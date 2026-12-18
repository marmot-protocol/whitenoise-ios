import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
struct WNToggleTests {
    @Test(arguments: [
        (ColorScheme.light, UIAccessibilityContrast.normal),
        (ColorScheme.light, UIAccessibilityContrast.high),
        (ColorScheme.dark, UIAccessibilityContrast.normal),
        (ColorScheme.dark, UIAccessibilityContrast.high),
    ])
    func thumbStaysVisibleAgainstTheOnTint(scheme: ColorScheme, contrast: UIAccessibilityContrast) {
        let ratio = ContrastProbe.ratio(
            foreground: WNTogglePalette.thumb,
            background: WNTogglePalette.onTint(for: scheme),
            style: scheme == .dark ? .dark : .light,
            contrast: contrast
        )

        #expect(ratio >= 3)
    }

    @Test(arguments: [UIAccessibilityContrast.normal, .high])
    func darkOnTintStaysDistinctFromOffTrackOnDarkAndPureBlack(contrast: UIAccessibilityContrast) {
        let onTint = WNTogglePalette.onTint(for: .dark)
        let onChannels = ContrastProbe.channels(onTint, style: .dark, contrast: contrast)
        let onLuminance = ContrastProbe.relativeLuminance(onChannels)

        // Distinct from achromatic gray/disabled tracks.
        let channelSpread = max(onChannels.red, onChannels.green, onChannels.blue)
            - min(onChannels.red, onChannels.green, onChannels.blue)
        #expect(channelSpread >= 0.3)

        // Distinct by luminance against both dark grouped rows and pure black,
        // and >= 3:1 against the native dark off track in normal contrast.
        for surface in [Color(uiColor: .secondarySystemGroupedBackground), Color.black] {
            let surfaceRatio = ContrastProbe.ratio(
                foreground: onTint,
                background: surface,
                style: .dark,
                contrast: contrast
            )
            #expect(surfaceRatio >= 4.5)

            if contrast == .normal {
                let offTrack = composited(
                    foreground: ContrastProbe.channels(Color(uiColor: .systemFill), style: .dark, contrast: contrast),
                    over: ContrastProbe.channels(surface, style: .dark, contrast: contrast)
                )
                let offLuminance = ContrastProbe.relativeLuminance(offTrack)
                let ratio = Double(WCAGContrast.ratio(CGFloat(onLuminance), CGFloat(offLuminance)))
                #expect(ratio >= 3)
            }
        }
    }

    @Test(.serialized, arguments: [
        (UIUserInterfaceStyle.light, UIAccessibilityContrast.normal, Color(uiColor: .secondarySystemGroupedBackground)),
        (UIUserInterfaceStyle.dark, UIAccessibilityContrast.normal, Color(uiColor: .secondarySystemGroupedBackground)),
        (UIUserInterfaceStyle.dark, UIAccessibilityContrast.normal, Color.black),
        (UIUserInterfaceStyle.dark, UIAccessibilityContrast.high, Color(uiColor: .secondarySystemGroupedBackground)),
    ])
    func renderedOnAndOffSwitchesAreVisiblyDistinctAndPreserveNativeSemantics(
        style: UIUserInterfaceStyle,
        contrast: UIAccessibilityContrast,
        surface: Color
    ) async throws {
        let scheme: ColorScheme = style == .dark ? .dark : .light
        let fixture = ToggleRenderFixture(surface: surface)
            .environment(\.colorScheme, scheme)
            .tint(.accentColor)
        let host = UIHostingController(rootView: fixture)
        host.traitOverrides.accessibilityContrast = contrast

        try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 390, height: 320), style: style) { window in
            window.tintColor = UIColor(named: "AccentColor")
            window.traitOverrides.accessibilityContrast = contrast
            window.layoutIfNeeded()
            await Task.yield()
            window.layoutIfNeeded()

            let switches = Self.findSwitches(in: window).sorted {
                $0.convert($0.bounds, to: window).minY < $1.convert($1.bounds, to: window).minY
            }
            try #require(switches.count == 4)

            let onSwitch = switches[0]
            let offSwitch = switches[1]
            let disabledOnSwitch = switches[2]
            let disabledOffSwitch = switches[3]

            #expect(onSwitch.isOn)
            #expect(onSwitch.isEnabled)
            #expect(!offSwitch.isOn)
            #expect(offSwitch.isEnabled)
            #expect(disabledOnSwitch.isOn)
            #expect(!disabledOnSwitch.isEnabled)
            #expect(!disabledOffSwitch.isOn)
            #expect(!disabledOffSwitch.isEnabled)

            let fullImage = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }

            let onMetrics = try Self.averageTrackSample(of: onSwitch, in: window, image: fullImage)
            let offMetrics = try Self.averageTrackSample(of: offSwitch, in: window, image: fullImage)

            // Rendered ON and OFF switches must differ meaningfully in actual pixels.
            let channelDelta = abs(onMetrics.red - offMetrics.red)
                + abs(onMetrics.green - offMetrics.green)
                + abs(onMetrics.blue - offMetrics.blue)
            #expect(channelDelta >= 0.25)

            if style == .dark {
                // In dark mode the ON track renders with a distinct green dominance, not neutral gray.
                #expect(onMetrics.green - max(onMetrics.red, onMetrics.blue) >= 0.15)
            } else {
                // In light mode the ON track stays visibly darker than the neutral OFF track.
                #expect(ContrastProbe.relativeLuminance(onMetrics) < ContrastProbe.relativeLuminance(offMetrics))
            }
        }
    }

    private func composited(
        foreground: ContrastProbe.Channels,
        over background: ContrastProbe.Channels
    ) -> ContrastProbe.Channels {
        ContrastProbe.Channels(
            red: foreground.red * foreground.alpha + background.red * (1 - foreground.alpha),
            green: foreground.green * foreground.alpha + background.green * (1 - foreground.alpha),
            blue: foreground.blue * foreground.alpha + background.blue * (1 - foreground.alpha),
            alpha: 1
        )
    }

    private static func findSwitches(in root: UIView) -> [UISwitch] {
        var result: [UISwitch] = []
        if let toggle = root as? UISwitch { result.append(toggle) }
        for subview in root.subviews {
            result.append(contentsOf: findSwitches(in: subview))
        }
        return result
    }

    /// Samples the track region opposite the thumb (left third when ON, right third when OFF)
    /// so the measurement reflects the rendered track rather than the thumb or outer background.
    private static func averageTrackSample(
        of toggle: UISwitch,
        in window: UIWindow,
        image: UIImage
    ) throws -> ContrastProbe.Channels {
        let cgImage = try #require(image.cgImage)
        let frame = toggle.convert(toggle.bounds, to: window)
        let scale = image.scale
        let xFraction: ClosedRange<CGFloat> = toggle.isOn ? 0.14...0.36 : 0.64...0.86
        let minX = max(0, Int(floor((frame.minX + frame.width * xFraction.lowerBound) * scale)))
        let maxX = min(cgImage.width - 1, Int(ceil((frame.minX + frame.width * xFraction.upperBound) * scale)))
        let minY = max(0, Int(floor((frame.minY + frame.height * 0.30) * scale)))
        let maxY = min(cgImage.height - 1, Int(ceil((frame.minY + frame.height * 0.70) * scale)))
        try #require(maxX > minX && maxY > minY)

        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = try #require(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var redSum = 0.0
        var greenSum = 0.0
        var blueSum = 0.0
        var count = 0.0
        for y in minY...maxY {
            for x in minX...maxX {
                let offset = (y * width + x) * 4
                redSum += Double(bytes[offset]) / 255.0
                greenSum += Double(bytes[offset + 1]) / 255.0
                blueSum += Double(bytes[offset + 2]) / 255.0
                count += 1
            }
        }
        try #require(count > 0)
        return ContrastProbe.Channels(
            red: redSum / count,
            green: greenSum / count,
            blue: blueSum / count,
            alpha: 1
        )
    }
}

private struct ToggleRenderFixture: View {
    let surface: Color
    @State private var onEnabled = true
    @State private var offEnabled = false
    @State private var onDisabled = true
    @State private var offDisabled = false

    var body: some View {
        VStack(spacing: 12) {
            WNToggle("Enabled On", isOn: $onEnabled)
            WNToggle("Enabled Off", isOn: $offEnabled)
            WNToggle("Disabled On", isOn: $onDisabled)
                .disabled(true)
            WNToggle("Disabled Off", isOn: $offDisabled)
                .disabled(true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(surface)
    }
}
