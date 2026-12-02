import Foundation

// Recording sessions are isolated when identity is unavailable.
// No identity is inferred from capacity or cycle count.
public struct HistoryCapture {
    public private(set) var epoch: UUID?
    private var last: BatterySnapshot?
    private var lastUptime: TimeInterval?
    private var lastObservedAt: Date?
    private var lastObservedUptime: TimeInterval?
    public var lastObservationTime: Date? { lastObservedAt }
    public init() {}
    public mutating func select(_ epoch: UUID) {
        self.epoch = epoch
        last = nil
        lastUptime = nil
        lastObservedAt = nil
        lastObservedUptime = nil
    }
    public mutating func suspend() {
        epoch = nil
        last = nil
        lastUptime = nil
        lastObservedAt = nil
        lastObservedUptime = nil
    }
    public func clockRegressed(_ sample: BatterySnapshot, uptime: TimeInterval) -> Bool {
        guard let last = lastObservedAt, let previous = lastObservedUptime else { return false }
        let elapsed = uptime - previous
        let wall = sample.capturedAt.timeIntervalSince(last)
        return elapsed < 0 || wall < 0 || abs(wall - elapsed) > 2 || elapsed > 15
    }
    public func shouldCapture(_ sample: BatterySnapshot, uptime: TimeInterval, now: Date) -> Bool {
        guard epoch != nil, uptime.isFinite, uptime >= 0,
              !sample.isStale(at: now, maximumAge: 30),
              sample.percentage != nil else { return false }
        guard let last = last, let previous = lastUptime else { return true }
        guard uptime >= previous, sample.capturedAt > last.capturedAt else { return false }
        let elapsed = uptime - previous
        return elapsed >= 1 && (
            sample.externalPower != last.externalPower || sample.isCharging != last.isCharging ||
             sample.condition != last.condition || sample.percentage != last.percentage ||
             sample.provenance != last.provenance ||
             sample.extendedTelemetryVersion != last.extendedTelemetryVersion ||
             sample.batteryPowerWatts != last.batteryPowerWatts ||
             sample.cellVoltagesMillivolts != last.cellVoltagesMillivolts ||
             sample.adapterRatedWatts != last.adapterRatedWatts ||
             sample.permanentFailureStatus != last.permanentFailureStatus ||
             sample.operationStatus != last.operationStatus ||
             sample.cycles != last.cycles || sample.currentCapacity != last.currentCapacity ||
             sample.maxCapacity != last.maxCapacity || sample.designCapacity != last.designCapacity ||
             sample.temperatureCelsius != last.temperatureCelsius ||
             sample.currentMilliamps != last.currentMilliamps || sample.voltageMillivolts != last.voltageMillivolts)
    }
    public mutating func observed(_ sample: BatterySnapshot, uptime: TimeInterval) {
        lastObservedAt = sample.capturedAt
        lastObservedUptime = uptime
    }
    public mutating func recorded(_ sample: BatterySnapshot, uptime: TimeInterval) {
        last = sample
        lastUptime = uptime
        observed(sample, uptime: uptime)
    }
}
