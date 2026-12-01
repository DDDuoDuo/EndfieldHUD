import Metal
import QuartzCore
import CoreGraphics

/// The Metal frame pieces the map's briefing and the OEM 3D Map share, on
/// the app's one device and queue (`HUDMetalDevice`): the drawable's formats
/// and the layer they draw into.
enum HUDMetalFrames {
    /// Drawables and resolve targets: 8-bit BGRA tagged sRGB (the shaders
    /// encode sRGB themselves), and 16-bit depth.
    static let colourFormat = MTLPixelFormat.bgra8Unorm
    static let depthFormat = MTLPixelFormat.depth16Unorm

    /// A Metal layer for a `side` px drawable, hidden until its first frame.
    /// `opaque`: its frames cover it (the briefing); else they are clear
    /// where nothing is drawn, premultiplied, over what lies under the layer
    /// (the 3D Map over its well). The first layer a process makes loads Core
    /// Animation's Metal support (about 1 to 5 ms on this M2), so the
    /// programs' compiles make one first, off any click.
    static func makeLayer(side: Int, opaque: Bool) -> CAMetalLayer {
        let metal = CAMetalLayer()
        HUDMotion.perform {
            metal.pixelFormat = colourFormat
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.framebufferOnly = true
            metal.isOpaque = opaque
            metal.drawableSize = CGSize(width: side, height: side)
            metal.isHidden = true
        }
        return metal
    }
}
