import Foundation
import CoreGraphics

/// Generalized, static Earth elevations. The app loads compact paths once; it
/// neither downloads terrain nor computes contours while the HUD is running.
struct WorldMapTerrain {
    static let worldSize = CGSize(width: 1024, height: 512)
    static let attribution = "Earth relief · NOAA ETOPO 2022"
    let bands: [WorldMapTerrainBand]
    let vertexCount: Int

    static let maximumBytes = 3 * 1024 * 1024

    static func load() throws -> WorldMapTerrain {
        try WorldMapTerrain(data: WorldMapBinaryReader.bundledData("WorldMap/Terrain.bin", bytes: 12...maximumBytes))
    }

    static func load(from url: URL) throws -> WorldMapTerrain {
        try WorldMapTerrain(data: WorldMapBinaryReader.data(at: url, bytes: 12...maximumBytes))
    }

    init(data: Data) throws {
        guard (12...Self.maximumBytes).contains(data.count),
              data.prefix(8) == Data("EHUDMAP1".utf8) else { throw WorldMapResourceError.invalidData }
        var reader = WorldMapBinaryReader(data: data, offset: 8, failure: WorldMapResourceError.invalidData)
        let bandCount = Int(try reader.uint32())
        guard (1...32).contains(bandCount) else { throw WorldMapResourceError.invalidData }
        var decoded: [WorldMapTerrainBand] = []
        var pointCount = 0
        var pathCount = 0
        for _ in 0..<bandCount {
            let elevation = Int(Int32(bitPattern: try reader.uint32()))
            let lineCount = Int(try reader.uint32())
            let fillCount = Int(try reader.uint32())
            guard (-12000...12000).contains(elevation), lineCount <= 20000, fillCount <= 20000,
                  pathCount + lineCount + fillCount <= 40000 else { throw WorldMapResourceError.invalidData }
            pathCount += lineCount + fillCount
            let contours = CGMutablePath()
            let fills = CGMutablePath()
            for index in 0..<(lineCount + fillCount) {
                let closed = try reader.byte()
                let count = Int(try reader.uint32())
                guard closed <= 1, count >= 2, count <= 150000,
                      pointCount + count <= 150000 else { throw WorldMapResourceError.invalidData }
                pointCount += count
                let path = index < lineCount ? contours : fills
                for pointIndex in 0..<count {
                    let x = CGFloat(try reader.uint16()) / 65535 * Self.worldSize.width
                    let y = CGFloat(try reader.uint16()) / 65535 * Self.worldSize.height
                    let point = CGPoint(x: x, y: y)
                    if pointIndex == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                if closed == 1 { path.closeSubpath() }
            }
            decoded.append(WorldMapTerrainBand(elevation: elevation, contourPath: contours,
                                                fillPath: fillCount == 0 ? nil : fills))
        }
        guard reader.offset == data.count else { throw WorldMapResourceError.invalidData }
        bands = decoded
        vertexCount = pointCount
    }
}

struct WorldMapTerrainBand {
    /// Metres above/below sea level. Negative bands are bathymetric contours.
    let elevation: Int
    let contourPath: CGPath
    /// Land above this elevation. Render using even-odd fill to retain lakes
    /// and interior depressions; negative elevation bands deliberately omit it.
    let fillPath: CGPath?
}
