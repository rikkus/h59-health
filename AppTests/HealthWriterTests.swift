@testable import H59Health
import BandCore
import HealthKit
import XCTest

@MainActor
final class HealthWriterTests: XCTestCase {
    func testQuantityAndCategoryMappings() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let device = HKDevice(name: "Fixture", manufacturer: nil, model: nil, hardwareVersion: nil,
                              firmwareVersion: nil, softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil)
        let oxygen = Observation(.oxygen, slot: "test", start: date, value: 0.97)
        let sample = try XCTUnwrap(MetricRegistry.sample(oxygen, metadata: [:], device: device) as? HKQuantitySample)
        XCTAssertEqual(sample.quantityType.identifier, HKQuantityTypeIdentifier.oxygenSaturation.rawValue)
        XCTAssertEqual(sample.quantity.doubleValue(for: .percent()), 0.97, accuracy: 0.00001)
        XCTAssertEqual(MetricRegistry.sleepStage(2), .asleepCore)
        XCTAssertEqual(MetricRegistry.sleepStage(5), .awake)
        XCTAssertEqual(MetricRegistry.sleepStage(0), .asleepUnspecified)
        let incompleteBP = Observation(.pressure, slot: "test", start: date, value: 119)
        XCTAssertNil(MetricRegistry.sample(incompleteBP, metadata: [:], device: device))
        let pressure = Observation(.pressure, slot: "test", start: date, value: 119, fields: ["diastolic": "79"])
        let correlation = try XCTUnwrap(MetricRegistry.sample(pressure, metadata: [:], device: device) as? HKCorrelation)
        XCTAssertEqual(correlation.objects.count, 2)
    }

    func testPendingRetryRevisionAndPermissionIsolation() async throws {
        let destination = RecordingHealth()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = HealthWriter(destination, receiptsURL: url)
        let band = fixtureBand()
        let time = Date()
        let step = Observation(.steps, slot: "step", start: time, end: time.addingTimeInterval(900), value: 3)
        destination.failNext = true
        let failed = await writer.save([step], for: .steps, band: band, enabled: [.steps])
        XCTAssertEqual(failed.deferred, 1)
        let recovered = await writer.save([step], for: .steps, band: band, enabled: [.steps])
        XCTAssertEqual(recovered.saved, 1)
        let repeated = await writer.save([step], for: .steps, band: band, enabled: [.steps])
        XCTAssertEqual(repeated.unchanged, 1)
        XCTAssertEqual(destination.attempts.count, 2)
        let pending = destination.attempts[0][0].metadata
        let saved = destination.attempts[1][0].metadata
        XCTAssertEqual(pending?[HKMetadataKeySyncIdentifier] as? String, saved?[HKMetadataKeySyncIdentifier] as? String)
        XCTAssertEqual(pending?[HKMetadataKeySyncVersion] as? Int, saved?[HKMetadataKeySyncVersion] as? Int)
        let corrected = Observation(.steps, slot: "step", start: time, end: time.addingTimeInterval(900), value: 4)
        _ = await writer.save([corrected], for: .steps, band: band, enabled: [.steps])
        XCTAssertGreaterThan(destination.attempts[2][0].metadata?[HKMetadataKeySyncVersion] as? Int ?? 0,
                             saved?[HKMetadataKeySyncVersion] as? Int ?? 0)
        destination.denied.insert(HKQuantityTypeIdentifier.restingHeartRate.rawValue)
        let rejected = await writer.save([.init(.restingHeartRate, slot: "day", start: time, value: 60)],
                                         for: .restingHeartRate, band: band, enabled: [.restingHeartRate])
        XCTAssertEqual(rejected.denied, 1)
        XCTAssertEqual(destination.attempts.count, 3)
        let receipts = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(receipts.contains("step"))
        XCTAssertFalse(receipts.contains("value"))
    }

    func testSleepReconciliationDeletesOnlySupersededID() async throws {
        let destination = RecordingHealth()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = HealthWriter(destination, receiptsURL: url)
        let band = fixtureBand()
        let time = Date()
        let boundary = time.addingTimeInterval(900)
        let end = boundary.addingTimeInterval(900)
        let original = [
            Observation(.sleep, slot: "a", start: time, end: boundary, value: 2, session: "night"),
            Observation(.sleep, slot: "b", start: boundary, end: end, value: 3, session: "night")
        ]
        _ = await writer.save(original, for: .sleep, band: band, enabled: [.sleep], completeSleepSession: "night")
        let id = try XCTUnwrap(destination.attempts[0][1].metadata?[HKMetadataKeySyncIdentifier] as? String)
        destination.failCleanup = true
        let replacement = [Observation(.sleep, slot: "a", start: time, end: end, value: 2, session: "night")]
        let deferred = await writer.save(replacement, for: .sleep, band: band, enabled: [.sleep], completeSleepSession: "night")
        XCTAssertEqual(deferred.deferred, 1)
        let retry = await writer.save(replacement, for: .sleep, band: band, enabled: [.sleep], completeSleepSession: "night")
        XCTAssertEqual(retry.unchanged, 1)
        XCTAssertEqual(destination.deletions, [[id], [id]])
        XCTAssertEqual(destination.attempts.count, 2)
    }

    private func fixtureBand() -> Enrollment {
        Enrollment(peer: BandPeer(id: UUID(), name: "Fixture"), bandID: UUID(),
                   identity: BandInfo(hardware: "test", firmware: "test", systemID: nil),
                   secret: Data(repeating: 7, count: 32))
    }
}

@MainActor
final class RecordingHealth: HealthDestination {
    var attempts: [[HKSample]] = []
    var deletions: [Set<String>] = []
    var denied: Set<String> = []
    var failNext = false
    var failCleanup = false

    func authorize(_ types: Set<HKSampleType>) async throws {}
    func sharing(_ type: HKSampleType) -> HKAuthorizationStatus {
        denied.contains(type.identifier) ? .sharingDenied : .sharingAuthorized
    }
    func save(_ samples: [HKSample]) async throws {
        attempts.append(samples)
        if failNext { failNext = false; throw LocalIssue.unavailable }
    }
    func saveWorkout(_ record: Observation, metadata: [String: Any], device: HKDevice) async throws {}
    func removeSleep(ids: Set<String>) async throws {
        deletions.append(ids)
        if failCleanup { failCleanup = false; throw LocalIssue.unavailable }
    }
}
