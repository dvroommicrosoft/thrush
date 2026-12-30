import Testing
import ThrushCore
import ThrushFixtures
@testable import Thrush

/// Output wakes the view once, however much more arrives before the view takes it. A draw takes the newest without
/// waiting for the wakeup, which then finds nothing to show.
@Test func outputWakesTheViewOnceUntilTheViewTakesIt() async throws {
    var wakes = 0, writes: UInt64 = 0
    let mailbox = OutputMailbox { wakes += 1 }
    var terminal = Terminal(columns: 16, rows: 2)
    func offer(_ output: String, status: ClientActor.Status = .connected) {
        terminal.write(output)
        writes += 1
        mailbox.offer(.init(terminal: terminal.snapshot(), status: status, writes: writes))
    }
    offer("~ # ")
    offer("clear")
    let drawn = try #require(mailbox.take())
    #expect(drawn.terminal.text(inRow: 0) == "~ # clear" && drawn.writes == 2)
    try await waitFor("the view wakes") { wakes == 1 }
    #expect(mailbox.take(notification: true) == nil && mailbox.newest?.writes == 2)

    // A hidden view that leaves output waiting hears of no more of it, but still hears where the client is.
    offer("a")
    try await waitFor("the view wakes") { wakes == 2 }
    offer("b")
    offer("c", status: .displaced)
    try await waitFor("the view wakes for the status") { wakes == 3 }
    mailbox.wakeForNextOutput()
    offer("d", status: .displaced)
    try await waitFor("the view wakes again") { wakes == 4 }
    #expect(mailbox.take(notification: true)?.terminal.text(inRow: 0) == "~ # clearabcd")
}

/// A view takes only the newest of what its client did, and still shows the client as it is: a replay in the last
/// screen's place, the output after it and the shell's end.
@Test func aViewThatSkipsUpdatesStillShowsTheClientAsItIs() async throws {
    let peer = try await ShellTestPeer()
    defer { peer.stop() }
    let client = peer.client(), actor = client.actor, theme = TerminalTheme.dark, mailbox = OutputMailbox {}
    defer { withExtendedLifetime(client) {} }
    await actor.attach(mailbox, palette: theme.palette, cursor: theme.cursor, cellPixels: nil)
    try await actor.reaches(.connected)
    try await peer.send("before", to: actor)
    let shown = try #require(mailbox.take())
    #expect(shown.terminal.text(inRow: 0) == "before" && shown.status == .connected && shown.writes == 1)

    try peer.send(control: #"{"type":"ready","resumed":true}"#)
    for output in ["replayed", " and", " more"] { try peer.send(output) }
    try peer.send(control: #"{"type":"exit"}"#)
    try await actor.reaches(.closed)
    let last = try #require(mailbox.take())
    #expect(last.terminal.text(inRow: 0) == "replayed and more" && last.status == .closed)
    // The replay isn't the program's writing.
    #expect(last.terminal.replays == shown.terminal.replays + 1 && last.writes == 3)
}
