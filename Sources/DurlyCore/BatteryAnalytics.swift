import Foundation

public struct AnalyticsInput {
    public let epoch: UUID
    public let samples: [HistorySample]
    public let events: [HistoryEvent]
    public let truncated: Bool
    public init(epoch: UUID, samples: [HistorySample], events: [HistoryEvent], truncated: Bool = false) {
        self.epoch = epoch; self.samples = samples; self.events = events; self.truncated = truncated
    }
}

public struct Exposure {
    public fileprivate(set) var seconds: Double = 0
    public fileprivate(set) var weightedTotal: Double = 0
    public var mean: Double? { seconds > 0 ? weightedTotal / seconds : nil }
    fileprivate mutating func add(_ value: Double, _ duration: Double) {
        seconds += duration; weightedTotal += value * duration
    }
}

public struct CapacityTrend {
    public let sampleCount: Int
    public let firstMedianMah: Double?
    public let lastMedianMah: Double?
    public let changeMah: Double?
    public let spanSeconds: Double
}

public enum AnomalyKind: String, CaseIterable {
    case serviceWarning, highTemperature, capacityDecrease, chargeDrop, chargingInconsistency, cellImbalance
}
public enum FindingState: String { case unknown, normal, active }
public enum FindingSeverity: String { case advisory, warning }
public struct AnalyticsFinding {
    public let kind: AnomalyKind
    public let state: FindingState
    public let severity: FindingSeverity
    public let reason: String
    public let start: Date?
    public let end: Date?
}
public struct BatteryAnalyticsResult {
    public let epoch: UUID
    public let window: DateInterval
    public let truncated: Bool
    public let sampleCount: Int
    public let observedSeconds: Double
    public var unknownSeconds: Double { max(0, window.duration - observedSeconds) }
    public var coverage: Double { window.duration > 0 ? observedSeconds / window.duration : 0 }
    public let charge: Exposure
    public let temperature: Exposure
    public let chargeBandsSeconds: [Double]
    public let temperatureBandsSeconds: [Double]
    public let jointHighChargeHeatSeconds: Double
    public let jointKnownSeconds: Double
    public let ac: Exposure
    public let charging: Exposure
    public let dischargeMilliampHours: Double?
    public let throughputKnownSeconds: Double
    public let equivalentCycles: Double?
    public let firmwareCycles: Int?
    public let capacity: CapacityTrend
    public let findings: [AnalyticsFinding]
}

public enum BatteryAnalytics {
    private struct Segment {
        let start: Date
        let end: Date
        let sample: BatterySnapshot
        let session: UUID
        var duration: Double { end.timeIntervalSince(start) }
    }
    // Only closed sessions or intervals bounded by another observed change.
    // Never extend a final unclosed snapshot to now. Ignore ambiguous overlaps.
    private static func segments(_ input: AnalyticsInput, _ window: DateInterval) -> [Segment] {
        let grouped = Dictionary(grouping: input.samples.compactMap { record -> HistorySample? in
            guard record.session != nil, record.snapshot.capturedAt.timeIntervalSince1970.isFinite else { return nil }
            return record
        }, by: { $0.session! })
        let events = Dictionary(grouping: input.events.compactMap { event -> HistoryEvent? in
            guard event.session != nil, event.capturedAt.timeIntervalSince1970.isFinite else { return nil }
            return event
        }, by: { $0.session! })
        var candidates: [Segment] = []
        for (session, rows) in grouped {
            let ordered = rows.sorted { $0.id < $1.id }
            let markers = (events[session] ?? []).sorted { $0.id < $1.id }
            let starts = markers.filter { $0.kind == .recordingStarted }
            guard starts.count == 1, let start = starts.first else { continue }
            let endings = markers.filter { $0.kind != .recordingStarted && $0.kind != .manualSMC }
            guard endings.count <= 1, endings.first.map({ $0.id > start.id }) ?? true else { continue }
            let end = endings.first?.capturedAt
            guard ordered.allSatisfy({ row in
                row.snapshot.capturedAt >= start.capturedAt && (end.map { row.snapshot.capturedAt <= $0 } ?? true)
            }) else { continue }
            guard zip(ordered, ordered.dropFirst()).allSatisfy({ pair in pair.0.snapshot.capturedAt < pair.1.snapshot.capturedAt }) else { continue }
            for i in ordered.indices {
                let snapshot = ordered[i].snapshot
                guard let next = i + 1 < ordered.count ? ordered[i + 1].snapshot.capturedAt : end else { continue }
                let a = max(snapshot.capturedAt, window.start), b = min(next, window.end)
                if a < b { candidates.append(Segment(start: a, end: b, sample: snapshot, session: session)) }
            }
        }
        let sorted = candidates.sorted { $0.start < $1.start }
        // Exclude whole overlapping intervals, including nested overlaps.
        var result: [Segment] = []
        var i = 0
        while i < sorted.count {
            var j = i + 1, end = sorted[i].end
            while j < sorted.count && sorted[j].start < end {
                end = max(end, sorted[j].end); j += 1
            }
            if j == i + 1 { result.append(sorted[i]) }
            i = j
        }
        return result
    }

    private static func median(_ values: [Int]) -> Double? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        return (Double(sorted[(sorted.count - 1) / 2]) + Double(sorted[sorted.count / 2])) / 2
    }

    private static func capacityTrend(_ rows: [BatterySnapshot]) -> CapacityTrend {
        // Compare medians of first/last three readings only with consistent provenance.
        let valid = rows.filter { ($0.maxCapacity ?? 0) > 0 && ($0.maxCapacity ?? 0) <= 100_000 }
        let span = valid.last.map { $0.capturedAt.timeIntervalSince(valid.first!.capturedAt) } ?? 0
        let source = valid.first?.provenance?["maxCapacity"]
        let comparable = valid.count >= 6 && span >= 86400 && source != nil &&
            valid.allSatisfy { $0.provenance?["maxCapacity"] == source }
        let first = comparable ? median(valid.prefix(3).compactMap { $0.maxCapacity }) : nil
        let last = comparable ? median(valid.suffix(3).compactMap { $0.maxCapacity }) : nil
        return CapacityTrend(sampleCount: valid.count, firstMedianMah: first, lastMedianMah: last,
            changeMah: first.flatMap { a in last.map { $0 - a } }, spanSeconds: span)
    }

    public static func analyze(_ input: AnalyticsInput, window: DateInterval) -> BatteryAnalyticsResult {
        let rows = input.samples.map { $0.snapshot }.filter {
            $0.capturedAt.timeIntervalSince1970.isFinite && $0.capturedAt >= window.start && $0.capturedAt <= window.end
        }.sorted { $0.capturedAt < $1.capturedAt }
        let intervals = segments(input, window)
        var charge = Exposure(), temperature = Exposure(), ac = Exposure(), charging = Exposure()
        var chargeBands = [0.0, 0, 0], tempBands = [0.0, 0, 0]
        var observed = 0.0, joint = 0.0, jointHigh = 0.0, discharge = 0.0, throughput = 0.0
        var design: Int? = nil, designConsistent = true
        for interval in intervals {
            let s = interval.sample, d = interval.duration
            observed += d
            let soc = s.percentage.flatMap { (0...100).contains($0) ? $0 : nil }
            let temp = s.temperatureCelsius.flatMap { $0.isFinite && (-20...100).contains($0) ? $0 : nil }
            if let value = soc { charge.add(Double(value), d); chargeBands[value < 20 ? 0 : value < 80 ? 1 : 2] += d }
            if let value = temp { temperature.add(value, d); tempBands[value < 10 ? 0 : value < 35 ? 1 : 2] += d }
            if let value = soc, let t = temp { joint += d; if value >= 80 && t >= 35 { jointHigh += d } }
            if let value = s.externalPower { ac.add(value ? 1 : 0, d) }
            if let value = s.isCharging { charging.add(value ? 1 : 0, d) }
            if s.provenance?["currentMilliamps"] == "IORegistry:Amperage",
               let current = s.currentMilliamps, (-100_000...100_000).contains(current),
               current != 0, s.externalPower != nil, s.isCharging != nil,
               !(current < 0 && s.isCharging == true), !(current > 0 && s.externalPower == false) {
                // A zero reading is not reliable proof of no throughput.
                throughput += d
                discharge += max(0, -Double(current)) * d / 3600
                if let value = s.designCapacity, (1...100_000).contains(value), s.provenance?["designCapacity"] == "IORegistry:DesignCapacity" {
                    if let previous = design, previous != value { designConsistent = false }
                    design = value
                } else { designConsistent = false }
            }
        }
        let trend = capacityTrend(rows)
        let findings = rules(rows, intervals, trend, truncated: input.truncated)
        return BatteryAnalyticsResult(epoch: input.epoch, window: window, truncated: input.truncated,
            sampleCount: rows.count, observedSeconds: observed, charge: charge, temperature: temperature,
            chargeBandsSeconds: chargeBands, temperatureBandsSeconds: tempBands,
            jointHighChargeHeatSeconds: jointHigh, jointKnownSeconds: joint, ac: ac, charging: charging,
            dischargeMilliampHours: throughput > 0 ? discharge : nil, throughputKnownSeconds: throughput,
            equivalentCycles: throughput > 0 && designConsistent ? design.map { discharge / Double($0) } : nil,
            firmwareCycles: rows.last?.cycles, capacity: trend, findings: findings)
    }

    private static func rules(_ rows: [BatterySnapshot], _ intervals: [Segment], _ trend: CapacityTrend, truncated: Bool) -> [AnalyticsFinding] {
        func finding(_ kind: AnomalyKind, _ state: FindingState, _ reason: String, _ start: Date? = nil, _ end: Date? = nil) -> AnalyticsFinding {
            AnalyticsFinding(kind: kind, state: state, severity: kind == .serviceWarning ? .warning : .advisory,
                reason: reason, start: start, end: end)
        }
        // Evaluate consecutive observed time, reset at gaps and missing values.
        // Hysteresis: a lower recovery boundary must persist for the same duration.
        func persistent(_ kind: AnomalyKind, seconds: Double, classify: (BatterySnapshot) -> Int?) -> AnalyticsFinding {
            var state = FindingState.unknown, run = 0.0, category: Int? = nil
            var start: Date? = nil, previous: Segment? = nil, evidenceStart: Date? = nil
            for segment in intervals {
                if previous?.end != segment.start || previous?.session != segment.session {
                    state = .unknown; run = 0; category = nil; evidenceStart = nil
                }
                let next = classify(segment.sample)
                if next == nil { state = .unknown; run = 0; category = nil; evidenceStart = nil }
                else if next == 0 { run = 0; category = nil }
                else {
                    if next != category { run = 0; start = segment.start }
                    category = next; run += segment.duration
                    if run >= seconds { state = next == 1 ? .active : .normal; evidenceStart = start }
                }
                previous = segment
            }
            return finding(kind, state, state == .unknown ? "Insufficient continuous observed evidence" :
                state == .active ? "Provisional threshold persisted" : "Recovery threshold persisted",
                evidenceStart, intervals.last?.end)
        }
        let health = rows.last?.condition?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let service = health.map { ["service recommended", "service battery", "replace now", "replace soon"].contains($0) } ?? false
        let knownNormal = health.map { ["normal", "good"].contains($0) } ?? false
        let serviceFinding = finding(.serviceWarning, service ? .active : knownNormal ? .normal : .unknown,
            service ? "System reported service warning" : knownNormal ? "System reported normal health" : "No recognized health report",
            rows.last?.capturedAt, rows.last?.capturedAt)
        let hot = persistent(.highTemperature, seconds: 300) { s in
            guard let t = s.temperatureCelsius, t.isFinite, (-20...100).contains(t) else { return nil }
            return t >= 40 ? 1 : t <= 37 ? -1 : 0
        }
        let inconsistent = persistent(.chargingInconsistency, seconds: 120) { s in
            guard let ac = s.externalPower, let charging = s.isCharging, let current = s.currentMilliamps,
                  s.provenance?["currentMilliamps"] == "IORegistry:Amperage" else { return nil }
            if (!ac && charging) || (charging && current < -200) || (!ac && current > 200) { return 1 }
            if abs(Double(current)) <= 200 { return 0 }
            return -1
        }
        let imbalance = persistent(.cellImbalance, seconds: 300) { s in
            guard s.provenance?["cellVoltagesMillivolts"] == "IORegistry:BatteryData.CellVoltage",
                  let spread = s.cellVoltageSpreadMillivolts else { return nil }
            return spread >= 150 ? 1 : spread <= 100 ? -1 : 0
        }
        let capacity = trend.firstMedianMah.flatMap { first in trend.changeMah.map { $0 / first } }
        let capacityFinding = finding(.capacityDecrease, truncated || capacity == nil ? .unknown :
            capacity! <= -0.05 ? .active : .normal, "First/last three comparable capacity readings; minimum one-day span; not a lifetime forecast",
            rows.first?.capturedAt, rows.last?.capturedAt)
        var drop: (Date, Date)? = nil, comparable = false
        for (a,b) in zip(intervals, intervals.dropFirst()) where a.session == b.session && a.end == b.start {
            let elapsed = b.start.timeIntervalSince(a.start)
            if elapsed <= 60, let first = a.sample.percentage, let second = b.sample.percentage,
               (0...100).contains(first), (0...100).contains(second), a.sample.externalPower == b.sample.externalPower,
               a.sample.externalPower != nil {
                comparable = true
                if first - second >= 10 { drop = (a.start,b.start) }
            }
        }
        let dropFinding = finding(.chargeDrop, drop != nil ? .active : comparable ? .normal : .unknown,
            "Reported charge dropped at least 10 percentage points within 60 seconds; historical event, not diagnosis",
            drop?.0, drop?.1)
        return [serviceFinding, hot, capacityFinding, dropFinding, inconsistent, imbalance]
    }
}
