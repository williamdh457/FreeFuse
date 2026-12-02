import CFFmpeg
import Foundation

public struct FFError: Error, CustomStringConvertible {
    public let code: Int32
    public let context: String
    public init(code: Int32, context: String) { self.code = code; self.context = context }
    public var description: String { "\(context): \(FFError.string(code)) (\(code))" }
    public static func string(_ code: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        av_strerror(code, &buf, 256)
        return String(cString: buf)
    }
    public static var eof: Int32 { ff_averror_eof() }
    public static var eagain: Int32 { ff_averror(EAGAIN) }
}

@inline(__always)
func check(_ code: Int32, _ ctx: @autoclosure () -> String) throws {
    if code < 0 { throw FFError(code: code, context: ctx()) }
}

let AV_NOPTS = ff_nopts()

extension AVRational {
    var double: Double { den == 0 ? 0 : Double(num) / Double(den) }
}

func seconds(_ ts: Int64, _ tb: AVRational) -> Double? {
    ts == AV_NOPTS ? nil : Double(ts) * tb.double
}

/// Owned AVPacket.
public final class Packet: @unchecked Sendable {
    public let ptr: UnsafeMutablePointer<AVPacket>
    public init() { ptr = av_packet_alloc() }
    public init(moving src: UnsafeMutablePointer<AVPacket>) {
        ptr = av_packet_alloc()
        av_packet_move_ref(ptr, src)
    }
    deinit { var p: UnsafeMutablePointer<AVPacket>? = ptr; av_packet_free(&p) }
    public func clone() -> Packet {
        let p = Packet()
        av_packet_ref(p.ptr, ptr)
        return p
    }
    public var streamIndex: Int { Int(ptr.pointee.stream_index) }
    public var size: Int { Int(ptr.pointee.size) }
    public var isKey: Bool { ptr.pointee.flags & AV_PKT_FLAG_KEY != 0 }
}

/// Owned AVFrame.
public final class Frame: @unchecked Sendable {
    public let ptr: UnsafeMutablePointer<AVFrame>
    public init() { ptr = av_frame_alloc() }
    deinit { var p: UnsafeMutablePointer<AVFrame>? = ptr; av_frame_free(&p) }
    public func clone() -> Frame {
        let f = Frame(); av_frame_ref(f.ptr, ptr); return f
    }
}

public enum FFLog {
    public static func setLevel(_ level: Int32) { av_log_set_level(level) }
    public static var quiet: Int32 { AV_LOG_QUIET }
    public static var error: Int32 { AV_LOG_ERROR }
    public static var warning: Int32 { AV_LOG_WARNING }
}
