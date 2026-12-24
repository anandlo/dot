import Foundation

/// The Wave row's opacity curve over the shared ``MeterRamp`` stops. It rises
/// faster than its height, so a quiet bar is present without being loud.
public enum WaveInk {
    /// The level at which the row reaches its speech gold.
    public static let speechPosition: Double = 0.52
    /// The level at which the row is at its brightest ordinary gold.
    public static let tipPosition: Double = 0.70

    /// The three body stops a material draws with, from the shared ramp.
    public static func stops(for material: HUDMaterial) -> (
        floor: MeterTint, speech: MeterTint, tip: MeterTint
    ) {
        let ramp = MeterRamp.stops(for: material)
        return (ramp.floor, ramp.body, ramp.peak)
    }

    /// The tint of one bar, from its height on the fixed `0...1` scale.
    public static func tint(level: Double, material: HUDMaterial) -> MeterTint {
        let height = min(max(level, 0), 1)
        let colour = MeterRamp.rgb(level: height, material: material)
        let rise = material == .black ? 0.55 : 0.45
        let base = material == .black ? 0.34 : 0.55
        let gain = material == .black ? 0.66 : 0.45
        return MeterTint(
            red: colour.red,
            green: colour.green,
            blue: colour.blue,
            opacity: base + gain * min(1, height / rise)
        )
    }
}
