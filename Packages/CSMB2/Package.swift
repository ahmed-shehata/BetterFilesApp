// swift-tools-version:5.9
// libsmb2 (https://github.com/sahlberg/libsmb2, commit aedafb2, with
// small changes marked "BetterFiles"), plus bf_smb.c, BetterFiles' interface to it. libsmb2 is LGPL 2.1 or later,
// see Sources/CSMB2/libsmb2/COPYING. All of its source is here, so the app can
// be rebuilt with a changed version.

import PackageDescription

let package = Package(
    name: "CSMB2",
    products: [
        .library(name: "CSMB2", targets: ["CSMB2"])
    ],
    targets: [
        .target(
            name: "CSMB2",
            exclude: ["libsmb2/COPYING", "libsmb2/LICENCE-LGPL-2.1.txt"],
            cSettings: [
                .headerSearchPath("libsmb2/include"),
                .headerSearchPath("libsmb2/include/apple"),
                .headerSearchPath("libsmb2/include/smb2"),
                .headerSearchPath("libsmb2/lib"),
                .define("_U_", to: "__attribute__((unused))"),
                .define("HAVE_CONFIG_H", to: "1"),
            ],
            linkerSettings: [.linkedFramework("GSS"), .linkedFramework("CoreFoundation")]
        )
    ]
)
