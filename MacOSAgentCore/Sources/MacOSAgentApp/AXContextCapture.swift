import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import MacOSAgentCore

// MARK: - AX Context Capture

@MainActor
final class AXContextCapture {
    private let pasteboardBridge: PasteboardBridge
    private let privacyGuard: PrivacyGuard

    init(pasteboardBridge: PasteboardBridge = PasteboardBridge(), privacyGuard: PrivacyGuard = PrivacyGuard()) {
        self.pasteboardBridge = pasteboardBridge
        self.privacyGuard = privacyGuard
    }

    func captureCurrentSelection() async -> SelectionContext? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let bundleID = frontApp.bundleIdentifier ?? "unknown.bundle"
        let appName = frontApp.localizedName ?? "Unknown App"
        let pid = frontApp.processIdentifier

        // Pre-flight privacy block before touching AX or pasteboard.
        let accessLevel = privacyGuard.accessLevel(for: bundleID)
        guard accessLevel != .blocked else { return nil }

        let mouseAnchor = CGRect(origin: NSEvent.mouseLocation, size: CGSize(width: 1, height: 1))
        var selectedText: String?
        var surroundingText: String?
        var windowTitle: String?
        var anchorRect = mouseAnchor
        var method: CaptureMethod = .accessibility

        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)
            // Enable AX tree on Chromium/Electron apps (Chrome, VS Code, Notion, Slack).
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

            if let focusedWindow = copyElementAttribute(appElement, kAXFocusedWindowAttribute) {
                windowTitle = copyStringAttribute(focusedWindow, kAXTitleAttribute)
            }

            if let focusedElement = copyElementAttribute(appElement, kAXFocusedUIElementAttribute) {
                selectedText = copyStringAttribute(focusedElement, kAXSelectedTextAttribute)

                if accessLevel == .fullContext,
                   let fullValue = copyStringAttribute(focusedElement, kAXValueAttribute),
                   let range = copyCFRangeAttribute(focusedElement, kAXSelectedTextRangeAttribute) {
                    surroundingText = extractSurrounding(from: fullValue, range: range, radius: 500)
                }

                if let sel = selectedText,
                   !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let axRect = copySelectionBounds(focusedElement),
                   axRect.width > 0, axRect.height > 0 {
                    let converted = convertAXRectToCocoa(axRect)
                    if NSScreen.screens.contains(where: { $0.frame.intersects(converted) }) {
                        anchorRect = converted
                    }
                }
            }
        }

        if selectedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            method = .pasteboardFallback
            selectedText = await pasteboardBridge.captureSelectedTextViaCopy()
        }

        let finalSelection = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        print("[MacOSAgent] Captured from \(appName) (\(bundleID)), AXTrusted=\(AXIsProcessTrusted()), method=\(method.rawValue), chars=\(finalSelection.count)")

        let rawContext = SelectionContext(
            selectedText: finalSelection,
            surroundingText: surroundingText,
            sourceAppBundleID: bundleID,
            sourceAppName: appName,
            sourceAppPID: pid,
            windowTitle: windowTitle,
            sourceURL: nil,
            sourceFilePath: nil,
            anchorRect: anchorRect,
            captureMethod: method
        )
        return privacyGuard.sanitize(rawContext)
    }

    // MARK: - AX Helpers

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value,
              CFGetTypeID(cfValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return (cfValue as! AXUIElement)
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyCFRangeAttribute(_ element: AXUIElement, _ attribute: String) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let cfValue = value,
              CFGetTypeID(cfValue) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        return AXValueGetValue(cfValue as! AXValue, .cfRange, &range) ? range : nil
    }

    private func copySelectionBounds(_ element: AXUIElement) -> CGRect? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeRef = rangeValue else {
            return nil
        }
        var boundsValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeRef,
            &boundsValue
        ) == .success,
              let boundsRef = boundsValue,
              CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return nil
        }
        var rect = CGRect.zero
        return AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect) ? rect : nil
    }

    private func extractSurrounding(from text: String, range: CFRange, radius: Int) -> String? {
        let nsText = text as NSString
        guard range.location >= 0, range.location <= nsText.length else { return nil }
        let start = max(0, range.location - radius)
        let end = min(nsText.length, range.location + range.length + radius)
        guard end > start else { return nil }
        return nsText.substring(with: NSRange(location: start, length: end - start))
    }

    private func convertAXRectToCocoa(_ axRect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080
        let cocoaY = primaryHeight - axRect.origin.y - axRect.size.height
        return CGRect(x: axRect.origin.x, y: cocoaY, width: axRect.width, height: axRect.height)
    }
}

// MARK: - Safe Write-Back Coordinator

enum WriteBackOutcome {
    case replacedViaAX
    case pastedIntoHostApp
    case copiedFallback(reason: String)
}

@MainActor
final class WriteBackCoordinator {
    private let pasteboardBridge: PasteboardBridge

    init(pasteboardBridge: PasteboardBridge = PasteboardBridge()) {
        self.pasteboardBridge = pasteboardBridge
    }

    func replaceSelection(with text: String, targetContext: SelectionContext) async -> WriteBackOutcome {
        guard let targetApp = NSRunningApplication(processIdentifier: targetContext.sourceAppPID),
              !targetApp.isTerminated else {
            copyToPasteboard(text)
            return .copiedFallback(reason: "目标应用已关闭，结果已复制到剪贴板")
        }

        // 1. Try direct AX write if accessible
        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(targetContext.sourceAppPID)
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let focused = focusedRef,
               CFGetTypeID(focused) == AXUIElementGetTypeID() {
                let axElement = focused as! AXUIElement
                var isSettable: DarwinBoolean = false
                if AXUIElementIsAttributeSettable(axElement, kAXSelectedTextAttribute as CFString, &isSettable) == .success,
                   isSettable.boolValue,
                   AXUIElementSetAttributeValue(axElement, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success {
                    return .replacedViaAX
                }
            }
        }

        // 2. Fallback: lossless pasteboard + reactivate host app + Cmd+V
        guard AXIsProcessTrusted() else {
            copyToPasteboard(text)
            return .copiedFallback(reason: "未授予辅助功能权限，结果已复制到剪贴板")
        }

        let backup = pasteboardBridge.snapshot()
        copyToPasteboard(text)
        targetApp.activate()

        try? await Task.sleep(nanoseconds: 70_000_000) // Wait for host window focus
        pasteboardBridge.postKeyCombo(virtualKey: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

        try? await Task.sleep(nanoseconds: 160_000_000)
        pasteboardBridge.restore(backup)
        return .pastedIntoHostApp
    }

    func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}
