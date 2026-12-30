import QuartzCore
import SwiftUI
import ThrushCore

/// A view that shows a terminal client. It keeps the client attached and its terminal current while hidden, and
/// draws nothing until it shows. Keep the client in a model that outlives the view's SwiftUI updates.
///
/// Like a SwiftUI background, the view's canvas extends under any bar, toolbar or safe area its frame meets,
/// while its grid stays inside the safe area. On iPhone the grid is the rows that fit above the keyboard, so a
/// full-screen program lays out its whole page there, and at a prompt the cursor's row rides just above the key row.
/// With the keyboard down, iPhone rows run on under the home indicator.
@MainActor public struct TerminalView: View {
    private let client: TerminalClient
    private let isActive: Bool
    private let theme: TerminalTheme?
    private let fontFamily: String?
    private let fontSize: CGFloat?
    private let cursorBlinks: Bool
    private let cursorShape: Terminal.CursorShape
    private let confirmPaste: (@MainActor (String) async -> Bool)?
    #if os(iOS)
    private let showsKeyRow: Bool
    #else
    private let optionAsMeta: OptionKeys
    private let menuItems: (@MainActor () -> [NSMenuItem])?
    #endif

    #if os(iOS)
    /// Creates a terminal view for a client, using the system appearance unless a theme is supplied.
    /// The view shows the client and the key row above the keyboard.
    ///
    /// - Parameters:
    ///   - client: The client whose output and input the view presents.
    ///   - isActive: Pass `false` while hiding a tab that remains in the view hierarchy. The view keeps its client
    ///     attached and draws nothing until it shows.
    ///   - theme: A theme override. The default follows the system appearance.
    ///   - fontFamily: The family of an installed monospaced font, such as `"Menlo"`. The default is the system's
    ///     monospaced font, which a family that isn't installed falls back to as well.
    ///   - fontSize: A size in points, from 6 through 96. The default is 13, following Dynamic Type up to the largest
    ///     standard size.
    ///   - cursorBlinks: Pass `false` to keep the cursor solid while the terminal takes typing. Either way, a block
    ///     cursor draws hollow while it doesn't, and the cursor holds steady when the program asks for a steady one
    ///     or the system's Prefer Non-Blinking Cursor setting is on.
    ///   - cursorShape: The cursor's shape until the program asks for its own, such as a bar while an editor inserts.
    ///     The default is a block. A program that asks for the default, as many do as they exit, gets this one back.
    ///   - confirmPaste: Asks before a paste or dropped text would press Return, because it holds a line break and the
    ///     program hasn't turned bracketed paste on, so each line runs as if typed. It gets the text and returns
    ///     whether to paste it. An answer that comes back after the view shows another client, or its shell is
    ///     replaced, is discarded. The default pastes everything straight away.
    ///   - showsKeyRow: Pass `false` to hide the key row of Esc, Ctrl, Tab and arrow keys above the software
    ///     keyboard. The row is shown by default.
    public init(_ client: TerminalClient, isActive: Bool = true, theme: TerminalTheme? = nil,
                fontFamily: String? = nil, fontSize: CGFloat? = nil, cursorBlinks: Bool = true,
                cursorShape: Terminal.CursorShape = .block,
                confirmPaste: (@MainActor (String) async -> Bool)? = nil, showsKeyRow: Bool = true) {
        self.client = client
        self.isActive = isActive
        self.theme = theme
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.cursorBlinks = cursorBlinks
        self.cursorShape = cursorShape
        self.confirmPaste = confirmPaste
        self.showsKeyRow = showsKeyRow
    }
    #else
    /// Creates a terminal view for a client, using the system appearance unless a theme is supplied.
    ///
    /// - Parameters:
    ///   - client: The client whose output and input the view presents.
    ///   - isActive: Pass `false` while hiding a tab that remains in the view hierarchy. The view keeps its client
    ///     attached and draws nothing until it shows.
    ///   - theme: A theme override. The default follows the system appearance.
    ///   - fontFamily: The family of an installed monospaced font, such as `"Menlo"`. The default is the system's
    ///     monospaced font, which a family that isn't installed falls back to as well.
    ///   - fontSize: A size in points, from 6 through 96. The default is 13.
    ///   - cursorBlinks: Pass `false` to keep the cursor solid while the terminal takes typing. Either way, a block
    ///     cursor draws hollow while it doesn't, and the cursor holds steady when the program asks for a steady one
    ///     or the system's Prefer Non-Blinking Cursor setting is on.
    ///   - cursorShape: The cursor's shape until the program asks for its own, such as a bar while an editor inserts.
    ///     The default is a block. A program that asks for the default, as many do as they exit, gets this one back.
    ///   - confirmPaste: Asks before a paste or dropped text would press Return, because it holds a line break and the
    ///     program hasn't turned bracketed paste on, so each line runs as if typed. It gets the text and returns
    ///     whether to paste it. An answer that comes back after the view shows another client, or its shell is
    ///     replaced, is discarded. The default pastes everything straight away.
    ///   - optionAsMeta: The Option keys that are Meta, so Option-B reaches the program as Escape and B rather than
    ///     typing ∫. The default is neither, so Option types é and ∂ as it does in any Mac app. Dead keys on a Meta
    ///     side are Meta too, and the other Option key keeps typing.
    ///   - menuItems: Items for the terminal's menu, which it adds after a separator below Select All, and offers to
    ///     VoiceOver as custom actions. The view asks each time, so a title can follow the app's state.
    public init(_ client: TerminalClient, isActive: Bool = true, theme: TerminalTheme? = nil,
                fontFamily: String? = nil, fontSize: CGFloat? = nil, cursorBlinks: Bool = true,
                cursorShape: Terminal.CursorShape = .block,
                confirmPaste: (@MainActor (String) async -> Bool)? = nil, optionAsMeta: OptionKeys = [],
                menuItems: (@MainActor () -> [NSMenuItem])? = nil) {
        self.client = client
        self.isActive = isActive
        self.theme = theme
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.cursorBlinks = cursorBlinks
        self.cursorShape = cursorShape
        self.confirmPaste = confirmPaste
        self.optionAsMeta = optionAsMeta
        self.menuItems = menuItems
    }

    /// The Option keys on a Mac keyboard, left and right.
    public struct OptionKeys: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// The Option key left of the space bar.
        public static let left = Self(rawValue: 1)
        /// The Option key right of the space bar.
        public static let right = Self(rawValue: 2)
        /// Both Option keys.
        public static let both: Self = [.left, .right]
    }
    #endif

    /// How the end-to-end tests, benchmarks and other tests reach inside each terminal view in an app they don't own,
    /// set with `.environment(\.terminalProbe, probe)` above it.
    package struct Probe {
        package enum Change {
            /// The client connected, and the view shows its shell.
            case ready
            /// The program wrote.
            case output
        }

        /// A native view to present instead of a new one, so a check can drive it directly.
        package var metalView: TerminalMetalView?
        /// Overrides whether the window shows the view. `true` shows it when the window can't be seen, as on a
        /// headless runner, and `false` hides it as a hidden tab would.
        package var isVisible: Bool?
        /// Overrides whether the app is in the foreground. `false` lets the client go, as an iPhone app in the
        /// background does, so a check can detach and resume a view on either platform.
        package var isInForeground: Bool?
        /// Called on the main actor for each change.
        package var observe: ((Change) -> Void)?
        /// Runs before the view first attaches each client, so a check can trace its first attachment.
        package var prepare: (@MainActor (TerminalClient) async -> Void)?

        package init(metalView: TerminalMetalView? = nil, isVisible: Bool? = nil, isInForeground: Bool? = nil,
                     observe: ((Change) -> Void)? = nil, prepare: (@MainActor (TerminalClient) async -> Void)? = nil) {
            self.metalView = metalView
            self.isVisible = isVisible
            self.isInForeground = isInForeground
            self.observe = observe
            self.prepare = prepare
        }
    }

    // SwiftUI may retain a tab or navigation destination's native view while it is offscreen. The coordinator keeps the
    // client attached until SwiftUI removes the view, and combines appearance callbacks with actual window and scene
    // visibility to decide whether it shows.
    @StateObject private var coordinator = Coordinator()

    /// The terminal surface for this client.
    public var body: some View {
        Representable(view: self, coordinator: coordinator)
            // The canvas insets the grid itself, from the native safe area.
            .ignoresSafeArea()
            .onAppear { coordinator.setAppeared(true) }
            .onDisappear { coordinator.setAppeared(false) }
            #if os(iOS)
            .toolbarColorScheme(coordinator.barScheme, for: .navigationBar)
            .toolbarColorScheme(coordinator.statusBarScheme, for: .statusBar)
            #endif
    }

    fileprivate func makeCanvas(_ coordinator: Coordinator, probe: Probe) -> CanvasView {
        let canvas = CanvasView(metalView: probe.metalView ?? TerminalMetalView(frame: .zero))
        coordinator.bind(canvas)
        return canvas
    }

    @MainActor fileprivate final class Coordinator: ObservableObject {
        /// The client's states as a person sees them. Every way the client waits for a shell is connecting.
        private enum Phase {
            case idle, connecting, connected, displaced
            /// The shell ended, and its last frame is on its way to the screen.
            case closing
            case closed
        }
        private weak var canvas: CanvasView?
        private var metalView: TerminalMetalView? { canvas?.metalView }
        #if os(iOS)
        /// A navigation bar over the view takes the scheme of the background it draws, so its title stays readable.
        @Published private(set) var barScheme: ColorScheme?
        /// The status bar takes the scheme while the view runs beneath it, so the clock stays readable.
        @Published private(set) var statusBarScheme: ColorScheme?
        #endif
        private var view: TerminalView?
        private var probe = Probe()
        /// The view's mailbox from its client, from when it first shows the client until SwiftUI removes it, and on
        /// iPhone while the app is in the foreground. The client keeps reading output, shown or not. Work begun with an
        /// earlier mailbox stops.
        private var output: OutputMailbox?
        /// How many of the program's writes the view has heard of through its mailbox.
        private var writes: UInt64 = 0
        /// The shell whose screen the view last showed, as the terminal counts them.
        private var shell: UInt64?
        /// Whether a person sees the view. A hidden view takes no input and reports no focus.
        private var shown = false
        private var reportedFocus = false
        private var appeared = false
        /// Whether the view draws. A window that's covered still shows its view, but nobody sees it draw.
        private var visible = false
        private var actions: Task<Void, Never>?
        private var spinnerDelay: Task<Void, Never>?
        private var announcedReconnect = false
        private var phase = Phase.idle {
            didSet {
                guard phase != oldValue else { return }
                if phase != .connecting { announcedReconnect = false }
                updateInput()
                updateSpinner()
            }
        }
        /// Whether the view was handed a screen. While connecting, it says "Reconnecting".
        private var hasScreen = false {
            didSet { if hasScreen != oldValue, phase == .connecting { updateSpinner() } }
        }
        private var size: Terminal.Size?

        fileprivate func bind(_ canvas: CanvasView) {
            self.canvas = canvas
            // The view draws once it shows.
            canvas.metalView.setVisible(false)
            canvas.onVisibility = { [weak self] in self?.updateActivity() }
            #if os(iOS)
            canvas.onBarSchemeChange = { [weak self] in
                // Layout reports the scheme, and SwiftUI can't observe a change during its own update.
                // UIKit holds a status bar request made during a commit until the next one, so the hop
                // lays SwiftUI out with the new scheme and asks for the style again.
                Task { @MainActor in
                    guard let self, let canvas = self.canvas else { return }
                    self.barScheme = canvas.barScheme
                    self.statusBarScheme = canvas.statusBarScheme
                    canvas.window?.layoutIfNeeded()
                    (canvas.next as? UIViewController)?.setNeedsStatusBarAppearanceUpdate()
                }
            }
            #endif
            canvas.metalView.onGridSizeChange = { [weak self] in self?.resize($0) }
            canvas.metalView.onThemeChange = { [weak self] theme in
                self?.perform { client in await client.actor.setPalette(theme.palette, cursor: theme.cursor) }
            }
            canvas.metalView.onMetricsChange = { [weak self] metrics in
                self?.perform { client in await client.actor.setCellPixels(metrics.cellPixels) }
            }
            canvas.metalView.beforeOutputDraw = { [weak self] in self?.presentOutput() }
            canvas.metalView.onInput = { [weak self] in self?.input($0) }
            canvas.metalView.onReclaim = { [weak self] in self?.reclaim() }
            canvas.metalView.onInputFocusChange = { [weak self] in self?.updateFocus() }
        }

        /// Takes the view's latest settings. `fades` says the transaction animates, so a change of the theme's
        /// background opacity fades.
        fileprivate func apply(_ next: TerminalView, probe: Probe, fades: Bool) {
            let clientChanged = view?.client !== next.client
            self.probe = probe
            if clientChanged {
                stop()
                phase = .idle
                hasScreen = false
                shell = nil
                metalView?.reset()
                if let prepare = probe.prepare { enqueue { await prepare(next.client) } }
            }
            view = next
            guard let canvas, let metalView else { return }
            if metalView.theme != next.theme { canvas.changeTheme(fading: fades) { metalView.theme = next.theme } }
            if metalView.fontFamily != next.fontFamily { metalView.fontFamily = next.fontFamily }
            if metalView.fontSize != next.fontSize { metalView.fontSize = next.fontSize }
            metalView.cursorBlinks = next.cursorBlinks
            metalView.cursorShape = next.cursorShape
            #if os(iOS)
            metalView.showsKeyRow = next.showsKeyRow
            #else
            metalView.optionAsMeta = next.optionAsMeta
            metalView.menuItems = next.menuItems
            #endif
            updateActivity()
        }

        fileprivate func setAppeared(_ value: Bool) {
            appeared = value
            updateActivity()
        }

        private func updateActivity() {
            guard let view, let canvas else { return }
            guard probe.isInForeground ?? canvas.isInForeground else { return stop() }
            let starting = output == nil
            if starting { take(view.client) }
            let wasShown = shown
            shown = appeared && view.isActive && (probe.isVisible ?? canvas.isShown)
            #if os(macOS)
            // Ends before the view draws as it shows, so it draws at the canvas's size.
            canvas.holdsTerminalSize = !shown
            #endif
            let visible = shown && (probe.isVisible ?? canvas.isVisible)
            if self.visible != visible { setVisible(visible) }
            if shown != wasShown {
                if !shown {
                    metalView?.cancelPendingInput()
                    metalView?.releaseSurfaces()
                }
                updateInput()
            }
            // The client records focus before it opens, so its first DECSET 1004 reply is current.
            updateFocus()
            if starting || shown && !wasShown, let measured = metalView?.gridSize { resize(measured) }
            #if os(macOS)
            // A window shows a few frames before AppKit reports it uncovered, and the view draws as it shows rather
            // than leave the window blank until then. That frame shows the newest screen, with any output the view held
            // while its window was ordered out, and it draws nothing more until AppKit reports it.
            if shown, !visible, probe.isVisible == nil, canvas.isInUnreportedKeyWindow {
                presentOutput()
                metalView?.drawFirstFrame()
            }
            #endif
        }

        /// Takes the client for this view, from any other that has it.
        private func take(_ client: TerminalClient) {
            let earlier = client.output
            earlier?.retire()
            let mailbox = OutputMailbox { [weak self] in self?.clientChanged() }
            (output, client.output) = (mailbox, mailbox)
            writes = 0
            // A view that takes a client another view let go of, as a tab moved to another window does, draws that
            // view's newest screen as it shows, rather than nothing until the client answers.
            if !hasScreen, let terminal = earlier?.newest?.terminal, terminal.replays > 0 { display(terminal) }
            // A view that attaches again holds keys until its client answers, as it does while it reconnects, so keys
            // typed as the app returns arrive. A key in a displaced view takes the shell back, and a closed shell
            // takes no keys.
            if hasScreen, phase == .idle || phase == .connected { phase = .connecting }
        }

        private func setVisible(_ visible: Bool) {
            self.visible = visible
            if visible {
                // The first frame shows the newest screen, with any output the view held while hidden.
                presentOutput(notification: true)
                view?.client.hasUnseenOutput = false
            }
            metalView?.setVisible(visible)
            updateSpinner()
        }

        /// Programs that set mode 1004 hear whether keystrokes reach this view, and its cursor shows it.
        private func updateFocus() {
            let focused = shown && canvas?.hasKeyboardFocus == true
            metalView?.drawsFocused = focused
            guard focused != reportedFocus, let client = view?.client else { return }
            reportedFocus = focused
            // A detached or reconnecting shell hears the current focus from its replay instead.
            enqueue { await client.actor.setFocused(focused) }
        }

        fileprivate func dismantle(_ surface: AnyObject) {
            guard canvas === surface else { return }
            stop()
            metalView?.beforeOutputDraw = nil
            metalView?.onInput = nil
            metalView?.onThemeChange = nil
            metalView?.onGridSizeChange = nil
            view = nil
            canvas = nil
        }

        private func stop() {
            guard let mailbox = output, let client = view?.client else { return }
            output = nil
            size = nil
            shown = false
            updateFocus()
            visible = false
            updateSpinner()
            updateInput()
            metalView?.cancelPendingInput()
            metalView?.finishFinalFrame()
            metalView?.setVisible(false)
            // The detach follows any attach still on its way, even after SwiftUI removes the view.
            enqueue {
                await client.actor.detach(mailbox)
                if client.output === mailbox { client.output = nil }
            }
        }

        /// Keep native actions ordered across actor hops and SwiftUI visibility changes.
        private func enqueue(_ body: @escaping @MainActor () async -> Void) {
            let previous = actions
            actions = Task {
                await previous?.value
                await body()
            }
        }

        private func perform(_ operation: @escaping @MainActor (TerminalClient) async throws -> Void) {
            guard let client = view?.client, let mailbox = output else { return }
            enqueue { [weak self] in
                guard self?.output === mailbox else { return }
                // The view hears of a shell that's out of reach as its client's status.
                try? await operation(client)
            }
        }

        private func resize(_ measured: Terminal.Size) {
            // A hidden view attaches at its first grid and holds later ones until it shows, so a window's live resize
            // reflows only the terminals a person sees.
            guard let output, measured != size, shown || size == nil else { return }
            size = measured
            perform { [weak self] client in
                // One layout can pass through several grids, as when a window toolbar's safe area settles after
                // the window resizes. The shell hears only the grid it settles on.
                guard let self, size == measured, let metalView else { return }
                // The new grid arrives as output, so a screen from before it can't draw after it.
                try await client.actor.sendResize(to: measured)
                // A client rests until a view attaches it, and again if its server breaks the protocol.
                guard self.output === output, (output.newest?.status ?? .idle) == .idle else { return }
                let theme = metalView.resolvedTheme
                await client.actor.attach(output, palette: theme.palette, cursor: theme.cursor,
                                          cellPixels: metalView.metrics?.cellPixels)
            }
        }

        private func input(_ input: Terminal.Input) {
            guard case .paste(let text) = input, let confirmPaste = view?.confirmPaste,
                  view?.client.pastePressesReturn(text) == true else { return send(input) }
            let mailbox = output, shell = shell
            Task { [weak self] in
                guard await confirmPaste(text), let self, output === mailbox, self.shell == shell else { return }
                send(input)
            }
        }

        private func send(_ input: Terminal.Input) {
            guard metalView?.acceptsTerminalInput == true else { return }
            if phase == .displaced { reclaim() }
            // A queued keystroke belongs to the shell that was on screen when it was typed.
            let shell = shell
            perform { client in try await client.actor.send(input, forShell: shell) }
        }

        private func reclaim() {
            phase = .connecting
            perform { client in await client.actor.attach(reclaim: true) }
        }

        /// The client changed since the view last took an update. A hidden view leaves the program's output in the
        /// mailbox, which wakes it for no more until the view takes the newest as it shows, so a streaming hidden terminal
        /// costs the main actor nothing. The view lets go of its own copies meanwhile, so the program's writes don't keep
        /// old rows alive.
        private func clientChanged() {
            guard let update = output?.newest else { return }
            if noteWrites(update), !visible { metalView?.releaseTerminal() } else { presentOutput(notification: true) }
        }

        /// Shows the client as it is now, unless the view does.
        private func presentOutput(notification: Bool = false) {
            guard let update = output?.take(notification: notification) else { return }
            noteWrites(update)
            let isNewShell = shell != nil && shell != update.terminal.newShells
            shell = update.terminal.newShells
            if isNewShell {
                metalView?.cancelPendingInput()
                if shown { metalView?.announce("New shell") }
            }
            if update.status == .closed { return finishClose(update.terminal) }
            // The client's terminal is blank until a shell has drawn in it.
            if update.terminal.replays > 0 { display(update.terminal) }
            let isReady = phase != .connected && update.status == .connected
            phase = switch update.status {
            case .idle: .idle
            case .connected: .connected
            case .displaced: .displaced
            case .connecting, .resuming, .waiting, .closing, .closed: .connecting
            }
            if isReady { probe.observe?(.ready) }
        }

        private func display(_ terminal: Terminal) {
            metalView?.display(terminal)
            hasScreen = true
        }

        /// Whether the program wrote since the view last heard, which a hidden view marks unseen.
        @discardableResult private func noteWrites(_ update: TerminalClient.Update) -> Bool {
            guard update.writes != writes else { return false }
            writes = update.writes
            probe.observe?(.output)
            if !visible { view?.client.hasUnseenOutput = true }
            return true
        }

        private func finishClose(_ final: Terminal) {
            guard phase != .closed else { return }
            let announces = phase != .idle && phase != .closing, mailbox = output
            phase = .closing
            Task {
                // Present the final bytes, including synchronized output, before the keyboard goes down.
                await metalView?.presentFinal(final)
                guard output === mailbox else { return }
                phase = .closed
                hasScreen = true
                metalView?.dismissKeyboard()
                if announces, shown { metalView?.announce("Shell closed") }
            }
        }

        /// A shown view takes keys while its shell is live. Until its client answers and while it waits for a shell,
        /// a new one included, it holds them, so keys typed into a new terminal reach its shell. A key in a displaced
        /// view takes the shell back.
        private func updateInput() {
            let availability: TerminalMetalView.InputAvailability = switch phase {
            case .connected: .live
            case .idle, .connecting: .holdingKeys
            case .displaced: .displaced
            case .closing, .closed: .blocked
            }
            metalView?.inputAvailability = shown ? availability : .blocked
        }

        private func updateSpinner() {
            spinnerDelay?.cancel()
            spinnerDelay = nil
            guard visible, phase == .connecting else {
                metalView?.setWaiting(nil)
                return
            }
            // Most attachments finish before an indicator or announcement would be useful.
            spinnerDelay = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                // A transition can cancel the wait after the sleep ends but before this resumes.
                guard !Task.isCancelled, let self else { return }
                metalView?.setWaiting(hasScreen ? "Reconnecting" : "Connecting")
                if hasScreen, !announcedReconnect {
                    announcedReconnect = true
                    metalView?.announce("Reconnecting")
                }
            }
        }
    }
}

// A plain key rather than @Entry, since Command Line Tools have no SwiftUI macros.
private struct TerminalProbeKey: EnvironmentKey {
    static var defaultValue: TerminalView.Probe { .init() }
}

extension EnvironmentValues {
    package var terminalProbe: TerminalView.Probe {
        get { self[TerminalProbeKey.self] }
        set { self[TerminalProbeKey.self] = newValue }
    }
}

extension TerminalView {
    @MainActor fileprivate struct Representable {
        let view: TerminalView
        let coordinator: Coordinator
        func makeCoordinator() -> Coordinator { coordinator }

        /// Links open through the environment's action, so an app can send them to its own browser.
        func update(_ canvas: PlatformView, _ environment: EnvironmentValues, fades: Bool) {
            coordinator.apply(view, probe: environment.terminalProbe, fades: fades)
            let openURL = environment.openURL
            (canvas as? CanvasView)?.metalView.openURL = { openURL($0) }
        }

        /// A terminal takes whatever size it's offered, and the grid is whatever fits. So SwiftUI never measures the
        /// canvas's views, and nothing in them can make a terminal wider than its split.
        func size(_ proposal: ProposedViewSize) -> CGSize { proposal.replacingUnspecifiedDimensions(by: .zero) }
    }
}

#if os(macOS)
extension TerminalView.Representable: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { view.makeCanvas(coordinator, probe: context.environment.terminalProbe) }
    func updateNSView(_ canvas: NSView, context: Context) {
        update(canvas, context.environment, fades: context.transaction.animation != nil)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? { size(proposal) }
    static func dismantleNSView(_ canvas: NSView, coordinator: TerminalView.Coordinator) { coordinator.dismantle(canvas) }
}
#else
extension TerminalView.Representable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PhoneCanvasController {
        PhoneCanvasController(view.makeCanvas(coordinator, probe: context.environment.terminalProbe))
    }
    func updateUIViewController(_ controller: PhoneCanvasController, context: Context) {
        update(controller.view, context.environment, fades: context.transaction.animation != nil)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: PhoneCanvasController,
                      context: Context) -> CGSize? {
        size(proposal)
    }
    static func dismantleUIViewController(_ controller: PhoneCanvasController, coordinator: TerminalView.Coordinator) {
        coordinator.dismantle(controller.view)
        controller.releaseHold()
    }
}
#endif
