import AppKit
import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

/// Manages MacBook lid (clamshell) state, external monitor docking detection, AC/Battery power checks, and timed standby assertions.
public final class MacBookPowerManager {
    private var sleepAssertionID: IOPMAssertionID = IOPMAssertionID(0)
    private var hasActiveAssertion = false
    private var standbyTimer: DispatchSourceTimer?

    public var onSystemWake: (() -> Void)?
    public var onScreenLocked: (() -> Void)?
    public var onScreenUnlocked: (() -> Void)?

    public init() {
        registerNotifications()
    }

    deinit {
        releaseStandbyAssertion()
    }

    /// Detects if another user app (e.g. Zoom, TencentMeeting, Teams, Chrome/Safari fullscreen video, Keynote)
    /// currently holds a display-sleep-prevention assertion so Suo won't lock during video calls or presentations.
    public func activeDisplaySleepBlockerAppName() -> String? {
        var rawDict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&rawDict) == kIOReturnSuccess,
              let assertionsByPID = rawDict?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return nil
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        let ignoredSystemDaemons: Set<String> = [
            "powerd", "WindowServer", "loginwindow", "hidd", "bluetoothd",
            "UserEventAgent", "apsd", "runningboardd", "coreaudiod",
            "sharingd", "cloudd", "backupd", "mds", "mds_stores"
        ]

        for (pidNum, assertions) in assertionsByPID {
            if pidNum.int32Value == myPID { continue }
            for entry in assertions {
                guard let assertType = entry[kIOPMAssertionTypeKey as String] as? String else { continue }
                if assertType == (kIOPMAssertPreventUserIdleDisplaySleep as String)
                    || assertType == "NoDisplaySleepAssertion" {
                    let procName = (entry["Process Name"] as? String)
                        ?? NSRunningApplication(processIdentifier: pidNum.int32Value)?.localizedName
                        ?? ""
                    if !procName.isEmpty && !ignoredSystemDaemons.contains(procName) {
                        return procName
                    }
                }
            }
        }
        return nil
    }

    /// Returns true if the MacBook physical lid is closed (`AppleClamshellState == true`).
    public func isPhysicalLidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }
        return (prop as? Bool) ?? false
    }

    /// Returns true if an external non-built-in display is connected and online (MacBook Clamshell Desktop Mode).
    public func hasActiveExternalDisplay() -> Bool {
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return false
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetOnlineDisplayList(displayCount, &displays, &displayCount) == .success else {
            return false
        }
        return displays.prefix(Int(displayCount)).contains { id in
            CGDisplayIsBuiltin(id) == 0 && CGDisplayIsOnline(id) != 0
        }
    }

    /// True ONLY when the MacBook lid is closed AND it is NOT operating in docked external-display mode.
    public func isUndockedClamshellClosed() -> Bool {
        guard isPhysicalLidClosed() else { return false }
        if isOnACPower() && hasActiveExternalDisplay() {
            return false
        }
        return true
    }

    /// Returns true when MacBook is plugged into AC wall/dock power.
    public func isOnACPower() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let typeCF = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() else {
            return true
        }
        return (typeCF as String) == (kIOPMACPowerKey as String)
    }

    public var powerStatusBadge: String {
        if isOnACPower() {
            return hasActiveAssertion ? "电源常驻守候" : "外接电源"
        } else {
            return hasActiveAssertion ? "电池浅休眠守候中" : "电池供电"
        }
    }

    /// Prevents deep system sleep (allowing display sleep) while locked so CoreBluetooth can sense the user returning.
    /// - On AC power: held continuously until unlocked.
    /// - On Battery: held ONLY for `batteryStandbyMinutes`, then released so MacBook sleeps deeply in a bag.
    public func updateStandbyAssertionForLockedState(batteryStandbyMinutes: Int) {
        if isUndockedClamshellClosed() {
            releaseStandbyAssertion()
            return
        }

        let onAC = isOnACPower()
        if !onAC && batteryStandbyMinutes <= 0 {
            releaseStandbyAssertion()
            return
        }

        acquireAssertionIfNeeded(reason: onAC
            ? "Suo Proximity Unlock Standby (AC Power)"
            : "Suo Proximity Unlock Short Standby (Battery \(batteryStandbyMinutes)m)"
        )

        standbyTimer?.cancel()
        standbyTimer = nil

        if !onAC {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .seconds(batteryStandbyMinutes * 60))
            timer.setEventHandler { [weak self] in
                self?.releaseStandbyAssertion()
            }
            timer.resume()
            standbyTimer = timer
        }
    }

    public func releaseStandbyAssertion() {
        standbyTimer?.cancel()
        standbyTimer = nil

        if hasActiveAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = IOPMAssertionID(0)
            hasActiveAssertion = false
        }
    }

    private func acquireAssertionIfNeeded(reason: String) {
        guard !hasActiveAssertion else { return }
        var id: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if status == kIOReturnSuccess {
            sleepAssertionID = id
            hasActiveAssertion = true
        }
    }

    private func registerNotifications() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onSystemWake?()
        }
        wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onSystemWake?()
        }

        let distCenter = DistributedNotificationCenter.default()
        distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.onScreenLocked?()
        }
        distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseStandbyAssertion()
            self?.onScreenUnlocked?()
        }
    }
}
