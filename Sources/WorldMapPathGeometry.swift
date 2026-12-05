import CoreGraphics

/// Segment clipping for the briefing's text frames
enum WorldMapPathGeometry {
    /// The part of the segment from `a` to `b` inside `r` (Liang and Barsky's
    /// clipping), or nil where none of it is: how far a frame line runs
    /// through a briefing task text's box
    static func clipSegment(_ a: CGPoint, _ b: CGPoint, to r: CGRect) -> (CGPoint, CGPoint)? {
        if r.contains(a), r.contains(b) { return (a,b) }
        let dx = b.x - a.x, dy = b.y - a.y
        var low: CGFloat = 0, high: CGFloat = 1
        for (p,q): (CGFloat, CGFloat) in [(-dx,a.x-r.minX),(dx,r.maxX-a.x),(-dy,a.y-r.minY),(dy,r.maxY-a.y)] {
            if p == 0 { if q < 0 { return nil } }
            else {
                let ratio = q / p
                if p < 0 { if ratio > high { return nil }; low = max(low,ratio) }
                else { if ratio < low { return nil }; high = min(high,ratio) }
            }
        }
        return (CGPoint(x: a.x + low * dx, y: a.y + low * dy), CGPoint(x: a.x + high * dx, y: a.y + high * dy))
    }
}
