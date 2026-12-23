import Foundation

// MARK: - One Mac's subscription, as pure state
//
// The store drives this from a timer and from the link's callbacks; the machine only decides.
// Mirrors the Mac's RemoteBoardWatcher: a dropped attempt backs off (2 s doubling, capped at a
// minute — a phone is foregrounded briefly, so shorter than the Mac's 5 min), a run of a minute or
// more counts as healthy and starts over, and a subscription that hears nothing (no snapshot, no
// heartbeat — the server beats at least every ~30 s) for 90 s is stale: dimmed, then dropped and
// redialed. An attempt that heard nothing moves on to the target's next address.

let boardStaleAfter: TimeInterval = 90

struct ConnectionMachine {
    let addressCount: Int
    private(set) var addressIndex = 0
    private(set) var isConnecting = false
    private(set) var isLive = false
    private(set) var lastHeard: Date?
    private var startedAt: Date?
    private var heardThisRun = false
    private var failures = 0
    private var notBefore = Date.distantPast

    init(addressCount: Int) { self.addressCount = max(1, addressCount) }

    func shouldConnect(now: Date) -> Bool { !isConnecting && now >= notBefore }

    mutating func connecting(now: Date) {
        isConnecting = true
        isLive = false
        heardThisRun = false
        startedAt = now
    }

    mutating func heard(now: Date) {
        lastHeard = now
        heardThisRun = true
        isLive = true
    }

    // The attempt or subscription ended. Returns the wait before the next attempt.
    mutating func ended(now: Date) -> TimeInterval {
        let ranFor = startedAt.map { now.timeIntervalSince($0) } ?? 0
        failures = ranFor >= 60 && heardThisRun ? 1 : failures + 1
        if !heardThisRun { addressIndex = (addressIndex + 1) % addressCount }
        isConnecting = false
        isLive = false
        startedAt = nil
        let delay = min(60, 2 * pow(2, Double(failures - 1)))
        notBefore = now.addingTimeInterval(delay)
        return delay
    }

    func isStale(now: Date) -> Bool {
        guard let lastHeard else { return true }
        return now.timeIntervalSince(lastHeard) > boardStaleAfter
    }

    // A subscription that is open but silent: the Mac slept or the path broke without a FIN.
    // Measured from the later of the last line and this attempt's start — lastHeard survives a
    // redial (the board stays dimmed, not blank), and a fresh attempt must get its own 90 s.
    func shouldDrop(now: Date) -> Bool {
        guard isConnecting, let startedAt else { return false }
        return now.timeIntervalSince(max(lastHeard ?? startedAt, startedAt)) > boardStaleAfter
    }

    // The app came back to the foreground: don't sit out a backoff the user can't see the reason for.
    mutating func resume() {
        failures = 0
        notBefore = .distantPast
    }
}
