import Foundation

/// v1.2.0's map pin styles, which the Terra map's dots and OEM's player
/// marker draw in (`WorldMapPinMarker`, `WorldMapPinArtwork`)
enum MapPinStyle {
    case yellow, green, player
}

enum WorldMapStoreError: LocalizedError {
    case invalidRecord, newerVersion, changedOnDisk
    case persistence(String)

    var errorDescription: String? {
        switch self {
        case .invalidRecord: return L10n.text("The saved map could not be read. The original data has been preserved", "无法读取已保存的地图，原始数据已保留")
        case .newerVersion: return L10n.text("This map was saved by a newer version of EndfieldHUD", "此地图由较新版本的 EndfieldHUD 保存")
        case .changedOnDisk: return L10n.text("The map changed outside this window. Reopen EndfieldHUD before editing it", "地图已在外部更改，请重新打开 EndfieldHUD 后再编辑")
        case .persistence(let detail): return L10n.text("The map could not be saved or opened: ", "无法保存或打开地图：") + detail
        }
    }
}

/// The shared steps of the map's saved files (Map & Operation's
/// `operations.json`, OEM's progress): a bounded open and read, a versioned
/// decode, sorted-key JSON and a guarded atomic write. Small, bounded
/// metadata only. There are no timers, polling, or idle disk operations
enum WorldMapStore {
    private struct Version: Decodable { let version: Int }
    private static let diagnosticDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("EndfieldHUD-WorldMap-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    /// The `WorldMap` folder of the app's data (`operations.json` and the
    /// clouds' cache); diagnostic runs use a temporary one
    static func applicationDirectory() -> URL {
        if CommandLine.arguments.contains(where: {
            $0 == "--ui-test" || $0.hasSuffix("smoke-test") || $0.hasPrefix("--render-")
        }) { return diagnosticDirectory }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("EndfieldCharge/WorldMap", isDirectory: true)
    }

    /// Sorted-key JSON, as the map's files are saved
    static func encodeArchive<Value: Encodable>(_ value: Value) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(value)
        } catch { throw WorldMapStoreError.persistence(error.localizedDescription) }
    }

    /// The guarded write of the map's files: a file changed since
    /// `persisted` is refused, data over `maximumBytes` is invalid, and the file
    /// is replaced atomically. Callers update memory only after it returns
    static func commitArchive(_ data: Data, to fileURL: URL, persisted: Data?, maximumBytes: Int) throws {
        do {
            guard try readArchive(at: fileURL, maximumBytes: maximumBytes) == persisted else { throw WorldMapStoreError.changedOnDisk }
            guard data.count <= maximumBytes else { throw WorldMapStoreError.invalidRecord }
            try data.write(to: fileURL, options: [.atomic])
        } catch let error as WorldMapStoreError { throw error }
        catch { throw WorldMapStoreError.persistence(error.localizedDescription) }
    }

    /// Opens a map file: creates its folder, then the bounded read. Any
    /// failure is a `WorldMapStoreError`
    static func openArchive(at fileURL: URL, maximumBytes: Int) throws -> Data? {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try readArchive(at: fileURL, maximumBytes: maximumBytes)
        } catch let error as WorldMapStoreError { throw error }
        catch { throw WorldMapStoreError.persistence(error.localizedDescription) }
    }

    /// The bounded read of the map's files: nil when the file is
    /// missing, `invalidRecord` when it is not a regular file or is too large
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

    /// The versioned read of the map's files: a version above
    /// `currentVersion` is `newerVersion`, one below 1 `invalidRecord`; then the
    /// record is decoded and `isValid` checks it with its version. A
    /// `WorldMapStoreError` passes through; any other failure is `invalidRecord`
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
