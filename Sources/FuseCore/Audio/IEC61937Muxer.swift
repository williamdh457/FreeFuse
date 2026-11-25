import CFFmpeg
import Foundation

enum HDMICompressedCodec: Equatable {
    case trueHD, dtsHD

    init?(codec: AVCodecID, profile: Int32) {
        switch codec {
        case AV_CODEC_ID_TRUEHD: self = .trueHD
        case AV_CODEC_ID_DTS where [AV_PROFILE_DTS_HD_HRA, AV_PROFILE_DTS_HD_MA,
                                    AV_PROFILE_DTS_HD_MA_X, AV_PROFILE_DTS_HD_MA_X_IMAX].contains(profile): self = .dtsHD
        default: return nil
        }
    }
}

/// One IEC 61937 burst in little-endian 16-bit carrier order.
struct IEC61937Burst: Equatable {
    static let trueHDByteCount = 61_440
    let bytes: Data

    init?(bytes: Data, codec: HDMICompressedCodec, sourcePacketSize: Int) {
        guard bytes.count >= 8 else { return nil }
        let start = bytes.startIndex
        guard bytes[start] == 0x72, bytes[start + 1] == 0xf8,
              bytes[start + 2] == 0x1f, bytes[start + 3] == 0x4e else { return nil }
        let type = bytes[start + 4] & 0x1f
        let payloadSize = Int(bytes[start + 6]) | (Int(bytes[start + 7]) << 8)
        guard payloadSize > 0, payloadSize <= bytes.count - 8 else { return nil }
        switch codec {
        case .trueHD:
            guard type == 0x16, bytes.count == Self.trueHDByteCount, payloadSize == 61_424 else { return nil }
        case .dtsHD:
            // FFmpeg can keep the DTS-HD type code while reducing an oversized packet to its core.
            // The encapsulated packet length must therefore match the original input packet too.
            guard type == 0x11, payloadSize >= 12 else { return nil }
            let subtype = Int(bytes[start + 5])
            let carriedLength = Int(bytes[start + 18]) | (Int(bytes[start + 19]) << 8)
            guard subtype < 6, bytes.count == (2_048 << subtype),
                  carriedLength > 0, carriedLength == sourcePacketSize, carriedLength <= payloadSize - 12 else { return nil }
        }
        self.bytes = bytes
    }
}

/// Worker-thread FFmpeg muxer. Build a fresh instance at each seek or stream change to reset MAT state.
final class IEC61937Muxer {
    private final class Capture {
        var bytes = Data()

        func write(_ source: UnsafePointer<UInt8>, count: Int) -> Int32 {
            guard count >= 0, count <= 65_536 - bytes.count else { return ff_averror(ENOSPC) }
            bytes.append(source, count: count)
            return Int32(count)
        }
    }

    private let codec: HDMICompressedCodec
    private let context: UnsafeMutablePointer<AVFormatContext>
    private let io: UnsafeMutablePointer<AVIOContext>
    private let capture = Capture()
    private var synchronized = false
    private var failed = false
    var isSynchronized: Bool { synchronized }

    init(parameters: UnsafePointer<AVCodecParameters>) throws {
        guard let codec = HDMICompressedCodec(codec: parameters.pointee.codec_id, profile: parameters.pointee.profile) else {
            throw FFError(code: ff_averror(EINVAL), context: "Unsupported HDMI bitstream codec")
        }
        var allocatedContext: UnsafeMutablePointer<AVFormatContext>?
        try check(avformat_alloc_output_context2(&allocatedContext, nil, "spdif", nil), "Create IEC 61937 muxer")
        guard let context = allocatedContext else {
            throw FFError(code: ff_averror(ENOMEM), context: "Allocate IEC 61937 muxer")
        }
        var allocatedIO: UnsafeMutablePointer<AVIOContext>?
        var ownershipTransferred = false
        defer {
            if !ownershipTransferred {
                avformat_free_context(context)
                Self.releaseIO(&allocatedIO)
            }
        }
        guard let stream = avformat_new_stream(context, nil), let buffer = av_malloc(4_096) else {
            throw FFError(code: ff_averror(ENOMEM), context: "Allocate IEC 61937 stream")
        }
        allocatedIO = avio_alloc_context(buffer.assumingMemoryBound(to: UInt8.self), 4_096, 1,
                                          Unmanaged.passUnretained(capture).toOpaque(), nil, { opaque, source, count in
            guard let opaque, let source else { return ff_averror(EINVAL) }
            return Unmanaged<Capture>.fromOpaque(opaque).takeUnretainedValue().write(source, count: Int(count))
        }, nil)
        guard let io = allocatedIO else {
            av_free(buffer)
            throw FFError(code: ff_averror(ENOMEM), context: "Allocate IEC 61937 IO")
        }
        context.pointee.pb = io
        context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        try check(avcodec_parameters_copy(stream.pointee.codecpar, parameters), "Copy IEC 61937 stream parameters")
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        if codec == .dtsHD {
            try check(av_dict_set(&options, "dtshd_rate", "768000", 0), "Set DTS-HD carrier rate")
            try check(av_dict_set(&options, "dtshd_fallback_time", "0", 0), "Set DTS-HD fallback window")
        }
        try check(avformat_write_header(context, &options), "Write IEC 61937 header")
        self.codec = codec
        self.context = context
        self.io = io
        ownershipTransferred = true
    }

    deinit {
        avformat_free_context(context)
        var allocatedIO: UnsafeMutablePointer<AVIOContext>? = io
        Self.releaseIO(&allocatedIO)
    }

    private static func releaseIO(_ io: inout UnsafeMutablePointer<AVIOContext>?) {
        if let buffer = io?.pointee.buffer { av_free(buffer) }
        io?.pointee.buffer = nil
        avio_context_free(&io)
    }

    func write(_ source: Packet) throws -> IEC61937Burst? {
        let count = source.size
        guard !failed, count >= 10, count <= 65_516, let data = source.ptr.pointee.data else {
            throw FFError(code: ff_averror(EINVAL), context: "Invalid IEC 61937 source packet or muxer state")
        }
        switch codec {
        case .trueHD:
            let majorSync = data[4] == 0xf8 && data[5] == 0x72 && data[6] == 0x6f && data[7] == 0xba
            if !synchronized {
                guard majorSync else { return nil }
                synchronized = true
            }
            let accessUnitBytes = (Int(data[0] & 0xf) << 8 | Int(data[1])) * 2
            guard accessUnitBytes == count, !majorSync || data[8] >> 4 <= 2 else {
                throw FFError(code: ff_averror(EINVAL), context: "TrueHD packet does not match the 768 kHz MAT carrier")
            }
        case .dtsHD:
            let coreSize = (Int(data[5] & 3) << 12 | Int(data[6]) << 4 | Int(data[7] >> 4)) + 1
            guard data[0] == 0x7f, data[1] == 0xfe, data[2] == 0x80, data[3] == 0x01,
                  coreSize >= 10, coreSize <= count - 4,
                  data[coreSize] == 0x64, data[coreSize + 1] == 0x58,
                  data[coreSize + 2] == 0x20, data[coreSize + 3] == 0x25 else {
                throw FFError(code: ff_averror(EINVAL), context: "DTS-HD packet lacks a supported core and extension pair")
            }
            synchronized = true
        }
        let packet = Packet()
        try check(av_packet_ref(packet.ptr, source.ptr), "Copy IEC 61937 packet reference")
        packet.ptr.pointee.stream_index = 0
        capture.bytes.removeAll(keepingCapacity: true)
        do {
            try check(av_write_frame(context, packet.ptr), "Mux IEC 61937 packet")
            avio_flush(io)
            try check(io.pointee.error, "Collect IEC 61937 packet")
            if capture.bytes.isEmpty, codec == .trueHD { return nil }
            guard let burst = IEC61937Burst(bytes: capture.bytes, codec: codec, sourcePacketSize: count) else {
                throw FFError(code: ff_averror(EINVAL), context: "IEC 61937 burst lost its HD payload")
            }
            return burst
        } catch {
            failed = true
            throw error
        }
    }
}
