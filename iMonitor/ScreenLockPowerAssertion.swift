//
//  ScreenLockPowerAssertion.swift
//  iMonitor
//
//  Keeps the Mac fully awake while the screen lock is up, so background work
//  (builds, downloads, renders) keeps running while the user is away.
//

import Foundation
import IOKit.pwr_mgt

/// Holds the system awake for the whole lock. Two layers are used because they
/// cover different mechanisms:
///
/// - A user-initiated `ProcessInfo` activity keeps iMonitor out of App Nap and
///   tells the scheduler its timers are user-visible work. Without it the
///   network/system samplers fall to background cadence while the panel is
///   hidden behind the lock.
/// - IOPM assertions are the kernel power-management contract. They appear in
///   `pmset -g assertions` and stop idle system sleep, display dimming and disk
///   parking for as long as the lock is up.
///
/// Assertions persist until `release()` — the kernel does not need them to be
/// re-asserted periodically — and are dropped by the OS if the process exits
/// first. Thermal throttling and Low Power Mode stay under macOS control.
final class ScreenLockPowerAssertion {
    private var activity: NSObjectProtocol?
    private var assertionIDs: [IOPMAssertionID] = []

    /// Acquires both layers. Safe to call again while active; the assertion
    /// types are created once per lock.
    func acquire() {
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [
                    .userInitiated,
                    .idleSystemSleepDisabled,
                    .idleDisplaySleepDisabled,
                ],
                reason: "iMonitor screen lock is active")
        }

        guard assertionIDs.isEmpty else { return }
        createAssertion(
            kIOPMAssertPreventUserIdleSystemSleep,
            name: "iMonitor screen lock: no idle system sleep")
        createAssertion(
            kIOPMAssertPreventUserIdleDisplaySleep,
            name: "iMonitor screen lock: no display dimming")
        // Keeps disks out of low-power states, so I/O-heavy background jobs do
        // not pay spin-up/parking latency. Cheap on SSDs, costs a little battery
        // on machines with a spinning disk.
        createAssertion(
            kIOPMAssertPreventDiskIdle,
            name: "iMonitor screen lock: no disk parking")

        AppLogger.info(
            "ScreenLock: keep-awake active (\(assertionIDs.count) power assertions)")
    }

    func release() {
        guard activity != nil || !assertionIDs.isEmpty else { return }
        for id in assertionIDs {
            IOPMAssertionRelease(id)
        }
        assertionIDs.removeAll()
        if let activity = activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        AppLogger.info("ScreenLock: keep-awake released")
    }

    private func createAssertion(_ type: String, name: String) {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            type as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            name as CFString,
            &id)
        guard result == kIOReturnSuccess else {
            AppLogger.warn(
                "ScreenLock: power assertion '\(name)' failed (IOReturn \(result))")
            return
        }
        assertionIDs.append(id)
    }
}
