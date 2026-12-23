import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import SuoCore

public enum UnlockExecutionResult: Equatable {
    case alreadyUnlocked
    case wokeDisplayOnly
    case injectedPassword
    case abortedScreenAlreadyUnlocked
    case missingAccessibilityPermission
    case missingPassword
}

public final class ScreenLockController {
    public static let shared = ScreenLockController()

    private typealias SACLockScreenImmediateFn = @convention(c) () -> Void
    private lazy var sacLockScreenFn: SACLockScreenImmediateFn? = {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let handle = dlopen(path, RTLD_LAZY),
              let sym = dlsym(handle, "SACLockScreenImmediate") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACLockScreenImmediateFn.self)
    }()

    private init() {}

    /// Reads real-time macOS WindowServer session lock state.
    public func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    /// Returns seconds elapsed since any local keyboard, mouse, or trackpad activity.
    public func hidIdleSeconds() -> TimeInterval {
        if let anyInput = CGEventType(rawValue: ~0) {
            let secs = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
            if secs.isFinite && secs >= 0 {
                return secs
            }
        }
        let trackedTypes: [CGEventType] = [
            .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel
        ]
        return trackedTypes
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .filter { $0.isFinite && $0 >= 0 }
            .min() ?? 9999.0
    }

    public func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Immediately locks macOS screen using `SACLockScreenImmediate` (fallback: Ctrl+Cmd+Q), optionally sleeping display.
    public func lockScreen(sleepDisplayAfterLock: Bool) {
        guard !isScreenLocked() else { return }

        if let lockFn = sacLockScreenFn {
            lockFn()
        } else {
            postKeyCombo(keyCode: KeyCodeMapper.kVK_ANSI_Q, flags: [.maskControl, .maskCommand])
        }

        if sleepDisplayAfterLock {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.65) {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
                task.arguments = ["displaysleepnow"]
                try? task.run()
            }
        }
    }

    /// Declares local user activity to IOKit Power Management to wake sleeping MacBook display.
    @discardableResult
    public func wakeDisplay() -> Bool {
        var assertionID: IOPMAssertionID = 0
        let reason = "Suo iPhone Proximity Auto-Wake" as CFString
        let result = IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &assertionID)
        return result == kIOReturnSuccess
    }

    /// Wakes display and safely types stored Keychain password into macOS `loginwindow` with per-keystroke lock verification.
    public func wakeAndAutoUnlock(password: String?, mode: UnlockMode) async -> UnlockExecutionResult {
        guard isScreenLocked() else {
            return .alreadyUnlocked
        }

        let wasDisplayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        wakeDisplay()

        if mode == .wakeOnly {
            return .wokeDisplayOnly
        }

        guard isAccessibilityTrusted(prompt: false) else {
            return .missingAccessibilityPermission
        }

        guard let password, !password.isEmpty else {
            return .missingPassword
        }

        // Give loginwindow time to wake display and focus the NSSecureTextField
        let wakeSettleNs: UInt64 = wasDisplayAsleep ? 480_000_000 : 180_000_000
        try? await Task.sleep(nanoseconds: wakeSettleNs)

        guard isScreenLocked() else {
            return .alreadyUnlocked
        }

        if wasDisplayAsleep {
            // Benign Shift tap ensures loginwindow input field activates without inserting characters or re-sleeping
            postModifierTap(keyCode: KeyCodeMapper.kVK_Shift, flag: .maskShift)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        guard isScreenLocked() else {
            return .abortedScreenAlreadyUnlocked
        }

        // Select-all (Cmd+A) so if any stray character was typed earlier, the first character replaces it cleanly
        postKeyCombo(keyCode: KeyCodeMapper.kVK_ANSI_A, flags: [.maskCommand])
        try? await Task.sleep(nanoseconds: 25_000_000)

        let specs = KeyCodeMapper.mapPassword(password)
        let source = CGEventSource(stateID: .hidSystemState)

        for spec in specs {
            // CRITICAL SAFETY CHECK: abort immediately if Touch ID or Watch unlocked the screen mid-stream!
            guard isScreenLocked() else {
                return .abortedScreenAlreadyUnlocked
            }

            postKeyStrokeSpec(spec, source: source)
            try? await Task.sleep(nanoseconds: 15_000_000)
        }

        guard isScreenLocked() else {
            return .abortedScreenAlreadyUnlocked
        }

        postVirtualKey(KeyCodeMapper.kVK_Return, flags: [], source: source)
        return .injectedPassword
    }

    // MARK: - Low-level CGEvent Helpers

    private func postKeyStrokeSpec(_ spec: KeyStrokeSpec, source: CGEventSource?) {
        switch spec {
        case .virtualKey(let code, let shift):
            if shift {
                if let shiftDown = CGEvent(keyboardEventSource: source, virtualKey: KeyCodeMapper.kVK_Shift, keyDown: true) {
                    shiftDown.flags = .maskShift
                    shiftDown.post(tap: .cghidEventTap)
                }
                postVirtualKey(code, flags: .maskShift, source: source)
                if let shiftUp = CGEvent(keyboardEventSource: source, virtualKey: KeyCodeMapper.kVK_Shift, keyDown: false) {
                    shiftUp.flags = []
                    shiftUp.post(tap: .cghidEventTap)
                }
            } else {
                postVirtualKey(code, flags: [], source: source)
            }

        case .unicode(var utf16Units):
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return
            }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
            up.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func postVirtualKey(_ keyCode: CGKeyCode, flags: CGEventFlags, source: CGEventSource?) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        postVirtualKey(keyCode, flags: flags, source: source)
    }

    private func postModifierTap(keyCode: CGKeyCode, flag: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = flag
            up.flags = []
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
