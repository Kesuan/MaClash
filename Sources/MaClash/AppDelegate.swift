import AppKit
import SwiftUI
import Combine
import CoreSupervisor
import AppCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var preferencesWindow: NSWindow?
    private var snapshotWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var signalSource: DispatchSourceSignal?
    private let showWindowOnLaunch: Bool

    init(showWindowOnLaunch: Bool = false) {
        self.showWindowOnLaunch = showWindowOnLaunch
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel()
        setupStatusItem()
        setupPopover()

        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        signalSource = source

        let triggers: [AnyPublisher<Void, Never>] = [
            model.$phase.map { _ in () }.eraseToAnyPublisher(),
            model.$systemProxyEnabled.map { _ in () }.eraseToAnyPublisher(),
            model.$tunnelEnabled.map { _ in () }.eraseToAnyPublisher(),
            model.$mode.map { _ in () }.eraseToAnyPublisher(),
            model.$isConnectionBusy.map { _ in () }.eraseToAnyPublisher(),
            model.$isTunnelBusy.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(triggers)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)

        updateStatusItem()

        if let snapshotPath = ProcessInfo.processInfo.environment["MACLASH_SNAPSHOT_PATH"], !snapshotPath.isEmpty {
            let surface = ProcessInfo.processInfo.environment["MACLASH_SNAPSHOT_SURFACE"] ?? "popover"
            renderSnapshotWindow(surface: surface, to: snapshotPath)
            return
        }

        if showWindowOnLaunch || model.profiles.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.showPopover()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Menu Bar Status Item & Popover

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusItemClick)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func setupPopover() {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 360, height: 520)
        let root = PopoverView(
            model: model,
            onOpenPreferences: { [weak self] in self?.openPreferencesWindow() },
            onQuit: { NSApp.terminate(nil) }
        )
        popover.contentViewController = NSHostingController(rootView: root)
        self.popover = popover
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let image: NSImage?
        switch model.displayPhase {
        case .connected:
            image = model.tunnelEnabled
                ? NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "MaClash")
                : Self.connectedLogo
        case .starting, .stopping:
            image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "MaClash")
        case .failed:
            image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "MaClash")
        case .idle:
            image = Self.menuLogo
        }
        // Let the menu bar adapt every template to its background, including while highlighted.
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageOnly
        button.toolTip = "MaClash · \(model.statusTitle)"
        button.setAccessibilityLabel("MaClash，\(model.statusTitle)")
    }

    private static let menuLogo: NSImage? = {
        guard let url = Bundle.main.url(forResource: "MenuLogo", withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            return NSImage(systemSymbolName: "network", accessibilityDescription: "MaClash")
        }
        image.size = NSSize(width: 18, height: 18)
        image.accessibilityDescription = "MaClash"
        return image
    }()

    private static let connectedLogo: NSImage? = {
        guard let logo = menuLogo else { return nil }
        let image = NSImage(size: NSSize(width: 24, height: 18), flipped: false) { _ in
            logo.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: 19, y: 6.5, width: 5, height: 5)).fill()
            return true
        }
        image.accessibilityDescription = "MaClash"
        return image
    }()

    @objc private func handleStatusItemClick() {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showQuickContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        model.refreshTunnelStatus()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showQuickContextMenu() {
        if popover.isShown { popover.performClose(nil) }
        let menu = NSMenu()
        let toggleItem = NSMenuItem(
            title: model.isMasterOn ? "断开 MaClash" : "开启 MaClash",
            action: #selector(toggleMasterFromMenu),
            keyEquivalent: ""
        )
        toggleItem.isEnabled = !model.profiles.isEmpty && !model.isConnectionBusy
        menu.addItem(toggleItem)
        menu.addItem(NSMenuItem(title: "复制终端代理命令", action: #selector(copyProxyCommand), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "规则与设置…", action: #selector(openPreferencesFromMenu), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "退出 MaClash", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: - Compact Preferences & Rules Window

    private func openPreferencesWindow() {
        if popover.isShown { popover.performClose(nil) }
        model.refreshTunnelStatus()
        if preferencesWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 500),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "规则与设置"
            win.minSize = NSSize(width: 540, height: 460)
            win.isReleasedWhenClosed = false
            win.setFrameAutosaveName("MaClashPreferencesWindow")
            win.contentView = NSHostingView(rootView: PreferencesView(model: model))
            if !win.setFrameUsingName("MaClashPreferencesWindow") {
                win.center()
            }
            preferencesWindow = win
        }
        preferencesWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleMasterFromMenu() {
        model.toggleMaster()
    }

    @objc private func copyProxyCommand() {
        model.copyProxyShellCommand()
    }

    @objc private func openPreferencesFromMenu() {
        openPreferencesWindow()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Dev Visual Snapshot Helper

    private func renderSnapshotWindow(surface: String, to path: String) {
        let size: NSSize = (surface == "preferences") ? NSSize(width: 580, height: 500) : NSSize(width: 360, height: 520)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        if let appearance = ProcessInfo.processInfo.environment["MACLASH_APPEARANCE"] {
            win.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        if surface == "preferences" {
            win.contentView = NSHostingView(rootView: PreferencesView(model: model))
        } else {
            win.contentView = NSHostingView(rootView: PopoverView(
                model: model,
                onOpenPreferences: {},
                onQuit: {}
            ))
        }
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        snapshotWindow = win

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if let contentView = self?.snapshotWindow?.contentView {
                contentView.layoutSubtreeIfNeeded()
                let bounds = contentView.bounds
                if let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) {
                    contentView.cacheDisplay(in: bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: path))
                    }
                }
            }
            NSApp.terminate(nil)
        }
    }
}
