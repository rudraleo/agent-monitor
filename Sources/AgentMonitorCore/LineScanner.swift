import Foundation

/// Streams complete lines from an append-only file without loading it whole.
/// Transcripts can pass 1 GB, so memory stays at one block plus the longest line.
public enum LineScanner {
    public struct Line {
        public let bytes: UnsafeRawBufferPointer
        public let offset: Int64
        public var length: Int64 { Int64(bytes.count) }

        public func hasPrefix(_ s: StaticString) -> Bool {
            bytes.count >= s.utf8CodeUnitCount
                && memcmp(bytes.baseAddress!, s.utf8Start, s.utf8CodeUnitCount) == 0
        }

        public func contains(_ s: StaticString, within limit: Int = .max) -> Bool {
            memmem(bytes.baseAddress!, min(limit, bytes.count), s.utf8Start, s.utf8CodeUnitCount) != nil
        }

        public func json() -> [String: Any]? {
            let data = Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!),
                count: bytes.count, deallocator: .none)
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    /// Reads up to `budget` bytes from `start` and returns the offset just past the
    /// last complete line, so a half-written last line is picked up next time.
    public static func scan(
        path: String, from start: Int64, budget: Int, _ body: (Line) throws -> Void
    ) throws -> Int64 {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }

        let block = 1 << 20
        var capacity = block * 2
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var held = 0
        var base = start
        var consumed = 0

        while true {
            if capacity - held < block {
                capacity *= 2
                let bigger = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
                bigger.copyMemory(from: buffer, byteCount: held)
                buffer.deallocate()
                buffer = bigger
            }
            let n = pread(fd, buffer + held, block, off_t(base) + off_t(held))
            if n < 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            if n == 0 { return base }
            let searchFrom = held
            held += n

            var lineStart = 0
            var probe = searchFrom
            while let nl = memchr(buffer + probe, 0x0A, held - probe) {
                let end = buffer.distance(to: nl)
                if end > lineStart {
                    try autoreleasepool {
                        try body(
                            Line(
                                bytes: UnsafeRawBufferPointer(
                                    start: buffer + lineStart, count: end - lineStart),
                                offset: base + Int64(lineStart)))
                    }
                }
                lineStart = end + 1
                probe = lineStart
                if probe >= held { break }
            }
            if lineStart > 0 {
                memmove(buffer, buffer + lineStart, held - lineStart)
                held -= lineStart
                base += Int64(lineStart)
                consumed += lineStart
                if consumed >= budget { return base }
            }
        }
    }

    /// Reads one record back from its source file. Nil if it is no longer there.
    public static func read(path: String, offset: Int64, length: Int64) -> Data? {
        guard length > 0, let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: UInt64(offset))) != nil else { return nil }
        return try? h.read(upToCount: Int(length))
    }
}
