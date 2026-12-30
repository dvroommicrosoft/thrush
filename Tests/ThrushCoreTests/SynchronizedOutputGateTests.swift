import Testing
@testable import ThrushCore
import ThrushFixtures

/// A terminal whose first row names each update, and the gate it goes through, at explicit times in seconds.
private struct Gate {
    var gate = SynchronizedOutputGate()
    var outputs: [String] = []
    private var terminal = Terminal(columns: 12, rows: 2)

    /// The gate of a view that shows something already, unless it's `new`.
    init(new: Bool = false) { if !new { _ = gate.submit(terminal.snapshot(), at: 0) } }

    /// Writes `text` after `mode` at `time`. Each DECSET starts a new group, and a repeated one keeps the hold.
    mutating func send(_ text: String, _ mode: String = "", at time: Double) {
        terminal.write(mode + "\(esc)[1;1H\(esc)[K" + text)
        record(gate.submit(terminal.snapshot(), at: time))
    }

    mutating func release(at time: Double) { record(gate.release(at: time)) }

    private mutating func record(_ output: Terminal?) {
        guard let output else { return }
        outputs.append(output.rows[0].text)
    }
}
private let begin = "\(esc)[?2026h", end = "\(esc)[?2026l"

@Test func endOfSynchronizedOutputShowsTheClosingOutputAtOnce() {
    var g = Gate()
    g.send("ready", at: 0)
    g.send("half", begin, at: 0)
    g.send("newer", at: 0.7)
    #expect(g.outputs == ["ready"])
    #expect(g.gate.deadline == 1)
    g.send("complete", end, at: 0.8)
    #expect(g.outputs == ["ready", "complete"])
    #expect(g.gate.deadline == nil)
    g.release(at: 1)
    #expect(g.outputs.count == 2)
}

@Test func aHoldShowsAtItsFirstDeadlineAndLaterUpdatesInItsGroupPassThrough() {
    var g = Gate()
    g.send("first", begin, at: 0)
    g.send("second", begin, at: 0.999)
    #expect(g.gate.deadline == 1 && g.outputs.isEmpty)
    g.release(at: 0.9995)
    #expect(g.outputs.isEmpty)
    g.release(at: 1)
    #expect(g.outputs == ["second"])
    #expect(g.gate.deadline == nil)
    g.send("third", at: 1)
    #expect(g.outputs.last == "third")
    g.send("new group", begin, at: 1.25)
    #expect(g.outputs.count == 2 && g.gate.deadline == 2.25)
}

/// A view shows nothing until its first output, so that shows even mid-update, and the update's rest still waits.
@Test func theFirstOutputShowsAtOnce() {
    var g = Gate(new: true)
    g.send("half", begin, at: 0)
    #expect(g.outputs == ["half"])
    g.send("more", at: 0.5)
    #expect(g.outputs == ["half"] && g.gate.deadline == 1)
    g.send("complete", end, at: 0.6)
    #expect(g.outputs == ["half", "complete"])
}

@Test func anUpdatePastTheDeadlineShowsBeforeItsWake() {
    var g = Gate()
    g.send("held", begin, at: 0)
    g.send("latest", at: 2)
    #expect(g.outputs == ["latest"])
    g.release(at: 2)
    #expect(g.outputs.count == 1)
}

@Test func anOverdueHoldShowsBeforeARepeatedDECSETStartsANewOne() {
    var g = Gate()
    g.send("previous", begin, at: 0)
    g.send("next", begin, at: 1.25)
    #expect(g.outputs == ["previous"])
    #expect(g.gate.deadline == 2.25)
    g.release(at: 1.25)
    #expect(g.outputs.count == 1)
    g.release(at: 2.25)
    #expect(g.outputs.last == "next")
}
