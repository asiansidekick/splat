import simd

/// Where a newly added model stands (Phil, 2026-11-28: "people are normally looking down at their device, place scans
/// lower in a person's field of view"). Kept apart from ARKit so the Mac tests can check it.
enum PlacementMath {
    /// How far down the picture the surface is looked for (0 top, 1 bottom): a little below the middle.
    static let lookPoint: Double = 0.65
    /// Without a surface: this far ahead along the ground...
    static let ahead: Float = 1.5
    /// ...and this far below the phone, about where the floor is for someone standing with the phone in front of them.
    static let below: Float = 1.3

    /// A surface found under the look point is used when it is below the phone and no more than 4 m away.
    static func accepts(camera: SIMD3<Float>, surface: SIMD3<Float>) -> Bool {
        let drop = camera.y - surface.y
        let away = simd_length(SIMD2(surface.x - camera.x, surface.z - camera.z))
        return drop >= 0.25 && away <= 4
    }

    /// The spot the model's bottom stands on.
    static func spot(camera: SIMD3<Float>, forward: SIMD3<Float>, surface: SIMD3<Float>?) -> SIMD3<Float> {
        if let surface, accepts(camera: camera, surface: surface) { return surface }
        var level = SIMD3(forward.x, 0, forward.z)
        level = simd_length(level) > 0.01 ? simd_normalize(level) : SIMD3(0, 0, -1)
        var spot = camera + level * ahead
        // A floor found further away still gives the floor's height.
        if let surface, camera.y - surface.y >= 0.25 { spot.y = surface.y } else { spot.y = camera.y - below }
        return spot
    }
}
