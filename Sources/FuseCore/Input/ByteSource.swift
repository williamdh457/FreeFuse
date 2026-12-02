import Foundation

/// Random-access byte source behind FuseCore's own IO layer (Infuse: FCFileInputStream / FCCloudInputStream ...).
public protocol ByteSource: AnyObject, Sendable {
    /// Total size if known.
    var size: Int64? { get }
    /// Reads up to `count` bytes at `offset`. Returns 0 at end of stream. May block.
    func read(at offset: Int64, count: Int) throws -> Data
    func cancel()
}

/// Optional streaming read extension for random-access byte sources (such as `HTTPSource`).
/// Delivers bytes incrementally from a single underlying request as they arrive, avoiding
/// per-subchunk round-trip overhead while still waking consumers on the first received bytes.
public protocol StreamingByteSource: ByteSource {
    /// Streams up to `count` bytes starting at `offset`, invoking `onChunk` incrementally
    /// as data arrives.
    ///
    /// Cancelling `cancellationToken` or returning `false` from `onChunk` aborts only this
    /// in-flight request (throwing `HTTPSourceError.cancelled`) without cancelling the source.
    @discardableResult
    func readStreaming(
        at offset: Int64,
        count: Int,
        cancellationToken: CancellationToken?,
        onChunk: @escaping @Sendable (Data) -> Bool
    ) throws -> Int
}

public extension StreamingByteSource {
    @discardableResult
    func readStreaming(
        at offset: Int64,
        count: Int,
        onChunk: @escaping @Sendable (Data) -> Bool
    ) throws -> Int {
        try readStreaming(at: offset, count: count, cancellationToken: nil, onChunk: onChunk)
    }
}

public final class FileSource: ByteSource, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var cancelled = false
    public let size: Int64?
    public init(path: String) throws {
        handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
    }
    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, Int64(count) <= Int64.max - offset else { throw HTTPSourceError.invalidRange }
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw HTTPSourceError.cancelled }
        if count == 0 || size.map({ offset >= $0 }) == true { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: count) ?? Data()
    }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// Several files played back to back (DVD VIDEO_TS title sets).
public final class ConcatSource: ByteSource, @unchecked Sendable {
    private let parts: [(FileSource, Int64)]   // source, start offset
    public let size: Int64?
    public init(paths: [String]) throws {
        var off: Int64 = 0, p: [(FileSource, Int64)] = []
        for path in paths { let f = try FileSource(path: path); p.append((f, off)); off += f.size ?? 0 }
        parts = p; size = off
    }
    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, Int64(count) <= Int64.max - offset else { throw HTTPSourceError.invalidRange }
        if count == 0 || offset >= (size ?? 0) { return Data() }
        guard let i = parts.lastIndex(where: { $0.1 <= offset }) else { return Data() }
        let (src, start) = parts[i]
        let d = try src.read(at: offset - start, count: count)
        if d.isEmpty, i + 1 < parts.count { return try parts[i + 1].0.read(at: 0, count: count) }
        return d
    }
    public func cancel() { parts.forEach { $0.0.cancel() } }
}

