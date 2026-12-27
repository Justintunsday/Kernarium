// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-2.0-or-later

import PackageDescription

// What Kernarium, Andarium and Deckarium share about hosting a guest, with
// no UIKit, SwiftUI or runtime dependency. `swift test` runs it on macOS.
// The rest of GuestHost is compiled into each application (GuestHost/README.md).
let package = Package(
    name: "GuestHostCore",
    defaultLocalization: "en",
    platforms: [.macOS("15.0"), .iOS("26.0")],
    products: [
        .library(name: "GuestHostCore", targets: ["GuestHostCore"]),
        // Hosted tests share the application's GuestHostCore framework.
        // A static support product pulls a second copy into the test bundle.
        .library(name: "GuestHostCoreTestSupport", type: .dynamic, targets: ["GuestHostCoreTestSupport"]),
    ],
    targets: [
        .target(
            name: "GuestHostCore",
            resources: [.process("Resources/Localizable.xcstrings")]
        ),
        .target(
            name: "GuestHostCoreTestSupport",
            dependencies: ["GuestHostCore"],
            path: "Tests/GuestHostCoreTestSupport"
        ),
        .testTarget(
            name: "GuestHostCoreTests",
            dependencies: ["GuestHostCore", "GuestHostCoreTestSupport"]
        ),
    ]
)
