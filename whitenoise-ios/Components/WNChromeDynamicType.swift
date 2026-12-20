import SwiftUI
import Synchronization
import UIKit

/// Bar and composer controls stop growing at `maximum`, the way system bars
/// do, so at accessibility sizes they leave room for the text beside them.
/// Past it, a long press shows the control in the Large Content Viewer.
nonisolated enum WNChromeDynamicType {
    static let maximum: DynamicTypeSize = .xxxLarge

    private struct CacheKey: Hashable, Sendable {
        let valueBitPattern: UInt64
        let textStyleRawValue: String
        let cappedSize: DynamicTypeSize
    }

    private static let maxCacheEntries = 256
    private static let scaledValueCache = Mutex<[CacheKey: CGFloat]>([:])

    static func capped(_ size: DynamicTypeSize) -> DynamicTypeSize {
        min(size, maximum)
    }

    /// `@ScaledMetric` with the cap applied: `value` scaled for `size`, but no
    /// further than it scales at `maximum`.
    static func scaled(
        _ value: CGFloat,
        relativeTo textStyle: UIFont.TextStyle = .body,
        at size: DynamicTypeSize
    ) -> CGFloat {
        let cappedSize = capped(size)
        let key = CacheKey(
            valueBitPattern: Double(value).bitPattern,
            textStyleRawValue: textStyle.rawValue,
            cappedSize: cappedSize
        )
        if let cached = scaledValueCache.withLock({ $0[key] }) {
            return cached
        }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(cappedSize))
        let scaled = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: value, compatibleWith: traits)
        scaledValueCache.withLock { cache in
            if cache.count < maxCacheEntries {
                cache[key] = scaled
            }
        }
        return scaled
    }
}

extension View {
    /// Caps a control at `WNChromeDynamicType.maximum` and lets a long press
    /// show it enlarged instead.
    func wnChromeDynamicType() -> some View {
        dynamicTypeSize(...WNChromeDynamicType.maximum)
            .accessibilityShowsLargeContentViewer()
    }
}
