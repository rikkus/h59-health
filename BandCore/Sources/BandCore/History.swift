import Foundation

public enum Metric: String, CaseIterable, Codable, Sendable {
    case sleep, heartRate, restingHeartRate, steps, distance, energy, oxygen, pressure, hrv, stress, workouts
}

public struct Observation: Codable, Equatable, Sendable {
    public let metric: Metric
    public let slot: String
    public let start: Date
    public var end: Date
    public let value: Double
    public var fields: [String: String]
    public let session: String?

    public init(_ metric: Metric, slot: String, start: Date, end: Date? = nil, value: Double,
                fields: [String: String] = [:], session: String? = nil) {
        self.metric = metric
        self.slot = slot
        self.start = start
        self.end = end ?? start
        self.value = value
        self.fields = fields
        self.session = session
    }

    public static func key(_ date: Date) -> String { String(Int(date.timeIntervalSince1970)) }
}

public struct ActivityDay {
    public let date: Date?
    public let records: [Observation]
    public let stepSlots: [Date: Int]
    public let ambiguousSlots: Int
    public let energyScaleFlag: UInt8?
}

public struct IndexedHistory {
    private var expected: Int?
    private var frames: [Int: [UInt8]] = [:]
    private var empty = false
    private var energyScaleFlag: UInt8?
    public let opcode: UInt8

    public init(_ opcode: UInt8) { self.opcode = opcode }

    public mutating func push(_ frame: [UInt8]) throws -> Bool {
        try Wire.validate(frame, opcode)
        if opcode == 0x43 && frame[1] == 0xF0 {
            energyScaleFlag = frame[3]
            return false
        }
        if frame[1] == 0xFF {
            guard frames.isEmpty else { throw BandError.incomplete }
            empty = true
            return true
        }
        let index = opcode == 0x43 ? Int(frame[5]) : Int(frame[1])
        if opcode == 0x43 || index == 0 {
            let count = Int(frame[opcode == 0x43 ? 6 : 2])
            guard count <= 96, opcode != 0x43 || count > index,
                  expected == nil || expected == count else { throw BandError.corrupt }
            expected = count
        }
        if let old = frames[index], old != frame { throw BandError.corrupt }
        frames[index] = frame
        guard let expected else { return false }
        let last = lastIndex(expected)
        guard frames.keys.allSatisfy({ $0 <= last }) else { throw BandError.corrupt }
        return frames.count == last + 1
    }

    private func lastIndex(_ count: Int) -> Int {
        switch opcode {
        case 0x43: return count - 1
        case 0x15: return max(0, count - 1)
        default: return count
        }
    }

    public func activity(clock: BandClock) throws -> ActivityDay {
        if empty { return .init(date: nil, records: [], stepSlots: [:], ambiguousSlots: 0, energyScaleFlag: nil) }
        guard opcode == 0x43, expected == frames.count else { throw BandError.incomplete }
        var date: Date?
        var records: [Observation] = []
        var steps: [Date: Int] = [:]
        var seen: Set<UInt8> = []
        var ambiguous = 0
        for f in frames.values.sorted(by: { $0[4] < $1[4] }) {
            let d = try clock.bcdDay(f[1...3])
            guard date == nil || date == d, f[4] < 96, seen.insert(f[4]).inserted else { throw BandError.corrupt }
            date = d
            let minute = Int(f[4]) * 15
            guard let start = try? clock.wall(d, minute: minute),
                  let end = minute == 1425 ? clock.day(d, offset: 1) : try? clock.wall(d, minute: minute + 15),
                  end.timeIntervalSince(start) == 900 else { ambiguous += 1; continue }
            let rawEnergy = Wire.le(f, 7)
            var fields = rawEnergy == 65535 ? [:] : ["energyRaw": String(rawEnergy), "energyUnit": "unverified"]
            for (metric, index) in [(Metric.steps, 9), (.distance, 11)] {
                let value = Wire.le(f, index)
                guard value != 65535 else { continue }
                if metric == .steps { steps[start] = value }
                records.append(.init(metric, slot: Observation.key(start), start: start, end: end,
                                     value: Double(value), fields: fields))
                fields = [:]
            }
        }
        return .init(date: date, records: records, stepSlots: steps, ambiguousSlots: ambiguous, energyScaleFlag: energyScaleFlag)
    }

    public func slots(day: Date, clock: BandClock) throws -> [(date: Date, value: Int, cadence: Int)] {
        if empty { return [] }
        guard let expected, frames.count == lastIndex(expected) + 1, let header = frames[0] else { throw BandError.incomplete }
        let last = lastIndex(expected)
        if last == 0 { return [] }
        let heart = opcode == 0x15
        let cadence = header[3] == 0 && heart ? 5 : Int(header[3])
        guard (1...60).contains(cadence) else { throw BandError.corrupt }
        var anchorMinute = 0
        if heart {
            guard let first = frames[1] else { throw BandError.incomplete }
            let difference = Wire.le(first, 2, 4) - clock.naiveMidnight(day)
            guard (0..<86400).contains(difference), difference.isMultiple(of: cadence * 60) else { throw BandError.wrongDay }
            anchorMinute = difference / 60
        }
        var output: [(Date, Int, Int)] = []
        for index in 1...last {
            guard let f = frames[index] else { throw BandError.incomplete }
            let offset = heart ? (index == 1 ? 0 : 9 + (index - 2) * 13) : (index - 1) * 13
            let first = heart && index == 1 ? 6 : 2
            for (i, byte) in f[first..<15].enumerated() where byte != 0 && byte != 255 {
                let minute = anchorMinute + (offset + i) * cadence
                guard minute < 1440 else { throw BandError.corrupt }
                output.append((try clock.wall(day, minute: minute), Int(byte), cadence))
            }
        }
        return output
    }
}

public enum ActivityEnergy {
    public static func confirm(activity: ActivityDay, dailyReply: [UInt8]) throws -> [Observation] {
        try Wire.validate(dailyReply, 0x48)
        guard let flag = activity.energyScaleFlag, flag <= 1 else { return [] }
        let amounts = activity.records.compactMap { record in
            record.fields["energyRaw"].flatMap(Int.init).map { (record, $0) }
        }
        func be24(_ index: Int) -> Int {
            Int(dailyReply[index]) << 16 | Int(dailyReply[index + 1]) << 8 | Int(dailyReply[index + 2])
        }
        func close(_ a: Int, _ b: Int) -> Bool {
            abs(a - b) <= max(2, b / 50)
        }
        let multiplier = flag == 1 ? 10 : 1
        let milliKcal = amounts.reduce(0) { $0 + $1.1 * multiplier }
        guard milliKcal >= 100, be24(7) >= 100, close(milliKcal, be24(7)),
              close(activity.stepSlots.values.reduce(0, +), be24(1)),
              close(activity.records.filter { $0.metric == .distance }.reduce(0) { $0 + Int($1.value) }, be24(10))
        else { return [] }
        return amounts.map { record, value in
            .init(.energy, slot: record.slot, start: record.start, end: record.end,
                  value: Double(value * multiplier) / 1000,
                  fields: ["scale": flag == 1 ? "centi-kcal" : "milli-kcal", "scaleEvidence": "daily summary comparison"])
        }
    }
}
