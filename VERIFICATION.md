# H59 Health verification

Test environment: Xcode 27.2 (27B52), iOS SDK 27.2, iOS 26.1 simulator and iOS 27.2.1 on a physical iPhone. The deployment target is iOS 17. The Max comparison reader returned Device Information, battery status and populated step history. The iOS app was signed, installed and launched. Foreground testing confirmed Bluetooth connectivity and successful HealthKit writes for heart rate and spot oxygen. Build 2 added the date-validated heart-rate fallback for the sleep clock check. Sleep and individual Apple Health source and timestamp checks remain pending.

## Local command results

| Command | Result |
| --- | --- |
| `swift test --disable-sandbox --package-path BandCore --scratch-path /tmp/h59-core-build -Xswiftc -module-cache-path -Xswiftc /tmp/h59-core-modules` | 6 tests passed. |
| `xcodebuild -project H59Health.xcodeproj -scheme H59Health -showdestinations` | Found the installed iPhone 17 simulator and generic iOS destination. |
| `xcodebuild -project H59Health.xcodeproj -scheme H59Health -destination 'platform=iOS Simulator,id=<installed simulator UUID>' -derivedDataPath /tmp/h59-sim-build -parallel-testing-enabled NO -test-timeouts-enabled YES -maximum-test-execution-time-allowance 60 test` | 5 tests passed on build 2, including the dated heart-rate fallback for sleep. Tests use a simulated band and recording Health destination. |
| `xcodebuild -project H59Health.xcodeproj -scheme H59Health -destination 'generic/platform=iOS' -derivedDataPath /tmp/h59-device-build CODE_SIGNING_ALLOWED=NO build` | Unsigned iPhone build succeeded. |

The physical build used `xcodebuild -project H59Health.xcodeproj -scheme H59Health -destination "platform=iOS,id=<confirmed phone UDID>" -allowProvisioningUpdates build` (an equivalent named destination was used for the first install). Code signature verification passed before `xcrun devicectl device install app` and `xcrun devicectl device process launch` both succeeded.

## Stream status

| Stream | App path | Evidence still needed |
| --- | --- | --- |
| Device information and battery | Standard GATT services, Keychain identity and checked UART battery response | Fresh reads, restoration and interrupted reconnect on the owner’s iPhone |
| Steps and distance | Indexed `43` records to quantity samples. Each field handles its own missing markers. | Physical reply comparison, 15-minute time alignment and repeat sync |
| Energy | Raw interval fields on a related activity sample. Current-day native kcal enabled if the flag and all three sums match the `48` summary. | Confirm scale on Max. Historical scale propagation and daily-only reconciliation are pending. |
| Sleep | Detail `27` to stage samples, complete-session replacement and scoped removal. Wake-date index is the initial assumption and can be changed before the first clock setting. | Ordinary detail access, real cross-midnight index and stage confirmation. The legacy UART probe diagnoses availability. Its stage encoding and conditional local enrolment fallback are unresolved. |
| Naps | Interleaved `3E` to unspecified sleep for confirmed intervals. Detailed sleep takes precedence on overlap. | Real populated reply, index basis and nap-specific codes |
| Heart rate | Indexed `15`, validation of the returned day and cadence, gaps preserved | Confirm packet count and header interpretation on Max, plus populated logging read-back after wear |
| Resting heart rate | Daily quiet-window estimate and independent HealthKit type. Requires a complete activity reply and readable workout summary. | A completed wear day, separate Health permission and real write. No native Max daily value established. |
| Oxygen | Hourly extrema can be hosted as cardiac metadata with oxygen permission. Foreground subtype 3 can save a valid spot rate as a fractional percentage. | Echo on days 0 and 1, real extrema and a real spot measurement |
| HRV | Vendor intervals as related cardiac metadata when an HR host and HRV permission are available | Confirm response variant, unit and statistic before enabling a native mapping |
| Stress | Vendor intervals as related cardiac metadata when an HR host is available | Confirm response variant, scaling and time basis |
| Blood pressure | Foreground subtype 2 checks status and requires a populated pair. Saves a HealthKit correlation. | Real firmware reply, exact supported result shape and correlation retry behaviour on the phone |
| Workouts | Detail `41/42` summaries through HKWorkoutBuilder. Generic workout activity with vendor type and summary fields as metadata. Interval metrics have their own import path. | Populated reply, native activity catalogue, detail `43/44/45`, timestamps and workout revision behaviour on the phone |
| Temperature, respiration and other metrics | No decoder or Health write path for additional unconfirmed streams | Capability discovery and a supported, identifiable reading |

## Remaining device checks

- Compare a fresh activity interval and the accepted oxygen and heart-rate samples with Apple Health. Keep device identifiers and personal values out of this report.
- Verify the retained-history choice on the band before clock changes. After a reset or time-zone change, use the in-app history preview before setting the clock again. Relative date streams require a dated activity anchor or a populated, date-validated heart-rate record after enrolment. Older dates already previewed are only imported through that explicit choice. Coverage scans through offset 14 on a full resync, with rotation on normal runs. Exact retention by stream is unknown.
- Wear the band for a night and a completed day. Confirm the sleep index against actual wake time, the HR series and the resting result in Apple Health. Compare sample counts on two identical syncs and check source attribution. Test disconnect, locked charging, return to range and reboot with first unlock.
- Follow-up code gaps include accessory setup on eligible OS versions, firmware-specific setup for additional logging, per-stream persisted coverage, preservation of enrichment metadata through incomplete retries, partial nap overlap reconciliation, and a user-confirmed range removal action. Background refresh and the Shortcuts intent require locked-phone testing.

Protocol code was implemented in Swift from the supplied Max reader and the packet descriptions in the handoff. The related repositories are reference material and their libraries are absent from the application. Health is the measurement store. Local storage contains settings, Keychain enrolment and keyed receipt and reconciliation identifiers.
