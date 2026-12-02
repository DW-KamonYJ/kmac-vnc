import Foundation
import IOKit.pwr_mgt
import RFBCore

/// Keeps the Mac from *idle* system sleep — a sleeping Mac drops off the network and nobody can
/// connect. The display still sleeps, and closing a laptop lid still sleeps (hardware).
enum SleepGuard {
    private static var assertion = IOPMAssertionID(0)
    private static let lock = NSLock()

    static func preventIdleSleep(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on, assertion == 0 {
            let rc = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "KMacVNC: stay reachable for remote viewers" as CFString, &assertion)
            if rc != kIOReturnSuccess { assertion = 0; RFBLog.warn("could not prevent idle sleep (\(rc))") }
        } else if !on, assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        RFBLog.info("idle system sleep: \(on ? "prevented" : "allowed")")
    }
}
