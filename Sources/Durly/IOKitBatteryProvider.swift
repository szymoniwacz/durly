import Foundation
import CryptoKit
import IOKit
import IOKit.ps
import DurlyCore

final class IOKitBatteryProvider: BatteryProvider {
    private(set) var batteryIdentity: String?
    func read() throws -> BatterySnapshot {
        batteryIdentity = nil
        // Query only the internal battery. No privileged calls or SMC writes.
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { throw BatteryReadError.unavailable }

        var powerSource: [String: Any]?
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?
                    .takeUnretainedValue() as? [String: Any],
                  description["Type"] as? String == "InternalBattery" else { continue }
            powerSource = description
            break
        }
        guard let powerSource = powerSource else { throw BatteryReadError.unavailable }

        var registry: [String: Any] = [:]
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("AppleSmartBattery"))
        if service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let values = properties?.takeRetainedValue() as? [String: Any] {
                registry = values
            }
        }
        // Use the battery's reported serial, never capacity or cycle count.
        if let raw = registry["BatterySerialNumber"] as? String ?? registry["Serial"] as? String {
            let serial = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = serial.lowercased()
            if !serial.isEmpty, serial.count >= 4,
               !["unknown", "none", "n/a", "not available", "default"].contains(normalized),
               Set(normalized).count > 1 {
                batteryIdentity = SHA256.hash(data: Data(("Durly/battery/v1:" + serial).utf8))
                    .map { String(format: "%02x", $0) }.joined()
            }
        }
        return BatteryDecoder.decode(registry: registry, powerSource: powerSource)
    }
}
