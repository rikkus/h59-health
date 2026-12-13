import BandCore
import CryptoKit
import Foundation
import HealthKit

enum MetricRegistry {
    static let prefix = "local.h59health.ios."
    static let pressure = HKCorrelationType(.bloodPressure)
    static let systolic = HKQuantityType(.bloodPressureSystolic)
    static let diastolic = HKQuantityType(.bloodPressureDiastolic)

    static func quantity(_ metric: Metric) -> (HKQuantityType, HKUnit)? {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        switch metric {
        case .heartRate: return (HKQuantityType(.heartRate), bpm)
        case .restingHeartRate: return (HKQuantityType(.restingHeartRate), bpm)
        case .steps: return (HKQuantityType(.stepCount), .count())
        case .distance: return (HKQuantityType(.distanceWalkingRunning), .meter())
        case .energy: return (HKQuantityType(.activeEnergyBurned), .kilocalorie())
        case .oxygen: return (HKQuantityType(.oxygenSaturation), .percent())
        default: return nil
        }
    }

    static func types(_ metric: Metric) -> [HKSampleType] {
        switch metric {
        case .sleep: return [HKCategoryType(.sleepAnalysis)]
        case .pressure: return [systolic, diastolic]
        case .workouts: return [HKWorkoutType.workoutType()]
        case .hrv:
            var types = [HKQuantityType(.heartRateVariabilitySDNN)]
            if #available(iOS 27.0, *) { types.append(HKQuantityType(.heartRateVariabilityRMSSD)) }
            return types
        default: return quantity(metric).map { [$0.0] } ?? []
        }
    }

    static func sleepStage(_ value: Double) -> HKCategoryValueSleepAnalysis {
        switch value {
        case 2: return .asleepCore
        case 3: return .asleepDeep
        case 4: return .asleepREM
        case 5: return .awake
        default: return .asleepUnspecified
        }
    }

    static func sample(_ record: Observation, metadata: [String: Any], device: HKDevice) -> HKSample? {
        if let (type, unit) = quantity(record.metric) {
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: record.value),
                                    start: record.start, end: record.end, device: device, metadata: metadata)
        }
        if record.metric == .sleep {
            return HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: sleepStage(record.value).rawValue,
                                    start: record.start, end: record.end, device: device, metadata: metadata)
        }
        if record.metric == .pressure, let lower = record.fields["diastolic"].flatMap(Double.init),
           lower > 0, record.value > lower {
            func child(_ type: HKQuantityType, _ value: Double) -> HKQuantitySample {
                var fields = metadata
                if let key = fields[HKMetadataKeySyncIdentifier] as? String {
                    fields[HKMetadataKeySyncIdentifier] = key + "." + type.identifier
                }
                return HKQuantitySample(type: type, quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: value),
                                        start: record.start, end: record.end, device: device, metadata: fields)
            }
            return HKCorrelation(type: pressure, start: record.start, end: record.end,
                                 objects: [child(systolic, record.value), child(diastolic, lower)],
                                 device: device, metadata: metadata)
        }
        return nil
    }
}

@MainActor
protocol HealthDestination {
    func authorize(_ types: Set<HKSampleType>) async throws
    func sharing(_ type: HKSampleType) -> HKAuthorizationStatus
    func save(_ samples: [HKSample]) async throws
    func saveWorkout(_ record: Observation, metadata: [String: Any], device: HKDevice) async throws
    func removeSleep(ids: Set<String>) async throws
}

@MainActor
final class AppleHealth: HealthDestination {
    private lazy var store = HKHealthStore()

    func authorize(_ types: Set<HKSampleType>) async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw LocalIssue.unavailable }
        try await store.requestAuthorization(toShare: types, read: [])
    }

    func sharing(_ type: HKSampleType) -> HKAuthorizationStatus {
        HKHealthStore.isHealthDataAvailable() ? store.authorizationStatus(for: type) : .sharingDenied
    }

    func save(_ samples: [HKSample]) async throws { try await store.save(samples) }

    func saveWorkout(_ record: Observation, metadata: [String: Any], device: HKDevice) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .other
        let builder = HKWorkoutBuilder(healthStore: store, configuration: configuration, device: device)
        do {
            try await builder.beginCollection(at: record.start)
            try await builder.addMetadata(metadata.merging([MetricRegistry.prefix + "sportType": record.value]) { original, _ in original })
            try await builder.endCollection(at: record.end)
            guard try await builder.finishWorkout() != nil else { throw LocalIssue.unavailable }
        } catch {
            builder.discardWorkout()
            throw error
        }
    }

    func removeSleep(ids: Set<String>) async throws {
        let type = HKCategoryType(.sleepAnalysis)
        let keys = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier, allowedValues: Array(ids))
        let source = HKQuery.predicateForObjects(from: HKSource.default())
        let filter = NSCompoundPredicate(andPredicateWithSubpredicates: [keys, source])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.deleteObjects(of: type, predicate: filter) { success, _, error in
                if let error { continuation.resume(throwing: error) }
                else if success { continuation.resume() }
                else { continuation.resume(throwing: LocalIssue.unavailable) }
            }
        }
    }
}

struct SaveCounts {
    var saved = 0
    var unchanged = 0
    var denied = 0
    var deferred = 0
    var unrepresented = 0
    var failure: String?
    var status: String {
        let counts = [(saved, "saved"), (unchanged, "unchanged"), (denied, "permission required"),
                      (deferred, "deferred"), (unrepresented, "unrepresented")].compactMap { count, label in
            count > 0 ? "\(count) \(label)" : nil
        }
        return (counts.isEmpty ? ["No records"] : counts).joined(separator: " · ") + (failure.map { " (\($0))" } ?? "")
    }
}

@MainActor
final class HealthWriter {
    private struct Receipt: Codable {
        let digest: String
        let revision: Int
        var committed: Bool
        var touched: Date
    }
    private struct Manifest: Codable {
        var ids: Set<String>
        var touched: Date
    }
    private struct Ledger: Codable {
        var receipts: [String: Receipt] = [:]
        var sessions: [String: Manifest] = [:]
    }

    private let destination: HealthDestination
    private let url: URL?

    init(_ destination: HealthDestination, receiptsURL: URL?) {
        self.destination = destination
        self.url = receiptsURL
    }

    func authorize(_ metrics: Set<Metric>) async throws {
        try await destination.authorize(Set(metrics.flatMap(MetricRegistry.types)))
    }

    func save(_ records: [Observation], for metric: Metric, band: Enrollment,
              enabled: Set<Metric>, completeSleepSession: String? = nil) async -> SaveCounts {
        var counts = SaveCounts()
        guard enabled.contains(metric) else { counts.unrepresented = records.count; return counts }
        guard !records.isEmpty else { return counts }
        let types = MetricRegistry.types(metric)
        guard !types.isEmpty else { counts.unrepresented = records.count; return counts }
        guard types.allSatisfy({ destination.sharing($0) == .sharingAuthorized }) else {
            counts.denied = records.count
            return counts
        }

        func digest(_ data: Data) -> String {
            HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: band.secret))
                .map { String(format: "%02x", $0) }.joined()
        }
        func key(_ purpose: String) -> String {
            digest(Data("\(band.bandID.uuidString)|\(purpose)".utf8))
        }

        let device = HKDevice(name: "H59 Max", manufacturer: nil, model: band.identity.hardware,
                              hardwareVersion: band.identity.hardware, firmwareVersion: band.identity.firmware,
                              softwareVersion: nil, localIdentifier: band.bandID.uuidString, udiDeviceIdentifier: nil)
        do {
            guard let url else { throw LocalIssue.unavailable }
            var ledger = FileManager.default.fileExists(atPath: url.path)
                ? try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url)) : Ledger()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let now = Date()
            let cutoff = now.addingTimeInterval(-45 * 86400)
            // Maintain the most recent import receipts. A wall-clock-based initial revision
            // can also replace a Health sample whose older receipt has aged out.
            ledger.receipts = ledger.receipts.filter { $0.value.touched >= cutoff || !$0.value.committed }
            ledger.sessions = ledger.sessions.filter { $0.value.touched >= cutoff }
            let sessionKey = completeSleepSession.map { key("session|" + $0) }
            var ids: Set<String> = []
            var pending: [String] = []
            var samples: [HKSample] = []
            var workouts: [(Observation, [String: Any])] = []
            for record in records {
                let id = key(record.metric.rawValue + "|" + record.slot)
                guard ids.insert(id).inserted else { throw BandError.corrupt }
                let hash = digest(try encoder.encode(record))
                let prior = ledger.receipts[id]
                let revision = prior?.digest == hash ? prior!.revision :
                    max((prior?.revision ?? 0) + 1, Int(now.timeIntervalSince1970 * 1000))
                if prior?.digest == hash && prior?.committed == true {
                    ledger.receipts[id]?.touched = now
                    counts.unchanged += 1
                    continue
                }
                var metadata: [String: Any] = [:]
                for (field, value) in record.fields where field != "spare" {
                    metadata[MetricRegistry.prefix + field] = value
                }
                metadata[MetricRegistry.prefix + "mappingVersion"] = 1
                metadata[HKMetadataKeySyncIdentifier] = id
                metadata[HKMetadataKeySyncVersion] = revision
                if let sessionKey { metadata[MetricRegistry.prefix + "session"] = sessionKey }
                if metric == .workouts { workouts.append((record, metadata)) }
                else if let sample = MetricRegistry.sample(record, metadata: metadata, device: device) { samples.append(sample) }
                else { counts.unrepresented += 1; continue }
                ledger.receipts[id] = Receipt(digest: hash, revision: revision, committed: false, touched: now)
                pending.append(id)
            }
            let superseded = sessionKey.flatMap { ledger.sessions[$0]?.ids.subtracting(ids) } ?? []
            if let sessionKey { ledger.sessions[sessionKey] = Manifest(ids: ids.union(superseded), touched: now) }
            try LocalState.write(ledger, to: url)
            if !samples.isEmpty { try await destination.save(samples) }
            for (record, metadata) in workouts { try await destination.saveWorkout(record, metadata: metadata, device: device) }
            for id in pending { ledger.receipts[id]?.committed = true }
            try LocalState.write(ledger, to: url)
            counts.saved = pending.count
            if !superseded.isEmpty, let sessionKey {
                try await destination.removeSleep(ids: superseded)
                for id in superseded { ledger.receipts.removeValue(forKey: id) }
                ledger.sessions[sessionKey] = Manifest(ids: ids, touched: now)
                try LocalState.write(ledger, to: url)
            }
        } catch {
            counts.deferred = max(1, records.count - counts.saved - counts.unchanged - counts.unrepresented)
            let issue = error as NSError
            counts.failure = issue.domain == HKErrorDomain ? "HealthKit \(issue.code)" : "Save or reconciliation pending"
        }
        return counts
    }
}
