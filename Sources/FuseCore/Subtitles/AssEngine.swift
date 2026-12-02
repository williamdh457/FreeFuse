import CLibass
import Foundation

public struct AssBitmap {
    public let w: Int, h: Int, stride: Int
    public let bitmap: UnsafeMutablePointer<UInt8>
    public let color: UInt32   // RGBA, A = transparency
    public let x: Int, y: Int
}

/// Thread-safe wrapper over libass: one library + renderer + track.
public final class AssEngine: @unchecked Sendable {
    private let lib: OpaquePointer
    private let renderer: OpaquePointer
    private var track: UnsafeMutablePointer<ASS_Track>?
    private let lock = NSLock()
    private var frameSize = (0, 0)
    private var storageSize = (0, 0)
    public private(set) var isNativeASS = false
    private var style = SubtitleStyle()
    private var styleApplied = false

    public init() {
        lib = ass_library_init()
        ass_set_message_cb(lib, { level, fmt, args, _ in
            guard level <= 1, let fmt, let args else { return }   // errors only
            var buf = [CChar](repeating: 0, count: 512)
            vsnprintf(&buf, 512, fmt, args)
            NSLog("[libass] %@", String(cString: buf))
        }, nil)
        ass_set_extract_fonts(lib, 1)
        renderer = ass_renderer_init(lib)
        ass_set_shaper(renderer, ASS_SHAPING_COMPLEX)
        ass_set_hinting(renderer, ASS_HINTING_NONE)
        ass_set_fonts(renderer, nil, "PingFang SC", Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
        ass_set_cache_limits(renderer, 0, 64)
        track = ass_new_track(lib)
    }

    deinit {
        if let track { ass_free_track(track) }
        ass_renderer_done(renderer)
        ass_library_done(lib)
    }

    public func addFont(name: String, data: Data) {
        addFonts([(name: name, data: data)])
    }

    /// Registers a batch of fonts and refreshes the libass font provider only once.
    public func addFonts(_ fonts: [(name: String, data: Data)]) {
        let valid = fonts.filter { !$0.data.isEmpty && $0.data.count <= 32 << 20 }
        guard !valid.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        for font in valid {
            font.data.withUnsafeBytes { raw in
                ass_add_font(lib, font.name, raw.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(font.data.count))
            }
        }
        ass_set_fonts(renderer, nil, "PingFang SC", Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
    }

    /// Codec private / full script header (from MKV CodecPrivate or ffmpeg subtitle_header).
    public func loadHeader(_ data: Data, nativeASS: Bool) {
        guard !data.isEmpty, data.count <= 16 << 20 else { return }
        lock.lock(); defer { lock.unlock() }
        isNativeASS = nativeASS
        data.withUnsafeBytes { raw in
            ass_process_codec_private(track, raw.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(data.count))
        }
        styleApplied = false
    }

    /// Loads a complete subtitle script (external .ass after charset conversion).
    public func loadScript(_ data: Data) {
        guard !data.isEmpty, data.count <= 128 << 20 else { return }
        lock.lock(); defer { lock.unlock() }
        isNativeASS = true
        data.withUnsafeBytes { raw in
            ass_process_data(track, UnsafeMutablePointer(mutating: raw.baseAddress!.assumingMemoryBound(to: CChar.self)), Int32(data.count))
        }
    }

    /// One Matroska-style event: "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text".
    public func addChunk(_ text: Data, startMs: Int64, durationMs: Int64) {
        guard !text.isEmpty, text.count <= 4 << 20, durationMs > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        text.withUnsafeBytes { raw in
            ass_process_chunk(track, raw.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(text.count), startMs, durationMs)
        }
    }

    public func flushEvents() { lock.lock(); ass_flush_events(track); lock.unlock() }

    public func setStyle(_ s: SubtitleStyle) {
        lock.lock(); defer { lock.unlock() }
        style = s; styleApplied = false
    }

    private func applyStyleLocked(videoHeight: Int) {
        guard !styleApplied, let track else { return }
        styleApplied = true
        let playResY = Double(track.pointee.PlayResY > 0 ? track.pointee.PlayResY : 288)
        ass_set_font_scale(renderer, isNativeASS && !style.overrideASS ? style.scale : 1)
        ass_set_line_position(renderer, style.topAligned ? 96 : (100 - style.verticalPosition))
        if isNativeASS && !style.overrideASS {
            if style.topAligned {
                var st = ASS_Style()
                let name = strdup("FreeFuseTop"), font = strdup(style.fontName)
                st.Name = name; st.FontName = font
                st.Alignment = 6
                st.MarginL = Int32(playResY * 0.05); st.MarginR = st.MarginL
                st.MarginV = Int32(playResY * 0.04)
                ass_set_selective_style_override(renderer, &st)
                ass_set_selective_style_override_enabled(renderer, Int32(ASS_OVERRIDE_BIT_ALIGNMENT.rawValue | ASS_OVERRIDE_BIT_MARGINS.rawValue))
                free(name); free(font)
            } else {
                ass_set_selective_style_override_enabled(renderer, 0)
            }
            return
        }
        var st = ASS_Style()
        let name = strdup("FreeFuse"), font = strdup(style.fontName)
        st.Name = name; st.FontName = font
        st.FontSize = playResY * 0.058 * style.scale
        func assColor(_ rgba: UInt32, alpha: UInt32? = nil) -> UInt32 {
            // libass: RGBA with A as transparency (0 = opaque)
            let a = alpha ?? (rgba & 0xFF)
            return (rgba & 0xFFFFFF00) | (255 - a)
        }
        st.PrimaryColour = assColor(style.textColor)
        st.SecondaryColour = assColor(style.textColor)
        st.OutlineColour = assColor(style.outlineColor)
        let bgAlpha = UInt32(Double(style.background.rawValue) / 100 * 255)
        st.BackColour = style.background == .none ? assColor(0x00000080) : assColor(0x000000FF, alpha: bgAlpha)
        st.Bold = style.bold ? 1 : 0
        st.ScaleX = 1; st.ScaleY = 1
        st.BorderStyle = style.background == .none ? 1 : 4   // 4 = libass box around each line
        st.Outline = playResY * 0.0028 * style.outlineWidth * 2
        st.Shadow = playResY * 0.0028 * style.shadow * 2
        st.Alignment = style.topAligned ? 6 : 2
        st.MarginL = Int32(playResY * 0.05); st.MarginR = st.MarginL
        st.MarginV = Int32(playResY * (style.topAligned ? 0.04 : 0.045))
        st.Blur = 0.5
        ass_set_selective_style_override(renderer, &st)
        let bits = Int32(ASS_OVERRIDE_BIT_STYLE.rawValue | ASS_OVERRIDE_BIT_SELECTIVE_FONT_SCALE.rawValue | ASS_OVERRIDE_BIT_ALIGNMENT.rawValue | ASS_OVERRIDE_BIT_MARGINS.rawValue)
        ass_set_selective_style_override_enabled(renderer, bits)
        free(name); free(font)
    }

    /// Renders the subtitles at `ms` into a frame of `size` px. `changed`: 0 same, 1 positions, 2 content.
    public func render(ms: Int64, frameWidth: Int, frameHeight: Int, storageWidth: Int, storageHeight: Int,
                       _ body: (_ images: [AssBitmap], _ changed: Int32) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard let track, frameWidth > 0, frameHeight > 0 else { body([], 0); return }
        guard frameWidth <= 32768, frameHeight <= 32768, storageWidth > 0, storageHeight > 0, storageWidth <= 32768, storageHeight <= 32768 else { body([], 0); return }
        if frameSize != (frameWidth, frameHeight) {
            frameSize = (frameWidth, frameHeight)
            ass_set_frame_size(renderer, Int32(frameWidth), Int32(frameHeight))
        }
        if storageSize != (storageWidth, storageHeight) {
            storageSize = (storageWidth, storageHeight)
            ass_set_storage_size(renderer, Int32(storageWidth), Int32(storageHeight))
        }
        applyStyleLocked(videoHeight: storageHeight)
        var changed: Int32 = 0
        var img = ass_render_frame(renderer, track, ms, &changed)
        var out: [AssBitmap] = []
        while let i = img {
            let p = i.pointee
            if p.w > 0 && p.h > 0 {
                out.append(AssBitmap(w: Int(p.w), h: Int(p.h), stride: Int(p.stride), bitmap: p.bitmap, color: p.color, x: Int(p.dst_x), y: Int(p.dst_y)))
            }
            img = p.next
        }
        body(out, changed)
    }
}
