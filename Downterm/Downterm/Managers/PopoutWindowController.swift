import AppKit
import SwiftUI
import SwiftTerm

/// Manages standalone pop-out terminal windows for detached tabs.
/// Each detached tab gets its own resizable window with the terminal view.
@MainActor
class PopoutWindowController: NSObject, NSWindowDelegate {

    static let shared = PopoutWindowController()

    /// Tracks open pop-out windows so they aren't released prematurely.
    private var windows: [UUID: NSWindow] = [:]
    private var sessions: [UUID: TerminalSession] = [:]

    private override init() {
        super.init()
    }

    /// Creates a new standalone window for the given terminal session.
    func popout(session: TerminalSession) {
        let windowID = session.id

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = session.title
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = .black
        win.delegate = self
        win.isReleasedWhenClosed = false

        // Embed the terminal view directly
        let tv = session.terminalView
        tv.removeFromSuperview()
        tv.frame = NSRect(origin: .zero, size: win.contentView!.bounds.size)
        tv.autoresizingMask = [.width, .height]
        win.contentView?.addSubview(tv)

        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        windows[windowID] = win
        sessions[windowID] = session

        // Update window title when the terminal title changes
        session.$title
            .receive(on: RunLoop.main)
            .sink { [weak win] title in win?.title = title }
            .store(in: &popoutCancellables)
    }

    private var popoutCancellables = Set<AnyCancellable>()

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow else { return }

        // Find which session this window belongs to and clean up
        if let entry = windows.first(where: { $0.value === closingWindow }) {
            sessions[entry.key]?.terminate()
            sessions.removeValue(forKey: entry.key)
            windows.removeValue(forKey: entry.key)
        }
    }
}

import Combine
