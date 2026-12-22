import AppKit
import Combine
import ServiceManagement
import SwiftUI

/// A borderless panel so the surface is pure white and clicking it never takes focus from the meeting.
final class AdvisorWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let engine = AdvisorEngine()
    private var statusItem: NSStatusItem!
    private var panel: AdvisorWindow!
    private var subscriptions = Set<AnyCancellable>()
    private var hotKey: LookupHotKey?
    private var contentHeight: CGFloat = 60
    private var outsideClickMonitor: Any?
    /// The snapshot draws the panel off screen, so it must not be moved back under the icon.
    private var isSnapshot = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        let isInstalled = Bundle.main.bundleURL.path.hasPrefix(
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        )

        if isInstalled, NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count > 1 {
            NSApp.terminate(nil)
            return
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.toolTip = "助言さん"
        Publishers.CombineLatest(engine.$phase, engine.$hasUnread)
            .sink { [weak self] phase, unread in
                let state = AdvisorPolicy.menuBarState(isRunning: phase == .running, meetingEnded: phase == .finished, hasUnread: unread)
                let image = NSImage(named: state.imageName)
                image?.isTemplate = state.isTemplate
                self?.statusItem.button?.image = image
            }
            .store(in: &subscriptions)

        panel = makePanel()
        engine.start()
        hotKey = LookupHotKey { [weak self] in
            Task { @MainActor in self?.engine.requestNow() }
        }

        if isInstalled {
            try? SMAppService.mainApp.register()
        }

        #if DEBUG
        if arguments.contains("--fixture") { engine.loadFixture() }
        if let flag = arguments.firstIndex(of: "--menu-preview"), arguments.indices.contains(flag + 1) {
            engine.previewMenuBar(arguments[flag + 1])
        }
        if let flag = arguments.firstIndex(of: "--snapshot"), arguments.indices.contains(flag + 1) {
            let path = arguments[flag + 1]
            engine.checkTranscriber()
            isSnapshot = true
            panel.setFrameOrigin(NSPoint(x: -4000, y: 200))
            panel.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.writeSnapshot(to: path)
                NSApp.terminate(nil)
            }
            return
        }
        #endif
        if arguments.contains("--open") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.showPanel() }
        }
    }

    private func makePanel() -> AdvisorWindow {
        let panel = AdvisorWindow(
            contentRect: NSRect(x: 0, y: 0, width: AdvisorPanel.width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.sharingType = .readOnly

        let host = NSHostingView(rootView: AdvisorPanel(
            engine: engine,
            onQuit: { NSApp.terminate(nil) },
            onHeightChange: { [weak self] height in self?.contentHeight = height; self?.reposition() },
            expandsAllCards: ProcessInfo.processInfo.arguments.contains("--expand-all")
        ))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }

    #if DEBUG
    private func writeSnapshot(to path: String) {
        guard let host = panel.contentView else { return }
        host.setFrameSize(NSSize(width: AdvisorPanel.width, height: contentHeight))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
    #endif

    @objc private func togglePanel() {
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        engine.panelOpened()
        panel.orderFrontRegardless()
        reposition()
        // A global monitor only sees clicks that go to other apps, so the icon and the panel itself are left to their own handlers.
        outsideClickMonitor = outsideClickMonitor ?? NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in self?.closeAfterOutsideClick() }
        }
    }

    private func hidePanel() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        panel.orderOut(nil)
        engine.panelClosed()
    }

    /// A click elsewhere closes the panel, except the clicks of a screenshot: those must not close what is being photographed.
    private func closeAfterOutsideClick() {
        guard panel.isVisible else { return }
        guard !Self.isCapturingScreen() else { return }
        hidePanel()
    }

    /// ⌘⇧4 runs the `screencapture` command and ⌘⇧5 the screenshot app; either one means a capture is under way.
    private static func isCapturingScreen() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: AdvisorPolicy.screenshotBundleID).isEmpty {
            return true
        }
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var name = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(max(count, 0)) where proc_name(pid, &name, UInt32(name.count)) > 0 {
            if String(cString: name) == AdvisorPolicy.screenshotCommand { return true }
        }
        return false
    }

    /// Keeps the top edge under the menu bar icon while the content grows or shrinks.
    private func reposition() {
        // A display left of the main one has negative x, so the position cannot tell the snapshot apart.
        guard panel?.isVisible == true, !isSnapshot,
              let button = statusItem?.button, let window = button.window, let screen = window.screen else { return }
        let anchor = window.convertToScreen(button.frame)
        let size = NSSize(width: AdvisorPanel.width, height: contentHeight)
        let x = min(max(anchor.midX - size.width / 2, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - size.width - 8)
        panel.setFrame(NSRect(x: x, y: anchor.minY - 6 - size.height, width: size.width, height: size.height), display: true)
    }
}

@main
enum LiveAdvisorMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
