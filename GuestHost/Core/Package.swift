// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import PackageDescription

let macOSFloor = ProcessInfo.processInfo.environment["UML_MACOS_UNIT_ON_SEQUOIA"] == "1"
    ? "15.0" : "27.0"

// What Kernarium and Andarium decide the same way about a guest they host,
// with no UIKit, SwiftUI or runtime dependency: `swift test` runs it on macOS,
// and both applications import it. The rest of GuestHost is compiled into each
// application and is not a package (GuestHost/README.md).
let package = Package(
    name: "GuestHostCore",
    defaultLocalization: "en",
    platforms: [.macOS(macOSFloor), .iOS("26.0")],
    products: [
        .library(name: "GuestHostCore", targets: ["GuestHostCore"]),
    ],
    targets: [
        .target(
            name: "GuestHostCore",
            resources: [.process("Resources/Localizable.xcstrings")]
        ),
        .testTarget(
            name: "GuestHostCoreTests",
            dependencies: ["GuestHostCore"]
        ),
    ]
)
