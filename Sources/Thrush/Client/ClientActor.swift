import Foundation
import ThrushCore
import ThrushProtocol

/// Drives a client's ``ClientState``. It owns the terminal, the input that waits for a shell and the connection to the
/// shell, performs each action the state decides on and tells the view what changed.
package actor ClientActor {
    package typealias Status = ClientState.Status

    enum ConnectionError: Error { case inactiveConnection }

    /// Connects the client to its shell, over a WebSocket or the app's own PTY, and reports what happens as
    /// ``ClientState`` events. Each connection runs on its client's actor.
    protocol Connection: AnyObject {
        /// Whether the shell outlives its connection, so ending it while none is open takes a new one.
        var canReattach: Bool { get }
        /// Connects for `attachment`, then reads what the shell sends on its own.
        func connect(attachment: Int, at size: Terminal.Size, in client: isolated ClientActor)
        /// Lets go of the connection. Returns the work that finishes letting go, if any remains.
        func disconnect(in client: isolated ClientActor) -> Task<Void, Error>?
        /// Queues a write on the connection, or returns nil when there's none.
        func write(_ write: Write, in client: isolated ClientActor) -> Task<Void, Error>?
    }

    enum Write: Sendable {
        case input([UInt8]), reply([UInt8]), resize(Terminal.Size), exit
    }

    let connection: any Connection
    private var state: ClientState
    package var status: Status { state.status }
    package internal(set) var terminal: Terminal
    /// The terminal applies every byte in the same turn that receives it.
    package private(set) var receivedBytes = 0
    /// Includes failed opens and retries.
    package internal(set) var socketAttempts = 0
    /// Hear each binary message once the terminal has applied it, and each input write as it begins.
    private var appliedTrace: (@Sendable (Data) -> Void)?
    private(set) var inputTrace: (@Sendable ([UInt8]) -> Void)?

    /// How many rows of history the server keeps, as its ready last said, which the terminal keeps too so a replay
    /// brings back every row. It's nil until a server says.
    var serverHistoryLimit: Int?
    /// The program running in the shell, as its server last said.
    var program: String?
    /// Typed input that waits for a shell, encoded only once it can be sent.
    private var held: [Terminal.Input] = []
    /// What the program made happen since the app last heard. The client takes it from the terminal as each write
    /// returns, since the next write starts over.
    private var unheard = Terminal.Events()

    /// Events the state has yet to hear, each with the binary message or input it's about, which the actions the state
    /// answers with act on.
    private var queue: [(event: ClientState.Event, bytes: Data?, input: Terminal.Input?)] = []
    private var started: [Task<Void, Error>] = []
    private var lastWrite: Task<Void, Error>?
    private let sleep: @Sendable (Duration) async throws -> Void
    /// What the client types at the first prompt of the shell it starts, while its state says it has yet to.
    private let command: String?

    /// The view that holds the client, which hears its newest update.
    private var view: OutputMailbox?
    /// How many times the program has written since the view attached, replays aside.
    private var writes: UInt64 = 0

    private let observer: TerminalClient.MetadataObserver?
    /// What the app last heard, or hears once the last report reaches it.
    private var reported = TerminalClient.Metadata()
    private(set) var lastReport: Task<Void, Never>?
    /// The local addresses programs print. Reading the screen for them costs more than a read of a flood's output, so
    /// the client reads it a moment after output arrives, at most ten times a second.
    private var localAddresses = LocalAddresses()
    private var addressRead: Task<Void, Never>?

    init(connection: any Connection, size: Terminal.Size? = nil, palette: Terminal.Palette = .default,
         historyLimit: Int = 1_000, command: String? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         observer: TerminalClient.MetadataObserver? = nil) {
        self.connection = connection
        self.sleep = sleep
        self.observer = observer
        self.command = command
        state = ClientState(command: command != nil, pty: connection is PTYConnection)
        terminal = Terminal(size: size ?? .init(columns: 80, rows: 24), palette: palette, historyLimit: historyLimit)
    }

    /// Attaches the client. Only the person can reclaim a displaced shell, and a closed client stays closed.
    package func attach(reclaim: Bool = false) { handle(.attach(reclaim: reclaim)) }

    /// Attaches the client for the view whose mailbox this is, which hears where the client is now and each change after,
    /// unless another view has taken the client since.
    func attach(_ view: OutputMailbox, palette: Terminal.Palette, cursor: Terminal.RGB,
                cellPixels: (width: Int, height: Int)?) async {
        guard !view.isRetired else { return }
        let report = terminal.setPalette(palette, cursor: cursor)
        terminal.cellPixels = cellPixels
        if self.view !== view { (self.view, writes) = (view, 0) }
        attach()
        // An app's PTY kept its shell while the view was hidden, so that shell hears a new appearance now.
        if let report { try? await send(report) }
    }

    package func detach() { handle(.detach) }

    /// Detaches the client from the view whose mailbox this is, unless another view has taken it since.
    func detach(_ view: OutputMailbox) {
        guard !view.isRetired else { return }
        self.view = nil
        detach()
    }

    /// Hands the view that holds the client its newest update, unless the view has it.
    private func updateView() {
        guard let view else { return }
        if let newest = view.newest, newest.status == status, newest.writes == writes,
           newest.terminal.generation == terminal.generation { return }
        view.offer(.init(terminal: terminal.snapshot(), status: status, writes: writes))
    }

    /// Encodes input using the program's current modes. Typed input waits for a shell that's opening or coming back.
    /// Input for `shell`, the one a view showed as it was typed, goes nowhere once a new shell has taken its place.
    package func send(_ input: Terminal.Input, forShell shell: UInt64? = nil) async throws {
        if let shell, shell != terminal.newShells { return }
        let count: Int, typed: Bool
        switch input {
        case .text(let text), .paste(let text): (count, typed) = (text.utf8.count, true)
        case .key(.character(let character, _), _): (count, typed) = (UTF8.width(character), true)
        case .key: (count, typed) = (1, true)
        case .pointer, .focus, .appearance: (count, typed) = (0, false)
        }
        for write in handle(.input(count: count, typed: typed), input: input) { try await write.value }
    }

    /// Remembers the latest measured grid, including while the shell is opening.
    package func sendResize(to size: Terminal.Size) async throws {
        for write in handle(.fit(size)) { try await write.value }
        // A PTY's answer lands as its write finishes.
        await lastReport?.value
    }

    /// How long closing waits on a server that doesn't answer.
    static let closeLimit = Duration.seconds(3)

    /// Ends the shell from any status. The client is closed, or closes once its socket opens, when this returns.
    /// It returns once the server has heard the exit and closed the socket, or after `closeLimit`, while an exit still
    /// on its way keeps trying.
    package func closeShell() async {
        let writes = handle(.close(canReattach: connection.canReattach))
        // A server that doesn't answer mustn't hold up an app that's dismissing its terminal.
        let (finished, finish) = AsyncStream<Never>.makeStream()
        Task {
            for write in writes { _ = await write.result }
            finish.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: Self.closeLimit)
            finish.finish()
        }
        for await _ in finished {}
        limit.cancel()
        await lastReport?.value
    }

    /// The app let go of the client. Its server keeps the shell, and an app's PTY, which only the client held, closes.
    func releaseClient() {
        view = nil
        handle(connection is PTYConnection ? .close(canReattach: false) : .detach)
    }

    /// Hands the state an event, performs the actions it decides on and returns the writes they started.
    @discardableResult
    func handle(_ event: ClientState.Event, bytes: Data? = nil, input: Terminal.Input? = nil) -> [Task<Void, Error>] {
        queue.append((event, bytes, input))
        // A connection can report an event while an action runs, which the state hears once it's done with this one.
        guard queue.count == 1 else { return [] }
        while let (event, bytes, input) = queue.first {
            // The state decides before any action runs, so an action can read what it decided.
            var actions: [ClientState.Action] = []
            state.handle(event) { actions.append($0) }
            for action in actions { perform(action, bytes: bytes, input: input) }
            queue.removeFirst()
        }
        updateView()
        updateApp()
        defer { started.removeAll() }
        return started
    }

    /// Handles what a connection heard, and returns once the writes it started went out and the app has heard.
    func respond(to event: ClientState.Event, bytes: Data? = nil) async {
        for write in handle(event, bytes: bytes) { _ = await write.result }
        await lastReport?.value
    }

    private func perform(_ action: ClientState.Action, bytes: Data?, input: Terminal.Input?) {
        switch action {
        case .connect(let attachment, let size):
            connection.connect(attachment: attachment, at: size, in: self)
        case .disconnect:
            start(connection.disconnect(in: self))
            // A write stuck on the old connection mustn't hold up the next one's.
            lastWrite = nil
        case .send:
            if let input { write(.input(terminal.encode(input))) }
        case .hold:
            if let input { held.append(input) }
        case .drop:
            start(Task { throw ConnectionError.inactiveConnection })
        case .release:
            // The program's modes by now decide each key's bytes.
            for input in held { write(.input(terminal.encode(input))) }
            held.removeAll()
        case .discard:
            held.removeAll()
        case .reset(let size):
            terminal.prepareForReplay(at: size, historyLimit: serverHistoryLimit)
        case .startNewShell(let size):
            terminal.startNewShell(at: size, historyLimit: serverHistoryLimit)
        case .write(let replay):
            guard let bytes else { return }
            if let replay {
                // The last screen stays visible until the complete replay can replace it.
                terminal.prepareForReplay(at: replay, historyLimit: serverHistoryLimit)
            } else {
                writes &+= 1
            }
            receivedBytes += bytes.count
            let reply = terminal.write(Span(viewing: bytes.bytes))
            var written = terminal.events
            // A replay marks again the commands it restores, which the app heard, if at all, as each happened.
            if replay != nil { written.commands = [] }
            unheard.append(written)
            appliedTrace?(bytes)
            // The reply reports this moment's focus, so it's queued before a later focus report can overtake it.
            if !reply.isEmpty { start(connection.write(.reply(reply), in: self)) }
            if state.command, terminal.showsPrompt { handle(.prompted) }
            readAddressesSoon()
        case .resizeTerminal(let size):
            terminal.resize(to: size)
        case .sendResize(let size):
            start(connection.write(.resize(size), in: self))
        case .sendExit:
            start(connection.write(.exit, in: self))
        case .report:
            // Another attachment may have told the shell otherwise, so a program that asked hears the current appearance.
            if let appearance = terminal.appearance { write(.input(terminal.encode(.appearance(appearance)))) }
        case .schedule(let timer, let milliseconds):
            Task { [weak self, sleep] in
                do { try await sleep(.milliseconds(milliseconds)) } catch { return }
                await self?.expire(timer: timer)
            }
        case .typeCommand:
            if let command { write(.input(terminal.encode(.text(command)) + terminal.encode(.key(.enter)))) }
        case .status(let next, _):
            if next == .closed { program = nil }
        }
    }

    /// Tells the state its timer ended, and whether the shell is sure to draw for the grid it took, as one at a prompt
    /// it draws again is.
    private func expire(timer: Int) {
        handle(.expire(timer: timer, willDraw: terminal.keepsPromptRows))
    }

    private func write(_ write: Write) {
        if case .input(let bytes) = write, bytes.isEmpty { return }
        start(connection.write(write, in: self))
    }

    private func start(_ task: Task<Void, Error>?) {
        if let task { started.append(task) }
    }

    package func text(inRow row: Int) -> String { terminal.text(inRow: row) }
    package func snapshot() -> Terminal { terminal.snapshot() }
    package func commands(last count: Int) -> [TerminalCommand] { terminal.commands(last: count) }
    package func screenText() -> String { terminal.screenText() }

    /// Applies the app's theme. Its background decides whether the theme is dark or light, whatever
    /// colors the program set, and a program that set mode 2031 hears each change.
    package func setPalette(_ palette: Terminal.Palette, cursor: Terminal.RGB) async {
        // A shell that isn't connected hears the current appearance once a resumed attachment activates.
        if let report = terminal.setPalette(palette, cursor: cursor) { try? await send(report) }
    }

    /// Records a cell's size in the view's pixels, which a program hears when it asks.
    package func setCellPixels(_ cellPixels: (width: Int, height: Int)) {
        terminal.cellPixels = cellPixels
    }

    /// Records whether the view has keyboard focus and tells a program that asked. A shell that isn't
    /// connected hears the current focus when its replay sets mode 1004 again.
    package func setFocused(_ focused: Bool) async {
        if let report = terminal.setFocused(focused) { try? await send(report) }
    }

    /// Lets a check watch this client's wire from its next message. `applied` hears each binary message once the
    /// terminal has applied it, and `inputWrites` each input write as it begins.
    package func trace(applied: (@Sendable (Data) -> Void)? = nil, inputWrites: (@Sendable ([UInt8]) -> Void)? = nil) {
        appliedTrace = applied
        inputTrace = inputWrites
    }

    /// Tells the app what changed of the terminal's title, working directory, progress, grid and local addresses, the
    /// running program, whether the shell waits at its prompt and the client's status, with any text the program copied,
    /// whether it rang the bell or posted notifications, and which commands started and ended. The app hears each report
    /// in the order they're made, the last once `lastReport` ends.
    func updateApp() {
        let metadata = TerminalClient.Metadata(status: TerminalClient.Status(status, full: state.full), title: terminal.title,
                                               workingDirectory: terminal.workingDirectory, progress: terminal.progress,
                                               program: program, isAtPrompt: terminal.isAtPrompt,
                                               size: terminal.replays > 0 ? terminal.size : nil,
                                               localAddresses: localAddresses.addresses,
                                               bracketsPaste: terminal.modes.bracketedPaste)
        let events = unheard
        guard let observer, metadata != reported || !events.isEmpty else { return }
        (reported, unheard) = (metadata, .init())
        lastReport = Task { @MainActor [lastReport] in
            await lastReport?.value
            observer.apply(metadata, events: events)
        }
    }

    private func readAddressesSoon() {
        guard observer != nil, addressRead == nil else { return }
        addressRead = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            await self?.readAddresses()
        }
    }

    private func readAddresses() {
        addressRead = nil
        localAddresses.read(terminal)
        updateApp()
    }

    /// Keystrokes, terminal replies and resizes reach the connection in the order accepted. Each write checks for itself
    /// that its connection is still current, so one that fails doesn't stop the next.
    func orderWrite(_ operation: @escaping @Sendable (isolated ClientActor) async throws -> Void) -> Task<Void, Error> {
        let previous = lastWrite
        let next = Task {
            _ = await previous?.result
            try await operation(self)
        }
        lastWrite = next
        return next
    }
}
