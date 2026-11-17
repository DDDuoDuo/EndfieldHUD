import Foundation

enum MapPinStyle: String, Codable, CaseIterable {
    case yellow, green, player
    var next: Self {
        switch self {
        case .yellow: return .green
        case .green: return .player
        case .player: return .yellow
        }
    }
}

struct MapPin: Codable, Equatable, Identifiable {
    let id: UUID
    let x: Double
    let y: Double
    let createdAt: Date
    let style: MapPinStyle
    /// A clock's time zone (an IANA ID, or `systemZone` for this computer's
    /// clock) and its listed city's id; a pin without a zone is a free pin of
    /// 1.3.1 and earlier, which the store clears (DESIGN §2: pins are time zones).
    let zone: String?
    let city: String?
    /// The zone of this computer's clock, which follows the system time zone.
    static let systemZone = "system"
    /// A saved zone or city id: 1 to this many printable ASCII characters.
    static let maximumTagLength = 64

    init(id: UUID, x: Double, y: Double, createdAt: Date, style: MapPinStyle = .yellow, zone: String? = nil, city: String? = nil) {
        self.id = id; self.x = x; self.y = y; self.createdAt = createdAt; self.style = style; self.zone = zone; self.city = city
    }
    private enum CodingKeys: String, CodingKey { case id, x, y, createdAt, style, zone, city }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        x = try values.decode(Double.self, forKey: .x); y = try values.decode(Double.self, forKey: .y)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        // The additive field leaves all earlier version-1...4 pins readable.
        style = try values.decodeIfPresent(MapPinStyle.self, forKey: .style) ?? .yellow
        zone = try values.decodeIfPresent(String.self, forKey: .zone)
        city = try values.decodeIfPresent(String.self, forKey: .city)
    }

    /// An absent zone or city, or one of 1 to `maximumTagLength` printable ASCII characters.
    static func isValidTag(_ value: String?) -> Bool {
        guard let value else { return true }
        return (1...maximumTagLength).contains(value.unicodeScalars.count) && value.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
    }
}

struct WorldMapViewport: Codable, Equatable {
    /// The redesigned map zooms out to the whole world (1×, spec §3.18).
    static let minZoom = 1.0
    /// v1.2.0's floor. That release refuses a saved camera below it, so the
    /// archive keeps this zoom in `viewport` and the wider one beside it.
    static let legacyMinZoom = 2.1
    static let maxZoom = 128.0
    static let defaultZoom = 3.0
    static let defaultCenterX = (114.0579 + 180) / 360
    static let defaultCenterY = (90 - 22.5431) / 180
    var centerX: Double = defaultCenterX
    var centerY: Double = defaultCenterY
    var zoom: Double = defaultZoom

    /// View-independent bounds. The renderer additionally constrains Y for the
    /// visible aspect ratio so panning cannot expose space outside the world.
    func normalized() throws -> WorldMapViewport {
        guard centerX.isFinite, centerY.isFinite, zoom.isFinite else {
            throw WorldMapStoreError.invalidCoordinates
        }
        return WorldMapViewport(centerX: WorldMapStore.wrappedX(centerX),
                                centerY: min(1, max(0, centerY)), zoom: min(Self.maxZoom, max(Self.minZoom, zoom)))
    }
}

enum WorldMapStoreError: LocalizedError {
    case invalidCoordinates, pinLimit, invalidRecord, newerVersion, changedOnDisk
    case persistence(String)

    var errorDescription: String? {
        switch self {
        case .invalidCoordinates: return L10n.text("The map position is invalid", "地图位置无效")
        case .pinLimit:
            return L10n.text("The map can hold up to \(WorldMapStore.maximumPinCount) pins. Remove a pin before adding another",
                             "地图最多可放置 \(WorldMapStore.maximumPinCount) 个标记，请先删除一个标记再添加")
        case .invalidRecord: return L10n.text("The saved map could not be read. The original data has been preserved", "无法读取已保存的地图，原始数据已保留")
        case .newerVersion: return L10n.text("This map was saved by a newer version of EndfieldHUD", "此地图由较新版本的 EndfieldHUD 保存")
        case .changedOnDisk: return L10n.text("The map changed outside this window. Reopen EndfieldHUD before editing it", "地图已在外部更改，请重新打开 EndfieldHUD 后再编辑")
        case .persistence(let detail): return L10n.text("The map could not be saved or opened: ", "无法保存或打开地图：") + detail
        }
    }
}

/// Small, bounded metadata only. Terrain and rendered tiles never enter this
/// archive. There are no timers, polling, or idle disk operations.
final class WorldMapStore {
    static let maximumPinCount = 128
    static let maximumArchiveBytes = 256 * 1024
    private(set) var pins: [MapPin] = []
    private(set) var viewport = WorldMapViewport()

    private let fileURL: URL
    private var persistedData: Data?
    private struct Archive: Codable {
        let version: Int; let pins: [MapPin]; let viewport: WorldMapViewport
        /// A zoom below `legacyMinZoom` (absent otherwise). v1.2.0 ignores it
        /// and drops it on its next save, which leaves `legacyMinZoom`.
        var wideZoom: Double? = nil

        static func current(pins: [MapPin], viewport: WorldMapViewport) -> Archive {
            guard viewport.zoom < WorldMapViewport.legacyMinZoom else { return Archive(version: 4, pins: pins, viewport: viewport) }
            var stored = viewport; stored.zoom = WorldMapViewport.legacyMinZoom
            return Archive(version: 4, pins: pins, viewport: stored, wideZoom: viewport.zoom)
        }
        /// The saved camera: `wideZoom` applies while `viewport` still holds the floor it replaced.
        var camera: WorldMapViewport {
            guard version >= 4, let wideZoom, wideZoom.isFinite, wideZoom >= WorldMapViewport.minZoom,
                  wideZoom < WorldMapViewport.legacyMinZoom, viewport.zoom == WorldMapViewport.legacyMinZoom else { return viewport }
            var value = viewport; value.zoom = wideZoom
            return value
        }
    }
    private struct Version: Decodable { let version: Int }
    private static let diagnosticDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("EndfieldHUD-WorldMap-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    static func applicationDirectory() -> URL {
        if CommandLine.arguments.contains(where: {
            $0 == "--ui-test" || $0.hasSuffix("smoke-test") || $0.hasPrefix("--render-")
        }) { return diagnosticDirectory }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("EndfieldCharge/WorldMap", isDirectory: true)
    }

    init(directory: URL) throws {
        fileURL = directory.appendingPathComponent("map.json")
        guard let data = try Self.openArchive(at: fileURL, maximumBytes: Self.maximumArchiveBytes) else { return }
        let archive = try Self.decode(data)
        pins = archive.pins
        viewport = archive.camera
        persistedData = data
        // Old starting cameras are upgraded once, keeping custom views.
        // Schema 4 lets users later choose either previous default zoom
        // without resetting it on each launch. The same one write clears
        // the pins without a zone (below), on any open that finds one.
        let oldDefault = (archive.version == 2 && archive.viewport == WorldMapViewport(zoom: 24))
            || (archive.version == 3 && archive.viewport == WorldMapViewport(zoom: 72))
        // Pins are time zones (DESIGN §2): every pin without one (a free pin
        // of 1.3.1 and earlier) is cleared in the same one write, and the
        // camera stays. Nothing marks it, so pins an older build adds later go too.
        let kept = pins.filter { $0.zone != nil }
        if archive.version < 4 || kept.count != pins.count {
            let next = archive.version == 1 || oldDefault ? WorldMapViewport() : viewport
            try commit(pins: kept, viewport: next)
        }
    }

    /// A clock's pin (`zone` and `city` as `MapPin` keeps them) at its
    /// place, yellow; older builds read it as a free pin there.
    @discardableResult
    func addClock(zone: String, city: String?, x: Double, y: Double) throws -> MapPin {
        guard x.isFinite, y.isFinite else { throw WorldMapStoreError.invalidCoordinates }
        guard MapPin.isValidTag(zone), MapPin.isValidTag(city) else { throw WorldMapStoreError.invalidRecord }
        guard pins.count < Self.maximumPinCount else { throw WorldMapStoreError.pinLimit }
        let pin = MapPin(id: UUID(), x: Self.wrappedX(x), y: min(1, max(0, y)), createdAt: Date(), zone: zone, city: city)
        try commit(pins: pins + [pin], viewport: viewport)
        return pin
    }

    func removePin(id: UUID) throws {
        guard pins.contains(where: { $0.id == id }) else { return }
        try commit(pins: pins.filter { $0.id != id }, viewport: viewport)
    }

    /// A style change is one explicit metadata edit. Preserve placement and
    /// identity, and publish it only after the same atomic archive write succeeds.
    @discardableResult
    func cyclePinStyle(id: UUID) throws -> MapPin? {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return nil }
        let original = pins[index]
        let updated = MapPin(id: original.id, x: original.x, y: original.y,
                             createdAt: original.createdAt, style: original.style.next, zone: original.zone, city: original.city)
        var next = pins; next[index] = updated
        try commit(pins: next, viewport: viewport)
        return updated
    }

    /// Call once at the end of a drag/zoom gesture rather than for each frame.
    /// Repeated identical values do not touch the filesystem.
    func setViewport(_ value: WorldMapViewport) throws {
        let next = try value.normalized()
        guard next != viewport else { return }
        try commit(pins: pins, viewport: next)
    }

    static func wrappedX(_ x: Double) -> Double {
        let remainder = x.truncatingRemainder(dividingBy: 1)
        let wrapped = remainder < 0 ? remainder + 1 : remainder
        // A tiny negative remainder may round up to exactly one. Both seams
        // represent the same point, but archives use the canonical near seam.
        return wrapped >= 1 ? 0 : wrapped
    }

    private func commit(pins nextPins: [MapPin], viewport nextViewport: WorldMapViewport) throws {
        let data = try Self.encodeArchive(Archive.current(pins: nextPins, viewport: nextViewport))
        try Self.commitArchive(data, to: fileURL, persisted: persistedData, maximumBytes: Self.maximumArchiveBytes)
        // Update memory only after the atomic replacement succeeds.
        pins = nextPins
        viewport = nextViewport
        persistedData = data
    }

    /// Sorted-key JSON, as the map's stores save it.
    static func encodeArchive<Value: Encodable>(_ value: Value) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(value)
        } catch { throw WorldMapStoreError.persistence(error.localizedDescription) }
    }

    /// The guarded write shared by the map's stores: a file changed since
    /// `persisted` is refused, data over `maximumBytes` is invalid, and the file
    /// is replaced atomically. Callers update memory only after it returns.
    static func commitArchive(_ data: Data, to fileURL: URL, persisted: Data?, maximumBytes: Int) throws {
        do {
            guard try readArchive(at: fileURL, maximumBytes: maximumBytes) == persisted else { throw WorldMapStoreError.changedOnDisk }
            guard data.count <= maximumBytes else { throw WorldMapStoreError.invalidRecord }
            try data.write(to: fileURL, options: [.atomic])
        } catch let error as WorldMapStoreError { throw error }
        catch { throw WorldMapStoreError.persistence(error.localizedDescription) }
    }

    /// Opens a map store's file: creates its folder, then the bounded read. Any
    /// failure is a `WorldMapStoreError`.
    static func openArchive(at fileURL: URL, maximumBytes: Int) throws -> Data? {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try readArchive(at: fileURL, maximumBytes: maximumBytes)
        } catch let error as WorldMapStoreError { throw error }
        catch { throw WorldMapStoreError.persistence(error.localizedDescription) }
    }

    /// The bounded read shared by the map's stores: nil when the file is
    /// missing, `invalidRecord` when it is not a regular file or is too large.
    static func readArchive(at fileURL: URL, maximumBytes: Int) throws -> Data? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        // A store keeps one URL, and off the main run loop it never drops the
        // values it cached at open, so every save reads the file's type and size afresh.
        var current = fileURL
        current.removeAllCachedResourceValues()
        let values = try current.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true,
              (values.fileSize ?? maximumBytes + 1) <= maximumBytes else {
            throw WorldMapStoreError.invalidRecord
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw WorldMapStoreError.invalidRecord }
        return data
    }

    private static func decode(_ data: Data) throws -> Archive {
        try decodeArchive(data, currentVersion: 4) { (archive: Archive, version) in
            guard archive.pins.count <= maximumPinCount,
                  Set(archive.pins.map(\.id)).count == archive.pins.count,
                  archive.pins.allSatisfy({
                      $0.x.isFinite && $0.y.isFinite && $0.createdAt.timeIntervalSinceReferenceDate.isFinite
                          && $0.x >= 0 && $0.x < 1 && $0.y >= 0 && $0.y <= 1
                  }),
                  archive.pins.allSatisfy({ MapPin.isValidTag($0.zone) && MapPin.isValidTag($0.city) }) else { return false }
            if version == 1 {
                let camera = archive.viewport
                return camera.centerX.isFinite && camera.centerY.isFinite && camera.zoom.isFinite
                    && camera.centerX >= 0 && camera.centerX < 1 && (0...1).contains(camera.centerY)
                    && (1...16).contains(camera.zoom)
            }
            return try archive.viewport.normalized() == archive.viewport
        }
    }

    /// The versioned read shared by the map's stores: a version above
    /// `currentVersion` is `newerVersion`, one below 1 `invalidRecord`; then the
    /// record is decoded and `isValid` checks it with its version. A
    /// `WorldMapStoreError` passes through; any other failure is `invalidRecord`.
    static func decodeArchive<Value: Decodable>(_ data: Data, currentVersion: Int,
                                                isValid: (Value, Int) throws -> Bool) throws -> Value {
        do {
            let decoder = JSONDecoder()
            let version = try decoder.decode(Version.self, from: data).version
            guard version <= currentVersion else { throw WorldMapStoreError.newerVersion }
            guard version >= 1 else { throw WorldMapStoreError.invalidRecord }
            let value = try decoder.decode(Value.self, from: data)
            guard try isValid(value, version) else { throw WorldMapStoreError.invalidRecord }
            return value
        } catch let error as WorldMapStoreError { throw error }
        catch { throw WorldMapStoreError.invalidRecord }
    }
}
