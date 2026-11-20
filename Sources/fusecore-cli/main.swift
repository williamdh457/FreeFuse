import Foundation
import FuseCore

let args = CommandLine.arguments
func usage() -> Never {
    print("""
    fusecore-cli <command> [args]
      probe <file>                         stream/chapter/color info
      frame <file> --at <sec> --out <png>  render one frame through the full pipeline
      play <file> [--duration s]           headless playback, prints sync/drop stats
      seek-test <file>                     seek accuracy test
    """)
    exit(2)
}
guard args.count >= 3 else { usage() }
FFLog.setLevel(FFLog.error)
let cmd = args[1], file = args[2]
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

do {
    switch cmd {
    case "probe":
        let d = try Demuxer(url: file)
        let i = d.info!
        print("format: \(i.formatName) (\(i.formatLongName))  duration: \(String(format: "%.3f", i.duration))s  bitrate: \(i.bitRate)")
        for s in i.streams {
            var line = "  #\(s.index) \(s.type.rawValue) \(s.codec)"
            if let p = s.profile { line += " [\(p)]" }
            switch s.type {
            case .video: line += " \(s.width)x\(s.height) \(String(format: "%.3f", s.frameRate))fps \(s.pixelFormat ?? "?") \(s.color.hdrLabel) prim=\(s.color.primaries) trc=\(s.color.transfer) mat=\(s.color.matrix) full=\(s.color.fullRange)"
                if let m = s.color.mastering { line += " mastering=\(m.minLuminance)-\(m.maxLuminance)nits" }
                if let c = s.color.contentLight { line += " maxCLL=\(c.maxCLL) maxFALL=\(c.maxFALL)" }
            case .audio: line += " \(s.sampleRate)Hz \(s.channelLayout ?? "")"
            default: break
            }
            line += "  \"\(s.displayName)\"" + (s.isDefault ? " default" : "")
            print(line)
        }
        for c in i.chapters { print(String(format: "  chapter %d %.3f-%.3f %@", c.id, c.start, c.end, c.title)) }
    default:
        try CLICommands.run(cmd: cmd, file: file, opt: opt)
    }
} catch {
    print("error: \(error)")
    exit(1)
}
