#if os(macOS)
import Foundation
import Synchronization
import Testing
import Thrush

/// A shell's command that prints `count` numbered lines, and the lines it prints.
private func numbered(_ count: Int) -> (command: String, lines: [String]) {
    let dots = String(repeating: ".", count: 48)
    return ("seq -f 'THRUSH %06.0f \(dots)' \(count)", (1...count).map { "THRUSH \("\(1_000_000 + $0)".dropFirst()) \(dots)" })
}

/// 512 KiB stays under what a server queues for a client before it skips ahead, so every byte arrives. 8 MiB doesn't, so
/// a slow client can miss lines but never sees one twice or out of order. Each ends on the same screen, live and replayed.
@Test(arguments: [8_192, 131_072])
func aLongOutputArrivesInOrderAndEndsOnTheSameScreenReplayed(count: Int) async throws {
    try await ServerProcess.run { server in
        // An app's own path and query, with an item that has no value and one that repeats.
        let url = try #require(URL(string: server.addresses[0] + "apps/terminal?debug&tag=a&tag=b")), id = UUID().uuidString
        let log = numbered(count), live = await ClientActor(url: url, id: id)
        try await live.open()
        // Every byte the shell printed, without the replays that catch the client up.
        let read = Mutex((output: Data(), replays: UInt64(1)))
        await live.trace(applied: { [live] bytes in
            let replays = live.assumeIsolated { $0.terminal.replays }
            read.withLock {
                if $0.replays == replays { $0.output += bytes }
                $0.replays = replays
            }
        })
        try await live.type("stty -echo; \(log.command); printf '\\033[HEND\\033[K'; read ack; exec printf '\\033[2HFINAL\\033[K'\r")
        try await live.read { $0.lines[0] == "END" }
        let output = read.withLock { $0.output }
        let numbers = String(decoding: output, as: UTF8.self).matches(of: /THRUSH (\d{6}) \.{48}\r\n/).compactMap { Int($0.1) }
        #expect(zip(numbers, numbers.dropFirst()).allSatisfy(<))
        let isWhole = output.range(of: Data(log.lines.joined(separator: "\r\n").utf8)) != nil
        if count == 8_192 { #expect(isWhole) }
        let screen = await live.snapshot().lines
        #expect(screen == ["END"] + log.lines.suffix(22) + [""])

        await live.detach()
        let fresh = await ClientActor(url: url, id: id)
        try await fresh.open()
        #expect(await fresh.snapshot().lines == screen)
        try await fresh.type("ack\r")
        try await waitFor("The client must hear its shell end.") { await fresh.status == .closed }
        #expect(await fresh.snapshot().lines[1] == "FINAL")
    }
}

/// A socket that reads nothing while its shell prints 8 MiB and exits still gets the last screen before the exit, and its
/// ID then starts a new shell.
@Test func aSocketThatStopsReadingGetsTheLastScreenBeforeTheExit() async throws {
    try await ServerProcess.run { server in
        let id = UUID().uuidString, log = numbered(131_072), size = Terminal.Size(columns: 80, rows: 24)
        let socket = URLSession.shared.webSocketTask(with: TerminalClient.socketURL(server.url(), id: id, size: size)!)
        socket.maximumMessageSize = 64 << 20
        socket.resume()
        try await socket.send(.data(Data("stty -echo; echo $$ > pid; \(log.command); exec printf '\\033[HEND\\033[K'\r".utf8)))
        let shell = try await number(in: server.work.appending(path: "pid"))
        try await waitFor("The shell must end.") { kill(shell, 0) != 0 }
        try await Task.sleep(for: .seconds(1))
        var controls: [String] = [], last = Data()
        while let message = try? await socket.receive() {
            switch message {
            case .data(let bytes): last = bytes
            case .string(let control): controls.append(control)
            @unknown default: break
            }
        }
        #expect(controls.last == #"{"type":"exit"}"# && controls.dropLast().last?.contains(#""type":"program""#) == true)
        var screen = Terminal(size: size)
        _ = screen.write(last)
        #expect(screen.lines == ["END"] + log.lines.suffix(22) + [""])
        let next = await server.client(id: id)
        try await next.actor.open()
        #expect(await next.actor.snapshot().history.isEmpty)
        await next.close()
    }
}

/// A second client of a shell takes it over, and the first hears so and stays away until a person takes it back.
@Test func aSecondClientTakesAShellUntilThePersonAtTheFirstTakesItBack() async throws {
    try await ServerProcess.run { server in
        let id = UUID().uuidString, url = server.url()
        let first = await ClientActor(url: url, id: id), second = await ClientActor(url: url, id: id)
        try await first.open()
        try await first.type("echo one-$((6*7))\r")
        try await first.read(until: "one-42")
        try await second.open()
        #expect(await second.snapshot().lines.contains("one-42"))
        try await waitFor("The first must hear that the second took its shell.") { await first.status == .displaced }
        await first.attach()
        #expect(await first.status == .displaced)

        await first.attach(reclaim: true)
        try await waitFor("The second must hear that the first took it back.") { await second.status == .displaced }
        try await first.type("echo two-$((6*7))\r")
        try await first.read(until: "two-42")
        await first.closeShell()
    }
}

/// The number a shell writes to `file`.
private func number(in file: URL) async throws -> pid_t {
    var number: pid_t?
    try await waitFor("The shell must write its number.") {
        number = (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .newlines)) }
        return number != nil
    }
    return number!
}

/// The screen takes each grid where the server answers, so through a run of them it equals a fresh client's replay. The
/// program ignores SIGWINCH and paints when asked, as many simple ones do.
@Test func aResizedScreenEqualsAFreshReplay() async throws {
    let painter = """
        paint() {
            row=1
            while [ $row -le $rows ]; do
                printf '\\033[%d;1H%d of %dx%d, frame %d\\033[K' $row $row $columns $rows $frame
                row=$((row + 1))
            done
        }
        rows=24 columns=80 frame=0
        printf '\\033[?1049h'
        # Each line after that names the grid to paint at, which the PTY takes once it rests.
        while
            until [ "$(stty size)" = "$rows $columns" ]; do sleep 0.01; done
            printf %s "$(paint)"
            read rows columns
        do frame=$((frame + 1)); done
        """
    try await ServerProcess.run { server in
        try painter.write(to: server.work.appending(path: "painter"), atomically: true, encoding: .utf8)
        let id = UUID().uuidString
        var live = await ClientActor(url: server.url(), id: id)
        try await live.open()
        try await live.type("stty -echo; exec sh painter\r")
        try await live.read { $0.lines.last == "24 of 80x24, frame 0" }
        // The second step resizes twice before the first answer.
        let steps: [[Terminal.Size]] = [[.init(columns: 40, rows: 12)],
                                        [.init(columns: 60, rows: 30), .init(columns: 100, rows: 20)],
                                        [.init(columns: 80, rows: 10)]]
        for (step, grids) in steps.enumerated() {
            let painted = await live.terminal.size, last = grids.last!
            try await live.type("\(painted.rows) \(painted.columns)\r")
            // The program paints at the grid it has before it hears the next.
            try await Task.sleep(for: .milliseconds(300))
            for grid in grids { try await live.sendResize(to: grid) }
            let frame = " of \(painted.columns)x\(painted.rows), frame \(step + 1)"
            let screen = try await live.read { terminal in terminal.size == last && terminal.lines.contains { $0.hasSuffix(frame) } }
            await live.detach()
            live = await ClientActor(url: server.url(), id: id)
            try await live.sendResize(to: last)
            try await live.open()
            #expect(await live.snapshot().lines == screen.lines)
        }
        await live.closeShell()
    }
}

/// A client with no ID has a shell that ends with its socket. Closing that client then opens nothing.
@Test func aShellWithNoIDEndsWithItsSocket() async throws {
    try await ServerProcess.run { server in
        let client = await server.client(id: nil)
        try await client.actor.open()
        try await client.actor.type("echo $$ > pid\r")
        let shell = try await number(in: server.work.appending(path: "pid"))
        #expect(kill(shell, 0) == 0)
        await client.actor.detach()
        try await waitFor("The shell must end with its socket.") { kill(shell, 0) != 0 }
        let attempts = await client.actor.socketAttempts
        await client.close()
        #expect(await client.actor.status == .closed)
        #expect(await client.actor.socketAttempts == attempts)
    }
}

/// A server keeps every shell it allows open at once. It turns the next client away, which says so and connects once a
/// shell closes.
@Test func aFullServerTakesAClientOnceAShellCloses() async throws {
    try await ServerProcess.run("--limit", "40") { server in
        var clients: [TerminalClient] = []
        for _ in 1...40 {
            clients.append(await server.client())
            try await clients.last!.actor.open()
        }
        let next = await server.client()
        await next.actor.attach()
        try await waitFor("The client must hear that the server is full.") { await next.status == .full }
        await clients[0].close()
        try await waitFor("The client must connect once there's room.") { await next.status == .connected }
    }
}

/// A shell starts in the folder its URL names, at the path it names, here through a link. One whose folder is missing
/// starts in the server's.
@Test func aShellStartsInTheFolderItsURLNames() async throws {
    try await ServerProcess.run { server in
        let folder = server.folder.appending(path: "start here"), link = server.folder.appending(path: "linked here")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        for (named, started) in [(link, link), (server.folder.appending(path: "missing"), server.work)] {
            let client = await server.client(["directory": named.path])
            try await client.actor.open()
            // The shell echoes the command as typed, so only its output reads 42.
            try await client.actor.type("printf %s \"$PWD\" > started; echo wrote-$((6*7))\r")
            try await client.actor.read(until: "wrote-42")
            #expect(try String(contentsOf: started.appending(path: "started"), encoding: .utf8) == started.path)
            await client.close()
        }
    }
}

/// A shell starts the program its URL names, and the server's own when that's a folder or isn't there.
@Test func aShellStartsTheProgramItsURLNames() async throws {
    try await ServerProcess.run { server in
        let missing = server.folder.appending(path: "missing").path
        for (named, started) in [("/bin/bash", "/bin/bash"), (server.folder.path, "/bin/sh"), (missing, "/bin/sh")] {
            let client = await server.client(["shell": named])
            try await client.actor.open()
            try await client.actor.type("echo started-$0\r")
            try await client.actor.read(until: "started-\(started)")
            // Of the two, only bash gets the script that reports its folder.
            #expect(await client.workingDirectory?.path == (started == "/bin/bash" ? server.work.path : nil))
            await client.close()
        }
    }
}

/// A shell closes its client however it ends, whether it exits with a failure or a signal ends it.
@Test(arguments: ["exit 3", "kill -9 $$"])
func aShellClosesItsClientHoweverItEnds(command: String) async throws {
    try await ServerProcess.run { server in
        let client = await server.client()
        try await client.actor.open()
        try await client.actor.type(command + "\r")
        try await waitFor("The app must hear that the client closed.") { await client.status == .closed }
    }
}

/// A shell's supervisor exits normally once a signal ends its shell. macOS would report the app as crashed if it ended by
/// the signal too. `script` gives it a PTY and ends with its status.
@Test func aSupervisorExitsNormallyOnceASignalEndsItsShell() async throws {
    let process = Process(), input = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/script")
    process.arguments = ["-q", "/dev/null", ServerProcess.executable.path, "--pty-child", "/bin/sh", "sh"]
    (process.standardInput, process.standardOutput) = (input, FileHandle.nullDevice)
    try process.run()
    try input.fileHandleForWriting.write(contentsOf: Data("kill -9 $$\n".utf8))
    try await waitFor("The supervisor must end with its shell.") { !process.isRunning }
    #expect(process.terminationStatus == 0)
}

/// A server that crashes cleans up idle, busy and SIGHUP-ignoring shells without touching another process.
@Test(arguments: ["idle", "busy", "ignoring"])
func aCrashedServerCleansUpOnlyItsShells(scenario: String) async throws {
    try await ServerProcess.run { server in
        let client = await server.client()
        try await client.actor.open()
        try await client.actor.type("echo $$ $PPID > thrush-pids\r")
        var fields: [pid_t] = []
        try await waitFor("The shell must report its supervisor.") {
            if let text = try? String(contentsOf: server.work.appending(path: "thrush-pids"), encoding: .utf8) {
                fields = text.split { $0.isWhitespace }.compactMap { pid_t($0) }
            }
            return fields.count == 2
        }
        let shell = fields[0], supervisor = fields[1]
        try #require(supervisor > 1 && shell > 1 && getsid(shell) == supervisor)
        var jobs = [shell, supervisor]
        defer {
            for pid in jobs.reversed() where getsid(pid) == supervisor { kill(pid, SIGKILL) }
        }

        if scenario != "idle" {
            let trap = scenario == "ignoring" ? "trap '' HUP; " : ""
            try await client.actor.type(trap + "/bin/sh -c 'echo $$ > foreground; exec sleep 300'\r")
            try await waitFor("The foreground command must start.") {
                guard let text = try? String(contentsOf: server.work.appending(path: "foreground"), encoding: .utf8),
                      let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                      pid > 1, getsid(pid) == supervisor else { return false }
                jobs.append(pid)
                return true
            }
        }

        let collateral = Process()
        collateral.executableURL = URL(filePath: "/bin/sleep")
        collateral.arguments = ["300"]
        try collateral.run()
        defer {
            if collateral.isRunning { collateral.terminate() }
        }

        try #require(kill(server.process.processIdentifier, SIGKILL) == 0)
        try await waitFor("The supervisor, shell and foreground job must end after the server crashes.") {
            jobs.allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
        }
        #expect(kill(collateral.processIdentifier, 0) == 0)
    }
}
#endif
