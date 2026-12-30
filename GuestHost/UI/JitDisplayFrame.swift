// SPDX-License-Identifier: GPL-2.0-or-later

#if !NO_JIT

import GuestHostCore
import SwiftUI
import UIKit

/// Supplies display updates from the window showing this application's root.
@MainActor
final class JitDisplayFrame {
    weak var window: UIWindow?

    nonisolated init() {}

    func wait() async {
        await JitFrameWait.wait { updated in
            guard let scene = window?.windowScene else { return nil }
            let target = DisplayLinkTarget(updated: updated)
            let selector = #selector(DisplayLinkTarget.tick(_:))
            let link: CADisplayLink?
            #if compiler(>=6.4)
            if #available(iOS 27, *) {
                link = scene.displayLink(target: target, selector: selector)
            } else {
                link = scene.screen.displayLink(withTarget: target, selector: selector)
            }
            #else
                link = scene.screen.displayLink(withTarget: target, selector: selector)
            #endif
            guard let link else { return nil }
            link.add(to: .main, forMode: .common)
            return { link.invalidate() }
        }
    }

    @MainActor
    private final class DisplayLinkTarget: NSObject {
        let updated: @MainActor () -> Void

        init(updated: @escaping @MainActor () -> Void) { self.updated = updated }

        @objc func tick(_ link: CADisplayLink) { updated() }
    }

    /// SwiftUI's window is supplied when it attaches the view to its scene.
    struct WindowReader: UIViewRepresentable {
        let frame: JitDisplayFrame
        let appeared: @MainActor () async -> Void

        func makeUIView(context: Context) -> WindowView {
            WindowView(frame: frame, appeared: appeared)
        }

        func updateUIView(_ view: WindowView, context: Context) {}
    }

    final class WindowView: UIView {
        private let frameWait: JitDisplayFrame
        private let appeared: @MainActor () async -> Void
        private var waiting: Task<Void, Never>?

        init(frame: JitDisplayFrame, appeared: @escaping @MainActor () async -> Void) {
            frameWait = frame
            self.appeared = appeared
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            waiting?.cancel()
            frameWait.window = window
            waiting = window == nil ? nil : Task { [appeared] in await appeared() }
        }
    }
}

#endif
