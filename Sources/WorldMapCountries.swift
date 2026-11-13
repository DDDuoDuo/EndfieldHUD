import Foundation
import CoreGraphics

/// Static Natural Earth polygons prepared during development. No geocoding,
/// boundary download or polygon simplification is performed by the app.
struct WorldMapCountries {
    static let worldSize = CGSize(width: 1024, height: 512)
    static let attribution = "Country outlines / Natural Earth; China / WGII, AMap"
    static let maximumBytes = 1024 * 1024
    static let maximumVertices = 120000
    let countries: [WorldMapCountry]
    let vertexCount: Int

    static func load() throws -> WorldMapCountries {
        try WorldMapCountries(data: WorldMapBinaryReader.bundledData("WorldMap/Countries.bin", bytes: 12...maximumBytes))
    }

    static func load(from url: URL) throws -> WorldMapCountries {
        try WorldMapCountries(data: WorldMapBinaryReader.data(at: url, bytes: 12...maximumBytes))
    }

    init(data: Data) throws {
        guard (12...Self.maximumBytes).contains(data.count), data.prefix(8) == Data("EHUDCTY1".utf8) else {
            throw WorldMapResourceError.invalidData
        }
        var reader = WorldMapBinaryReader(data: data, offset: 8, failure: WorldMapResourceError.invalidData)
        let count = Int(try reader.uint32())
        guard (1...512).contains(count) else { throw WorldMapResourceError.invalidData }
        var decoded: [WorldMapCountry] = []
        var identifiers = Set<String>()
        var totalVertices = 0, totalComponents = 0, totalRings = 0
        for _ in 0..<count {
            let identifier = try reader.string(length: Int(try reader.byte()), maximum: 12)
            guard identifier.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                  identifiers.insert(identifier).inserted else { throw WorldMapResourceError.invalidData }
            let name = try reader.string(length: Int(try reader.uint16()), maximum: 128)
            let componentCount = Int(try reader.uint32())
            guard componentCount > 0, componentCount <= 8192, totalComponents + componentCount <= 10000 else {
                throw WorldMapResourceError.invalidData
            }
            totalComponents += componentCount
            var components: [WorldMapCountryComponent] = []
            let fullPath = CGMutablePath()
            for _ in 0..<componentCount {
                let ringCount = Int(try reader.uint32())
                guard ringCount > 0, ringCount <= 1024, totalRings + ringCount <= 20000 else { throw WorldMapResourceError.invalidData }
                totalRings += ringCount
                let componentPath = CGMutablePath()
                for _ in 0..<ringCount {
                    let pointCount = Int(try reader.uint32())
                    guard pointCount >= 3, pointCount <= Self.maximumVertices,
                          totalVertices + pointCount <= Self.maximumVertices else { throw WorldMapResourceError.invalidData }
                    totalVertices += pointCount
                    for index in 0..<pointCount {
                        let rawX = try reader.uint32(), rawY = try reader.uint32()
                        guard rawX <= 16777215, rawY <= 16777215 else { throw WorldMapResourceError.invalidData }
                        let point = CGPoint(x: CGFloat(rawX) / 16777215 * Self.worldSize.width,
                                            y: CGFloat(rawY) / 16777215 * Self.worldSize.height)
                        if index == 0 { componentPath.move(to: point) } else { componentPath.addLine(to: point) }
                    }
                    componentPath.closeSubpath()
                }
                let bounds = componentPath.boundingBoxOfPath
                guard !bounds.isNull, !bounds.isEmpty else { throw WorldMapResourceError.invalidData }
                components.append(WorldMapCountryComponent(path: componentPath, bounds: bounds))
                fullPath.addPath(componentPath)
            }
            decoded.append(WorldMapCountry(id: identifier, name: name, path: fullPath,
                                           bounds: fullPath.boundingBoxOfPath, components: components))
        }
        guard reader.offset == data.count else { throw WorldMapResourceError.invalidData }
        countries = decoded
        vertexCount = totalVertices
    }
}

struct WorldMapCountry {
    let id: String
    let name: String
    /// All country components and holes. Use even-odd filling.
    let path: CGPath
    let bounds: CGRect
    /// Individual islands / mainland pieces, allowing close-view culling even
    /// for a country with distant components on both sides of the world seam.
    let components: [WorldMapCountryComponent]
}

struct WorldMapCountryComponent {
    /// One exterior and its interior holes. Use even-odd filling.
    let path: CGPath
    let bounds: CGRect
}
