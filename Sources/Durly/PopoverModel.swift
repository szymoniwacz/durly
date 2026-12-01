import Foundation
import AppKit
import UniformTypeIdentifiers
import Combine
import Dispatch
import DurlyCore

final class PopoverModel: ObservableObject {
    @Published private(set) var snapshot: BatterySnapshot?
    @Published private(set) var settings: DisplaySettings
    var unavailable: Bool { snapshot == nil }

    @Published private(set) var smcProbeRunning = false
    @Published private(set) var smcProbeReport: String?
    @Published private(set) var smcProbeBlocked = false
    let canProbeSMC: Bool

    private let powerControl: PowerControl
    var controlExplanation: String {
        powerControl.capability.reason == .unsupportedDevice
            ? "Charge control is not verified for this Mac. Durly does not change charging."
            : "Charge control is under investigation for this Mac. Durly does not change charging."
    }
    @Published private(set) var historyStatus = "History not initialized"
    @Published private(set) var previousEpochAvailable = false
    @Published private(set) var recordingHistory = false
    @Published private(set) var recentHistory: [HistorySample] = []
    @Published private(set) var historyReadError = false
    private var history: BatteryHistory?
    private var capture = HistoryCapture()
    private var recordingSession: UUID?
    @Published private(set) var recentEvents: [HistoryEvent] = []
    @Published private(set) var previousEpoch: UUID?
    @Published private(set) var historyEpochs: [BatteryEpoch] = []
    @Published private(set) var viewedEpoch: UUID?
    @Published private(set) var observedBaseline: BatterySnapshot?
    private var historyLimit = 20
    @Published private(set) var exportingHistory = false
    private var historyVisible = false
    private var sleeping = false

    func setHistoryVisible(_ visible: Bool) {
        historyVisible = visible
        if visible { loadHistory() }
    }
    @Published private(set) var historyActionStatus: String?

    func exportSelectedHistory() {
        guard !exportingHistory, let history = history, let epoch = viewedEpoch else { return }
        let panel = NSSavePanel()
        panel.title = "Export battery history"
        panel.nameFieldStringValue = "Durly-" + epoch.uuidString + ".jsonl"
        panel.allowedContentTypes = [.init(filenameExtension: "jsonl") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportingHistory = true
        historyActionStatus = "Exporting…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status: String
            do {
                try history.export(epoch: epoch, to: url)
                status = "History exported."
            } catch {
                status = "Export failed. Choose a new file name."
            }
            DispatchQueue.main.async {
                self?.exportingHistory = false
                self?.historyActionStatus = status
            }
        }
    }

    func deleteSelectedArchive(_ epoch: UUID) {
        guard !exportingHistory, let history = history, epoch != previousEpoch else { return }
        do {
            try history.deleteArchivedEpoch(epoch)
            selectHistory(previousEpoch)
            historyActionStatus = "Archived battery deleted."
        } catch {
            historyActionStatus = "Deletion failed. History preserved."
        }
    }

    func selectHistory(_ id: UUID?) {
        historyActionStatus = nil
        viewedEpoch = id
        historyLimit = 20
        loadHistory()
    }

    func showMoreHistory() {
        historyLimit = min(historyLimit + 20, 10000)
        loadHistory()
    }

    var canShowMoreHistory: Bool {
        guard let epoch = historyEpochs.first(where: { $0.id == viewedEpoch }) else { return false }
        return Int64(recentHistory.count) < epoch.sampleCount && historyLimit < 10000
    }

    private let monitor: BatteryMonitor
    private let store: DisplaySettingsStore
    var onChange: (() -> Void)?

    init(provider: BatteryProvider, store: DisplaySettingsStore = DisplaySettingsStore()) {
        let identity = NativeSMCProbe.platformIdentity()
        self.canProbeSMC = SMCProbeTarget.supports(model: identity.model, os: identity.os, architecture: identity.architecture)
        let capability = ControlCapabilityDetector.detect(model: identity.model, os: identity.os, architecture: identity.architecture)
        self.powerControl = ReadOnlyBackend(reason: capability.reason ?? .unverifiedBackend)
        self.monitor = BatteryMonitor(provider: provider)
        self.store = store
        self.settings = store.load()
        do {
            let folder = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("Durly", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            history = try BatteryHistory(url: folder.appendingPathComponent("history.sqlite"))
            previousEpoch = try history?.latestEpoch()
            previousEpochAvailable = previousEpoch != nil
            historyStatus = "Waiting for battery telemetry"
        } catch { history = nil; historyStatus = "History unavailable: storage initialization failed" }
    }

    private func endRecording(_ kind: HistoryEventKind, status: String) {
        let epoch = capture.epoch
        let session = recordingSession
        // The discontinuity may only be detected well after observation ceased.
        // Never extend coverage to the detection time or a regressed wall clock.
        let lastObserved = capture.lastObservationTime
        let detectedAt = Date()
        capture.suspend()
        recordingSession = nil
        recordingHistory = false
        guard let epoch = epoch, let history = history else { return }
        do {
            try history.appendEvent(epoch: epoch, at: lastObserved ?? detectedAt, kind: kind,
                detail: "Session closed; detection Unix seconds: " + String(detectedAt.timeIntervalSince1970), session: session)
            historyStatus = status
            if historyVisible { loadHistory() }
        } catch {
            historyStatus = "Recording paused: could not save end event"
        }
    }

    func finishRecording() {
        endRecording(.appQuit, status: "Recording stopped")
    }

    func loadHistory() {
        guard let history = history else {
            recentHistory = []
            recentEvents = []
            observedBaseline = nil
            historyReadError = true
            return
        }
        do {
            historyEpochs = try history.epochs()
            if viewedEpoch == nil { viewedEpoch = previousEpoch }
            guard let epoch = viewedEpoch else {
                recentHistory = []
                recentEvents = []
                observedBaseline = nil
                historyReadError = false
                return
            }
            recentHistory = try history.sampleRecords(epoch: epoch, limit: historyLimit)
            recentEvents = try history.events(epoch: epoch, limit: 20)
            observedBaseline = try history.observedBaseline(epoch: epoch)
            historyReadError = false
        } catch {
            recentHistory = []
            recentEvents = []
            observedBaseline = nil
            historyReadError = true
        }
    }

    private var activeIdentity: String?

    private func ensureRecording() {
        guard let history = history, let sample = snapshot, sample.percentage != nil else { return }
        let identity = monitor.batteryIdentity
        if recordingHistory && activeIdentity == identity { recordHistory(); return }
        if recordingHistory {
            let knownReplacement = activeIdentity != nil && identity != nil
            endRecording(knownReplacement ? .replacement : .telemetryUnavailable,
                status: knownReplacement ? "Battery identity changed" : "Battery identity evidence changed")
        }
        do {
            let session = UUID()
            let id = try history.beginSession(identity: identity, sample: sample, session: session)
            let followedCurrent = viewedEpoch == nil || viewedEpoch == previousEpoch
            previousEpoch = id
            previousEpochAvailable = true
            if followedCurrent && viewedEpoch != id { viewedEpoch = id; historyLimit = 20 }
            recordingSession = session
            activeIdentity = identity
            capture.select(id)
            recordingHistory = true
            capture.recorded(sample, uptime: ProcessInfo.processInfo.systemUptime)
            historyStatus = identity == nil ? "Recording · unidentified battery" : "Recording · last saved " + DateFormatter.localizedString(from: sample.capturedAt, dateStyle: .none, timeStyle: .medium)
            if historyVisible { loadHistory() }
        } catch {
            capture.suspend()
            recordingSession = nil
            recordingHistory = false
            historyStatus = "History unavailable: storage or identity error"
        }
    }

    private func recordHistory() {
        guard let history = history, let sample = snapshot, let epoch = capture.epoch, let session = recordingSession else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        if capture.clockRegressed(sample, uptime: uptime) {
            endRecording(.clockChange, status: "Recording paused: clock changed or observation gap")
            ensureRecording()
            return
        }
        let changed = capture.shouldCapture(sample, uptime: uptime, now: Date())
        capture.observed(sample, uptime: uptime)
        guard changed else { return }
        do {
            try history.append(sample, epoch: epoch, session: session)
            capture.recorded(sample, uptime: uptime)
            if historyVisible { loadHistory() }
            historyStatus = (activeIdentity == nil ? "Recording · unidentified battery · " : "Recording · ") + "last saved " + DateFormatter.localizedString(from: sample.capturedAt, dateStyle: .none, timeStyle: .medium)
        } catch {
            endRecording(.telemetryUnavailable, status: "Recording paused: storage error")
        }
    }

    func suspendHistory(kind: HistoryEventKind = .telemetryUnavailable) {
        endRecording(kind, status: "Waiting for battery telemetry")
    }

    // Explicit, one-shot diagnostic only; never poll the private driver.
    func probeSMC() {
        guard !sleeping, canProbeSMC, !smcProbeRunning, !smcProbeBlocked else { return }
        let probeEpoch = capture.epoch
        let probeSession = recordingSession
        let probeStarted = Date()
        smcProbeRunning = true
        smcProbeReport = nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report: String
            let blocked: Bool
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = TimeZone.current
            do {
                let result = try NativeSMCProbe.read()
                var lines = ["Started: " + formatter.string(from: result.startedAt),
                             "Completed: " + formatter.string(from: result.completedAt)]
                lines += SMCChargeKey.allCases.map { key in
                    switch result.values[key] {
                    case .success(let value)?: return "\(key.rawValue): \(value)"
                    case .failure(let error)?: return "\(key.rawValue): \(error)"
                    case nil: return "\(key.rawValue): unavailable"
                    }
                }
                if let error = result.closeError {
                    lines.append("Connection close failed: \(error). Further reads disabled until restart.")
                }
                report = lines.joined(separator: "\n")
                blocked = result.closeError != nil
            } catch {
                report = "Attempt ended: " + formatter.string(from: Date()) + "\nSMC unavailable: \(error)"
                blocked = (error as? SMCReadError) == .sessionBlocked
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.smcProbeReport = report
                self.smcProbeBlocked = blocked
                self.smcProbeRunning = false
                if let epoch = probeEpoch, let session = probeSession,
                   self.capture.epoch == epoch, self.recordingSession == session,
                   let history = self.history {
                    do {
                        try history.appendEvent(epoch: epoch, at: probeStarted, kind: .manualSMC,
                            detail: report, session: session)
                        self.loadHistory()
                    } catch {
                        self.endRecording(.telemetryUnavailable, status: "Recording paused: diagnostic save failed")
                    }
                } else {
                    self.smcProbeReport = report + "\nNot archived: no continuous confirmed recording session."
                }
            }
        }
    }

    func refresh() {
        guard !sleeping else { return }
        monitor.refresh()
        snapshot = BatteryPresentation.fresh(monitor.snapshot, settings: settings)
        if snapshot?.percentage == nil { suspendHistory() } else { ensureRecording() }
        onChange?()
    }

    func update(showPercentage: Bool? = nil, showDetails: Bool? = nil, refreshSeconds: Int? = nil) {
        let next = DisplaySettings(showPercentage: showPercentage ?? settings.showPercentage,
                                   showDetails: showDetails ?? settings.showDetails,
                                   refreshSeconds: refreshSeconds ?? settings.refreshSeconds)
        guard next != settings else { return }
        let intervalChanged = next.refreshSeconds != settings.refreshSeconds
        settings = next
        store.save(next)
        if intervalChanged { refresh() } else { expireStaleSnapshot(); onChange?() }
    }

    func resumeAfterWake() {
        sleeping = false
        refresh()
    }

    func invalidateSnapshot() {
        sleeping = true
        suspendHistory(kind: .sleep)
        snapshot = nil
        onChange?()
    }

    func expireStaleSnapshot() {
        if snapshot != nil && BatteryPresentation.fresh(snapshot, settings: settings) == nil {
            suspendHistory()
            snapshot = nil
            onChange?()
        }
    }

    var chargeState: String { BatteryPresentation.chargeState(for: snapshot) }
    var batterySymbol: String { BatteryPresentation.symbol(for: snapshot?.percentage) }

    var healthSeverity: BatteryHealthSeverity { BatteryHealthSeverity.classify(snapshot?.condition) }

    var healthWarning: String? {
        guard let condition = snapshot?.condition?.trimmingCharacters(in: .whitespacesAndNewlines),
              !condition.isEmpty else { return nil }
        return BatteryHealthSeverity.classify(condition) == .normal ? nil : condition
    }
}
