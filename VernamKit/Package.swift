// swift-tools-version:6.0

//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

// VERNAM: the Rust core (vernam-ffi) as a local package. `VernamFfiFFI.xcframework` is a build
// output, copied here by `Scripts/vernam/sync-ffi.sh` (gitignored). `Sources/VernamFfi` is the
// UniFFI-generated Swift, committed. Set VERNAM_FFI_XCFRAMEWORK to use another xcframework.
// TODO(vernam): for releases, publish the zip with a checksum and use `url:checksum:` here, as
// BinaryDependencies does for libsignal.

//
// Fresh clone or `git clean -fdx`: run `Scripts/vernam/sync-ffi.sh --build` first. Without the
// xcframework the whole Signal.xcworkspace fails to resolve packages, so this manifest stops with
// that instruction instead of SwiftPM's "does not contain binary artifact".

import Foundation
import PackageDescription

let ffi: Target = if let path = Context.environment["VERNAM_FFI_XCFRAMEWORK"] {
    .binaryTarget(name: "VernamFfiFFI", path: path)
} else {
    .binaryTarget(name: "VernamFfiFFI", path: "VernamFfiFFI.xcframework")
}

if
    Context.environment["VERNAM_FFI_XCFRAMEWORK"] == nil,
    !FileManager.default.fileExists(atPath: Context.packageDirectory + "/VernamFfiFFI.xcframework/Info.plist")
{
    fatalError("VernamKit/VernamFfiFFI.xcframework is missing: run Scripts/vernam/sync-ffi.sh --build (from the vernam-ios root) before building.")
}

let package = Package(
    name: "VernamKit",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "VernamFfi", targets: ["VernamFfi"]),
    ],
    targets: [
        ffi,
        .target(
            name: "VernamFfi",
            dependencies: ["VernamFfiFFI"],
            path: "Sources/VernamFfi",
            swiftSettings: [.swiftLanguageMode(.v5)],
        ),
    ],
)
