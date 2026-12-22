import Foundation

extension NukeroViewModel {
    /// When the current protection session began (the sing-box daemon's start), or `nil` while
    /// protection is off. Cached per sing-box PID so `sysctl` runs at most once per daemon launch.
    public var protectionSessionStart: Date? {
        guard isProtectionActive, let pid = status.singboxRunning.pid, pid > 0 else { return nil }
        let pid32 = Int32(clamping: pid)
        if let cached = cachedProcessStart, cached.pid == pid32 {
            return cached.date
        }
        guard let date = ProcessStartTime.startDate(pid: pid32) else { return nil }
        cachedProcessStart = (pid32, date)
        return date
    }
}
