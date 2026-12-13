@testable import H59Health
import BandCore
import Foundation
import XCTest

@MainActor
final class CoordinatorTests: XCTestCase {
    func testConcurrentSyncCoalescesAndOtherStreamsSurviveSleepFailure() async throws {
        try await checkSync(missingActivity: false)
    }

    func testDatedHeartHistoryAllowsSleepReadWithoutActivity() async throws {
        try await checkSync(missingActivity: true)
    }

    private func checkSync(missingActivity: Bool) async throws {
        let now = Date()
        let band = Enrollment(peer: .init(id: UUID(), name: "H59MAX_FIXTURE"), bandID: UUID(),
                              identity: .init(hardware: "fixture", firmware: "fixture", systemID: nil),
                              secret: Data(repeating: 1, count: 32),
                              clock: .init(instant: now.addingTimeInterval(-4 * 86400), zone: TimeZone.current.identifier,
                                           offset: TimeZone.current.secondsFromGMT()))
        let transport = SimulatedBand(band.identity, missingActivity: missingActivity)
        let store = RecordingHealth()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let coordinator = SyncCoordinator(transport: transport, health: store, writer: HealthWriter(store, receiptsURL: url),
                                          testEnrollment: band)
        for metric in [Metric.hrv, .stress, .oxygen, .energy] { coordinator.setEnabled(metric, false) }
        async let a = coordinator.sync()
        async let b = coordinator.sync()
        let results = await [a, b]
        XCTAssertEqual(results, [true, true])
        XCTAssertEqual(transport.batteryRequests, 1)
        XCTAssertEqual(coordinator.battery, 75)
        XCTAssertTrue(coordinator.statuses[.sleep]?.contains("unavailable") == true)
        XCTAssertFalse(store.attempts.isEmpty)
        XCTAssertEqual(transport.sleepRequests, 1)
        if missingActivity { XCTAssertEqual(transport.currentHeartRequests, 1) }
    }
}

@MainActor
private final class SimulatedBand: BandTransport {
    let identity: BandInfo
    let missingActivity: Bool
    var batteryRequests = 0
    var currentHeartRequests = 0
    var sleepRequests = 0

    init(_ identity: BandInfo, missingActivity: Bool) {
        self.identity = identity
        self.missingActivity = missingActivity
    }
    func connect(_ peer: BandPeer) async throws -> BandInfo { identity }
    func abort() {}
    func uart(_ opcode: UInt8, _ body: [UInt8]) async throws -> [UInt8] {
        guard opcode == 3 else { throw BandError.unsupported }
        batteryRequests += 1
        try await Task.sleep(for: .milliseconds(50))
        return Wire.uart(3, [75, 0])
    }
    func indexed(_ opcode: UInt8, _ body: [UInt8]) async throws -> IndexedHistory {
        var history = IndexedHistory(opcode)
        let clock = BandClock(zone: .current)
        let today = clock.naiveMidnight(Date())
        if opcode == 0x15, missingActivity, Wire.le(body, 0, 4) == today {
            currentHeartRequests += 1
            _ = try history.push(Wire.uart(opcode, [0, 2, 5]))
            _ = try history.push(Wire.uart(opcode, [1] + Wire.bytes(today, 4) + [65]))
        } else if opcode == 0x43, !missingActivity {
            let day = clock.day(Date(), offset: -Int(body[0]))
            let parts = Array(clock.setting(day).prefix(3))
            _ = try history.push(Wire.uart(opcode, parts + [0, 0, 1, 0, 0, 5, 0, 4, 0]))
        } else {
            _ = try history.push(Wire.uart(opcode, [255]))
        }
        return history
    }
    func detail(_ opcode: UInt8, _ body: [UInt8], response: UInt8) async throws -> [DetailFrame] {
        if opcode == 0x27 { sleepRequests += 1 }
        throw BandError.unsupported
    }
    func measure(_ subtype: UInt8) async throws -> [UInt8] { throw BandError.unsupported }
}
