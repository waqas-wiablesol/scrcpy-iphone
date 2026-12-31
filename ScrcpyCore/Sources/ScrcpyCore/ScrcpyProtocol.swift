import Foundation

/// The files the app copies to the target.
public struct ServerFiles {
    public var server: [UInt8]
    /// Audio-only server for rooted Android 10.
    public var rootAudioServer: [UInt8]?
    /// Helper for `DirectLink`; nil keeps everything on ADB.
    public var directHelper: [UInt8]?

    public init(server: [UInt8], rootAudioServer: [UInt8]?, directHelper: [UInt8]?) {
        self.server = server
        self.rootAudioServer = rootAudioServer
        self.directHelper = directHelper
    }
}

/// Commands and stream layout of scrcpy-server v5.2. Keep in step with
/// ScrcpyProtocol.kt in the Android app, which explains the choices.
enum ScrcpyProtocol {
    static let version = "5.2"
    static let main = "com.genymobile.scrcpy.Server"
    static let shellAudioMinSdk = 30
    static let rootAudioMinSdk = 29
    static let codecH264: UInt32 = 0x6832_3634
    static let codecRaw: UInt32 = 0x0072_6177
    static let headerSize = 12
    static let deviceNameLength = 64
    static let maxPacketSize = 64 * 1024 * 1024
    static let fastEncoder = "c2.qti.avc.encoder"

    static func socketName(_ id: UInt32) -> String { "scrcpy_" + hex8(id) }
    static func serverPath(_ id: UInt32) -> String { "/data/local/tmp/scrcpy-server-\(hex8(id)).jar" }
    static func rootAudioPath(_ id: UInt32) -> String { "/data/local/tmp/scrcpy-audio-\(hex8(id)).jar" }
    static func directPath(_ id: UInt32) -> String { "/data/local/tmp/scrcpy-direct-\(hex8(id)).jar" }
    static func directCommand(path: String) -> String { "CLASSPATH=\(path) app_process / Direct \(path)" }

    static func serverCommand(id: UInt32, settings: StreamSettings, audio: Bool, path: String, fast: Bool) -> String {
        var args = [
            "CLASSPATH=\(path)", "app_process", "/", main, version,
            "scid=\(hex8(id))",
            "log_level=warn",
            "video=true",
            "video_codec=h264",
            "audio=\(audio)",
            "tunnel_forward=true",
            "control=true",
            "send_dummy_byte=true",
            "send_device_meta=true",
            "send_frame_meta=true",
            "send_stream_meta=true",
            "stay_awake=true",
            "clipboard_autosync=true",
        ]
        if audio { args.append("audio_codec=raw") }
        args.append("max_size=\(settings.maxSize)")
        args.append("video_bit_rate=\(settings.bitrateMbps * 1_000_000)")
        if settings.maxFps > 0 { args.append("max_fps=\(settings.maxFps)") }
        if fast {
            args.append("video_encoder=\(fastEncoder)")
            args.append("video_codec_options=priority:int=0,operating-rate:int=120,latency:int=1,max-bframes:int=0")
        }
        return args.joined(separator: " ")
    }

    static func fastEncoderCheck(path: String) -> String {
        "grep -qs \(fastEncoder) /vendor/etc/media_codecs*.xml && CLASSPATH=\(path) app_process / "
            + "\(main) \(version) list_encoders=true cleanup=false 2>&1 | grep 'video-encoder=\(fastEncoder) '"
    }

    static func rootAudioCommand(id: UInt32, path: String) -> String {
        let server = [
            "CLASSPATH=\(path)", "app_process", "/", main, version,
            "scid=\(hex8(id))",
            "log_level=warn",
            "video=false",
            "control=false",
            "audio=true",
            "audio_codec=raw",
            "tunnel_forward=true",
            "send_dummy_byte=false",
            "send_device_meta=false",
            "send_frame_meta=true",
            "send_stream_meta=true",
            "cleanup=false",
            "power_on=false",
        ].joined(separator: " ")
        return "su -Z u:r:shell:s0 -c '\(server)'; rm -f \(path)"
    }

    /// Raises Android's separate volume for captured sound, never the speaker's.
    static let fullCaptureVolume =
        #"if dumpsys audio | sed -n '/^- STREAM_MUSIC:/,/Devices:/p' | "#
        + #"grep -q 'Devices: remote_submix *$'; then "#
        + #"m=$(media volume --stream 3 --get | sed -n 's/.*\[[0-9]*\.\.\([0-9]*\)\].*/\1/p'); "#
        + #"[ -n "$m" ] && media volume --stream 3 --set "$m"; fi"#

    enum Header: Equatable {
        case size(width: Int, height: Int)
        case packet(ptsUs: Int64, size: Int, isConfig: Bool, isKeyFrame: Bool)
    }

    static func parseHeader(_ bytes: [UInt8]) throws -> Header {
        if bytes[0] & 0x80 != 0 {
            let width = Int(bytes.be32(4)), height = Int(bytes.be32(8))
            guard (1...65535).contains(width), (1...65535).contains(height) else {
                throw AdbError("Invalid picture size \(width)x\(height).")
            }
            return .size(width: width, height: height)
        }
        let flags = bytes.be64(0)
        let size = Int(bytes.be32(8))
        guard (1...maxPacketSize).contains(size) else { throw AdbError("Invalid stream packet size \(size).") }
        return .packet(
            ptsUs: Int64(flags & (1 << 61 - 1)),
            size: size,
            isConfig: flags & (1 << 62) != 0,
            isKeyFrame: flags & (1 << 61) != 0
        )
    }
}
