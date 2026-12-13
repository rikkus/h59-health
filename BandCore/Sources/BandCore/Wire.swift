import Foundation

public enum BandError: String, Error, Equatable {
    case corrupt, incomplete, ambiguousTime, wrongDay, unsupported, deviceRejected
}

public enum Wire {
    public static func uart(_ opcode: UInt8, _ payload: [UInt8] = []) -> [UInt8] {
        precondition(payload.count <= 14)
        let body = [opcode] + payload + Array(repeating: UInt8(0), count: 14 - payload.count)
        return body + [body.reduce(0, &+)]
    }

    public static func validate(_ frame: [UInt8], _ opcode: UInt8) throws {
        guard frame.count == 16, frame[0] == opcode,
              frame.prefix(15).reduce(0, &+) == frame[15] else { throw BandError.corrupt }
    }

    public static func le(_ bytes: [UInt8], _ offset: Int, _ count: Int = 2) -> Int {
        (0..<count).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
    }

    public static func bytes(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    public static func crc(_ body: [UInt8]) -> UInt16 {
        body.reduce(UInt16.max) { prior, byte in
            (0..<8).reduce(prior ^ UInt16(byte)) { crc, _ in
                (crc >> 1) ^ (crc & 1 == 1 ? 0xA001 : 0)
            }
        }
    }

    public static func detail(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        [0xBC, type] + bytes(body.count, 2) + bytes(Int(crc(body)), 2) + body
    }

    public static func battery(_ frame: [UInt8]) throws -> (percent: Int, charging: Bool) {
        try validate(frame, 3)
        guard frame[1] <= 100, frame[2] <= 1 else { throw BandError.corrupt }
        return (Int(frame[1]), frame[2] == 1)
    }
}

public struct DetailFrame: Equatable {
    public let type: UInt8
    public let body: [UInt8]
}

public struct DetailFramer {
    private var buffer: [UInt8] = []
    public private(set) var corruptFrames = 0
    public init() {}

    public mutating func append(_ bytes: [UInt8]) -> [DetailFrame] {
        buffer += bytes
        var output: [DetailFrame] = []
        while let lead = buffer.firstIndex(of: 0xBC) {
            buffer.removeFirst(lead)
            guard buffer.count >= 6 else { return output }
            let length = Wire.le(buffer, 2)
            if length > 8192 {
                corruptFrames += 1
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= length + 6 else { return output }
            let body = Array(buffer[6..<(length + 6)])
            if Int(Wire.crc(body)) == Wire.le(buffer, 4) {
                output.append(.init(type: buffer[1], body: body))
                buffer.removeFirst(length + 6)
            } else {
                corruptFrames += 1
                buffer.removeFirst()
            }
        }
        buffer.removeAll()
        return output
    }
}

public struct BandClock {
    public var calendar: Calendar
    public init(zone: TimeZone) {
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
    }

    public func day(_ date: Date, offset: Int = 0) -> Date {
        calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date))!
    }

    public func wall(_ date: Date, minute: Int) throws -> Date {
        guard (0..<1440).contains(minute) else { throw BandError.corrupt }
        let start = day(date)
        let anchor = start.addingTimeInterval(-1)
        var components = calendar.dateComponents([.year, .month, .day], from: start)
        components.hour = minute / 60
        components.minute = minute % 60
        components.second = 0
        guard let first = calendar.nextDate(after: anchor, matching: components,
                                            matchingPolicy: .strict, repeatedTimePolicy: .first),
              let last = calendar.nextDate(after: anchor, matching: components,
                                           matchingPolicy: .strict, repeatedTimePolicy: .last),
              first == last, first < day(date, offset: 1) else { throw BandError.ambiguousTime }
        return first
    }

    public func bcdDay(_ bytes: ArraySlice<UInt8>) throws -> Date {
        guard bytes.count == 3, bytes.allSatisfy({ $0 >> 4 < 10 && $0 & 15 < 10 }) else {
            throw BandError.corrupt
        }
        let numbers = bytes.map { Int($0 >> 4) * 10 + Int($0 & 15) }
        let parts = DateComponents(year: 2000 + numbers[0], month: numbers[1], day: numbers[2])
        guard let date = calendar.date(from: parts),
              calendar.dateComponents([.year, .month, .day], from: date) == parts else { throw BandError.corrupt }
        return date
    }

    public func naiveMidnight(_ date: Date) -> Int {
        let start = day(date)
        return Int(start.timeIntervalSince1970) + calendar.timeZone.secondsFromGMT(for: start)
    }

    public func setting(_ now: Date) -> [UInt8] {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        return [c.year! % 100, c.month!, c.day!, c.hour!, c.minute!, c.second!].map {
            UInt8(($0 / 10) << 4 | ($0 % 10))
        } + [1]
    }
}
