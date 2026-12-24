// swift-tools-version:6.4
import Foundation
import PackageDescription

// Demuxing and decoding of non-Apple formats come from FFmpeg (libavformat,
// libavcodec, libavutil, libswresample, libswscale, libavfilter): Reel's own build in Vendor/ffmpeg
// (tools/ffmpeg/build.sh), or Homebrew's when there is none; build-app.sh copies the dylibs into the
// app bundle. Override the location with FFMPEG_PREFIX=/path when it lives elsewhere.
let ffmpegPrefix: String = {
    if let p = ProcessInfo.processInfo.environment["FFMPEG_PREFIX"], !p.isEmpty { return p }
    for candidate in [Context.packageDirectory + "/Vendor/ffmpeg", "/opt/homebrew/opt/ffmpeg", "/usr/local/opt/ffmpeg"]
    where FileManager.default.fileExists(atPath: candidate + "/include/libavformat/avformat.h") {
        return candidate
    }
    return "/opt/homebrew/opt/ffmpeg"
}()

// DVD-Video (libdvdread, libdvdnav) and Blu-ray (libbluray) from Homebrew. libdvdread and libdvdnav are linked statically
// (Sources/CDisc/shim.c supplies the sector reader libdvdread expects; no decryption code is involved); libbluray is a
// dylib that build-app.sh bundles with its chain. Override the location with DISC_PREFIX=/path (holding opt/<lib>/).
let discPrefix: String = {
    if let p = ProcessInfo.processInfo.environment["DISC_PREFIX"], !p.isEmpty { return p }
    return FileManager.default.fileExists(atPath: "/opt/homebrew/opt/libdvdread/include") ? "/opt/homebrew/opt" : "/usr/local/opt"
}()
let discIncludes = ["libdvdread", "libdvdnav", "libbluray", "libudfread"].map { "-I\(discPrefix)/\($0)/include" }

// Updates: Sparkle is kept in Vendor/ and linked weakly, so a build that does not embed it starts normally and has no updates.
let sparkleDir = Context.packageDirectory + "/Vendor/Sparkle"

let package = Package(
    name: "Reel",
    platforms: [.macOS(.v27)],
    targets: [
        .target(
            name: "CFFmpeg",
            path: "Sources/CFFmpeg",
            cSettings: [.unsafeFlags(["-I\(ffmpegPrefix)/include"])],
            linkerSettings: [
                // The run path is for builds that run from here; tools/bundle-dylibs.sh takes it out of the app. The room in the
                // header is for the longer names the libraries get there.
                .unsafeFlags(["-L\(ffmpegPrefix)/lib", "-Xlinker", "-rpath", "-Xlinker", "\(ffmpegPrefix)/lib", "-Xlinker", "-headerpad_max_install_names"]),
                .linkedLibrary("avformat"), .linkedLibrary("avcodec"), .linkedLibrary("avutil"),
                .linkedLibrary("swresample"), .linkedLibrary("swscale"), .linkedLibrary("avfilter"),
            ]
        ),
        .target(
            name: "CDisc",
            path: "Sources/CDisc",
            cSettings: [.unsafeFlags(discIncludes)],
            linkerSettings: [
                .unsafeFlags(["-L\(discPrefix)/libbluray/lib", "-L\(discPrefix)/libudfread/lib",
                              "\(discPrefix)/libdvdnav/lib/libdvdnav.a", "\(discPrefix)/libdvdread/lib/libdvdread.a"]),
                .linkedLibrary("bluray"), .linkedLibrary("udfread"),
            ]
        ),
        .executableTarget(
            name: "Reel",
            dependencies: ["CFFmpeg", "CDisc"],
            path: "Sources/Reel",
            swiftSettings: [.unsafeFlags(["-parse-as-library", "-F", sparkleDir, "-Xfrontend", "-disable-autolink-framework", "-Xfrontend", "Sparkle",
                                          "-Xcc", "-I\(ffmpegPrefix)/include"] + discIncludes.flatMap { ["-Xcc", $0] })],
            linkerSettings: [
                .unsafeFlags(["-F", sparkleDir, "-Xlinker", "-weak_framework", "-Xlinker", "Sparkle",
                              "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .linkedFramework("AVFoundation"), .linkedFramework("AVKit"), .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"), .linkedFramework("VideoToolbox"), .linkedFramework("MediaPlayer"),
                .linkedFramework("ScreenCaptureKit"), .linkedFramework("UniformTypeIdentifiers"), .linkedFramework("Speech"), .linkedFramework("Translation"),
            ]
        ),
        // Quick Look extensions (Finder thumbnails and space-bar preview for MKV, WebM, AVI, TS and the like). SwiftPM builds them as executables;
        // build-app.sh wraps each one into Reel.app/Contents/PlugIns/<Name>.appex. They share only QuickLookPoster, a small self-contained FFmpeg reader.
        .target(
            name: "QuickLookPoster",
            dependencies: ["CFFmpeg"],
            path: "Sources/QuickLookPoster",
            swiftSettings: [.unsafeFlags(["-Xcc", "-I\(ffmpegPrefix)/include"])]
        ),
        .executableTarget(
            name: "ReelThumbnail",
            dependencies: ["QuickLookPoster"],
            path: "Sources/ReelThumbnail",
            swiftSettings: [.unsafeFlags(["-parse-as-library", "-application-extension", "-Xcc", "-I\(ffmpegPrefix)/include"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain", "-Xlinker", "-application_extension"]),
                             .linkedFramework("QuickLookThumbnailing")]
        ),
        .executableTarget(
            name: "ReelPreview",
            dependencies: ["QuickLookPoster"],
            path: "Sources/ReelPreview",
            swiftSettings: [.unsafeFlags(["-parse-as-library", "-application-extension", "-Xcc", "-I\(ffmpegPrefix)/include"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain", "-Xlinker", "-application_extension"]),
                             .linkedFramework("QuickLookUI")]
        ),
        .testTarget(
            name: "ReelTests",
            dependencies: ["Reel", "QuickLookPoster"],
            path: "Tests/ReelTests",
            swiftSettings: [.unsafeFlags(["-F", sparkleDir, "-Xfrontend", "-disable-autolink-framework", "-Xfrontend", "Sparkle", "-Xcc", "-I\(ffmpegPrefix)/include"] + discIncludes.flatMap { ["-Xcc", $0] })],
            linkerSettings: [.unsafeFlags(["-F", sparkleDir, "-Xlinker", "-weak_framework", "-Xlinker", "Sparkle"])]
        ),
    ],
    swiftLanguageModes: [.v5]
)
