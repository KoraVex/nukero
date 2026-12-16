import Darwin
import Foundation

/// Start time of a running process, read with `sysctl(KERN_PROC_PID)` (no privileges needed).
/// The protection session clock uses the sing-box daemon's start: it starts on `nukero on` and on
/// server activation, which is when the user's tunnel session begins.
public enum ProcessStartTime {
    public static func startDate(pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, u_int(buf.count), &info, &size, nil, 0)
        }
        guard rc == 0, size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        let seconds = TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
    }
}
