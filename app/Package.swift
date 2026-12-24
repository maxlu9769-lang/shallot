// swift-tools-version: 6.0
import PackageDescription

// The slicing core and its libraries are built beforehand by the scripts in core/.
// SHALLOT_BUILD says where, see scripts/env.sh.
let build = Context.environment["SHALLOT_BUILD"] ?? "\(Context.packageDirectory)/../build"
let upstream = "\(build)/upstream/src"
let core = "\(build)/core-ios/src"
let deps = "\(build)/deps/ios/prefix"

let coreLibraries: [String] = [
    "\(core)/libslic3r/liblibslic3r.a",
    "\(core)/libslic3r/liblibslic3r_cgal.a",
    "\(core)/mcut/libmcut.a",
    "\(core)/clipper2/libClipper2.a",
    "\(core)/clipper/libclipper.a",
    "\(core)/qhull/libqhullstatic.a",
    "\(core)/admesh/libadmesh.a",
    "\(core)/miniz/libminiz_static.a",
    "\(core)/glu-libtess/libglu-libtess.a",
    "\(core)/semver/libsemver.a",
    "\(core)/boost/libnowide.a",
]

let dependencyLibraries: [String] = [
    "\(deps)/lib/libboost_log_setup.a",
    "\(deps)/lib/libboost_log.a",
    "\(deps)/lib/libboost_locale.a",
    "\(deps)/lib/libboost_thread.a",
    "\(deps)/lib/libboost_filesystem.a",
    "\(deps)/lib/libboost_chrono.a",
    "\(deps)/lib/libboost_date_time.a",
    "\(deps)/lib/libboost_atomic.a",
    "\(deps)/lib/libboost_serialization.a",
    "\(deps)/lib/libboost_iostreams.a",
    "\(deps)/lib/libtbbmalloc.a",
    "\(deps)/lib/libtbb.a",
    "\(deps)/lib/libgmp.a",
    "\(deps)/lib/libgmpxx.a",
    "\(deps)/lib/libmpfr.a",
    "\(deps)/lib/libcrypto.a",
    "\(deps)/lib/libssl.a",
    "\(deps)/lib/libz.a",
    "\(deps)/lib/libexpat.a",
    "\(deps)/lib/libpng16.a",
    "\(deps)/lib/libfreetype.a",
    "\(deps)/lib/libnlopt.a",
    "\(deps)/lib/liblibnoise_static.a",
]

let coreLinkFlags: [String] = coreLibraries + dependencyLibraries + [
    "-framework", "Foundation",
    "-framework", "CoreFoundation",
    "-framework", "Security",
    "-framework", "ModelIO",
    "-liconv",
    "-lc++",
]

let package = Package(
    name: "Shallot",
    platforms: [
        .iOS("26.0"),
        .macOS(.v14),
    ],
    products: [
        // An xtool project must contain exactly one library product: the app.
        .library(
            name: "Shallot",
            targets: ["Shallot"]
        ),
    ],
    targets: [
        // C++ core: stable C ABI over libslic3r (real slicing) for iOS.
        .target(
            name: "SliceEngine",
            path: "Sources/SliceEngine",
            publicHeadersPath: "include",
            cxxSettings: [
                .unsafeFlags([
                    // Must match how libslic3r was compiled: its headers contain
                    // inline code that depends on these.
                    "-std=c++17", "-O2", "-DNDEBUG",
                    "-DBAMBU_HAVE_LIBSLIC3R=1",
                    "-DBAMBU_IOS_CORE=1",
                    "-DUSE_TBB", "-DTBB_USE_CAPTURED_EXCEPTION=0", "-DUNICODE", "-D_UNICODE",
                    "-DBOOST_ASIO_DISABLE_KQUEUE",
                    "-Wno-deprecated-declarations",
                    "-I\(deps)/include",
                    "-I\(upstream)",
                    "-I\(upstream)/miniz",
                    "-I\(upstream)/eigen",
                    "-I\(upstream)/clipper2/Clipper2Lib/include",
                    "-I\(upstream)/admesh",
                    "-I\(upstream)/nlohmann",
                    "-I\(core)/platform",
                    "-I\(core)/libslic3r",
                ]),
            ],
            linkerSettings: [.unsafeFlags(coreLinkFlags)]
        ),
        // SwiftUI app shell.
        .target(
            name: "Shallot",
            dependencies: ["SliceEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
