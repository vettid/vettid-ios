import Foundation

/// The system's continuous clock (it keeps counting while the phone sleeps and cannot be set), with the boot it belongs to:
/// the app lock's cover time is a point on it (IOS-PLAN §6.6, §6.9). A reading from another boot is not comparable, and the
/// extension then posts the public form.
public enum PushClock {
    /// `CLOCK_MONOTONIC`, which on Apple's systems keeps counting while the phone sleeps.
    public static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

    /// `kern.bootsessionuuid`: names this boot. Empty when it cannot be read.
    public static func boot() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8) ?? ""
    }

    /// A point [seconds] from now on the continuous clock, with this boot; nil when the boot cannot be read.
    public static func cover(in seconds: Double) -> PushCover? {
        let boot = boot()
        return boot.isEmpty ? nil : PushCover(boot: boot, at: now() + seconds)
    }
}
