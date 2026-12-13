# H59 Health

Private SwiftUI app for iPhone (iOS 17 and later). It connects directly to the H59 Max and writes to Apple Health. The source has no external dependencies. The Xcode project and shared scheme are checked in alongside the XcodeGen specification.

## Install and set up

1. Review the source and open `H59Health.xcodeproj`. Connect and unlock the intended iPhone. If prompted, trust this Mac and enable Developer Mode. Select the phone as the run destination.
2. In Xcode Settings → Accounts, sign in with your Apple Developer account. In the app target’s Signing & Capabilities tab, verify that automatic signing is enabled and select your team. To keep the selection local when regenerating the project, set `DEVELOPMENT_TEAM` in the ignored `Configuration/Signing.local.xcconfig` file. The bundle ID is `local.h59health.ios`. If your team needs a different identifier, choose it before the first install, then keep both the identifier and team stable for upgrades. Build and run. For signing renewal, reconnect and run a freshly signed build over the installed copy with the same team and bundle ID.

   iOS treats a build with a different bundle ID as a separate app. It gets its own enrolment and Health permissions. Existing Apple Health samples stay attributed to the app that saved them.
3. Grant Bluetooth access, select your H59 Max and review the retained history preview. Leave any other collector disconnected. Tap **Allow Apple Health writes** and grant the types you want. The app uses a write-only HealthKit permission request. You can change permissions in Health later.
4. Compare the preview dates with your wear history. Choose **Import history I recognise** if the dates are familiar, or **Start from this enrolment** to set the clock for new records. The band retains records for a limited time. Only records accepted by Health remain after the band overwrites them.
5. Move around briefly so the band can return a dated activity bucket. Wear it overnight and for a completed day, then tap **Sync now**. In Health, check Sleep, Heart Rate and Resting Heart Rate separately and inspect sample dates and the H59 Health source. The resting value is a personal estimate. Repeat the same sync and compare sample counts before and after.

### Optional Shortcuts trigger

Create a personal automation in Shortcuts for **Charger → Is Connected** or **Time of Day**, select **Run Immediately**, and add **Sync H59 Band**. Leave the app installed, detach the debugger and unlock after a restart. iOS chooses the timing of scheduled refreshes. Verify the automation with the phone locked after the first unlock and record the result.

### Reproduce the build

```sh
swift test --package-path BandCore
xcodebuild -project H59Health.xcodeproj -scheme H59Health -showdestinations
xcodebuild -project H59Health.xcodeproj -scheme H59Health \
  -destination 'platform=iOS Simulator,id=<installed-simulator-UUID>' test
xcodebuild -project H59Health.xcodeproj -scheme H59Health \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

This workspace’s SwiftPM sandbox requires `--disable-sandbox` when running package tests inside the managed shell. Xcode device and simulator services were run with host access.

The estimator is in [RestingRateEstimator.swift](BandCore/Sources/BandCore/RestingRateEstimator.swift). Modify sleep stages and quantity units in [HealthWriter.swift](App/HealthWriter.swift) and import defaults in [SyncCoordinator.swift](App/SyncCoordinator.swift). The [verification report](VERIFICATION.md) lists firmware assumptions and the remaining physical checks.
