import Foundation

/// Règle le rythme des requêtes OneNote, pour toute l'app.
///
/// Limites de Microsoft par utilisateur : 120 requêtes par minute, 400 par heure, 5 en même temps.
/// Les requêtes refusées (429) comptent aussi : après un refus, tout le monde attend.
/// https://learn.microsoft.com/graph/throttling-limits
actor RequestGate {
    static let shared = RequestGate()

    enum Decision {
        case go
        case wait(until: Date)
    }

    private let maxConcurrent: Int
    private let windows: [(seconds: TimeInterval, count: Int)]
    private let firstPause: TimeInterval
    private let longestPause: TimeInterval

    private var active = 0
    private var sent: [Date] = []
    private var pausedUntil = Date.distantPast
    private var refusals = 0

    /// Un peu sous les limites, pour laisser une marge.
    init(maxConcurrent: Int = 4,
         windows: [(seconds: TimeInterval, count: Int)] = [(60, 110), (3600, 390)],
         firstPause: TimeInterval = 30, longestPause: TimeInterval = 600) {
        self.maxConcurrent = maxConcurrent
        self.windows = windows
        self.firstPause = firstPause
        self.longestPause = longestPause
    }

    /// Réserve une place (à rendre avec `leave`), ou dit jusqu'à quand attendre.
    func enter() -> Decision {
        let now = Date()
        if now < pausedUntil { return .wait(until: pausedUntil) }
        let longest = windows.map(\.seconds).max() ?? 0
        sent.removeAll { now.timeIntervalSince($0) >= longest }
        for window in windows {
            let recent = sent.filter { now.timeIntervalSince($0) < window.seconds }
            if recent.count >= window.count {
                return .wait(until: recent[recent.count - window.count].addingTimeInterval(window.seconds))
            }
        }
        guard active < maxConcurrent else { return .wait(until: now.addingTimeInterval(0.1)) }
        active += 1
        sent.append(now)
        return .go
    }

    func leave() { active -= 1 }

    /// Refus 429 : pause générale, doublée à chaque refus successif si Microsoft n'indique pas de durée.
    func refused(retryAfter: TimeInterval?) {
        let now = Date()
        // Les refus des requêtes parties en même temps ne comptent qu'une fois.
        if now >= pausedUntil { refusals += 1 }
        let pause = retryAfter ?? min(longestPause, firstPause * pow(2, Double(max(0, refusals - 1))))
        pausedUntil = max(pausedUntil, now.addingTimeInterval(pause))
    }

    func accepted() {
        if Date() >= pausedUntil { refusals = 0 }
    }
}
