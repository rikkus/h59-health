import Foundation

public enum RestingRateEstimator {
    public static func estimate(day: Date, clock: BandClock, heart: [Observation], activity: ActivityDay?,
                                sleep: [Observation]?, workouts: [Observation]?, now: Date) -> Observation? {
        guard let activity, activity.ambiguousSlots == 0,
              now >= clock.day(day, offset: 1), let workouts else { return nil }
        var candidates: [(value: Double, time: Date, confirmed: Bool)] = []
        for hour in (sleep == nil ? 9..<20 : 6..<23) {
            for half in [0, 30] {
                guard let start = try? clock.wall(day, minute: hour * 60 + half) else { continue }
                let end = start.addingTimeInterval(1800)
                let busy = (sleep ?? []).contains { $0.start < end && $0.end > start }
                    || workouts.contains { $0.start < end && $0.end.addingTimeInterval(1800) > start }
                let previous = start.addingTimeInterval(-900)
                guard !busy, !activity.stepSlots.contains(where: { $0.key >= previous && $0.key < end && $0.value > 0 }) else {
                    continue
                }
                let samples = heart.filter { $0.start >= start && $0.start < end }.sorted { $0.start < $1.start }
                guard samples.count >= 3, let first = samples.first, let last = samples.last,
                      last.start.timeIntervalSince(first.start) >= 900 else { continue }
                let values = samples.map(\.value).sorted()
                guard values.last! - values.first! <= 10 else { continue }
                let middle = values.count / 2
                let median = values.count.isMultiple(of: 2) ? (values[middle - 1] + values[middle]) / 2 : values[middle]
                let confirmed = [previous, start, start.addingTimeInterval(900)].allSatisfy { activity.stepSlots[$0] == 0 }
                candidates.append((median, samples[middle].start, confirmed))
            }
        }
        let sorted = candidates.sorted {
            if $0.confirmed != $1.confirmed { return $0.confirmed }
            if $0.value != $1.value { return $0.value < $1.value }
            return $0.time < $1.time
        }
        var hours: Set<Int> = []
        let distinct = sorted.filter { hours.insert(clock.calendar.component(.hour, from: $0.time)).inserted }
        guard distinct.count >= 3 else { return nil }
        let selected = Array(distinct.prefix(3)).sorted { $0.value < $1.value }
        return .init(.restingHeartRate, slot: Observation.key(day), start: selected[1].time,
                     value: selected[1].value.rounded(),
                     fields: ["method": "quiet-window-median", "methodVersion": "1", "windowCount": String(distinct.count),
                              "activityEvidence": selected.allSatisfy(\.confirmed) ? "zero steps" : "sparse activity",
                              "sleepEvidence": sleep == nil ? "09:00–20:00 fallback" : "sleep history"])
    }
}
