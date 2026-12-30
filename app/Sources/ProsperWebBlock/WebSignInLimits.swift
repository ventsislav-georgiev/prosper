import Foundation

/// #3253: how often the phone may ring, and the quiet after a "no". All that is stored of sign-ins: times and lengths, in
/// seconds since 1970. It holds over a restart of Prosper. Pure.
///
/// A clock that was set back lifts neither: a time that is still to come counts as now, so an hour or a quiet begins anew. A
/// clock set forward does, but only an administrator of the Mac can do that.
struct WebSignInLimits: Codable, Equatable, Sendable {
    enum Hit: String, Sendable {
        case hour = "6 an hour", quiet
    }

    static let most = 6, hour = 3600.0, quiet = 900.0
    /// "The rest of the day" is never longer: the longest day has 25 hours.
    static let longest = 90_000.0

    private(set) var asked: [Double] = []
    private(set) var quietFrom: Double?
    private(set) var quietFor = 0.0

    init() {}

    /// nil: nothing is stored. What cannot be read counts as a "no" of now: it is no way around a quiet.
    init(stored: Data?, now: Double) {
        guard let stored else { return }
        if let read = try? JSONDecoder().decode(Self.self, from: stored) { self = read } else { (quietFrom, quietFor) = (now, Self.quiet) }
    }

    mutating func hit(at now: Double) -> Hit? {
        turns(to: now)
        return quietFrom != nil ? .quiet : asked.count >= Self.most ? .hour : nil
    }

    mutating func counts(at now: Double) {
        turns(to: now)
        asked.append(now)
    }

    /// A shorter quiet does not end a longer one.
    mutating func refused(at now: Double, for seconds: Double) {
        turns(to: now)
        let seconds = min(max(seconds, Self.quiet), Self.longest)
        if let quietFrom, quietFrom + quietFor > now + seconds { return }
        (quietFrom, quietFor) = (now, seconds)
    }

    private mutating func turns(to now: Double) {
        asked = asked.map { min($0, now) }.filter { now - $0 < Self.hour }.suffix(Self.most)
        if let from = quietFrom {
            quietFrom = min(from, now)
            if now - min(from, now) >= min(quietFor, Self.longest) { (quietFrom, quietFor) = (nil, 0) }
        }
    }
}
