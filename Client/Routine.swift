import Foundation

enum RoutineSchedule: Codable, Equatable {
    case interval(minutes: Int)
    case daily(hour: Int, minute: Int)
    case weekdays(hour: Int, minute: Int)

    var label: String {
        switch self {
        case .interval(let m): return "每 \(m) 分钟"
        case .daily(let h, let m): return String(format: "每天 %02d:%02d", h, m)
        case .weekdays(let h, let m): return String(format: "周一至周五 %02d:%02d", h, m)
        }
    }

    func following(_ now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .interval(let minutes):
            return now.addingTimeInterval(Double(max(1, minutes)) * 60)
        case .daily(let hour, let minute), .weekdays(let hour, let minute):
            let components = DateComponents(hour: hour, minute: minute, second: 0)
            var cursor = now
            while let next = calendar.nextDate(after: cursor, matching: components, matchingPolicy: .nextTime) {
                if case .weekdays = self, !(2...6).contains(calendar.component(.weekday, from: next)) {
                    cursor = next
                    continue
                }
                return next
            }
            return .distantFuture
        }
    }
}

struct Routine: Codable, Identifiable, Equatable {
    var id = Identity.new()
    var sid, name, prompt: String
    var schedule: RoutineSchedule
    var enabled = true
    var next: Date
    var last: Date?
    // Saved before the alarm fires. A replay of the same alarm must use the same engine journal.
    var nextJobID: String?

    init(sid: String, name: String, prompt: String, schedule: RoutineSchedule) {
        self.sid = sid
        self.name = name
        self.prompt = prompt
        self.schedule = schedule
        self.next = schedule.following(.now)
    }
}
