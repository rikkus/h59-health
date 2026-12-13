import BandCore
import Foundation
import SwiftUI

@MainActor
final class SyncCoordinator: ObservableObject {
    struct Preview {
        var dates: [Date] = []
        var records: [Observation] = []
        var failures: [Metric: String] = [:]
    }

    @Published private(set) var enrollment: Enrollment?
    @Published private(set) var preview: Preview?
    @Published private(set) var statuses: [Metric: String] = [:]
    @Published private(set) var message = "Choose your band to get started."
    @Published private(set) var battery: Int?
    @Published private(set) var charging = false
    @Published private(set) var measuring = false
    @Published private(set) var sleepMinutes: Int?
    @Published private(set) var restingBPM: Int?
    @Published private(set) var lastSave: Date?
    @Published private(set) var lastAttempt: Date?
    @Published private(set) var lastRead: Date?
    @Published private(set) var running = false
    @Published private(set) var enabled = Set(Metric.allCases)

    let transport: BandTransport
    let writer: HealthWriter
    let health: HealthDestination
    private var run: Task<Bool, Never>?
    private var spotTask: Task<[UInt8], Error>?
    private var recentIndex = 1
    private var wakeDateIndex = true
    private var previewZone: TimeZone?
    private var configurationURL: URL?
    private var expiry: Date = .distantFuture

    private struct Configuration: Codable {
        var disabled: Set<Metric>
        var lastSave: Date?
        var nextDay: Int
        var wakeDateIndex: Bool
    }

    init(transport: BandTransport, health: HealthDestination, writer: HealthWriter, testEnrollment: Enrollment? = nil) {
        self.transport = transport
        self.health = health
        self.writer = writer
        if let testEnrollment {
            enrollment = testEnrollment
        } else {
            do {
                enrollment = try LocalState.load()
                configurationURL = try LocalState.url("settings.json")
                if let configurationURL, FileManager.default.fileExists(atPath: configurationURL.path) {
                    let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: configurationURL))
                    enabled.subtract(config.disabled)
                    lastSave = config.lastSave
                    recentIndex = min(14, max(1, config.nextDay))
                    wakeDateIndex = config.wakeDateIndex
                }
                if enrollment != nil { message = "Ready to sync." }
            } catch { message = "Device settings are unavailable. Unlock the iPhone and try again." }
        }
    }

    private func persist() {
        if let configurationURL {
            do {
                try LocalState.write(Configuration(disabled: Set(Metric.allCases).subtracting(enabled),
                                                   lastSave: lastSave, nextDay: recentIndex,
                                                   wakeDateIndex: wakeDateIndex), to: configurationURL)
            } catch { message = "Could not save app settings." }
        }
    }

    func setEnabled(_ metric: Metric, _ on: Bool) {
        if on { enabled.insert(metric) } else { enabled.remove(metric) }
        persist()
    }

    func authorize() async {
        guard !running else { return }
        do {
            try await writer.authorize(enabled)
            message = "Health permissions updated."
        } catch { message = "Health permissions unavailable (\((error as NSError).code))." }
    }

    func select(_ peer: BandPeer) async {
        guard !running else { return }
        running = true
        defer { running = false }
        preview = nil
        do {
            let information = try await transport.connect(peer)
            let band = Enrollment(peer: peer, bandID: UUID(), identity: information, secret: try LocalState.secret())
            try LocalState.save(band)
            enrollment = band
            await fetchPreview(band)
        } catch { message = description(error) }
    }

    func rereadBeforeClockChange() async {
        guard let enrollment, !running else { return }
        running = true
        defer { running = false }
        await fetchPreview(enrollment)
    }

    private func fetchPreview(_ band: Enrollment) async {
        message = "Reading retained history before setting the clock…"
        let zone = band.clock.flatMap { TimeZone(identifier: $0.zone) } ?? .current
        let clock = BandClock(zone: zone)
        previewZone = zone
        var result = Preview()
        var anchor: Date?
        var seenDays: Set<Date> = []
        await readBattery(band)
        for offset in 0...6 {
            do {
                let day = try await readActivity(offset, band: band, clock: clock)
                if offset == 0 { anchor = day.date }
                if let date = day.date {
                    guard seenDays.insert(date).inserted else { throw BandError.wrongDay }
                    result.dates.append(date)
                }
                result.records += day.records
            } catch {
                result.failures[.steps] = description(error)
                if error as? LinkIssue == .timeout || error as? LinkIssue == .disconnected { break }
            }
        }
        if let anchor {
            do { result.records += try await readSleep(band, day: anchor, clock: clock) }
            catch { result.failures[.sleep] = description(error) }
            for offset in 0...6 {
                do {
                    let day = clock.day(anchor, offset: -offset)
                    result.records += try await readHeart(band, day: day, clock: clock)
                } catch {
                    result.failures[.heartRate] = description(error)
                    if error as? LinkIssue == .timeout || error as? LinkIssue == .disconnected { break }
                }
            }
        } else {
            result.failures[.sleep] = "No dated activity to anchor relative history."
            result.failures[.heartRate] = result.failures[.sleep]
        }
        result.dates += result.records.map(\.start)
        preview = result
        statuses.merge(result.failures) { _, latest in latest }
        message = "Review the dates before setting the band clock."
    }

    func establishClock(importHistory: Bool) async {
        guard let band = enrollment, let preview, !running else { return }
        running = true
        defer { running = false }
        var revised = band
        if importHistory {
            var completed = true
            let clock = BandClock(zone: previewZone ?? .current)
            for day in Set(preview.records.map { clock.day($0.start) }).sorted() {
                let records = preview.records.filter { clock.day($0.start) == day }
                for metric in [Metric.steps, .distance, .heartRate] {
                    let saved = await save(records.filter { $0.metric == metric }, metric: metric, band: band)
                    completed = completed && saved
                }
            }
            let savedSleep = await saveSleep(preview.records.filter { $0.metric == .sleep }, band: band)
            if !completed || !savedSleep {
                message = "Some selected history is still pending. Check Apple Health permissions or retry before setting the clock."
                return
            }
        }
        do {
            try await connected(band)
            let clock = BandClock(zone: .current)
            let now = Date()
            _ = try await transport.uart(0x01, clock.setting(now))
            revised.clock = ClockSetting(instant: now, zone: clock.calendar.timeZone.identifier,
                                         offset: clock.calendar.timeZone.secondsFromGMT(for: now))
            revised.acceptHistory = importHistory
            try LocalState.save(revised)
            enrollment = revised
            self.preview = nil
            do {
                try await enableHeart(band: revised)
                message = "Clock set. Wear the band to verify timed readings and heart rate logging."
            } catch { message = "Clock set. Heart rate logging: \(description(error))" }
        } catch { message = description(error) }
    }

    func setSleepIndex(wakeDate: Bool) {
        guard !running, enrollment?.clock == nil else { return }
        wakeDateIndex = wakeDate
        preview = nil
        persist()
    }

    private func enableHeart(band: Enrollment) async throws {
        try await connected(band)
        let current = try await transport.uart(0x16, [1])
        if current[2] == 1, current[3] == 5 { return }
        _ = try await transport.uart(0x16, [2, 1, 5])
        let checked = try await transport.uart(0x16, [1])
        guard checked[2] == 1, checked[3] == 5 else { throw BandError.deviceRejected }
    }

    func sync(full: Bool = false, duration: TimeInterval = 100) async -> Bool {
        if let run { return await run.value }
        guard !running, let band = enrollment, let setting = band.clock else { return false }
        guard setting.zone == TimeZone.current.identifier else {
            message = "Time zone changed. Review retained history before setting the clock again."
            return false
        }
        let task = Task { @MainActor in
            self.running = true
            self.expiry = Date().addingTimeInterval(duration)
            let timeout = Task { @MainActor in
                try? await Task.sleep(for: .seconds(duration))
                if !Task.isCancelled { self.cancel() }
            }
            defer { timeout.cancel(); self.running = false; self.expiry = .distantFuture }
            return await self.pull(band, setting: setting, full: full)
        }
        run = task
        let result = await task.value
        run = nil
        return result
    }

    func cancel() { run?.cancel() }

    func cancelMeasurement() { spotTask?.cancel() }

    private func pull(_ band: Enrollment, setting: ClockSetting, full: Bool) async -> Bool {
        guard let zone = TimeZone(identifier: setting.zone) else { return false }
        let clock = BandClock(zone: zone)
        let now = Date()
        let today = clock.day(now)
        lastAttempt = now
        message = "Syncing…"
        sleepMinutes = nil
        restingBPM = nil
        await readBattery(band)
        if Task.isCancelled { return false }
        var current: ActivityDay?
        var priorDay: ActivityDay?
        var trusted = false
        do {
            current = try await readActivity(0, band: band, clock: clock)
            if let date = current?.date, date != today { throw BandError.wrongDay }
            trusted = current?.date == today
            if current?.date == nil {
                priorDay = try await readActivity(1, band: band, clock: clock)
                trusted = priorDay?.date == clock.day(today, offset: -1)
            }
        } catch { statuses[.steps] = description(error) }
        // A populated HR history carries an independently validated wall-clock anchor.
        // A valid empty history has no anchor, and a conflicting activity date takes precedence.
        var currentHeart: [Observation]?
        if !trusted, current?.date == nil, priorDay?.date == nil, !Task.isCancelled {
            do {
                let readings = try await readHeart(band, day: today, clock: clock)
                currentHeart = readings
                trusted = readings.contains { $0.start >= setting.instant && $0.start <= now }
                    && clock.day(Date()) == today
            } catch { statuses[.heartRate] = description(error) }
        }
        var sleep: [Observation]?
        var workouts: [Observation]?
        if trusted {
            do {
                let received = try await readSleep(band, day: today, clock: clock)
                guard clock.day(Date()) == today else { throw BandError.wrongDay }
                let records = Dictionary(grouping: received, by: \.session).values
                    .filter { session in session.allSatisfy { $0.start >= setting.instant && $0.end <= now } }
                    .flatMap { $0 }.sorted { $0.start < $1.start }
                sleep = records
                if let latest = records.last(where: { $0.fields["kind"] == "night" })?.session {
                    sleepMinutes = Int(records.lazy.filter { $0.session == latest && $0.value != 5 }
                        .reduce(0) { $0 + $1.end.timeIntervalSince($1.start) } / 60)
                }
                await saveSleep(records, band: band)
            } catch {
                statuses[.sleep] = description(error)
                if !Task.isCancelled {
                    // The older UART encoding remains unresolved. The request can establish availability only.
                    do {
                        let legacy = try await transport.uart(0x0D, [])
                        if legacy[1] != 0xFF { statuses[.sleep, default: ""] += " · UART reply has unverified stages" }
                        // This command may continue streaming on the same channel.
                        transport.abort()
                    } catch { /* preserve the detail-channel status */ }
                }
            }
        } else { statuses[.sleep] = "Waiting for a dated activity or heart-rate record to confirm the band clock." }

        do {
            try await connected(band)
            let replies = try await transport.detail(0x41, [0, 0, 0, 0], response: 0x42)
            let decoded = try DetailHistory.workouts(replies[0].body)
            workouts = decoded.filter { $0.start >= setting.instant && $0.end <= now }
            await save(workouts ?? [], metric: .workouts, band: band)
        } catch { statuses[.workouts] = description(error) }

        let offsets = full ? Array(0...14) : Array(Set([0, 1, recentIndex])).sorted()
        var anyComplete = trusted
        for offset in offsets {
            guard !Task.isCancelled, Date() < expiry, clock.day(Date()) == today else { break }
            let day = clock.day(today, offset: -offset)
            guard clock.day(setting.instant) <= day else { continue }
            var activity: ActivityDay?
            do {
                if offset == 0 { activity = current }
                else if offset == 1, let priorDay { activity = priorDay }
                else { activity = try await readActivity(offset, band: band, clock: clock) }
                guard clock.day(Date()) == today else { throw BandError.wrongDay }
                if let date = activity?.date, date != day { activity = nil; throw BandError.wrongDay }
                if let activity {
                    let records = activity.records.filter { $0.start >= setting.instant }
                    await save(records.filter { $0.metric == .steps }, metric: .steps, band: band)
                    await save(records.filter { $0.metric == .distance }, metric: .distance, band: band)
                    let rawCount = records.filter { $0.fields["energyRaw"] != nil }.count
                    if rawCount > 0 { statuses[.energy] = "\(rawCount) raw interval fields · kcal scale unverified" }
                    if offset == 0, trusted, enabled.contains(.energy) {
                        await checkEnergy(activity, eligible: records, band: band)
                    }
                    anyComplete = true
                }
            } catch { statuses[.steps] = description(error) }
            do {
                let readings: [Observation]
                if offset == 0, let currentHeart { readings = currentHeart }
                else { readings = try await readHeart(band, day: day, clock: clock) }
                var heart = readings.filter { $0.start >= setting.instant && $0.start <= now }
                if trusted, day > clock.day(setting.instant) {
                    await addMetadata(&heart, offset: offset, day: day, clock: clock, band: band)
                }
                await save(heart, metric: .heartRate, band: band)
                anyComplete = true
                if offset > 0, enabled.contains(.restingHeartRate) {
                    let estimate = RestingRateEstimator.estimate(day: day, clock: clock, heart: heart,
                                                                 activity: activity, sleep: sleep, workouts: workouts, now: now)
                    if let estimate {
                        if restingBPM == nil { restingBPM = Int(estimate.value) }
                        await save([estimate], metric: .restingHeartRate, band: band)
                    } else if restingBPM == nil {
                        statuses[.restingHeartRate] = workouts == nil ? "Waiting for workout history" : "Insufficient quiet readings"
                    }
                }
            } catch { statuses[.heartRate] = description(error) }
        }
        if enabled.contains(.restingHeartRate), statuses[.restingHeartRate] == nil {
            statuses[.restingHeartRate] = "Waiting for a completed day with enough quiet readings"
        }
        if anyComplete { lastRead = Date() }
        recentIndex = recentIndex == 14 ? 1 : recentIndex + 1
        persist()
        message = Task.isCancelled ? "Sync paused. Completed reads were processed." :
            (anyComplete ? "Sync finished. See each stream for its result." : "Sync could not complete a history read.")
        return anyComplete && !Task.isCancelled
    }

    private func checkEnergy(_ activity: ActivityDay, eligible: [Observation], band: Enrollment) async {
        guard let flag = activity.energyScaleFlag, activity.ambiguousSlots == 0 else { return }
        do {
            try await connected(band)
            let summary = try await transport.uart(0x48, [])
            let energies = try ActivityEnergy.confirm(activity: activity, dailyReply: summary)
            guard !energies.isEmpty else { return }
            let eligibleSlots = Set(eligible.map(\.slot))
            await save(energies.filter { eligibleSlots.contains($0.slot) }, metric: .energy, band: band)
            statuses[.energy, default: ""] += " · checked against 0x48, flag \(flag)"
        } catch {
            statuses[.energy, default: ""] += " · summary comparison unavailable"
        }
    }

    private func addMetadata(_ heart: inout [Observation], offset: Int, day: Date, clock: BandClock,
                             band: Enrollment) async {
        if enabled.contains(.oxygen) {
            do {
                try await connected(band)
                let expectedToday = clock.day(day, offset: offset)
                let frames = try await transport.detail(0x2A, [UInt8(0) &- UInt8(offset)], response: 0x2A)
                guard clock.day(Date()) == expectedToday else { throw BandError.wrongDay }
                let ranges = try DetailHistory.oxygen(frames[0].body, offset: UInt8(offset), day: day, clock: clock)
                var unattached = 0
                for range in ranges {
                    guard let i = heart.firstIndex(where: { $0.start >= range.start && $0.start < range.end }),
                          MetricRegistry.types(.oxygen).allSatisfy({ health.sharing($0) == .sharingAuthorized }) else {
                        unattached += 1
                        continue
                    }
                    heart[i].fields["oxygenExtrema"] = "\(range.min)–\(range.max)%"
                    heart[i].fields["oxygenInterval"] = Observation.key(range.start) + "/" + Observation.key(range.end)
                }
                statuses[.oxygen] = "\(ranges.count - unattached) hourly ranges attached · \(unattached) unrepresented"
            } catch { statuses[.oxygen] = description(error) }
        }
        for (metric, opcode) in [(Metric.hrv, UInt8(0x39)), (.stress, 0x37)] where enabled.contains(metric) {
            do {
                try await connected(band)
                let reply = try await transport.indexed(opcode, [UInt8(offset)])
                guard clock.day(Date()) == clock.day(day, offset: offset) else { throw BandError.wrongDay }
                let slots = try reply.slots(day: day, clock: clock)
                var unattached = 0
                for slot in slots {
                    let end = slot.date.addingTimeInterval(Double(slot.cadence * 60))
                    guard let i = heart.firstIndex(where: { $0.start >= slot.date && $0.start < end }),
                          MetricRegistry.types(metric).isEmpty || MetricRegistry.types(metric).contains(where: {
                              health.sharing($0) == .sharingAuthorized
                          }) else { unattached += 1; continue }
                    heart[i].fields[metric.rawValue + "VendorValue"] = String(slot.value)
                    heart[i].fields[metric.rawValue + "Interval"] = Observation.key(slot.date) + "/" + Observation.key(end)
                    heart[i].fields[metric.rawValue + "Unit"] = metric == .hrv ? "ms, statistic unverified" : "vendor score"
                }
                statuses[metric] = "\(slots.count - unattached) fields attached · \(unattached) unrepresented"
            } catch { statuses[metric] = description(error) }
        }
    }

    func measure(_ metric: Metric) async {
        guard !running, let band = enrollment, enabled.contains(metric), [.pressure, .oxygen].contains(metric) else { return }
        running = true
        measuring = true
        defer { running = false; measuring = false; spotTask = nil }
        message = "Measuring. Stay still and keep the band on your wrist."
        let task = Task {
            try await connected(band)
            return try await transport.measure(metric == .pressure ? 2 : 3)
        }
        spotTask = task
        do {
            let reply = try await task.value
            let time = Date()
            let value = metric == .pressure ? Double(reply[4]) : Double(reply[3]) / 100
            let fields = metric == .pressure ? ["diastolic": String(reply[5])] : [:]
            await save([.init(metric, slot: Observation.key(time), start: time, value: value, fields: fields)],
                       metric: metric, band: band)
            message = statuses[metric] ?? "Measurement finished."
        } catch { message = description(error) }
    }

    private func connected(_ band: Enrollment) async throws {
        try Task.checkCancellation()
        guard Date() < expiry else { throw LinkIssue.timeout }
        let current = try await transport.connect(band.peer)
        guard current.hardware == band.identity.hardware,
              band.identity.systemID?.isEmpty != false || current.systemID == band.identity.systemID else {
            transport.abort()
            throw LinkIssue.wrongBand
        }
    }

    private func readBattery(_ band: Enrollment) async {
        do {
            try await connected(band)
            let value = try Wire.battery(await transport.uart(3, []))
            battery = value.percent
            charging = value.charging
        } catch { battery = nil }
    }

    private func readActivity(_ offset: Int, band: Enrollment, clock: BandClock) async throws -> ActivityDay {
        try await connected(band)
        return try await transport.indexed(0x43, [UInt8(offset), 15, 0, 0x5F, 1]).activity(clock: clock)
    }

    private func readHeart(_ band: Enrollment, day: Date, clock: BandClock) async throws -> [Observation] {
        try await connected(band)
        let packets = try await transport.indexed(0x15, Wire.bytes(clock.naiveMidnight(day), 4))
        return try packets.slots(day: day, clock: clock).map {
            .init(.heartRate, slot: Observation.key($0.date), start: $0.date, value: Double($0.value))
        }
    }

    private func readSleep(_ band: Enrollment, day: Date, clock: BandClock) async throws -> [Observation] {
        try await connected(band)
        let replies = try await transport.detail(0x27, [0xFF, 1], response: 0x27)
        let nights = try replies.filter { $0.type == 0x27 }.flatMap {
            try DetailHistory.sleep($0.body, anchor: day, clock: clock, wakeDateIndex: wakeDateIndex)
        }.sorted { $0.start < $1.start }
        var naps: [Observation] = []
        for reply in replies where reply.type == 0x3E {
            do { naps += try DetailHistory.sleep(reply.body, anchor: day, clock: clock, nap: true) }
            catch { statuses[.sleep] = "Nap transfer: \(description(error))" }
        }
        return nights + naps.filter { nap in !nights.contains { $0.start < nap.end && $0.end > nap.start } }
    }

    @discardableResult
    private func saveSleep(_ records: [Observation], band: Enrollment) async -> Bool {
        var completed = true
        statuses[.sleep] = "No eligible sleep records"
        let sessions = Dictionary(grouping: records) { $0.session ?? "" }
        for session in sessions.keys.sorted() {
            guard let samples = sessions[session], !Task.isCancelled else { return false }
            let saved = await save(samples, metric: .sleep, band: band, session: session)
            completed = completed && saved
        }
        return completed
    }

    @discardableResult
    private func save(_ records: [Observation], metric: Metric, band: Enrollment, session: String? = nil) async -> Bool {
        guard !Task.isCancelled else { return false }
        let counts = await writer.save(records, for: metric, band: band, enabled: enabled, completeSleepSession: session)
        statuses[metric] = enabled.contains(metric) ? counts.status : "Disabled"
        if counts.saved > 0 { lastSave = Date(); persist() }
        return counts.denied == 0 && counts.deferred == 0
    }

    private func description(_ error: Error) -> String {
        switch error {
        case LinkIssue.timeout: return "Band reply timed out"
        case LinkIssue.disconnected: return "Band disconnected"
        case LinkIssue.bluetoothUnavailable: return "Bluetooth unavailable or denied"
        case LinkIssue.wrongBand: return "Band identity could not be verified"
        case LinkIssue.missingService, BandError.unsupported: return "Required Bluetooth service unavailable"
        case BandError.wrongDay: return "Reply date disagrees with the expected band day"
        case BandError.corrupt: return "Corrupt or unexpected reply"
        case BandError.incomplete: return "Incomplete history transfer"
        case BandError.ambiguousTime: return "Band time falls in an ambiguous clock interval"
        case BandError.deviceRejected: return "Band rejected the command"
        case is CancellationError: return "Cancelled"
        default: return "Operation unavailable (\((error as NSError).code))"
        }
    }
}
