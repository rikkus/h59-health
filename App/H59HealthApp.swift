import AppIntents
import BackgroundTasks
import BandCore
import SwiftUI

@MainActor
final class Runtime {
    static let shared = Runtime()
    let bluetooth: BluetoothBand
    let sync: SyncCoordinator
    private let refreshID = "local.h59health.ios.refresh"

    private init() {
        let bluetooth = BluetoothBand()
        let health = AppleHealth()
        self.bluetooth = bluetooth
        sync = SyncCoordinator(transport: bluetooth, health: health,
                               writer: HealthWriter(health, receiptsURL: try? LocalState.url("receipts.json")))
        bluetooth.restored = { [weak self] in
            guard let self else { return }
            Task { _ = await self.sync.sync(duration: 25) }
        }
    }

    func registerRefresh() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: .main) { task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in
                self.scheduleRefresh()
                refresh.expirationHandler = { Task { @MainActor in self.sync.cancel() } }
                let success = await self.sync.sync(duration: 24)
                refresh.setTaskCompleted(success: success)
            }
        }
    }

    func scheduleRefresh() {
        guard sync.enrollment?.clock != nil else { return }
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date().addingTimeInterval(45 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

final class LaunchDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Runtime.shared.registerRefresh()
        return true
    }
}

struct SyncBandIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync H59 Band"
    static let description = IntentDescription("Download records from your H59 Max and save them to Apple Health.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let success = await Runtime.shared.sync.sync(duration: 25)
        Runtime.shared.scheduleRefresh()
        let dialog: IntentDialog = success ? "H59 sync ran. Open H59 Health for stream status." :
            "H59 sync could not complete. Check setup and band range in H59 Health."
        return .result(dialog: dialog)
    }
}

struct H59Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SyncBandIntent(), phrases: ["Sync my band with \(.applicationName)"],
                    shortTitle: "Sync H59 Band", systemImageName: "arrow.trianglehead.clockwise.rotate.90")
    }
}

@main
struct H59HealthApp: App {
    @UIApplicationDelegateAdaptor(LaunchDelegate.self) private var launchDelegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            H59Status(sync: Runtime.shared.sync, bluetooth: Runtime.shared.bluetooth)
                .onChange(of: phase, initial: true) { _, phase in
                    if phase == .active {
                        Runtime.shared.scheduleRefresh()
                        Task { _ = await Runtime.shared.sync.sync() }
                    }
                }
        }
    }
}

private struct H59Status: View {
    @ObservedObject var sync: SyncCoordinator
    @ObservedObject var bluetooth: BluetoothBand
    @Environment(\.scenePhase) private var phase
    @State private var showClockConfirmation = false
    @State private var importHistory = false

    var body: some View {
        NavigationStack {
            List {
                Section("Band") {
                    if let band = sync.enrollment {
                        LabeledContent("Accessory", value: band.peer.name)
                        LabeledContent("Firmware", value: band.identity.firmware)
                        LabeledContent("Hardware", value: band.identity.hardware)
                        if phase == .active, let battery = sync.battery {
                            LabeledContent("Battery", value: "\(battery)%\(sync.charging ? " · Charging" : "")")
                        }
                    } else {
                        Button("Find H59 Max") { bluetooth.scan() }
                        ForEach(bluetooth.discovered) { peer in
                            Button(peer.name) { Task { await sync.select(peer) } }
                        }
                    }
                    Text(bluetooth.state).foregroundStyle(.secondary)
                }
                Section("Sync") {
                    Text(sync.message).font(.subheadline)
                    if sync.running { ProgressView().accessibilityLabel("Working") }
                    Button("Allow Apple Health writes") { Task { await sync.authorize() } }.disabled(sync.running)
                    if let preview = sync.preview, phase == .active { previewContent(preview) }
                    if let band = sync.enrollment, sync.preview == nil {
                        if band.clock != nil {
                            Button("Sync now") { Task { _ = await sync.sync() } }.disabled(sync.running)
                            Button("Resync retained days") { Task { _ = await sync.sync(full: true, duration: 180) } }.disabled(sync.running)
                            if phase == .active {
                                if let minutes = sync.sleepMinutes { LabeledContent("Latest night asleep", value: "\(minutes / 60) h \(minutes % 60) min") }
                                if let bpm = sync.restingBPM {
                                    LabeledContent("Estimated by H59 Health", value: "\(bpm) BPM")
                                }
                            }
                            if let attempted = sync.lastAttempt { LabeledContent("Last attempt") { Text(attempted, style: .relative) } }
                            if let read = sync.lastRead { LabeledContent("Last complete read") { Text(read, style: .relative) } }
                            if let saved = sync.lastSave { LabeledContent("Last accepted Health save") { Text(saved, style: .relative) } }
                        }
                        Button("Read history before setting the clock") { Task { await sync.rereadBeforeClockChange() } }
                            .disabled(sync.running)
                    }
                }
                if sync.enrollment != nil {
                    Section("Measure now") {
                        if sync.measuring { Button("Cancel measurement", role: .cancel) { sync.cancelMeasurement() } }
                        Button("Blood pressure") { Task { await sync.measure(.pressure) } }
                            .disabled(sync.running || !sync.enabled.contains(.pressure))
                        Button("Oxygen saturation") { Task { await sync.measure(.oxygen) } }
                            .disabled(sync.running || !sync.enabled.contains(.oxygen))
                    }
                    Section("Imports") {
                        ForEach(Metric.allCases, id: \.self) { metric in
                            Toggle(isOn: Binding(get: { sync.enabled.contains(metric) },
                                                 set: { sync.setEnabled(metric, $0) })) {
                                VStack(alignment: .leading) {
                                    Text(metric.title)
                                    if let result = sync.statuses[metric] {
                                        Text(result).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.disabled(sync.running)
                        }
                    }
                }
            }
            .navigationTitle("H59 Health")
            .confirmationDialog("Set the band clock?", isPresented: $showClockConfirmation, titleVisibility: .visible) {
                Button(importHistory ? "Import recognised history and set clock" : "Set clock and start fresh") {
                    Task {
                        await sync.establishClock(importHistory: importHistory)
                        Runtime.shared.scheduleRefresh()
                        if sync.enrollment?.clock != nil { _ = await sync.sync() }
                    }
                }
            } message: {
                Text("When the band overwrites records, only measurements saved to Apple Health are retained.")
            }
        }
        .privacySensitive()
        .overlay {
            if phase != .active {
                Color(uiColor: .systemBackground).ignoresSafeArea()
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background { sync.cancelMeasurement() }
        }
    }

    @ViewBuilder
    private func previewContent(_ preview: SyncCoordinator.Preview) -> some View {
        if let first = preview.dates.min(), let last = preview.dates.max() {
            Text("\(first.formatted(date: .abbreviated, time: .omitted)) to \(last.formatted(date: .abbreviated, time: .omitted))")
            ForEach(Metric.allCases, id: \.self) { metric in
                let count = preview.records.filter { $0.metric == metric }.count
                if count > 0 { LabeledContent(metric.title, value: "\(count)") }
            }
            Button("Import history I recognise") { importHistory = true; showClockConfirmation = true }
        } else {
            Text("No dated records in this preview. See import status for streams that could not be read.")
        }
        Button("Start from this enrolment") { importHistory = false; showClockConfirmation = true }
        if sync.enrollment?.clock == nil {
            Menu("Night date convention") {
                Button("Night index is the wake date") { sync.setSleepIndex(wakeDate: true) }
                Button("Night index is the start date") { sync.setSleepIndex(wakeDate: false) }
            }
        }
    }
}

private extension Metric {
    var title: String {
        switch self {
        case .sleep: return "Sleep and naps"
        case .heartRate: return "Heart rate"
        case .restingHeartRate: return "Resting heart rate"
        case .steps: return "Steps"
        case .distance: return "Walking and running distance"
        case .energy: return "Activity energy"
        case .oxygen: return "Oxygen saturation"
        case .pressure: return "Blood pressure"
        case .hrv: return "Heart rate variability"
        case .stress: return "Stress"
        case .workouts: return "Workouts"
        }
    }
}
