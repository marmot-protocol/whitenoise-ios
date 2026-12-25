import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

struct WNButtonTests {
    @Test func chromeControlsGrowWithTextUntilTheCapThenStop() {
        let base = WNSecondaryButtonStyle.Metrics.circleDiameter
        let atCap = WNChromeDynamicType.scaled(base, at: WNChromeDynamicType.maximum)

        #expect(WNChromeDynamicType.scaled(base, at: .xSmall) < WNChromeDynamicType.scaled(base, at: .large))
        #expect(WNChromeDynamicType.scaled(base, at: .large) < atCap)
        for size in DynamicTypeSize.allCases where size > WNChromeDynamicType.maximum {
            #expect(WNChromeDynamicType.scaled(base, at: size) == atCap)
        }
    }

    @Test func cappedChromeStillClearsTheMinimumTapTargetAtTheDefaultSize() {
        let diameter = WNChromeDynamicType.scaled(WNSecondaryButtonStyle.Metrics.circleDiameter, at: .large)
        #expect(diameter >= 44)
    }

    @Test func accentIsMonochromeAgainstTheColorScheme() {
        #expect(WNButton.Metrics.accent(for: .light) == .black)
        #expect(WNButton.Metrics.accent(for: .dark) == .white)
    }

    @Test func disabledPrimaryContentLooksDifferentFromEnabled() {
        for colorScheme in [ColorScheme.light, .dark] {
            #expect(
                WNButton.Metrics.contentColor(emphasis: .primary, colorScheme: colorScheme, isEnabled: false)
                    != WNButton.Metrics.contentColor(emphasis: .primary, colorScheme: colorScheme, isEnabled: true)
            )
        }
    }

    @Test func fallbackLabelMinHeightClearsTheAppleMinimumTapTarget() {
        #expect(WNButton.Metrics.fallbackLabelMinHeight >= 44)
    }

    /// A new call site must keep its own circle until it opts out, so a toolbar
    /// item that hides the shared background cannot silently lose all chrome.
    @Test @MainActor func anIconButtonDrawsItsOwnSurfaceUnlessToldOtherwise() {
        let button = WNIconButton(
            title: "Close search",
            systemImage: "xmark",
            action: {}
        )

        #expect(button.emphasis == .secondary)
        #expect(button.chrome == .own)
        #expect(
            !WNIconButton.inheritsContainerSurface(
                emphasis: button.emphasis,
                chrome: button.chrome
            )
        )
    }

    @MainActor
    @Test func destructiveLabelsMeetTextContrastAcrossAppearanceAndContrastSettings() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            for contrast in [UIAccessibilityContrast.normal, .high] {
                let scheme: ColorScheme = style == .dark ? .dark : .light
                #expect(ContrastProbe.ratio(
                    foreground: WNButton.Metrics.contentColor(emphasis: .destructive, colorScheme: scheme, isEnabled: true),
                    background: WNButton.Metrics.tint(for: .destructive, colorScheme: scheme),
                    style: style,
                    contrast: contrast
                ) >= 4.5)
            }
        }
    }

    /// A destructive button is never a bare toolbar item, so it always paints
    /// its own red surface instead of borrowing a container's.
    @Test func destructiveAlwaysPaintsItsOwnSurface() {
        for size in [WNButton.Size.large, .standard, .compact] {
            #expect(WNButton.Metrics.drawsOwnSurface(emphasis: .destructive, size: size))
        }
    }

    /// Moved from WNSearchBarPaletteTests: the search bar's clear control
    /// forwards to these two colors, so the glyph-on-fill guard lives here.
    @MainActor
    @Test(arguments: [ColorScheme.light, .dark])
    func primaryContentStaysLegibleOnTheAccentFill(_ scheme: ColorScheme) {
        let style: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
        let ratio = ContrastProbe.ratio(
            foreground: WNButton.Metrics.contentColor(
                emphasis: .primary,
                colorScheme: scheme,
                isEnabled: true
            ),
            background: WNButton.Metrics.accent(for: scheme),
            style: style
        )

        #expect(ratio >= 4.5, "primary glyph contrast \(ratio) in \(scheme)")
    }

    /// The system's prominent style draws a label white, also on the accent of
    /// dark mode, which is white too. White is right only on a red button.
    @MainActor
    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func thePrimaryStyleColorsAPlainLabelToFitItsButton(style: UIUserInterfaceStyle) async throws {
        let plain = try await drawnLuminances(of: .init(role: nil, style: style))
        #expect(WCAGContrast.ratio(plain.label, plain.fill) >= 4.5, "\(plain)")

        let red = try await drawnLuminances(of: .init(role: .destructive, style: style))
        #expect(red.label > red.fill, "\(red)")
    }

    private struct DrawnButton {
        let role: ButtonRole?
        let style: UIUserInterfaceStyle
    }

    /// With a square as its label, a button shows the label's color in the
    /// middle and its fill around that.
    @MainActor
    private func drawnLuminances(of button: DrawnButton) async throws -> (label: CGFloat, fill: CGFloat) {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let view = Button(role: button.role) {} label: { Rectangle().frame(width: 40, height: 40) }
            .wnPrimaryButtonStyle()
            .tint(button.role == .destructive ? .red : nil)
            .frame(width: bounds.width, height: bounds.height)
            .ignoresSafeArea()
        return try await withHostedWindow(
            UIHostingController(rootView: view), frame: bounds, style: button.style
        ) { window in
            let image = try #require(UIGraphicsImageRenderer(bounds: bounds).image { _ in
                window.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }.cgImage)
            func luminance(x: CGFloat) throws -> CGFloat {
                let context = try #require(CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: bounds.offsetBy(dx: -x, dy: -bounds.midY))
                let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
                return WCAGContrast.relativeLuminance(UIColor(
                    red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255, blue: CGFloat(pixel[2]) / 255, alpha: 1))
            }
            return (label: try luminance(x: 50), fill: try luminance(x: 25))
        }
    }

    /// The asset-catalog AccentColor is the only place the catalog is tied to
    /// the code accent.
    @MainActor
    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func accentColorAssetMatchesExistingMonochromeControls(style: UIUserInterfaceStyle) throws {
        let asset = try #require(UIColor(named: "AccentColor"))
        let channels = ContrastProbe.channels(Color(uiColor: asset), style: style)
        let expected: Double = style == .dark ? 1 : 0
        #expect(channels.red == expected)
        #expect(channels.green == expected)
        #expect(channels.blue == expected)
        #expect(channels.alpha == 1)
        #expect(ContrastProbe.ratio(
            foreground: WNNeutralAccent.foreground,
            background: Color(uiColor: asset),
            style: style
        ) >= 4.5)
    }

    @MainActor
    @Test func windowTintTracksThemeChanges() throws {
        let window = UIWindow()
        let asset = try #require(UIColor(named: "AccentColor"))
        for theme in [AppearanceTheme.light, .dark, .system] {
            AppAppearanceRuntime.apply(theme: theme, to: [window])
            #expect(window.overrideUserInterfaceStyle == theme.userInterfaceStyle)
            let traits = UITraitCollection(userInterfaceStyle: theme.userInterfaceStyle)
            #expect(window.tintColor.resolvedColor(with: traits) == asset.resolvedColor(with: traits))
        }
    }
}
