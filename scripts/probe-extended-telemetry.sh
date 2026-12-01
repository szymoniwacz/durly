#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "This read-only probe requires macOS." >&2
  exit 1
fi
# Stream the registry property list directly into an allowlisted Swift decoder.
# No raw registry file is written or printed.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/probe.swift" <<'SWIFT'
import Foundation
import CoreFoundation

func report(_ key: String, _ value: Any?) {
    guard let value = value else { print("\(key): unavailable"); return }
    if let number = value as? NSNumber {
        print("\(key): \(number.stringValue)")
    } else if let numbers = value as? [NSNumber], numbers.count <= 16 {
        print("\(key): \(numbers.map { $0.stringValue }.joined(separator: ", "))")
    } else {
        print("\(key): present (value withheld)")
    }
}
let data = FileHandle.standardInput.readDataToEndOfFile()
guard let roots = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [[String: Any]],
      let battery = roots.first else {
    fatalError("Battery registry unavailable")
}
print("Captured: " + ISO8601DateFormatter().string(from: Date()))
for key in ["Amperage", "Voltage", "CurrentCapacity", "MaxCapacity", "AppleRawCurrentCapacity", "AppleRawMaxCapacity", "DesignCapacity", "Temperature", "CycleCount", "ExternalConnected", "IsCharging", "BatteryInstalled", "PermanentFailureStatus", "OperationStatus", "CellVoltage", "ManufactureDate"] {
    report(key, battery[key])
}
let adapter = battery["AdapterDetails"] as? [String: Any]
report("AdapterDetails.Watts", adapter?["Watts"])
let pack = battery["BatteryData"] as? [String: Any]
report("BatteryData.Resistance", pack?["Resistance"])
report("BatteryData.CellVoltage", pack?["CellVoltage"])
report("BatteryData.Flags", pack?["Flags"])
SWIFT
swiftc "$tmp/probe.swift" -o "$tmp/probe"
for i in 1 2 3; do
  ioreg -r -c AppleSmartBattery -a | "$tmp/probe"
  if [[ "$i" != 3 ]]; then sleep 5; fi
done
