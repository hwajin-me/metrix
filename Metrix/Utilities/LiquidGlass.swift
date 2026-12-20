// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI

/// The Liquid Glass backdrop, for a window whose background is clear.
///
/// Glass alone: a vibrancy view under it is drawn as a solid grey, and would be
/// all there is to see through it. Content drawn over this must leave it
/// visible: an opaque fill anywhere hides the glass under it.
struct LiquidGlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSGlassEffectView {
        let glass = NSGlassEffectView()
        glass.style = .regular
        // No rounding of its own: the window already clips its corners, and
        // a larger radius here would leave a see-through wedge at each corner.
        glass.cornerRadius = 0
        glass.contentView = NSView()
        return glass
    }

    func updateNSView(_ view: NSGlassEffectView, context: Context) {}
}

/// The window with the conversations, told apart from Settings, the activity
/// log, a call and the media viewers, which can all become main too.
@MainActor
enum MainWindow {
    fileprivate(set) static weak var window: NSWindow?

    /// Brings the window up, opening one with `open` when there is none.
    static func show(orOpen open: () -> Void) {
        // While the app is hidden its windows say they are not visible.
        let wasHidden = NSApp.isHidden
        NSApp.activate()
        if let window, window.isVisible || window.isMiniaturized || wasHidden {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            open()
        }
    }
}

/// Makes the hosting window see-through for Liquid Glass, and solid again
/// for the other appearances. The title bar has no ground of its own: its
/// controls float over what scrolls beneath them.
struct GlassWindowConfigurator: NSViewRepresentable {
    var usesGlass: Bool
    var isMain: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Task { @MainActor in configure(view.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        Task { @MainActor in configure(view.window) }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        window.isOpaque = !usesGlass
        window.backgroundColor = usesGlass ? .clear : .windowBackgroundColor
        if window.isSheet {
            // A sheet has a vibrancy view of its own under its content, which
            // would be all there is to see through the glass.
            for case let backing as NSVisualEffectView in window.contentView?.superview?.subviews ?? [] {
                backing.isHidden = usesGlass
            }
        }
        guard isMain else { return }
        MainWindow.window = window
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
    }
}
