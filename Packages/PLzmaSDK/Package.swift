// swift-tools-version: 5.9
// Vendored copy of PLzmaSDK 1.6.2 (https://github.com/OlehKulykov/PLzmaSDK,
// commit 4dbac7ac03ffd7f69ea5b03ec149683a351c37a9), MIT + LZMA SDK (public domain).
// Patched so the 7z encoder also stores folders (including empty ones); see PATCHES.md.

import PackageDescription

let package = Package(
    name: "PLzmaSDK",
    products: [
        .library(name: "PLzmaSDK", targets: ["PLzmaSDK"])
    ],
    targets: [
        .target(name: "libplzma",
                path: "src",
                cSettings: [
                    .define("LIBPLZMA_VERSION_BUILD", to: "1466"),
                    .unsafeFlags(["-fPIC"])
                ],
                cxxSettings: [
                    .define("LIBPLZMA_VERSION_BUILD", to: "1466"),
                    .unsafeFlags(["-fPIC", "-fno-rtti"])
                ]),
        .target(name: "PLzmaSDK",
                dependencies: [.target(name: "libplzma")],
                path: "swift",
                resources: [.copy("../resources/PrivacyInfo.xcprivacy")])
    ],
    cLanguageStandard: .c11,
    cxxLanguageStandard: .cxx11
)
