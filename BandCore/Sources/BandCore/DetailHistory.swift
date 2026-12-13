import Foundation

public enum DetailHistory {
    public static func sleep(_ body: [UInt8], anchor: Date, clock: BandClock, nap: Bool = false,
                             wakeDateIndex: Bool = true) throws -> [Observation] {
        guard let count = body.first else { throw BandError.incomplete }
        var cursor = 1
        var results: [Observation] = []
        var sessions: Set<String> = []
        for _ in 0..<Int(count) {
            guard body.count - cursor >= 6 else { throw BandError.incomplete }
            let day = clock.day(anchor, offset: -Int(body[cursor]))
            let startMinute = Wire.le(body, cursor + 2)
            let endMinute = Wire.le(body, cursor + 4)
            let limit = nap ? cursor + Int(body[cursor + 1]) + 2 : body.count
            guard limit <= body.count, limit >= cursor + 6,
                  startMinute < 1440, endMinute < 1440, startMinute != endMinute else { throw BandError.corrupt }
            cursor += 6
            let span = (endMinute - startMinute + 1440) % 1440
            let crossedMidnight = endMinute < startMinute
            let startDay = wakeDateIndex && crossedMidnight && !nap ? clock.day(day, offset: -1) : day
            let start = try clock.wall(startDay, minute: startMinute)
            let end = try clock.wall(crossedMidnight ? clock.day(startDay, offset: 1) : startDay, minute: endMinute)
            let session = nap ? "nap:\(Observation.key(start))" : "night:\(Observation.key(day))"
            guard sessions.insert(session).inserted else { throw BandError.corrupt }
            var elapsed = 0
            var segments: [Observation] = []
            func segment(_ stage: UInt8, _ length: Int) throws {
                guard length > 0, elapsed + length <= span else { throw BandError.corrupt }
                func boundary(_ delta: Int) throws -> Date {
                    let minute = startMinute + delta
                    return try clock.wall(clock.day(startDay, offset: minute / 1440), minute: minute % 1440)
                }
                let lower = try boundary(elapsed)
                let upper = try boundary(elapsed + length)
                let value = (2...5).contains(stage) ? Double(stage) : 0
                if let last = segments.indices.last, segments[last].value == value,
                   segments[last].fields["stage"] == String(stage) {
                    segments[last].end = upper
                } else {
                    segments.append(.init(.sleep, slot: session + ":" + Observation.key(lower),
                                          start: lower, end: upper, value: value,
                                          fields: ["stage": String(stage), "kind": nap ? "nap" : "night"], session: session))
                }
                elapsed += length
            }
            if nap {
                guard (limit - cursor).isMultiple(of: 2) else { throw BandError.corrupt }
                // The nap-specific stage codes are unresolved. Keep the confirmed interval.
                cursor = limit
                results.append(.init(.sleep, slot: session, start: start, end: end, value: 0,
                                     fields: ["kind": "nap"], session: session))
            } else {
                while elapsed < span {
                    guard cursor + 2 <= limit else { throw BandError.incomplete }
                    try segment(body[cursor], Int(body[cursor + 1]))
                    cursor += 2
                }
                results += segments
            }
        }
        guard cursor == body.count else { throw BandError.corrupt }
        return results
    }

    public static func oxygen(_ body: [UInt8], offset: UInt8, day: Date, clock: BandClock) throws
        -> [(start: Date, end: Date, min: Int, max: Int)] {
        guard body.count == 49 else { throw BandError.incomplete }
        guard body[0] == 0 &- offset else { throw BandError.wrongDay }
        return try (0..<24).compactMap { hour in
            let low = Int(body[1 + 2 * hour]), high = Int(body[2 + 2 * hour])
            if low == 0 && high == 0 { return nil }
            guard (1...100).contains(low), (low...100).contains(high) else { throw BandError.corrupt }
            return (try clock.wall(day, minute: hour * 60),
                    hour == 23 ? clock.day(day, offset: 1) : try clock.wall(day, minute: (hour + 1) * 60), low, high)
        }
    }

    public static func workouts(_ body: [UInt8]) throws -> [Observation] {
        guard let count = body.first else { throw BandError.incomplete }
        var pos = 1
        var output: [Observation] = []
        for _ in 0..<Int(count) {
            guard pos + 2 <= body.count else { throw BandError.incomplete }
            let end = pos + Int(body[pos])
            guard end >= pos + 2, end <= body.count else { throw BandError.corrupt }
            let type = body[pos + 1]
            pos += 2
            var fields: [Int: Int] = [:]
            while pos < end {
                guard pos + 2 <= end else { throw BandError.corrupt }
                let length = Int(body[pos]), key = Int(body[pos + 1])
                guard [3, 4, 6].contains(length), pos + length <= end, fields[key] == nil else { throw BandError.corrupt }
                fields[key] = Wire.le(body, pos + 2, length - 2)
                pos += length
            }
            guard let timestamp = fields[1], timestamp >= 946684800,
                  let duration = fields[2], (1...172800).contains(duration) else { throw BandError.corrupt }
            let start = Date(timeIntervalSince1970: Double(timestamp))
            let extras = fields.filter { $0.key > 2 }
            output.append(.init(.workouts, slot: Observation.key(start), start: start,
                                end: start.addingTimeInterval(Double(duration)), value: Double(type),
                                fields: Dictionary(uniqueKeysWithValues: extras.map { ("sportField\($0.key)", String($0.value)) })))
        }
        guard pos == body.count else { throw BandError.corrupt }
        return output
    }
}
