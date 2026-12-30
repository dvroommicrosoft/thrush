import Synchronization
import ThrushCore
import ThrushProtocol

extension TerminalClient {
    /// What a view shows of its client. Each update stands on its own, so a view that skips some still shows the client
    /// as it is.
    struct Update: Sendable {
        /// A copy of the client's terminal, blank until a shell has drawn in it.
        let terminal: Terminal
        let status: ClientState.Status
        /// How many times the program has written since the view attached, replays aside, so a view tells its output
        /// from a resize's answer.
        let writes: UInt64
    }
}

/// Where a client leaves its view's updates, from when the view attaches it until it detaches it. The client keeps its
/// newest update here and wakes the view for it at most once until the view takes one, so neither waits for the other.
final class OutputMailbox: Sendable {
    private struct State: Sendable {
        var newest: TerminalClient.Update?
        var taken = true
        var notified = false
        var isRetired = false
    }
    private let state = Mutex(State())
    private let notify: @MainActor @Sendable () -> Void

    init(notify: @escaping @MainActor @Sendable () -> Void) { self.notify = notify }

    /// The newest update, which stays after the view takes it, so a view that takes the client from this one draws it
    /// as it shows.
    var newest: TerminalClient.Update? { state.withLock { $0.newest } }

    /// Whether another view has taken the client, so this one's attach and detach no longer count, whichever of the two
    /// SwiftUI updates first.
    var isRetired: Bool { state.withLock { $0.isRetired } }
    func retire() { state.withLock { $0.isRetired = true } }

    /// Keeps `update` as the newest. A view that leaves output waiting, as a hidden one does, still hears a new status.
    func offer(_ update: TerminalClient.Update) {
        let wakes = state.withLock { state in
            let wakes = !state.notified || state.newest?.status != update.status
            (state.newest, state.taken, state.notified) = (update, false, true)
            return wakes
        }
        if wakes { Task { @MainActor in notify() } }
    }

    /// Lets the next update wake the view, even while one it hasn't taken waits.
    func wakeForNextOutput() { state.withLock { $0.notified = false } }

    /// The newest update, unless the view took it. A draw can take it before the queued wakeup arrives.
    func take(notification: Bool = false) -> TerminalClient.Update? {
        state.withLock { state in
            if notification { state.notified = false }
            defer { state.taken = true }
            return state.taken ? nil : state.newest
        }
    }
}
