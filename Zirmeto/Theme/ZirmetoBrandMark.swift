// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// Saturn brand mark (`L-04`) and `Zirmeto` wordmark lockup (`L-15`).
/// Selects `mark-flat.svg` below 20 pt, `saturn-nav.svg` up to 40 pt, and `saturn-mid.svg` above 40 pt.
struct ZirmetoBrandMark: View {
    var height: CGFloat = 26

    static func assetName(forHeight height: CGFloat) -> String {
        if height < 20 { return "mark-flat" }
        if height <= 40 { return "saturn-nav" }
        return "saturn-mid"
    }

    private static var cache: [String: NSImage] {
        var loaded: [String: NSImage] = [:]
        for name in ["mark-flat", "saturn-nav", "saturn-mid", "saturn-full"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "Brand"),
               let image = NSImage(contentsOf: url) {
                loaded[name] = image
            }
        }
        return loaded
    }

    private static let images = cache

    static func image(forHeight height: CGFloat) -> NSImage? { images[assetName(forHeight:height)] }

    var body: some View {
        let width = round(height * 184.0 / 120.0)
        if let image = Self.images[Self.assetName(forHeight: height)] {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: width, height: height)
                .accessibilityHidden(true)
        }
    }
}

/// In-app wordmark lockup (`L-15`): 26 pt Saturn mark paired with `"Zirmeto"` at 18 pt medium weight.
struct ZirmetoBrandLockup: View {
    static let wordmarkText = "Zirmeto"

    var body: some View {
        HStack(spacing: 10) {
            ZirmetoBrandMark(height: 26)
            Text(Self.wordmarkText)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(ZirmetoTheme.ink)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(UXText.text("app.name"))
    }
}
