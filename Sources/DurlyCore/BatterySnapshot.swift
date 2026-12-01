import Foundation
import CoreFoundation

public struct BatterySnapshot: Equatable, Codable {
    public let capturedAt: Date
    public let percentage: Int?
    public let externalPower: Bool?
    public let isCharging: Bool?
    public let cycles: Int?
    public let currentCapacity: Int?
    public let maxCapacity: Int?
    public let designCapacity: Int?
    public let temperatureCelsius: Double?
    public let currentMilliamps: Int64?
    public let voltageMillivolts: Int?
    public let condition: String?
    // Missing in legacy records; values name the actual selected source/key.
    public var provenance: [String: String]? = nil

    // Additive payload version; nil denotes an older snapshot, not zero power.
    public var extendedTelemetryVersion: Int? = nil
    public var batteryPowerWatts: Double? = nil
    public var cellVoltagesMillivolts: [Int]? = nil
    public var adapterRatedWatts: Int? = nil
    public var permanentFailureStatus: Int? = nil
    public var operationStatus: Int? = nil

    public var cellVoltageSpreadMillivolts: Int? {
        guard let cells = cellVoltagesMillivolts, cells.count >= 2,
              cells.allSatisfy({ (2000...5000).contains($0) }),
              let low = cells.min(), let high = cells.max() else { return nil }
        return high - low
    }

    // Same AppleSmartBattery registry snapshot only. Positive is into the
    // battery, negative is out of it; not adapter input or system consumption.
    public static func signedBatteryPower(currentMilliamps: Int64?, voltageMillivolts: Int?,
                                         provenance: [String: String]?) -> Double? {
        guard provenance?["currentMilliamps"] == "IORegistry:Amperage",
              provenance?["voltageMillivolts"] == "IORegistry:Voltage",
              let current = currentMilliamps, (-100_000...100_000).contains(current),
              let voltage = voltageMillivolts, (1_000...30_000).contains(voltage)
        else { return nil }
        return Double(current) * Double(voltage) / 1_000_000
    }

    public var rawChargePercentage: Double? {
        guard let current = currentCapacity, let max = maxCapacity, max > 0,
              current <= max else { return nil }
        return Double(current) / Double(max) * 100
    }

    public var capacityRetention: Double? {
        guard let max = maxCapacity, let design = designCapacity, design > 0 else { return nil }
        return Double(max) / Double(design) * 100
    }

    public func isStale(at now: Date = Date(), maximumAge: TimeInterval = 30) -> Bool {
        let age = now.timeIntervalSince(capturedAt)
        return age < 0 || age > maximumAge
    }
}

public protocol BatteryProvider {
    func read() throws -> BatterySnapshot
    var batteryIdentity: String? { get }
}

public extension BatteryProvider {
    var batteryIdentity: String? { nil }
}

// Reject placeholder or conflicting evidence rather than matching a different
// physical battery. Raw serials remain transient and are never exported.
public enum BatteryIdentityEvidence {
    public static func serial(registry: [String: Any]) -> String? {
        let candidates = ["BatterySerialNumber", "Serial"].compactMap { key -> String? in
            guard let raw = registry[key] as? String else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = value.lowercased()
            guard (4...128).contains(value.count),
                  !["unknown", "none", "n/a", "not available", "default", "invalid", "undefined", "null", "123456789", "1234567890", "0123456789"].contains(lower),
                  Set(lower).count > 1,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            return value
        }
        let unique = Set(candidates)
        return unique.count == 1 ? unique.first : nil
    }
}

public enum BatteryReadError: Error { case unavailable }

public enum BatteryDecoder {
    private static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let i = Int(n.stringValue), i >= 0 else { return nil }
        return i
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    // IOKit may expose a negative current as an unsigned 64-bit number.
    private static func current(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let signed = Int64(n.stringValue) ?? UInt64(n.stringValue).map { Int64(bitPattern: $0) }
        guard let signed = signed, (-100_000...100_000).contains(signed) else { return nil }
        return signed
    }

    private static func positive(_ value: Any?) -> Int? {
        guard let n = integer(value), n > 0 else { return nil }
        return n
    }

    private static func capacityPair(_ current: Any?, _ maximum: Any?) -> (Int, Int)? {
        guard let current = integer(current), let maximum = positive(maximum), current <= maximum else { return nil }
        return (current, maximum)
    }

    public static func decode(registry: [String: Any], powerSource: [String: Any],
                              capturedAt: Date = Date()) -> BatterySnapshot {
        let displayed: Int?
        if let cur = integer(powerSource["Current Capacity"]),
           let max = positive(powerSource["Max Capacity"]), cur <= max {
            displayed = Int((Double(cur) / Double(max) * 100).rounded())
        } else { displayed = nil }
        let temperature = integer(registry["Temperature"]).map { Double($0) / 100 }
            .flatMap { (-20...100).contains($0) ? $0 : nil }
        let source: Bool?
        switch powerSource["Power Source State"] as? String {
        case "AC Power": source = true
        case "Battery Power": source = false
        default: source = boolean(registry["ExternalConnected"])
        }
        // Never combine capacity values from different registry key families.
        let raw = capacityPair(registry["AppleRawCurrentCapacity"], registry["AppleRawMaxCapacity"])
        let standard = capacityPair(registry["CurrentCapacity"], registry["MaxCapacity"])
        let pair = raw ?? standard
        // Preserve individually available capacity data if no complete pair exists,
        // but select both fields from the same family.
        let useRaw = raw != nil || (standard == nil && (integer(registry["AppleRawCurrentCapacity"]) != nil || positive(registry["AppleRawMaxCapacity"]) != nil))
        let partialCurrent = integer(registry[useRaw ? "AppleRawCurrentCapacity" : "CurrentCapacity"])
        let partialMax = positive(registry[useRaw ? "AppleRawMaxCapacity" : "MaxCapacity"])
        let selectedCurrent = pair?.0 ?? (partialMax == nil ? partialCurrent : nil)
        let selectedMax = pair?.1 ?? partialMax
        var snapshot = BatterySnapshot(
            capturedAt: capturedAt, percentage: displayed, externalPower: source,
            isCharging: boolean(powerSource["Is Charging"]) ?? boolean(registry["IsCharging"]),
            cycles: integer(registry["CycleCount"]),
            currentCapacity: selectedCurrent,
            maxCapacity: selectedMax,
            designCapacity: positive(registry["DesignCapacity"]),
            temperatureCelsius: temperature, currentMilliamps: current(registry["Amperage"]),
            voltageMillivolts: positive(registry["Voltage"]),
            condition: powerSource["BatteryHealth"] as? String
                ?? registry["BatteryHealth"] as? String
                ?? registry["BatteryHealthCondition"] as? String
        )
        var provenance: [String: String] = [:]
        if displayed != nil { provenance["percentage"] = "IOPS:Current Capacity/Max Capacity" }
        if source != nil {
            provenance["externalPower"] = ["AC Power", "Battery Power"].contains(powerSource["Power Source State"] as? String ?? "")
                ? "IOPS:Power Source State" : "IORegistry:ExternalConnected"
        }
        if snapshot.isCharging != nil {
            provenance["isCharging"] = boolean(powerSource["Is Charging"]) != nil ? "IOPS:Is Charging" : "IORegistry:IsCharging"
        }
        if selectedCurrent != nil { provenance["currentCapacity"] = useRaw ? "IORegistry:AppleRawCurrentCapacity" : "IORegistry:CurrentCapacity" }
        if selectedMax != nil { provenance["maxCapacity"] = useRaw ? "IORegistry:AppleRawMaxCapacity" : "IORegistry:MaxCapacity" }
        if snapshot.cycles != nil { provenance["cycles"] = "IORegistry:CycleCount" }
        if snapshot.designCapacity != nil { provenance["designCapacity"] = "IORegistry:DesignCapacity" }
        if snapshot.temperatureCelsius != nil { provenance["temperatureCelsius"] = "IORegistry:Temperature" }
        if snapshot.currentMilliamps != nil { provenance["currentMilliamps"] = "IORegistry:Amperage" }
        if snapshot.voltageMillivolts != nil { provenance["voltageMillivolts"] = "IORegistry:Voltage" }
        if snapshot.condition != nil {
            provenance["condition"] = powerSource["BatteryHealth"] is String ? "IOPS:BatteryHealth"
                : registry["BatteryHealth"] is String ? "IORegistry:BatteryHealth" : "IORegistry:BatteryHealthCondition"
        }
        // These keys are verified on the initial Intel Monterey target.
        // Cell array ordering is retained; no physical cell labels inferred.
        let pack = registry["BatteryData"] as? [String: Any]
        if let values = pack?["CellVoltage"] as? [Any], (2...8).contains(values.count),
           let voltage = snapshot.voltageMillivolts {
            let cells = values.compactMap { integer($0) }
            if cells.count == values.count, cells.allSatisfy({ (2000...5000).contains($0) }),
               (1000...30000).contains(voltage),
               abs(cells.reduce(0, +) - voltage) <= 200 {
                snapshot.cellVoltagesMillivolts = cells
                provenance["cellVoltagesMillivolts"] = "IORegistry:BatteryData.CellVoltage"
            }
        }
        let adapter = registry["AdapterDetails"] as? [String: Any]
        if source == true, let watts = positive(adapter?["Watts"]), (1...500).contains(watts) {
            snapshot.adapterRatedWatts = watts
            provenance["adapterRatedWatts"] = "IORegistry:AdapterDetails.Watts"
        }
        if let flags = integer(registry["PermanentFailureStatus"]), flags <= Int(UInt32.max) {
            snapshot.permanentFailureStatus = flags
            provenance["permanentFailureStatus"] = "IORegistry:PermanentFailureStatus"
        }
        if let flags = integer(registry["OperationStatus"]), flags <= Int(UInt32.max) {
            snapshot.operationStatus = flags
            provenance["operationStatus"] = "IORegistry:OperationStatus"
        }
        snapshot.extendedTelemetryVersion = 1
        snapshot.batteryPowerWatts = BatterySnapshot.signedBatteryPower(
            currentMilliamps: snapshot.currentMilliamps, voltageMillivolts: snapshot.voltageMillivolts,
            provenance: provenance)
        if snapshot.batteryPowerWatts != nil {
            provenance["batteryPowerWatts"] = "Derived:IORegistry:Amperage*Voltage/1000000"
        }
        snapshot.provenance = provenance
        return snapshot
    }
}

public final class BatteryMonitor {
    public private(set) var snapshot: BatterySnapshot?
    public private(set) var failed = false
    public private(set) var batteryIdentity: String?
    private let provider: BatteryProvider
    public init(provider: BatteryProvider) { self.provider = provider }
    public func refresh() {
        do { snapshot = try provider.read(); batteryIdentity = provider.batteryIdentity; failed = false }
        catch { snapshot = nil; batteryIdentity = nil; failed = true }
    }
    public func freshSnapshot(at now: Date = Date()) -> BatterySnapshot? {
        guard !failed, let value = snapshot, !value.isStale(at: now) else { return nil }
        return value
    }
}
