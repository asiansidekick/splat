import simd

/// Where a newly added model stands. Kept apart from ARKit so the Mac tests can check it.
/// Phil, 2026-11-28: "people are normally looking down at their device, place scans lower".
/// Phil, 2026-11-29: "Models keep loading above me and too close, place them on the floor". Every new model now stands on
/// the floor (never on a table or at eye height), where the line a little below the middle of the screen meets it, at
/// least 1.8 m away, and further back when it is too big to be seen whole from there.
enum PlacementMath {
    /// How far down the screen the model lands (0 top, 1 bottom): a little below the middle.
    static let lookPoint: Double = 0.65
    /// A new model starts between these distances along the floor...
    static let nearest: Float = 1.8
    static let furthest: Float = 4
    /// ...and is pushed back no further than this to be seen whole.
    static let furthestToFit: Float = 7
    /// With no floor found, the floor is this far below the phone (held at chest height to look down at it).
    static let below: Float = 1.4
    /// A surface found this far below the phone is taken as the floor (a table top is nearer the phone than this).
    static let floorDrop: ClosedRange<Float> = 0.9...2.3
    /// The most a model fills of the picture's height or width when it lands.
    static let fill: Float = 0.8

    /// Whether a surface at height `y` can be the floor seen from a phone at `camera`.
    static func isFloor(camera: SIMD3<Float>, y: Float) -> Bool {
        floorDrop.contains(camera.y - y)
    }

    /// The floor's height: the lowest of the surfaces found that can be the floor, else `below` under the phone.
    static func floorHeight(camera: SIMD3<Float>, found: [Float]) -> (y: Float, found: Bool) {
        if let lowest = found.filter({ isFloor(camera: camera, y: $0) }).min() { return (lowest, true) }
        return (camera.y - below, false)
    }

    /// The spot on the floor where a model lands: where `look` (the line of sight a little below the middle of the
    /// screen) meets the floor, kept between `nearest` and `furthest` along the floor. Looking level or up, `furthest`;
    /// looking straight down, `nearest` towards `ahead` (the way the phone faces on the floor plan).
    static func spot(camera: SIMD3<Float>, look: SIMD3<Float>, ahead: SIMD3<Float>, floorY: Float) -> SIMD3<Float> {
        var level = SIMD3(look.x, 0, look.z)
        let across = simd_length(level)
        if across < 0.05 {
            level = SIMD3(ahead.x, 0, ahead.z)
            level = simd_length(level) > 0.01 ? simd_normalize(level) : SIMD3(0, 0, -1)
        } else {
            level /= across
        }
        let drop = max(camera.y - floorY, 0.1)
        var distance = furthest
        if look.y < -0.001 { distance = across < 0.05 ? nearest : drop * across / -look.y }
        distance = min(max(distance, nearest), furthest)
        var spot = camera + level * distance
        spot.y = floorY
        return spot
    }

    /// How much of the view the screen shows each way, as tangents of half the angle (wide, high): the camera picture
    /// fills the screen and the screen's own shape crops it. `long` and `short` are the camera picture's own
    /// tangents, along its long and short side; `aspect` is the screen's width over its height.
    static func visibleTangents(long: Float, short: Float, aspect: Float) -> (wide: Float, high: Float) {
        guard aspect > 0, long > 0, short > 0 else { return (0.3, 0.3) }
        let (wide, high) = aspect < 1 ? (short, long) : (long, short)
        return (min(wide, high * aspect), min(high, wide / aspect))
    }

    /// How far along the floor a model `height` tall and `width` wide must stand from a phone `eye` above the floor so
    /// that all of it shows within `fill` of the screen's height and width (the phone tilts up or down to it).
    static func fitDistance(height: Float, width: Float, eye: Float, wide: Float, high: Float) -> Float {
        let allowedHigh = 2 * atan(high) * fill
        let allowedWide = 2 * atan(wide) * fill
        func fits(_ d: Float) -> Bool {
            let tall = atan2(eye, d) + atan2(height - eye, d)
            let across = 2 * atan2(width / 2, d)
            return tall <= allowedHigh && across <= allowedWide
        }
        var low: Float = 0.2, top = furthestToFit
        if fits(low) { return low }
        if !fits(top) { return top }
        for _ in 0..<32 {
            let mid = (low + top) / 2
            if fits(mid) { top = mid } else { low = mid }
        }
        return top
    }

    /// Phil, 2026-12-09: "when the model is placed it is outside of the top of screen, place it in the middle of the
    /// screen's view". How far along the middle of the view a model `height` tall, `width` wide and `depth` deep goes
    /// so all of it shows within `fill` of the screen, its middle on the middle of the screen: never nearer than
    /// `nearestCentred`, never further than `furthestCentred`.
    static let nearestCentred: Float = 0.8
    static let furthestCentred: Float = 12
    static func centredDistance(height: Float, width: Float, depth: Float, wide: Float, high: Float) -> Float {
        guard wide > 0, high > 0 else { return nearestCentred }
        let across = max(height / 2 / (high * fill), width / 2 / (wide * fill))
        return min(max(across + max(depth, 0) / 2, nearestCentred), furthestCentred)
    }

    /// Where a model standing at `spot` goes so it can be seen whole: pushed straight back from the phone along the
    /// floor to `distance`, never pulled nearer.
    static func pushedBack(_ spot: SIMD3<Float>, camera: SIMD3<Float>, to distance: Float) -> SIMD3<Float> {
        var away = SIMD3(spot.x - camera.x, 0, spot.z - camera.z)
        let now = simd_length(away)
        guard now > 0.01, distance > now else { return spot }
        away /= now
        return SIMD3(camera.x + away.x * distance, spot.y, camera.z + away.z * distance)
    }
}
