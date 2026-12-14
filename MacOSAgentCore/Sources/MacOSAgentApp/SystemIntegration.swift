import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import MacOSAgentCore

// MARK: - Permission Manager

@MainActor
final class PermissionManager {
    static let shared = PermissionManager()

    var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    func requestAccessibilityPrompt() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Global Hotkey Combo & Manager (Carbon + NSEvent)

struct HotkeyCombo: Codable, Equatable, Sendable {
    let keyCode: UInt32
    let carbonModifiers: UInt32

    static let defaultCombo = HotkeyCombo(
        keyCode: UInt32(kVK_Space),
        carbonModifiers: UInt32(optionKey | shiftKey)
    )

    init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    init(keyCode: UInt16, cocoaModifiers: NSEvent.ModifierFlags) {
        self.keyCode = UInt32(keyCode)
        var carbon: UInt32 = 0
        if cocoaModifiers.contains(.command) { carbon |= UInt32(cmdKey) }
        if cocoaModifiers.contains(.option) { carbon |= UInt32(optionKey) }
        if cocoaModifiers.contains(.control) { carbon |= UInt32(controlKey) }
        if cocoaModifiers.contains(.shift) { carbon |= UInt32(shiftKey) }
        self.carbonModifiers = carbon
    }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (carbonModifiers & UInt32(cmdKey)) != 0 { flags.insert(.command) }
        if (carbonModifiers & UInt32(optionKey)) != 0 { flags.insert(.option) }
        if (carbonModifiers & UInt32(controlKey)) != 0 { flags.insert(.control) }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { flags.insert(.shift) }
        return flags
    }

    var displayLabel: String {
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        parts += Self.keyName(for: Int(keyCode))
        return parts
    }

    private static func keyName(for keyCode: Int) -> String {
        switch keyCode {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Grave: return "`"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key(\(keyCode))"
        }
    }
}

@MainActor
final class HotkeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastTriggerTime: Date = .distantPast
    private var activeCombo: HotkeyCombo = .defaultCombo
    private var onTrigger: (@MainActor () -> Void)?
    var isSuspended: Bool = false

    /// Registers a system-wide hotkey using both Carbon RegisterEventHotKey and NSEvent monitors.
    func register(
        combo: HotkeyCombo = .defaultCombo,
        onTrigger: @escaping @MainActor () -> Void
    ) {
        unregister()
        self.activeCombo = combo
        self.onTrigger = onTrigger

        installCarbonHotkey(keyCode: combo.keyCode, modifiers: combo.carbonModifiers)
        installNSEventMonitors(combo: combo)
    }

    private func fireDebounced(source: String) {
        guard !isSuspended else { return }
        let now = Date()
        guard now.timeIntervalSince(lastTriggerTime) > 0.25 else { return }
        lastTriggerTime = now
        print("[MacOSAgent] Hotkey matched via \(source) (\(activeCombo.displayLabel))")
        fflush(stdout)
        onTrigger?()
    }

    private func installCarbonHotkey(keyCode: UInt32, modifiers: UInt32) {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.fireDebounced(source: "Carbon")
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )

        guard status == noErr else {
            print("[MacOSAgent] Failed to install Carbon hotkey handler, OSStatus=\(status)")
            fflush(stdout)
            return
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4D41474E), id: 1) // 'MAGN'
        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &hotKeyRef
        )
        print("[MacOSAgent] Carbon hotkey register (\(activeCombo.displayLabel)): OSStatus=\(regStatus)")
        fflush(stdout)
    }

    private func installNSEventMonitors(combo: HotkeyCombo) {
        let targetKeyCode = UInt16(combo.keyCode)
        let targetFlags = combo.cocoaModifiers
        let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(relevantMask)
            if event.keyCode == targetKeyCode && flags == targetFlags {
                Task { @MainActor in
                    self?.fireDebounced(source: "NSEventGlobal")
                }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isSuspended else { return event }
            let flags = event.modifierFlags.intersection(relevantMask)
            if event.keyCode == targetKeyCode && flags == targetFlags {
                Task { @MainActor in
                    self.fireDebounced(source: "NSEventLocal")
                }
                return nil
            }
            return event
        }
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }
}

// MARK: - Lossless Pasteboard Bridge

struct PasteboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]
}

@MainActor
final class PasteboardBridge {
    private static let concealedTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("com.agilebits.onepassword")
    ]

    func hasSensitiveContent() -> Bool {
        let pb = NSPasteboard.general
        guard let types = pb.types else { return false }
        return !Self.concealedTypes.isDisjoint(with: types)
    }

    func snapshot() -> PasteboardSnapshot {
        let pb = NSPasteboard.general
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
        return PasteboardSnapshot(items: savedItems)
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !snapshot.items.isEmpty else { return }
        let pbItems: [NSPasteboardItem] = snapshot.items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(pbItems)
    }

    /// Simulates Cmd+C with lossless backup/restore and async changeCount polling (max 200ms).
    func captureSelectedTextViaCopy() async -> String? {
        guard AXIsProcessTrusted() else { return nil }
        guard !hasSensitiveContent() else { return nil }

        // Brief settle so physical hotkey modifiers (Option/Shift/Control) don't collide with Cmd+C.
        try? await Task.sleep(nanoseconds: 60_000_000)

        let pb = NSPasteboard.general
        let backup = snapshot()
        let beforeCount = pb.changeCount

        postKeyCombo(virtualKey: CGKeyCode(kVK_ANSI_C), flags: .maskCommand)

        for _ in 0..<14 {
            try? await Task.sleep(nanoseconds: 15_000_000) // 15ms * 14 ≈ 210ms
            if pb.changeCount != beforeCount {
                let copied = pb.string(forType: .string)
                restore(backup)
                return copied?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? copied : nil
            }
        }

        restore(backup)
        return nil
    }

    func postKeyCombo(virtualKey: CGKeyCode, flags: CGEventFlags) {
        // Use .privateState so physically held hotkey modifiers do not leak into synthetic Cmd+C/V.
        let source = CGEventSource(stateID: .privateState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true)
        keyDown?.flags = flags
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false)
        keyUp?.flags = flags

        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}
