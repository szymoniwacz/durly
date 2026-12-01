# Extended telemetry (#20)

Target: MacBookPro11,5 / Monterey 12.7.6. Read-only AppleSmartBattery and IOPS. No new private SMC polling.

| Field | Source | Units / interpretation | Status |
| --- | --- | --- | --- |
| Display percentage | IOPS Current Capacity / Max Capacity | %; not raw capacity | Existing target evidence |
| Current | AppleSmartBattery Amperage | signed mA, including unsigned 64-bit representation | Existing target evidence; negative direction requires local validation |
| Voltage | AppleSmartBattery Voltage | mV | Existing decoder; local unit check required |
| Battery power | same registry dictionary, Amperage × Voltage / 1,000,000 | W, signed; positive into pack, negative out; estimated terminal power | Implemented, native validation pending |
| Raw capacities | AppleRawCurrentCapacity / AppleRawMaxCapacity or matching standard pair | mAh | Existing decoder; never mix key families |
| Design capacity | DesignCapacity | mAh | Existing decoder |
| Temperature | Temperature | hundredths of °C, estimated | Existing target evidence |
| Cycle count | CycleCount | firmware count | Existing target evidence |
| AC / charging | IOPS, registry fallback | boolean | Existing decoder |
| Condition | IOPS BatteryHealth, registry fallback | reported text | Existing decoder |
| Pack flags | candidate numeric flags only | semantics unverified | Not collected |
| Cell voltage | candidate CellVoltage array | units and cell mapping unverified | Not collected |
| Adapter rating | candidate AdapterDetails.Watts | nominal rating, not measured draw | Not collected pending device evidence |
| Manufacture date | candidate ManufactureDate | encoding unverified | Not collected |
| Resistance | candidate BatteryData.Resistance | units unverified | Not collected |

The power calculation only accepts the exact current/voltage provenance from the same AppleSmartBattery read, signed current within ±100 A and voltage within 1–30 V. These broad sanity bounds reject gross unit mismatches; they do not prove units or guarantee physical plausibility. Do not equate battery terminal power with charger rating or whole-computer consumption. No inferred direction from AC connection or charging flag.

Snapshot payload version 1 adds optional extendedTelemetryVersion and batteryPowerWatts keys. Legacy records decode with nil values and are never rewritten. The existing SQLite v6 schema is unchanged. History records changes rather than periodic duplicates. Registry refresh cadence may differ from Durly's five-second observation interval.

## Local evidence collection

Run `bash scripts/probe-extended-telemetry.sh` on the target Mac. It prints only allowlisted numeric/boolean values, candidate key presence/type and numeric cell arrays; it never prints serials, full dictionaries, process details or raw strings. Repeat while plugged in and unplugged to validate direction, units and observed update cadence. Candidate fields are deliberately not persisted until their semantics are established.
