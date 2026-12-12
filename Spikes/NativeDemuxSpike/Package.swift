// swift-tools-version:5.9
// P0 spike for docs/plans/native-playback-engine.md — standalone, not part of the app package.
// Links the app's bundled FFmpeg 8.1.1 dylibs; headers from the identical Homebrew 8.1.1 build.
import PackageDescription

let libDir = Context.packageDirectory + "/../../Sources/LaughPlayer/codec-tools/lib"
let ffInclude = "/opt/homebrew/Cellar/ffmpeg/8.1.1/include"

let package = Package(
    name: "NativeDemuxSpike",
    platforms: [.macOS("26.0")],
    targets: [
        .target(
            name: "CLav",
            path: "Sources/CLav",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-I\(ffInclude)"])],
            linkerSettings: [.unsafeFlags([
                "\(libDir)/libavformat.62.dylib", "\(libDir)/libavcodec.62.dylib", "\(libDir)/libavutil.60.dylib",
            ])]  // run via ./run.sh (sets DYLD_LIBRARY_PATH; dylibs use @loader_path install names)
        ),
        .executableTarget(name: "spike", dependencies: ["CLav"], path: "Sources/spike"),
    ]
)
