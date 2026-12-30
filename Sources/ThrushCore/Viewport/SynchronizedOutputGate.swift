/// Holds a program's synchronized output, DEC mode 2026, so a view never shows half an update, while the terminal
/// keeps parsing. A hold that hasn't ended after `limit` seconds shows anyway, and the view calls `release(at:)` at
/// the `deadline`. The first output shows at once, since a view shows nothing until then.
package struct SynchronizedOutputGate {
    /// The longest synchronized output holds what a view shows, in seconds.
    package static let limit = 1.0

    /// When held output shows even though its group hasn't ended, or nil when nothing waits for it.
    package private(set) var deadline: Double?
    private var group: UInt64?
    private var held: Terminal?
    private var isFirst = true

    package init() {}

    /// Takes the terminal's latest output at `time`, and returns the output to show now, if any.
    package mutating func submit(_ terminal: Terminal, at time: Double) -> Terminal? {
        var released: Terminal?
        let id = terminal.modes.synchronizedOutputID
        if id != group {
            if id == nil {
                deadline = nil
            } else {
                // A repeated DECSET changes the id but keeps the hold's first deadline. A DECSET after the deadline
                // starts a new hold.
                released = release(at: time)
                if deadline == nil { deadline = time + Self.limit }
            }
            group = id
        }
        guard deadline != nil, !isFirst else {
            isFirst = false
            held = nil
            return terminal
        }
        held = terminal
        return released ?? release(at: time)
    }

    /// The held output, once its deadline has passed at `time`. Out of line, so its callers share one copy.
    @inline(never)
    package mutating func release(at time: Double) -> Terminal? {
        guard let deadline, let held, time >= deadline else { return nil }
        self.deadline = nil
        self.held = nil
        return held
    }
}
