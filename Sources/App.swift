import AppKit
import SwiftUI
import UniformTypeIdentifiers

private final class CardHostingView: NSHostingView<Card> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class GlanceDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let model: CardModel
    private var cardWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var hideItem: NSMenuItem?
    private var connectItem: NSMenuItem?
    private var refreshItem: NSMenuItem?
    private var disconnectItem: NSMenuItem?
    private var dayTimer: Timer?

    init(model: CardModel) {
        self.model = model
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        addItem("Show card", action: #selector(showCard), to: menu)
        hideItem = addItem("Hide card", action: #selector(hideCard), to: menu)
        connectItem = addItem("Connect Google Health…", action: #selector(connect), to: menu)
        refreshItem = addItem("Refresh Google Health", action: #selector(refresh), to: menu)
        disconnectItem = addItem("Disconnect Google Health…", action: #selector(disconnect), to: menu)
        menu.addItem(.separator())
        addItem("Quit Fitbit Glance", action: #selector(quit), to: menu, key: "q")
        status.menu = menu
        statusItem = status
        model.onChange = { [weak self] in self?.updateStatus() }
        updateStatus()
        model.start()

        let timer = Timer(timeInterval: 15, target: self, selector: #selector(updateDay), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        dayTimer = timer
        showCard()
    }

    private func installMainMenu() {
        let menuBar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Fitbit Glance")
        addItem("Show card", action: #selector(showCard), to: appMenu)
        addItem("Hide card", action: #selector(hideCard), to: appMenu, key: "w")
        addItem("Connect Google Health…", action: #selector(connect), to: appMenu)
        appMenu.addItem(.separator())
        addItem("Quit Fitbit Glance", action: #selector(quit), to: appMenu, key: "q")
        appItem.submenu = appMenu
        menuBar.addItem(appItem)

        NSApp.mainMenu = menuBar
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showCard()
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hideCard()
        return false
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateDay()
        hideItem?.isHidden = cardWindow?.isVisible != true
        connectItem?.isHidden = model.connected && !model.needsReconnect
        refreshItem?.isHidden = !model.connected || model.needsReconnect
        disconnectItem?.isHidden = !model.connected
    }

    @discardableResult
    private func addItem(_ title: String, action: Selector, to menu: NSMenu, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func updateDay() {
        model.tick()
    }

    private func updateStatus() {
        guard let button = statusItem?.button else { return }
        button.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil)
        if let sleep = model.displaySleep {
            button.title = sleep
            button.imagePosition = .imageLeading
            button.toolTip = "Fitbit Glance · Today’s total sleep \(sleep)"
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
            button.toolTip = "Fitbit Glance"
        }
        button.setAccessibilityLabel(button.toolTip)
    }

    @objc private func showCard() {
        updateDay()
        if cardWindow == nil {
            let card = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Card.width, height: 1),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
            card.title = "Fitbit Glance"
            card.delegate = self
            card.appearance = NSAppearance(named: .aqua)
            card.standardWindowButton(.miniaturizeButton)?.isHidden = true
            card.standardWindowButton(.zoomButton)?.isHidden = true
            card.isReleasedWhenClosed = false
            card.isMovableByWindowBackground = true
            card.collectionBehavior = .canJoinAllSpaces
            let content = CardHostingView(rootView: Card(
                model: model,
                connect: { [weak self] in self?.connect() },
                retrySavedConnection: { [weak self] in self?.retrySavedConnection() },
                onHeightChange: { [weak self] height in self?.resizeCard(to: height) }
            ))
            card.contentView = content
            card.setContentSize(NSSize(width: Card.width, height: ceil(content.fittingSize.height)))

            let frameName = "FitbitGlanceCard"
            if !card.setFrameUsingName(frameName) { placeCard(card) }
            card.setFrameAutosaveName(frameName)
            cardWindow = card
        }
        guard let cardWindow else { return }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(cardWindow.frame) }) {
            placeCard(cardWindow)
        }
        cardWindow.orderFrontRegardless()
    }

    private func resizeCard(to height: CGFloat) {
        guard let cardWindow, height.isFinite, height > 0 else { return }
        let current = cardWindow.frame
        let content = NSRect(x: 0, y: 0, width: Card.width, height: height)
        var frame = cardWindow.frameRect(forContentRect: content)
        guard abs(frame.height - current.height) >= 1 else { return }
        frame.origin = NSPoint(x: current.minX, y: current.maxY - frame.height)
        if let visibleFrame = cardWindow.screen?.visibleFrame, frame.height <= visibleFrame.height {
            frame.origin.y = max(visibleFrame.minY, frame.minY)
        }
        cardWindow.setFrame(frame, display: true)
    }

    private func placeCard(_ card: NSWindow) {
        guard let usable = NSScreen.main?.visibleFrame else { return }
        card.setFrameTopLeftPoint(NSPoint(x: usable.maxX - card.frame.width - 24, y: usable.maxY - 24))
    }

    @objc private func hideCard() {
        cardWindow?.orderOut(nil)
    }

    @objc private func connect() {
        showCard()
        guard !model.busy, !model.connected || model.needsReconnect else { return }
        if let client = model.client {
            model.connect(client)
            return
        }
        NSApp.activate()
        let picker = NSOpenPanel()
        picker.message = "Select the OAuth Desktop app client JSON you downloaded from Google Cloud."
        picker.allowedContentTypes = [.json]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        if picker.runModal() == .OK, let url = picker.url {
            do {
                model.connect(try DesktopClient.read(url))
            } catch {
                model.message = GoogleError.clientFile.errorDescription
            }
        }
    }

    @objc private func refresh() { model.refresh() }

    private func retrySavedConnection() {
        NSApp.activate()
        cardWindow?.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in self?.model.start() }
    }

    @objc private func disconnect() {
        showCard()
        guard !model.busy else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Disconnect Google Health?"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Disconnect")
        if alert.runModal() == .alertSecondButtonReturn {
            model.disconnect()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
