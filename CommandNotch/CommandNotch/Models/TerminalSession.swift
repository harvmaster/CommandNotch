import AppKit
import SwiftTerm
import Combine

/// Tracks whether the terminal viewport should follow live output or preserve
/// the user's current scrollback position.
final class TerminalScrollCoordinator {
    private let bottomThreshold: Double
    private var suppressScrollTracking = false

    private(set) var followsOutput = true
    private(set) var preservedScrollPosition: Double = 1

    init(bottomThreshold: Double = 0.999) {
        self.bottomThreshold = bottomThreshold
    }

    func terminalDidScroll(to position: Double, canScroll: Bool) {
        guard !suppressScrollTracking else { return }

        guard canScroll else {
            followsOutput = true
            preservedScrollPosition = 1
            return
        }

        let clampedPosition = min(max(position, 0), 1)
        if clampedPosition >= bottomThreshold {
            followsOutput = true
            preservedScrollPosition = 1
        } else {
            followsOutput = false
            preservedScrollPosition = clampedPosition
        }
    }

    func outputRestorePosition(canScroll: Bool) -> Double? {
        guard canScroll, !followsOutput else { return nil }
        return preservedScrollPosition
    }

    @discardableResult
    func userDidStartTyping() -> Bool {
        let shouldJumpToBottom = !followsOutput
        followsOutput = true
        preservedScrollPosition = 1
        return shouldJumpToBottom
    }

    func suppressTracking<T>(_ body: () -> T) -> T {
        suppressScrollTracking = true
        defer { suppressScrollTracking = false }
        return body()
    }
}

/// Wraps a single SwiftTerm TerminalView + LocalProcess pair.
@MainActor
class TerminalSession: NSObject, ObservableObject, LocalProcessDelegate, @preconcurrency TerminalViewDelegate {

    let id = UUID()
    let terminalView: TerminalView
    private var process: LocalProcess?
    private var keyEventMonitor: Any?
    private var scrollEventMonitor: Any?
    private let backgroundColor = NSColor.black
    private let configuredShellPath: String
    private var scrollbackLines: Int
    private let launchDirectory: String
    private let scrollCoordinator = TerminalScrollCoordinator()

    @Published var title: String = "shell"
    @Published var isRunning: Bool = true
    @Published var currentDirectory: String?

    init(
        fontSize: CGFloat,
        theme: TerminalTheme,
        shellPath: String,
        scrollbackLines: Int,
        initialDirectory: String? = nil,
        startImmediately: Bool = true
    ) {
        terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        configuredShellPath = shellPath
        self.scrollbackLines = max(0, scrollbackLines)
        launchDirectory = Self.resolveInitialDirectory(initialDirectory)
        currentDirectory = launchDirectory
        super.init()

        terminalView.terminalDelegate = self
        installOsc52ClipboardHandler()

        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        terminalView.font = font
        applyTheme(theme)
        updateScrollbackLines(self.scrollbackLines)
        installCommandArrowMonitor()
        installScrollWheelMonitor()

        if startImmediately {
            startShell()
        } else {
            isRunning = false
        }
    }

    deinit {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
        }
        if let scrollEventMonitor {
            NSEvent.removeMonitor(scrollEventMonitor)
        }
    }

    // MARK: - Shell management

    private func startShell() {
        let shellPath = resolveShell()
        let shellName = (shellPath as NSString).lastPathComponent
        let loginExecName = "-\(shellName)"

        let proc = LocalProcess(delegate: self)
        // Launch as a login shell so user startup files initialize PATH/tools.
        proc.startProcess(
            executable: shellPath,
            args: ["-l"],
            environment: nil,
            execName: loginExecName,
            currentDirectory: launchDirectory
        )
        process = proc
        title = shellName
    }

    private static func resolveInitialDirectory(_ directory: String?) -> String {
        normalizedDirectory(directory) ?? NSHomeDirectory()
    }

    private static func normalizedDirectory(_ directory: String?) -> String? {
        let trimmed = directory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return nil
        }

        if let url = URL(string: trimmed), url.isFileURL {
            return url.path(percentEncoded: false)
        }

        return (trimmed as NSString).expandingTildeInPath
    }

    private func resolveShell() -> String {
        let custom = configuredShellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty && FileManager.default.isExecutableFile(atPath: custom) {
            return custom
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    private func installOsc52ClipboardHandler() {
        let maxPayloadSize = 1_048_576 // 1 MB
        terminalView.getTerminal().registerOscHandler(code: 52) { [weak self] data in
            guard data.count >= 2,
                  data[data.startIndex] == UInt8(ascii: "c"),
                  data[data.startIndex + 1] == UInt8(ascii: ";") else { return }

            let base64 = Data(data[(data.startIndex + 2)...])
            guard let content = Data(base64Encoded: base64),
                  content.count <= maxPayloadSize,
                  let string = String(data: content, encoding: .utf8) else { return }

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(string, forType: .string)
        }
    }

    private func installCommandArrowMonitor() {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard let window = self.terminalView.window else { return event }
            guard event.window === window else { return event }
            guard window.firstResponder === self.terminalView else { return event }

            guard let sequence = TerminalCommandArrowBehavior.sequence(
                for: event.modifierFlags,
                keyCode: event.keyCode,
                applicationCursor: self.terminalView.getTerminal().applicationCursor
            ) else {
                return event
            }

            self.terminalView.send(data: sequence[...])
            return nil
        }
    }

    private func installScrollWheelMonitor() {
        scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            guard let window = self.terminalView.window else { return event }
            guard event.window === window else { return event }
            guard window.firstResponder === self.terminalView else { return event }

            let terminal = self.terminalView.getTerminal()
            guard TerminalScrollWheelRouter.shouldSendMouseWheel(
                allowMouseReporting: self.terminalView.allowMouseReporting,
                mouseMode: terminal.mouseMode,
                deltaY: event.deltaY
            ) else {
                return event
            }

            let localPoint = self.terminalView.convert(event.locationInWindow, from: nil)
            let dims = terminal.getDims()
            let hit = TerminalScrollWheelRouter.gridPosition(
                point: localPoint,
                bounds: self.terminalView.bounds,
                cols: dims.cols,
                rows: dims.rows
            )
            let button = event.deltaY > 0 ? 4 : 5
            let flags = terminal.encodeButton(
                button: button,
                release: false,
                shift: event.modifierFlags.contains(.shift),
                meta: event.modifierFlags.contains(.option),
                control: event.modifierFlags.contains(.control)
            )

            for _ in 0..<TerminalScrollWheelRouter.velocity(for: event.deltaY) {
                terminal.sendEvent(
                    buttonFlags: flags,
                    x: hit.x,
                    y: hit.y,
                    pixelX: hit.pixelX,
                    pixelY: hit.pixelY
                )
            }

            return nil
        }
    }

    func updateFontSize(_ size: CGFloat) {
        terminalView.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func applyTheme(_ theme: TerminalTheme) {
        // Keep the notch visually consistent while swapping the terminal's
        // default foreground color and ANSI palette for command output.
        terminalView.nativeBackgroundColor = backgroundColor
        terminalView.nativeForegroundColor = theme.foregroundColor
        terminalView.installColors(theme.ansiColors)
    }

    func updateScrollbackLines(_ scrollbackLines: Int) {
        let sanitizedScrollbackLines = max(0, scrollbackLines)
        self.scrollbackLines = sanitizedScrollbackLines
        terminalView.getTerminal().changeHistorySize(sanitizedScrollbackLines)
    }

    func terminate() {
        process?.terminate()
        process = nil
        isRunning = false
    }

    // MARK: - LocalProcessDelegate

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        Task { @MainActor in
            self.isRunning = false
            self.resetTerminalModes()
        }
    }

    private func resetTerminalModes() {
        let resetSequences: [[UInt8]] = [
            Array("\u{1b}[?9l".utf8),
            Array("\u{1b}[?1000l".utf8),
            Array("\u{1b}[?1002l".utf8),
            Array("\u{1b}[?1003l".utf8),
            Array("\u{1b}[?1006l".utf8),
            Array("\u{1b}[?1015l".utf8),
            Array("\u{1b}[?2004l".utf8),
            Array("\u{1b}[?1l".utf8),
            Array("\u{1b}[?1049l".utf8),
            Array("\u{1b}[?25h".utf8),
        ]

        for seq in resetSequences {
            terminalView.feed(byteArray: seq[...])
        }
    }

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        let data = slice
        Task { @MainActor in
            if let restorePosition = self.scrollCoordinator.outputRestorePosition(canScroll: self.terminalView.canScroll) {
                self.scrollCoordinator.suppressTracking {
                    self.terminalView.feed(byteArray: data)
                    self.terminalView.scroll(toPosition: restorePosition)
                }
            } else {
                self.terminalView.feed(byteArray: data)
            }
        }
    }

    nonisolated func getWindowSize() -> winsize {
        var ws = winsize()
        ws.ws_col = 80
        ws.ws_row = 24
        return ws
    }

    // MARK: - TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if scrollCoordinator.userDidStartTyping() {
            terminalView.scroll(toPosition: 1)
        }
        process?.send(data: data)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        self.title = title.isEmpty ? "shell" : title
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        guard let proc = process else { return }
        let fd = proc.childfd
        guard fd >= 0 else { return }

        var ws = winsize()
        ws.ws_col = UInt16(newCols)
        ws.ws_row = UInt16(newRows)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let normalizedDirectory = Self.normalizedDirectory(directory) else { return }
        currentDirectory = normalizedDirectory
    }

    func scrolled(source: TerminalView, position: Double) {
        scrollCoordinator.terminalDidScroll(to: position, canScroll: source.canScroll)
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(content, forType: .string)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String : String]) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    func bell(source: TerminalView) { NSSound.beep() }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
}
