# Extended telemetry (#20)

Target: MacBookPro11,5 / Monterey 12.7.6. Read-only AppleSmartBattery and IOPS. No new private SMC polling.

| Field | Source | Units / interpretation | Status |
| --- | --- | --- | --- |
| Display percentage | IOPS Current Capacity / Max Capacity | %; not raw capacity | Existing target evidence |
| Current | AppleSmartBattery Amperage | signed mA, including unsigned 64-bit representation | Existing target evidence; negative direction confirmed on target |
| Voltage | AppleSmartBattery Voltage | mV | Existing decoder; local unit check required |
| Battery power | same registry dictionary, Amperage × Voltage / 1,000,000 | W, signed; positive into pack, negative out; estimated terminal power | Implemented, native validation pending |
| Raw capacities | AppleRawCurrentCapacity / AppleRawMaxCapacity or matching standard pair | mAh | Existing decoder; never mix key families |
| Design capacity | DesignCapacity | mAh | Existing decoder |
| Temperature | Temperature | hundredths of °C, estimated | Existing target evidence |
| Cycle count | CycleCount | firmware count | Existing target evidence |
| AC / charging | IOPS, registry fallback | boolean | Existing decoder |
| Condition | IOPS BatteryHealth, registry fallback | reported text | Existing decoder |
| Pack flags | PermanentFailureStatus, OperationStatus | raw unsigned numeric values, bits uninterpreted | Collected, observed on target |
| Cell voltage | BatteryData.CellVoltage | mV, original array order, max-minus-min spread | Collected, target sum matches pack voltage |
| Adapter rating | AdapterDetails.Watts | nominal W, not measured draw; only when AC is reported | Collected, observed 85 W |
| Manufacture date | candidate ManufactureDate | encoding unverified | Not collected |
| Resistance | candidate BatteryData.Resistance | units unverified | Not collected |

The power calculation only accepts the exact current/voltage provenance from the same AppleSmartBattery read, signed current within ±100 A and voltage within 1–30 V. These broad sanity bounds reject gross unit mismatches; they do not prove units or guarantee physical plausibility. Do not equate battery terminal power with charger rating or whole-computer consumption. No inferred direction from AC connection or charging flag.

Snapshot payload version 1 adds optional extendedTelemetryVersion and batteryPowerWatts keys. Legacy records decode with nil values and are never rewritten. The existing SQLite v6 schema is unchanged. History records changes rather than periodic duplicates. Registry refresh cadence may differ from Durly's five-second observation interval.

## Local evidence collection

Run `bash scripts/probe-extended-telemetry.sh` on the target Mac. It prints only allowlisted numeric/boolean values, candidate key presence/type and numeric cell arrays; it never prints serials, full dictionaries, process details or raw strings. Repeat while plugged in and unplugged to validate direction, units and observed update cadence. Unsupported manufacture date and resistance remain uncollected. Raw status words are not interpreted as faults.

## Sanitized target evidence — 2026-12-01

Three observations at 15:18:40, 15:18:45 and 15:18:50 UTC on the initial Monterey target, AC connected, not charging: current 0 mA, adapter rating 85 W, failure status 0, operation status 58375. Pack/cells: 12033 mV / [4000,4022,4011]; 12015 mV / [3997,4016,4002] twice. The sum matches pack voltage exactly in all three observations; this supports mV units, not physical cell numbering. Spread is 22 then 19 mV. Cell arrays require 2–8 valid values in 2000–5000 mV and agreement with pack voltage within 200 mV (conservative heuristic, not a safety threshold). Missing or implausible values remain nil. Observed voltage changed within five seconds then stayed constant, so the poll interval is not a guaranteed sensor refresh cadence. ManufactureDate and BatteryData.Resistance were absent. Adapter rating is not measured input power. Signed discharge current confirmed in subsequent target evidence.

## Unplugged target evidence — 2026-12-01

At 21:39:25–35 UTC, three reads five seconds apart reported AC disconnected, not charging, 0 mA, 12011 mV, cell voltages [3993,4013,4005] (sum 12011 mV, spread 20 mV), adapter rating absent. Zero current while unplugged is observed but its physical accuracy is not established; sensor update may lag. Later measurements confirmed negative current; see below. Do not infer actual zero battery consumption from this reading.

## Nonzero discharge evidence — 2026-12-01

At 21:52:27 and 21:52:32 UTC: AC disconnected, charging false, -2582 mA, 11284 mV, estimated terminal power -29.135288 W, cells [3732,3797,3755] mV, spread 65 mV. At 21:52:37 UTC: -3030 mA, 11257 mV, estimated terminal power -34.10871 W, cells [3725,3791,3741] mV, spread 66 mV. Both cell sums match pack voltage exactly. Negative current while discharging confirmed; positive charging current is supported by earlier target observations with the previous battery. Zero-current observations immediately after disconnection do not establish physical zero consumption. No claim about precise sensor refresh latency.
