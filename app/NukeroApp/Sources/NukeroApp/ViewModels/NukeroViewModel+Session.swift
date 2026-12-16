import Foundation

extension NukeroViewModel {
    /// When the current protection session began (the sing-box daemon's start), or `nil` while
    /// protection is off. Cheap enough (one `sysctl`) to call from a once-a-second `TimelineView`.
    public var protectionSessionStart: Date? {
        guard isProtectionActive, let pid = status.singboxRunning.pid, pid > 0 else { return nil }
        return ProcessStartTime.startDate(pid: Int32(clamping: pid))
    }
}
