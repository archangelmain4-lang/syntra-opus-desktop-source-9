//
//  AIAssistOverlayManager.swift
//  Syntra
//
//  Manages a single floating AI-assist chat overlay window. No dormant pill,
//  no separate shapes — just a clean window that opens, closes, and grows
//  taller when a chat is active.
//

import Cocoa
import SwiftUI
import Carbon
import Combine

final class AIAssistOverlayManager: ObservableObject {

    // MARK: - Singleton
    static let shared = AIAssistOverlayManager()

    // MARK: - Published properties
    @Published var isVisible: Bool = false
    @Published var isAnimating: Bool = false

    // MARK: - Sizing
    private let fullCompactSize = NSSize(width: 520, height: 200)
    private let fullExpandedSize = NSSize(width: 520, height: 620)
    private let windowMargin: CGFloat = 12
    private var fullSize: NSSize { isChatActive ? fullExpandedSize : fullCompactSize }
    private(set) var isChatActive: Bool = false
    private var lastGlobalHideTime: CFAbsoluteTime = 0

    // MARK: - Private
    private var cancellables = Set<AnyCancellable>()
    private let contextManager = AIContextManager.shared
    private var preOverlayActivationPolicy: NSApplication.ActivationPolicy?

    lazy var windowViewController = AIAssistWindowController()
    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: - Reset / stop

    private func resetState() {
        let snapshot = AIConnectionManager.shared.visibleConversationSnapshot()
        if !snapshot.isEmpty {
            ChatHistoryStore.shared.save(messages: snapshot)
        }
        AIConnectionManager.shared.clearConversation()
        Task { @MainActor in
            AIConnectionManager.shared.isReceiving = false
        }
    }

    func stop() {
        windowViewController.window?.orderOut(nil)
        restoreActivationPolicyAfterHide()
        resetState()
        isChatActive = false
        isVisible = false
        isAnimating = false
    }

    // MARK: - Toggle / show

    func toggle() {
        guard let window = windowViewController.window else { show(); return }
        if window.isVisible {
            stop()
            return
        }
        show()
    }

    /// Global ⇧⌘1 behavior: Spotlight/Raycast-style launcher. Always bring
    /// Syntra to the current app/Space and place its top-left at the cursor.
    func toggleFromGlobalShortcut() {
        let window = windowViewController.window
        logWindowState("toggleFromGlobalShortcut() entry", window: window)

        if let window, window.isVisible {
            hideFromGlobalShortcut(window)
            return
        }

        // Fresh window per global summon avoids AppKit keeping a borderless
        // window attached to an older Space/full-screen desktop.
        show(captureContext: true, anchoredToCursor: true, recreateWindow: true)
    }

    private func hideFromGlobalShortcut(_ window: NSWindow) {
        lastGlobalHideTime = CFAbsoluteTimeGetCurrent()
        isVisible = false
        isAnimating = true
        debugLog("Shortcut fired while visible → hiding overlay")

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.0, 0.35, 1.0)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak window] in
            guard let self else { return }
            window?.orderOut(nil)
            window?.alphaValue = 1
            self.isAnimating = false
            self.restoreActivationPolicyAfterHide()
            self.debugLog("Overlay hidden by ⇧⌘1")
        })
    }

    /// Used by the global ⇧⌘1 shortcut. It should always bring Syntra to the
    /// current desktop/browser/app instead of hiding an already-open window.
    func summon(anchoredToCursor: Bool = false) {
        guard let window = windowViewController.window else { show(anchoredToCursor: anchoredToCursor); return }
        guard window.isVisible else { show(anchoredToCursor: anchoredToCursor); return }

        debugLog("summon(anchoredToCursor=\(anchoredToCursor))")
        promoteActivationPolicyForOverlay()

        configureWindowLevel(window)
        let target = anchoredToCursor ? cursorAnchoredFrame(size: fullSize) : frameForSummon(window.frame)
        if target != window.frame {
            window.setFrame(target, display: true)
        }
        window.alphaValue = 1
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        NSApp.unhide(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        isVisible = true
        logWindowState("summon() complete", window: window)
    }

    /// Grow taller when a chat begins; shrink back when cleared.
    func setChatActive(_ active: Bool) {
        guard active != isChatActive else { return }
        isChatActive = active
        guard let window = windowViewController.window,
              window.isVisible else { return }
        let current = window.frame
        let targetHeight = (active ? fullExpandedSize : fullCompactSize).height
        var target = current
        target.size.height = targetHeight
        target = clampKeepingBottomLeft(target)
        // Keep the user's chosen bottom-left position fixed. The panel should
        // spring open upward from where it already is, never jump around screen.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.46
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.94, 0.18, 1.0)
            window.animator().setFrame(target, display: true)
        })
    }

    func show(captureContext: Bool = true, anchoredToCursor: Bool = true, recreateWindow: Bool = false) {
        if recreateWindow {
            recreateOverlayWindow()
        }
        guard let window = windowViewController.window else { return }
        logWindowState("show(captureContext=\(captureContext), anchoredToCursor=\(anchoredToCursor), recreateWindow=\(recreateWindow)) entry", window: window)
        if window.isVisible {
            summon(anchoredToCursor: anchoredToCursor)
            if captureContext {
                Task { try? await contextManager.captureCurrentContext(captureImage: true) }
            }
            return
        }
        if isAnimating {
            debugLog("show() ignored while animation is in progress")
            return
        }

        let mousePoint = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mousePoint, $0.frame, false) } ?? NSScreen.main
        var target = anchoredToCursor ? cursorAnchoredFrame(size: fullSize, on: screen) : defaultFullFrame(near: mousePoint, on: screen)
        target.size = fullSize

        // No window-position animation: opening should not shove the app around.
        window.setFrame(target, display: true)
        window.alphaValue = 0
        configureWindowLevel(window)
        promoteActivationPolicyForOverlay()
        NSApp.unhide(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)

        isAnimating = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.86, 0.22, 1.0)
            window.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.isAnimating = false
            guard self.isVisible, window.isVisible else { return }
            self.summon(anchoredToCursor: false)
        })

        isVisible = true
        logWindowState("show() displayed", window: window)

        if captureContext {
            Task {
                try await contextManager.captureCurrentContext(captureImage: true)
            }
        }
    }

    // MARK: - Helpers

    private func configureWindowLevel(_ window: NSWindow) {
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.canHide = false
    }

    var recentlyHiddenByGlobalShortcut: Bool {
        CFAbsoluteTimeGetCurrent() - lastGlobalHideTime < 0.75
    }

    private func recreateOverlayWindow() {
        guard windowViewController.window != nil else { return }
        debugLog("Recreating overlay window for fresh active-Space attach")
        windowViewController.window?.orderOut(nil)
        windowViewController.close()
        windowViewController = AIAssistWindowController()
    }

    private func activationPolicyName(_ policy: NSApplication.ActivationPolicy) -> String {
        switch policy {
        case .regular: return "regular"
        case .accessory: return "accessory"
        case .prohibited: return "prohibited"
        @unknown default: return "unknown(\(policy.rawValue))"
        }
    }

    private func promoteActivationPolicyForOverlay() {
        let current = NSApp.activationPolicy()
        debugLog("activationPolicy before activation=\(activationPolicyName(current))")
        guard current != .regular else { return }
        if preOverlayActivationPolicy == nil {
            preOverlayActivationPolicy = current
        }
        NSApp.setActivationPolicy(.regular)
        debugLog("activationPolicy switched to \(activationPolicyName(NSApp.activationPolicy()))")
    }

    private func restoreActivationPolicyAfterHide() {
        guard let previous = preOverlayActivationPolicy else { return }
        preOverlayActivationPolicy = nil
        NSApp.setActivationPolicy(previous)
        debugLog("activationPolicy restored to \(activationPolicyName(NSApp.activationPolicy()))")
    }

    private func debugLog(_ message: String) {
        print("[SyntraOverlay] \(message)")
    }

    private func logWindowState(_ prefix: String, window: NSWindow?) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        debugLog("\(prefix) | activationPolicy=\(activationPolicyName(NSApp.activationPolicy())) mouse=\(mouse) activeScreen=\(String(describing: screen?.localizedName)) visible=\(window?.isVisible ?? false) frame=\(String(describing: window?.frame)) windowScreen=\(String(describing: window?.screen?.localizedName))")
    }

    func refreshScreenContextAndSummon() {
        summon()
        Task { try? await contextManager.captureCurrentContext(captureImage: true) }
    }

    private func defaultFullFrame(near point: NSPoint, on screen: NSScreen?) -> NSRect {
        let s = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var frame = NSRect(origin: .zero, size: fullSize)
        frame.origin.x = min(max(point.x - fullSize.width / 2, s.minX + 12), s.maxX - fullSize.width - 12)
        frame.origin.y = min(max(point.y - fullSize.height + 40, s.minY + 12), s.maxY - fullSize.height - 12)
        return frame
    }

    private func cursorAnchoredFrame(size: NSSize, on screen: NSScreen? = nil) -> NSRect {
        let point = NSEvent.mouseLocation
        let s = screen?.visibleFrame
            ?? NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var frame = NSRect(x: point.x, y: point.y - size.height, width: size.width, height: size.height)
        frame.origin.x = min(max(frame.origin.x, s.minX + windowMargin), s.maxX - size.width - windowMargin)
        frame.origin.y = min(max(frame.origin.y, s.minY + windowMargin), s.maxY - size.height - windowMargin)
        return frame
    }

    private func clampToScreen(_ frame: NSRect, around point: NSPoint) -> NSRect {
        let s = (NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = frame
        f.origin.x = min(max(f.origin.x, s.minX + 8), s.maxX - f.width - 8)
        f.origin.y = min(max(f.origin.y, s.minY + 8), s.maxY - f.height - 8)
        return f
    }

    private func clampToVisibleScreenIfNeeded(_ frame: NSRect) -> NSRect {
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) { return frame }
        return clampToScreen(frame, around: NSEvent.mouseLocation)
    }

    private func frameForSummon(_ frame: NSRect) -> NSRect {
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            return clampKeepingBottomLeft(frame)
        }
        let mousePoint = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mousePoint, $0.frame, false) } ?? NSScreen.main
        var target = defaultFullFrame(near: mousePoint, on: screen)
        target.size = fullSize
        return target
    }

    private func clampKeepingBottomLeft(_ frame: NSRect) -> NSRect {
        let screen = NSScreen.screens.first { $0.visibleFrame.intersects(frame) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = frame
        f.origin.x = min(max(f.origin.x, visible.minX + windowMargin), visible.maxX - f.width - windowMargin)
        f.origin.y = min(max(f.origin.y, visible.minY + windowMargin), visible.maxY - f.height - windowMargin)
        return f
    }

    // MARK: - Screenshot helpers

    func captureScreenshot() {
        Task {
            let window = windowViewController.window
            await MainActor.run {
                if !(window?.isVisible ?? false) {
                    self.show()
                }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)

            if let data = await ScreenshotCapture.captureHidingWindow(window, mode: .interactive) {
                await MainActor.run {
                    AIConnectionManager.shared.pendingImages.append(data)
                }
            }
        }
    }
}
