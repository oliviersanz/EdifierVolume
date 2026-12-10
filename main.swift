// EdifierVolume: controls the internal volume of Edifier S3000MKII speakers from the Mac.
//
// Audio stays on the cable; only the command goes over Bluetooth LE, like the ConneX app.
// Default shortcuts: Cmd + Volume Up / Down (one step out of 50), Cmd + Mute (mute / restore).
// They can be changed from the "Keyboard Shortcuts" menu.
//
// Protocol (observed on S3000MKII, see docs/PROTOCOL.md):
//   service 48097F01-1A48-11E9-AB14-D663BD873D93, advertises the short service 7F00
//   write 48090002-…, notifications 48090001-…
//   request: AA EC <cmd> 00 <len> <payload XOR A5…> <sum of bytes & FF>
//   reply:   BB EC <cmd> 00 <len> <payload XOR A5…> <sum>
//   66 = read volume  -> reply [max, current]   (max = 50)
//   67 = set volume, payload [level]            -> reply [01] = OK
//
// Interface texts: Resources/<lang>.lproj/Localizable.strings

import AppKit
import CoreBluetooth
import ServiceManagement
import os

let log = Logger(subsystem: "local.edifier.volume", category: "keys")

let serviceUUID = CBUUID(string: "48097F01-1A48-11E9-AB14-D663BD873D93")
let notifyUUID = CBUUID(string: "48090001-1A48-11E9-AB14-D663BD873D93")
let writeUUID = CBUUID(string: "48090002-1A48-11E9-AB14-D663BD873D93")
let advertisedUUID = CBUUID(string: "7F00")
let xorKey: UInt8 = 0xA5

/// Localized interface text (Resources/<lang>.lproj/Localizable.strings).
func L(_ key: String, _ args: CVarArg...) -> String {
    let format = NSLocalizedString(key, comment: "")
    return args.isEmpty ? format : String(format: format, arguments: args)
}

func frame(_ cmd: UInt8, _ payload: [UInt8] = []) -> Data {
    var f: [UInt8] = [0xAA, 0xEC, cmd, 0x00, UInt8(payload.count)] + payload.map { $0 ^ xorKey }
    f.append(f.reduce(0, &+))
    return Data(f)
}

/// Safety limits for raising the volume. Lowering it is never limited.
enum Safety {
    /// At most one step up per interval (10 steps per second), whatever the number of presses.
    static let minUpInterval: TimeInterval = 0.1
    /// Steps up that can pile up while the current volume is being read.
    static let maxPendingUp = 2
    /// Presses delivered later than this (e.g. while the Mac was frozen) can't raise the volume.
    static let staleAfter: TimeInterval = 0.5
}

// MARK: - Speakers (Bluetooth LE)

final class Speaker: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum State { case bluetoothOff, searching, connecting, ready }

    var onChange: (() -> Void)?
    private(set) var state: State = .searching { didSet { onChange?() } }
    private(set) var level: Int? { didSet { onChange?() } }
    private(set) var maxLevel = 50

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var rx = Data()
    private var lastStepAt = Date.distantPast
    private var lastUpAt = Date.distantPast
    private var pendingDelta = 0
    private var pendingMute = false
    private var pendingUnmuteAllowed = true
    private var readInFlight = false
    private var readToken = 0
    /// Level to restore after Cmd + Mute. Forgotten as soon as the volume changes any other way.
    private var levelBeforeMute: Int?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // Public actions

    /// Cmd + volume. At the start of each series of presses, the actual volume is read first
    /// (it may have been changed with the remote); following presses chain without re-reading.
    /// Raising is rate-limited (see Safety): extra presses are dropped, not queued.
    func step(_ delta: Int) {
        let now = Date()
        if delta > 0 {
            guard now.timeIntervalSince(lastUpAt) >= Safety.minUpInterval else {
                log.debug("up dropped (rate limit)")
                return
            }
            lastUpAt = now
        }
        let newBurst = now.timeIntervalSince(lastStepAt) > 1.0
        lastStepAt = now
        levelBeforeMute = nil
        pendingDelta = min(pendingDelta + delta, Safety.maxPendingUp)
        if newBurst || level == nil || readInFlight { requestLevel() } else { applyPending() }
    }

    /// Menu slider: absolute value chosen by the user.
    func set(_ value: Int) {
        levelBeforeMute = nil
        pendingDelta = 0
        write(value)
    }

    /// Cmd + Mute: always decided on a freshly read volume.
    /// With allowUnmute false (late press), it can mute but never bring the sound back.
    func toggleMute(allowUnmute: Bool = true) {
        pendingMute = true
        pendingUnmuteAllowed = allowUnmute
        requestLevel()
    }

    func reconnect() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        level = nil
        startSearch()
    }

    // Internals

    private func write(_ value: Int) {
        guard state == .ready, let w = writeChar, let p = peripheral else { return }
        let target = max(0, min(maxLevel, value))
        p.writeValue(frame(0x67, [UInt8(target)]), for: w, type: .withResponse)
        level = target
    }

    private func applyPending() {
        guard let base = level, pendingDelta != 0 else { pendingDelta = 0; return }
        let delta = pendingDelta
        pendingDelta = 0
        write(base + delta)
    }

    private func requestLevel() {
        guard state == .ready, let w = writeChar, let p = peripheral else { return }
        if readInFlight { return }              // the pending reply will apply the accumulated presses
        readInFlight = true
        readToken += 1
        let token = readToken
        p.writeValue(frame(0x66), for: w, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.readInFlight, self.readToken == token else { return }
            // No reply: never act on a possibly stale value.
            self.readInFlight = false
            self.pendingDelta = 0
            self.pendingMute = false
            self.level = nil
        }
    }

    private func startSearch() {
        guard central.state == .poweredOn else { return }
        state = .searching
        central.scanForPeripherals(withServices: [advertisedUUID], options: nil)
    }

    private func handle(cmd: UInt8, payload: [UInt8]) {
        switch cmd {
        case 0x66 where payload.count == 2:
            let actual = Int(payload[1])
            maxLevel = Int(payload[0])
            readInFlight = false
            if let known = level, known != actual { levelBeforeMute = nil } // changed with the remote
            level = actual
            if pendingMute {
                pendingMute = false
                pendingDelta = 0
                if actual > 0 {
                    write(0)
                    levelBeforeMute = actual
                } else if pendingUnmuteAllowed {
                    let restore = min(levelBeforeMute ?? 5, maxLevel)
                    levelBeforeMute = nil
                    write(restore)
                }
            } else {
                applyPending()
            }
        default:
            break
        }
    }

    // CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            if let p = peripheral { state = .connecting; c.connect(p) } else { startSearch() }
        } else {
            state = .bluetoothOff
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData ad: [String: Any], rssi: NSNumber) {
        c.stopScan()
        peripheral = p
        p.delegate = self
        state = .connecting
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([serviceUUID])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.startSearch() }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        writeChar = nil
        readInFlight = false
        pendingDelta = 0
        pendingMute = false
        level = nil
        rx.removeAll()
        guard peripheral == p else { return }
        // Reconnect automatically as soon as the speakers are available again.
        state = .connecting
        c.connect(p)
    }

    // CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == serviceUUID }) else { reconnect(); return }
        p.discoverCharacteristics([notifyUUID, writeUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        writeChar = s.characteristics?.first { $0.uuid == writeUUID }
        if let n = s.characteristics?.first(where: { $0.uuid == notifyUUID }) { p.setNotifyValue(true, for: n) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard error == nil, ch.uuid == notifyUUID, writeChar != nil else { return }
        state = .ready
        requestLevel()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let v = ch.value else { return }
        rx.append(v)
        while rx.count >= 6 {
            let b = [UInt8](rx)
            guard b[0] == 0xBB else { rx.removeFirst(); continue }
            let total = Int(b[4]) + 6
            guard b.count >= total else { break }
            let body = b[0..<(total - 1)]
            if body.reduce(UInt8(0), &+) == b[total - 1] {
                handle(cmd: b[2], payload: b[5..<(total - 1)].map { $0 ^ xorKey })
            }
            rx.removeFirst(total)
        }
    }
}

// MARK: - Keyboard shortcuts

enum Action: String, CaseIterable, Codable {
    case up, down, mute
    var title: String {
        switch self {
        case .up: return L("action.up")
        case .down: return L("action.down")
        case .mute: return L("action.mute")
        }
    }
}

struct Shortcut: Codable, Equatable {
    enum Kind: String, Codable { case media, key }
    var kind: Kind
    var code: Int64
    var mods: UInt64      // ⌘ ⌥ ⌃ ⇧ only
    var label: String     // key name for character keys, e.g. "K"

    static let modMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    var display: String {
        let f = CGEventFlags(rawValue: mods)
        var s = ""
        if f.contains(.maskControl) { s += "⌃" }
        if f.contains(.maskAlternate) { s += "⌥" }
        if f.contains(.maskShift) { s += "⇧" }
        if f.contains(.maskCommand) { s += "⌘" }
        return s.isEmpty ? keyName : "\(s) \(keyName)"
    }

    var keyName: String {
        switch kind {
        case .media: return Shortcut.mediaKeys[code].map { L($0) } ?? label
        case .key: return code == 49 ? L("key.space") : Shortcut.specialKeys[code] ?? label
        }
    }

    static let defaults: [Action: Shortcut] = [
        .up: Shortcut(kind: .media, code: 0, mods: CGEventFlags.maskCommand.rawValue, label: ""),
        .down: Shortcut(kind: .media, code: 1, mods: CGEventFlags.maskCommand.rawValue, label: ""),
        .mute: Shortcut(kind: .media, code: 7, mods: CGEventFlags.maskCommand.rawValue, label: ""),
    ]

    /// Media keys that can be used (NX_KEYTYPE_*), with their localization keys.
    static let mediaKeys: [Int64: String] = [
        0: "media.volumeUp", 1: "media.volumeDown", 7: "media.mute",
        16: "media.playPause", 17: "media.next", 18: "media.previous", 19: "media.next", 20: "media.previous",
    ]

    static let specialKeys: [Int64: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
        106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
    ]
    static func isFunctionKey(_ code: Int64) -> Bool { specialKeys[code]?.hasPrefix("F") == true }
}

final class ShortcutTap {
    var shortcuts: [Action: Shortcut] = [:]
    /// Called with the action and the event's timestamp (seconds since startup, 0 if unknown).
    var handler: ((Action, TimeInterval) -> Void)?
    /// When set, the next key combination is captured instead of triggered (nil = cancelled).
    var recorder: ((Shortcut?) -> Void)?
    /// Called when a key without a modifier is rejected while recording.
    var onRejected: (() -> Void)?
    private var tap: CFMachPort?
    private var swallowedKeyUps = Set<Int64>()

    /// Returns false until Accessibility access is granted.
    func start() -> Bool {
        if tap != nil { return true }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<ShortcutTap>.fromOpaque(refcon!).takeUnretainedValue()
            return me.process(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        let mask = (CGEventMask(1) << 14) | (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: mask,
                                        callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    /// Returns true if the event must be swallowed.
    private func process(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return false
        }
        let mods = event.flags.rawValue & Shortcut.modMask.rawValue

        if type == .keyDown || type == .keyUp {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if type == .keyUp { return swallowedKeyUps.remove(code) != nil }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            if let rec = recorder {
                swallowedKeyUps.insert(code)
                if isRepeat { return true }
                if code == 53 && mods == 0 { finishRecording(rec, nil); return true }   // Escape
                // A regular key needs ⌘, ⌥ or ⌃, otherwise it would get in the way of typing.
                let strongMods = mods & (CGEventFlags.maskCommand.rawValue | CGEventFlags.maskAlternate.rawValue
                                         | CGEventFlags.maskControl.rawValue)
                guard strongMods != 0 || Shortcut.isFunctionKey(code) else {
                    DispatchQueue.main.async { self.onRejected?() }
                    return true
                }
                let label = Shortcut.specialKeys[code]
                    ?? NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.uppercased() ?? "#\(code)"
                finishRecording(rec, Shortcut(kind: .key, code: code, mods: mods, label: label))
                return true
            }
            guard let action = match(.key, code, mods) else { return false }
            swallowedKeyUps.insert(code)
            let ts = NSEvent(cgEvent: event)?.timestamp ?? 0
            if !(isRepeat && action == .mute) { DispatchQueue.main.async { self.handler?(action, ts) } }
            return true
        }

        guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return false }
        let code = Int64((ns.data1 & 0xFFFF0000) >> 16)
        let isDown = ((ns.data1 & 0xFF00) >> 8) == 0x0A
        let isRepeat = (ns.data1 & 0x1) != 0

        if let rec = recorder {
            guard Shortcut.mediaKeys[code] != nil else { return false }
            if isDown && !isRepeat { finishRecording(rec, Shortcut(kind: .media, code: code, mods: mods, label: "")) }
            return true
        }
        guard let action = match(.media, code, mods) else { return false }
        let ts = ns.timestamp
        if isDown && !(isRepeat && action == .mute) { DispatchQueue.main.async { self.handler?(action, ts) } }
        return true // swallow press and release: the Mac's own volume doesn't change
    }

    private func match(_ kind: Shortcut.Kind, _ code: Int64, _ mods: UInt64) -> Action? {
        shortcuts.first { $0.value.kind == kind && $0.value.code == code && $0.value.mods == mods }?.key
    }

    private func finishRecording(_ rec: @escaping (Shortcut?) -> Void, _ s: Shortcut?) {
        recorder = nil
        DispatchQueue.main.async { rec(s) }
    }
}

// MARK: - Overlay under the menu bar icon

final class HUD {
    /// Frame (screen coordinates) of the menu bar icon.
    var anchor: (() -> NSRect?)?
    private let panel: NSPanel
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let bar = NSLevelIndicator()
    private var hideWork: DispatchWorkItem?
    private let size = NSSize(width: 280, height: 64)

    init() {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .popover
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        bg.layer?.masksToBounds = true
        panel.contentView = bg

        icon.frame = NSRect(x: 14, y: 30, width: 22, height: 22)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        icon.contentTintColor = .labelColor
        title.frame = NSRect(x: 40, y: 33, width: 170, height: 18)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        value.frame = NSRect(x: 196, y: 33, width: 70, height: 18)
        value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        value.textColor = .labelColor
        value.alignment = .right
        subtitle.frame = NSRect(x: 14, y: 9, width: 252, height: 17)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .labelColor
        subtitle.lineBreakMode = .byTruncatingTail
        bar.frame = NSRect(x: 14, y: 12, width: 252, height: 10)
        bar.levelIndicatorStyle = .continuousCapacity
        bar.minValue = 0
        bar.warningValue = 1000
        bar.criticalValue = 1000
        [icon, title, value, subtitle, bar].forEach(bg.addSubview)
    }

    /// Current volume, with a level bar.
    func show(level: Int?, max: Int) {
        let l = level ?? 0
        let symbol = l == 0 ? "speaker.slash.fill" : l < max / 3 ? "speaker.wave.1.fill"
            : l < 2 * max / 3 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        title.stringValue = L("hud.title")
        title.frame.size.width = 170
        value.stringValue = "\(level.map(String.init) ?? "…") / \(max)"
        bar.maxValue = Double(max)
        bar.doubleValue = Double(l)
        bar.isHidden = false
        subtitle.isHidden = true
        present(hideAfter: 1.4)
    }

    /// Two-line message. Without a delay it stays until hide().
    func message(_ text: String, detail: String, symbol: String, hideAfter: Double? = 2.5) {
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        title.stringValue = text
        title.frame.size.width = 226
        value.stringValue = ""
        subtitle.stringValue = detail
        subtitle.isHidden = false
        bar.isHidden = true
        present(hideAfter: hideAfter)
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    private func present(hideAfter: Double?) {
        position()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        hideWork?.cancel()
        guard let delay = hideAfter else { return }
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self?.panel.animator().alphaValue = 0 },
                                                completionHandler: { self?.panel.orderOut(nil) })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Centered under the icon, just below the menu bar, kept inside the screen.
    private func position() {
        let rect = anchor?() ?? .zero
        let screen = NSScreen.screens.first { $0.frame.intersects(rect) } ?? NSScreen.main
        guard let screen else { return }
        let f = screen.frame
        let menuBarBottom = rect == .zero ? screen.visibleFrame.maxY : rect.minY
        var x = (rect == .zero ? f.maxX - size.width - 10 : rect.midX - size.width / 2)
        x = min(max(x, f.minX + 8), f.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: menuBarBottom - size.height - 6))
    }
}

// MARK: - Application (menu bar)

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let speaker = Speaker()
    let keys = ShortcutTap()
    let hud = HUD()
    var statusItem: NSStatusItem!
    let statusLine = NSMenuItem()
    let statusLabel = NSTextField(labelWithString: "")
    let accessItem = NSMenuItem(title: L("menu.allowShortcuts"), action: #selector(openAccessibility), keyEquivalent: "")
    let loginItem = NSMenuItem(title: L("menu.openAtLogin"), action: #selector(toggleLogin), keyEquivalent: "")
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 50, target: nil, action: nil)
    var shortcutItems: [Action: NSMenuItem] = [:]
    var showHUDOnNextChange = false
    var hudResetWork: DispatchWorkItem?
    var recordTimeout: DispatchWorkItem?
    /// Menu open: the slider already shows the volume, the overlay would be redundant.
    var menuOpen = false

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "hifispeaker.2.fill", accessibilityDescription: "Edifier")
        statusItem.button?.imagePosition = .imageLeading

        let menu = NSMenu()
        menu.delegate = self
        statusLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textColor = .labelColor
        statusLine.view = labelView(statusLabel, height: 24)
        menu.addItem(statusLine)

        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.isContinuous = true
        let sliderView = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 30))
        slider.frame = NSRect(x: 20, y: 4, width: 222, height: 22)
        sliderView.addSubview(slider)
        let sliderItem = NSMenuItem()
        sliderItem.view = sliderView
        menu.addItem(sliderItem)

        menu.addItem(.separator())
        let shortcutsMenu = NSMenu()
        for action in Action.allCases {
            let item = NSMenuItem(title: action.title, action: #selector(recordShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action.rawValue
            shortcutItems[action] = item
            shortcutsMenu.addItem(item)
        }
        shortcutsMenu.addItem(.separator())
        let reset = NSMenuItem(title: L("menu.resetShortcuts"), action: #selector(resetShortcuts), keyEquivalent: "")
        reset.target = self
        shortcutsMenu.addItem(reset)
        let shortcutsItem = NSMenuItem(title: L("menu.shortcuts"), action: nil, keyEquivalent: "")
        shortcutsItem.submenu = shortcutsMenu
        menu.addItem(shortcutsItem)

        accessItem.target = self
        menu.addItem(accessItem)
        loginItem.target = self
        menu.addItem(loginItem)
        let reco = NSMenuItem(title: L("menu.reconnect"), action: #selector(reconnect), keyEquivalent: "")
        reco.target = self
        menu.addItem(reco)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        hud.anchor = { [weak self] in
            guard let b = self?.statusItem.button, let w = b.window else { return nil }
            return w.convertToScreen(b.convert(b.bounds, to: nil))
        }
        keys.shortcuts = loadShortcuts()
        speaker.onChange = { [weak self] in self?.refresh() }
        keys.handler = { [weak self] action, timestamp in self?.handle(action, timestamp: timestamp) }
        keys.onRejected = { [weak self] in
            self?.hud.message(L("hud.needModifier"), detail: L("hud.needModifier.detail"),
                              symbol: "keyboard", hideAfter: nil)
        }
        startKeyTap(prompt: true)
        refresh()
    }

    /// Non-clickable but readable text row (a disabled item would be greyed out).
    func labelView(_ label: NSTextField, height: CGFloat) -> NSView {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: height))
        label.frame = NSRect(x: 20, y: (height - 18) / 2, width: 232, height: 18)
        label.lineBreakMode = .byTruncatingTail
        v.addSubview(label)
        return v
    }

    func startKeyTap(prompt: Bool) {
        if keys.start() { refresh(); return }
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        // Retry until access is granted in System Settings.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startKeyTap(prompt: false) }
        refresh()
    }

    func handle(_ action: Action, timestamp: TimeInterval) {
        // A press delivered late (Mac frozen, then catching up) must not raise the volume.
        let age = ProcessInfo.processInfo.systemUptime - timestamp
        let late = timestamp > 0 && age > Safety.staleAfter && age < 3600
        log.debug("\(action.rawValue, privacy: .public) age=\(age, format: .fixed(precision: 3), privacy: .public)s late=\(late, privacy: .public)")
        if late && action == .up { return }
        guard speaker.state == .ready else {
            if menuOpen { return }
            hud.message(L("hud.notConnected"), detail: L("hud.notConnected.detail"),
                        symbol: "exclamationmark.triangle.fill")
            return
        }
        switch action {
        case .up: speaker.step(+1)
        case .down: speaker.step(-1)
        case .mute: speaker.toggleMute(allowUnmute: !late)
        }
        // If the volume must be read first, the overlay updates when the reply arrives.
        showHUDOnNextChange = true
        hudResetWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.showHUDOnNextChange = false }
        hudResetWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
        if !menuOpen { hud.show(level: speaker.level, max: speaker.maxLevel) }
    }

    // Shortcuts: recording and persistence

    @objc func recordShortcut(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let action = Action(rawValue: raw) else { return }
        guard AXIsProcessTrusted(), keys.start() else {
            hud.message(L("hud.notAllowed"), detail: L("hud.notAllowed.detail"),
                        symbol: "exclamationmark.triangle.fill")
            return
        }
        hud.message(L("hud.newShortcut", action.title),
                    detail: L("hud.newShortcut.detail"), symbol: "keyboard", hideAfter: nil)
        keys.recorder = { [weak self] shortcut in self?.finishRecording(action, shortcut) }
        recordTimeout?.cancel()
        let t = DispatchWorkItem { [weak self] in
            guard let self, self.keys.recorder != nil else { return }
            self.keys.recorder = nil
            self.hud.hide()
        }
        recordTimeout = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: t)
    }

    func finishRecording(_ action: Action, _ shortcut: Shortcut?) {
        recordTimeout?.cancel()
        guard let shortcut else { hud.hide(); return }
        var all = keys.shortcuts
        var detail = action.title
        // A key combination can only be used by one action.
        for (other, s) in all where other != action && s == shortcut {
            all[other] = nil
            detail = L("hud.shortcutRemoved", other.title)
        }
        all[action] = shortcut
        keys.shortcuts = all
        saveShortcuts(all)
        hud.message(L("hud.shortcutSaved", shortcut.display), detail: detail, symbol: "checkmark.circle.fill")
        refresh()
    }

    @objc func resetShortcuts() {
        keys.shortcuts = Shortcut.defaults
        saveShortcuts(Shortcut.defaults)
        refresh()
    }

    func loadShortcuts() -> [Action: Shortcut] {
        guard let data = UserDefaults.standard.data(forKey: "shortcuts"),
              let dict = try? JSONDecoder().decode([String: Shortcut].self, from: data) else { return Shortcut.defaults }
        var out: [Action: Shortcut] = [:]
        for (k, v) in dict { if let a = Action(rawValue: k) { out[a] = v } }
        return out
    }

    func saveShortcuts(_ s: [Action: Shortcut]) {
        let dict = Dictionary(uniqueKeysWithValues: s.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(dict) { UserDefaults.standard.set(data, forKey: "shortcuts") }
    }

    /// "Raise Volume        ⌘ Volume Up": action on the left, shortcut right-aligned.
    func shortcutTitle(_ action: Action) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .right, location: 300)]
        let font = NSFont.menuFont(ofSize: 0)
        let s = NSMutableAttributedString(string: action.title,
                                          attributes: [.font: font, .paragraphStyle: para])
        let sc = keys.shortcuts[action]?.display ?? L("shortcut.none")
        s.append(NSAttributedString(string: "\t" + sc, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .medium),
            .paragraphStyle: para,
        ]))
        return s
    }

    func refresh() {
        let lvl = speaker.level
        statusItem.button?.title = speaker.state == .ready ? " \(lvl.map(String.init) ?? "–")" : " –"
        statusItem.button?.appearsDisabled = speaker.state != .ready
        switch speaker.state {
        case .ready: statusLabel.stringValue = L("status.ready", lvl.map(String.init) ?? "?", speaker.maxLevel)
        case .connecting: statusLabel.stringValue = L("status.connecting")
        case .searching: statusLabel.stringValue = L("status.searching")
        case .bluetoothOff: statusLabel.stringValue = L("status.bluetoothOff")
        }
        slider.maxValue = Double(speaker.maxLevel)
        slider.isEnabled = speaker.state == .ready
        if let lvl, !(slider.isHighlighted) { slider.integerValue = lvl }
        for (action, item) in shortcutItems { item.attributedTitle = shortcutTitle(action) }
        accessItem.isHidden = AXIsProcessTrusted()
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if showHUDOnNextChange, speaker.state == .ready, !menuOpen {
            hud.show(level: lvl, max: speaker.maxLevel)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        hud.hide()
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    @objc func sliderMoved() { speaker.set(slider.integerValue) }
    @objc func reconnect() { speaker.reconnect() }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = L("alert.loginItemFailed")
            a.informativeText = error.localizedDescription
            a.runModal()
        }
        refresh()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
