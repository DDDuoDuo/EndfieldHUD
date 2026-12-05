import Compression
import Foundation

/// Little-endian reads of the prepared map resources (Terra.bin and its fog,
/// emblem and operation-code files) and of OEM's files. Every read is
/// bounds-checked and throws the loader's own error, so a short or damaged
/// file never reads past its end
struct WorldMapBinaryReader {
    let data: Data
    var offset: Int
    let failure: Error

    init(data: Data, offset: Int, failure: Error) {
        self.data = data; self.offset = offset; self.failure = failure
    }

    mutating func byte() throws -> UInt8 {
        guard offset < data.count else { throw failure }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func uint16() throws -> UInt16 {
        let a = UInt16(try byte()), b = UInt16(try byte())
        return a | (b << 8)
    }

    mutating func uint32() throws -> UInt32 {
        let a = UInt32(try uint16()), b = UInt32(try uint16())
        return a | (b << 16)
    }

    mutating func float32() throws -> Float {
        Float(bitPattern: try uint32())
    }

    mutating func string(length: Int, maximum: Int) throws -> String {
        guard (1...maximum).contains(length), length <= data.count - offset,
              let value = String(data: data[(data.startIndex + offset)..<(data.startIndex + offset + length)], encoding: .utf8),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw failure
        }
        offset += length
        return value
    }

    /// `count` raw bytes, as a copy that does not keep the mapped file alive.
    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= data.count - offset else { throw failure }
        let start = data.startIndex + offset
        defer { offset += count }
        return [UInt8](data[start..<(start + count)])
    }
}

/// The failures of the prepared map resources (Terra.bin, its fog and
/// emblems, the Terra relief and OperationCodes.bin), all read from the app bundle
enum WorldMapResourceError: Error, LocalizedError {
    case missingResource
    case invalidData

    var errorDescription: String? {
        switch self {
        case .missingResource: return L10n.text("A bundled map resource is unavailable", "内置地图资源不可用")
        case .invalidData: return L10n.text("A bundled map resource could not be read", "无法读取内置地图资源")
        }
    }
}

extension WorldMapBinaryReader {
    /// A bundled map resource, read by `data(at:bytes:)`. Never on the main thread.
    static func bundledData(_ path: String, bytes: ClosedRange<Int>) throws -> Data {
        guard let url = HUDResources.url(for: path) else { throw WorldMapResourceError.missingResource }
        return try data(at: url, bytes: bytes)
    }

    /// The bounded load shared by the map resources: the file size is checked
    /// before anything is read, then the file is read whole, mapped when safe.
    static func data(at url: URL, bytes: ClosedRange<Int>) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes.contains(size) else { throw WorldMapResourceError.invalidData }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    /// One compressed stream (raw DEFLATE `COMPRESSION_ZLIB`, or an xz stream
    /// `COMPRESSION_LZMA`) straight into a buffer of the known size `count`
    /// (one byte more, so a longer stream shows as a wrong length): nil unless
    /// it decodes to exactly `count` bytes. A damaged stream never grows past the buffer.
    static func decompress(_ packed: Data, count: Int, algorithm: compression_algorithm) -> [UInt8]? {
        guard count > 0, !packed.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: count + 1)
        let decoded = packed.withUnsafeBytes { input in
            out.withUnsafeMutableBufferPointer { buffer in
                compression_decode_buffer(buffer.baseAddress!, buffer.count, input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil,
                                          algorithm)
            }
        }
        guard decoded == count else { return nil }
        out.removeLast()
        return out
    }
}
