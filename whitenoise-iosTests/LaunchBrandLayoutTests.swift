import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
@Suite(.serialized)
struct LaunchBrandLayoutTests {
    private static let markIdentifier = "launch.mark"

    @Test(arguments: [
        CGSize(width: 320, height: 568),
        CGSize(width: 912, height: 420),
        CGSize(width: 834, height: 1194),
    ])
    func launchAndRuntimeLoadingKeepTheSameMarkFrame(size: CGSize) async throws {
        let launch = try #require(UIStoryboard(name: "LaunchScreen", bundle: .main).instantiateInitialViewController())
        let expected = try await Self.markFrame(in: launch, size: size)
        #expect(expected.width > 0)
        #expect(expected.height <= size.height * 0.3 + 1)
        #expect(abs(expected.midX - size.width / 2) < 1)
        #expect(abs(expected.midY - size.height / 2) < 1)

        for textSize in [DynamicTypeSize.large, .accessibility5] {
            let loading = UIHostingController(rootView:
                LaunchBrandView().ignoresSafeArea()
                    .environment(\.dynamicTypeSize, textSize)
            )
            let actual = try await Self.markFrame(in: loading, size: size)
            #expect(abs(actual.minX - expected.minX) < 1)
            #expect(abs(actual.minY - expected.minY) < 1)
            #expect(abs(actual.width - expected.width) < 1)
            #expect(abs(actual.height - expected.height) < 1)
        }
    }

    private static func markFrame(in controller: UIViewController, size: CGSize) async throws -> CGRect {
        // UIKit can turn a landscape window back to the scene's portrait size.
        // Give the child the requested bounds independently of the window.
        let host = UIViewController()
        host.addChild(controller)
        controller.view.autoresizingMask = []
        controller.view.frame = CGRect(origin: .zero, size: size)
        host.view.addSubview(controller.view)
        controller.didMove(toParent: host)

        return try await withHostedWindow(host) { _ in
            controller.view.layoutIfNeeded()
            try #require(controller.view.bounds.size == size)
            let mark = try #require(Self.mark(in: controller.view) as? UIImageView)
            // A blank splash would still lay out an empty view under the identifier.
            #expect(mark.image != nil)
            return mark.convert(mark.bounds, to: controller.view)
        }
    }

    // 912x420 is the compact-height case that lays Welcome out side by side.
    @Test(arguments: [
        CGSize(width: 320, height: 568),
        CGSize(width: 912, height: 420),
        CGSize(width: 1194, height: 834),
    ])
    func welcomeMarkRemainsVisibleAndBounded(size: CGSize) async throws {
        let suiteName = "LaunchBrandLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        let appState = AppState.test()
        let key = WelcomeView.hasAcceptedTermsStorageKey
        for accepted in [false, true] {
            defaults.set(accepted, forKey: key)
            for textSize in [DynamicTypeSize.large, .accessibility5] {
                // Navigation can publish a zero-size frame before its first usable layout.
                let markReport = FrameReport()
                let actionsReport = FrameReport()
                let welcome = UIHostingController(rootView:
                    NavigationStack { WelcomeView() }
                        .environment(appState)
                        .defaultAppStorage(defaults)
                        .environment(\.dynamicTypeSize, textSize)
                        .environment(\.verticalSizeClass, size.height < 500 ? .compact : .regular)
                        .overlayPreferenceValue(WelcomeBrandBoundsKey.self) { anchor in
                            GeometryReader { geometry in
                                Color.clear
                                    .onChange(of: anchor.map { geometry[$0] }, initial: true) { _, frame in
                                        markReport.record(frame)
                                    }
                            }
                            .allowsHitTesting(false)
                        }
                        .overlayPreferenceValue(WelcomeActionsBoundsKey.self) { anchor in
                            GeometryReader { geometry in
                                Color.clear
                                    .onChange(of: anchor.map { geometry[$0] }, initial: true) { _, frame in
                                        actionsReport.record(frame)
                                    }
                            }
                            .allowsHitTesting(false)
                        }
                )
                window.rootViewController = welcome
                window.makeKeyAndVisible()
                welcome.view.layoutIfNeeded()

                // SwiftUI Image need not create a UIImageView; measure its rendered layout instead.
                let actual = try #require(
                    await markReport.usableFrame(timeout: .seconds(5)),
                    "Welcome logo did not report layout for \(size), \(textSize), accepted=\(accepted)"
                )
                #expect(actual.width > 0)
                #expect(actual.height > 0)
                #expect(actual.width <= window.bounds.width * 0.5 + 1)
                #expect(actual.height <= window.bounds.height * 0.3 + 1)
                #expect(window.bounds.insetBy(dx: -1, dy: -1).contains(actual))

                let actions = try #require(
                    await actionsReport.usableFrame(timeout: .seconds(5)),
                    "Welcome actions did not report layout for \(size), \(textSize), accepted=\(accepted)"
                )
                #expect(actions.width > 0)
                #expect(actions.height > 0)
                #expect(actions.minX >= -1 && actions.maxX <= window.bounds.width + 1)
                if !textSize.isAccessibilitySize {
                    // Standard text sizes keep the notice and both buttons pinned on screen in portrait and landscape.
                    #expect(window.bounds.insetBy(dx: -1, dy: -1).contains(actions))
                } else {
                    // Accessibility text sizes place actions inside the ScrollView so their full height is reachable.
                    let scrollView = try #require(Self.firstScrollView(in: welcome.view))
                    let actionsInScrollContent = scrollView.convert(actions, from: welcome.view)
                    #expect(actionsInScrollContent.maxY <= scrollView.contentSize.height + 1)
                }
            }
        }
    }

    private static func mark(in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == markIdentifier {
            return view
        }
        return view.subviews.lazy.compactMap { mark(in: $0) }.first
    }

    private static func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView {
            return scrollView
        }
        return view.subviews.lazy.compactMap { firstScrollView(in: $0) }.first
    }
}

/// Resolves once a measured Welcome region reports a non-empty frame, or with
/// nil when the timeout passes first; no fixed sleeps on the happy path.
@MainActor
private final class FrameReport {
    private var frame: CGRect?
    private let reported = TestLatch()

    func record(_ frame: CGRect?) {
        guard let frame, !frame.isEmpty else { return }
        self.frame = frame
        reported.signal()
    }

    func usableFrame(timeout: Duration) async -> CGRect? {
        try? await reported.wait(timeout: timeout)
        return frame
    }
}
