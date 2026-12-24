import Foundation

/// A clock, as the HUD shows it.
public enum HUDClock {
    /// The clock of a recording, as `m:ss`.
    ///
    /// - Parameter seconds: the length of the recording.
    /// - Returns: the clock, as it is drawn.
    public static func string(for seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    /// The length of a finished take, as the transcript card shows it.
    ///
    /// The running clock counts whole seconds from 0:00, which is right while
    /// the take is going. A finished take under a second would read 0:00, a
    /// recording of nothing, so it shows no length.
    ///
    /// - Parameter seconds: the length of the recording.
    /// - Returns: the clock, or `nil` for a take under a second.
    public static func takeLength(_ seconds: TimeInterval) -> String? {
        seconds >= 1 ? string(for: seconds) : nil
    }
}
