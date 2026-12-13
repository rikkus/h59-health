import BandCore
import Foundation
import XCTest

final class ProtocolTests: XCTestCase {
    let clock = BandClock(zone: TimeZone(identifier: "Europe/London")!)

    func testBatteryAndCorruption() throws {
        XCTAssertEqual(Wire.uart(3), [3] + Array(repeating: 0, count: 14) + [3])
        let reply = Wire.uart(3, [100, 1])
        XCTAssertEqual(reply[15], 0x68)
        XCTAssertEqual(try Wire.battery(reply).percent, 100)
        XCTAssertThrowsError(try Wire.battery(Array(reply.dropLast()) + [0]))
    }

    func testFragmentedCoalescedAndCorruptDetail() {
        let first = Wire.detail(0x3E, [0])
        let second = Wire.detail(0x27, [0])
        var decoder = DetailFramer()
        XCTAssertTrue(decoder.append(Array(first.prefix(4))).isEmpty)
        XCTAssertEqual(decoder.append(Array(first.dropFirst(4)) + second).map(\.type), [0x3E, 0x27])
        var corrupt = first
        corrupt[6] = 1
        XCTAssertEqual(decoder.append(corrupt + second).map(\.type), [0x27])
        XCTAssertEqual(decoder.corruptFrames, 1)
        XCTAssertEqual(Wire.crc(Array("123456789".utf8)), 0x4B37)
    }

    func testClockAndNight() throws {
        let spring = try clock.bcdDay([0x26, 0x03, 0x29][...])
        let autumn = try clock.bcdDay([0x26, 0x10, 0x25][...])
        XCTAssertThrowsError(try clock.wall(spring, minute: 90))
        XCTAssertThrowsError(try clock.wall(autumn, minute: 90))
        let december = try clock.bcdDay([0x26, 0x12, 0x12][...])
        let february = try clock.bcdDay([0x26, 0x02, 0x04][...])
        XCTAssertNotEqual(february, december)
        let body: [UInt8] = [1, 0, 0, 0x8C, 5, 0xAE, 1, 2, 200, 5, 20, 3, 200, 4, 30]
        let records = try DetailHistory.sleep(body, anchor: december, clock: clock)
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(records.first?.start, try clock.wall(clock.day(december, offset: -1), minute: 1420))
        XCTAssertEqual(records.last?.end, try clock.wall(december, minute: 430))
        XCTAssertEqual(records.filter { $0.value != 5 }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) } / 60, 430)
        var tomorrow = body
        tomorrow[1] = 1
        XCTAssertEqual(try DetailHistory.sleep(tomorrow, anchor: clock.day(december, offset: 1), clock: clock), records)
        XCTAssertThrowsError(try DetailHistory.sleep(Array(body.dropLast()), anchor: december, clock: clock))
        let nap = try DetailHistory.sleep([1, 0, 6, 32, 3, 62, 3, 7, 30], anchor: december, clock: clock, nap: true)
        XCTAssertEqual(nap.first?.value, 0)
        XCTAssertEqual(nap.first!.end.timeIntervalSince(nap.first!.start), 1800)
    }

    func testIndexedHeartRespectsDuplicatesAndGaps() throws {
        let day = try clock.bcdDay([0x26, 0x12, 0x12][...])
        var decoder = IndexedHistory(0x15)
        let second = Wire.uart(0x15, [2, 65, 0, 66])
        XCTAssertFalse(try decoder.push(second))
        XCTAssertFalse(try decoder.push(Wire.uart(0x15, [0, 3, 5])))
        XCTAssertFalse(try decoder.push(second))
        XCTAssertThrowsError(try decoder.slots(day: day, clock: clock))
        XCTAssertTrue(try decoder.push(Wire.uart(0x15, [1] + Wire.bytes(clock.naiveMidnight(day), 4) + [60, 0, 255, 61])))
        let slots = try decoder.slots(day: day, clock: clock)
        XCTAssertEqual(slots.map(\.value), [60, 61, 65, 66])
        XCTAssertEqual(slots.map { $0.date.timeIntervalSince(day) / 60 }, [0, 15, 45, 55])
        XCTAssertThrowsError(try decoder.slots(day: clock.day(day, offset: 1), clock: clock))
    }

    func testActivityEnergyRequiresMatchingDailySummary() throws {
        var decoder = IndexedHistory(0x43)
        XCTAssertFalse(try decoder.push(Wire.uart(0x43, [0xF0, 0, 1])))
        XCTAssertTrue(try decoder.push(Wire.uart(0x43, [0x26, 0x12, 0x12, 40, 0, 1, 50, 0, 10, 0, 8, 0])))
        let day = try decoder.activity(clock: clock)
        let summary = Wire.uart(0x48, [0, 0, 10, 0, 0, 0, 0, 1, 244, 0, 0, 8])
        XCTAssertEqual(try ActivityEnergy.confirm(activity: day, dailyReply: summary).first?.value, 0.5)
        XCTAssertTrue(try ActivityEnergy.confirm(activity: day, dailyReply: Wire.uart(0x48)).isEmpty)
    }

    func testSparseRestingEstimateAndLateExercise() throws {
        let day = try clock.bcdDay([0x26, 0x12, 0x12][...])
        var activity = IndexedHistory(0x43)
        XCTAssertTrue(try activity.push(Wire.uart(0x43, [0xFF])))
        let complete = try activity.activity(clock: clock)
        var heart: [Observation] = []
        for (index, rate) in [57, 60, 63, 72].enumerated() {
            for minute in [0, 10, 20] {
                let time = try clock.wall(day, minute: (9 + index) * 60 + minute)
                heart.append(.init(.heartRate, slot: Observation.key(time), start: time, value: Double(rate)))
            }
        }
        let now = clock.day(day, offset: 1)
        let value = RestingRateEstimator.estimate(day: day, clock: clock, heart: heart, activity: complete,
                                                  sleep: nil, workouts: [], now: now)
        XCTAssertEqual(value?.value, 60)
        XCTAssertEqual(value?.fields["activityEvidence"], "sparse activity")
        let start = try clock.wall(day, minute: 9 * 60)
        let run = Observation(.workouts, slot: "test", start: start, end: start.addingTimeInterval(1800), value: 0)
        XCTAssertEqual(RestingRateEstimator.estimate(day: day, clock: clock, heart: heart, activity: complete,
                                                     sleep: nil, workouts: [run], now: now)?.value, 63)
        XCTAssertNil(RestingRateEstimator.estimate(day: day, clock: clock, heart: heart, activity: nil,
                                                   sleep: nil, workouts: [], now: now))
    }
}
