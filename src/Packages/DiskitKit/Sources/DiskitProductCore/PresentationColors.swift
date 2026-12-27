public struct ProductColor: Hashable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public var alpha: Double = 1
    public func opacity(_ value: Double) -> Self {
        var result = self; result.alpha = value; return result
    }
}
public struct TreemapHierarchyColorComponents: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
}

/// The family policy separates meaningful nested branches. Within each small
/// local family, depth changes luminance while preserving its hue.
public enum TreemapHierarchyPalette {
    private static let baseColors: [TreemapHierarchyColorComponents] = [
        .init(red: 0.18, green: 0.52, blue: 0.96), // blue
        .init(red: 0.90, green: 0.28, blue: 0.62), // magenta
        .init(red: 0.72, green: 0.82, blue: 0.20), // lime
        .init(red: 0.08, green: 0.72, blue: 0.78), // cyan
        .init(red: 0.98, green: 0.68, blue: 0.16), // orange
        .init(red: 0.62, green: 0.34, blue: 0.92), // violet
        .init(red: 0.20, green: 0.76, blue: 0.48), // green
        .init(red: 0.96, green: 0.38, blue: 0.28), // red
        .init(red: 0.38, green: 0.42, blue: 0.94), // indigo
    ]

    public static func components(family: Int, depth: Int) -> TreemapHierarchyColorComponents {
        let index = max(0, family) % baseColors.count
        let base = baseColors[index]
        let depthOffset = max(0, depth - 1)
        let luminance = max(0.72, 1 - Double(depthOffset) * 0.055)
        return TreemapHierarchyColorComponents(
            red: base.red * luminance,
            green: base.green * luminance,
            blue: base.blue * luminance
        )
    }

}
public enum TreemapFileTypePalette {
    private static let otherVariants: [ProductColor] = [
        ProductColor(red: 0.34, green: 0.37, blue: 0.86),
        ProductColor(red: 0.00, green: 0.57, blue: 0.76),
        ProductColor(red: 0.18, green: 0.62, blue: 0.43),
        ProductColor(red: 0.78, green: 0.48, blue: 0.08),
        ProductColor(red: 0.72, green: 0.24, blue: 0.64),
        ProductColor(red: 0.82, green: 0.31, blue: 0.30),
        ProductColor(red: 0.38, green: 0.53, blue: 0.91),
    ]
    private static let aggregateVariants: [ProductColor] = [
        ProductColor(red: 0.56, green: 0.35, blue: 0.72),
        ProductColor(red: 0.24, green: 0.52, blue: 0.70),
        ProductColor(red: 0.30, green: 0.58, blue: 0.46),
        ProductColor(red: 0.70, green: 0.43, blue: 0.20),
    ]

    public static func color(
        _ category: TreemapFileTypeCategory,
        depth: Int,
        variantSeed: UInt64 = 0
    ) -> ProductColor {
        let base: ProductColor = switch category {
        case .folder: ProductColor(red: 0.18, green: 0.42, blue: 0.68)
        case .application: ProductColor(red: 0.82, green: 0.20, blue: 0.42)
        case .image: ProductColor(red: 0.55, green: 0.28, blue: 0.78)
        case .video: ProductColor(red: 0.86, green: 0.38, blue: 0.12)
        case .audio: ProductColor(red: 0.00, green: 0.55, blue: 0.58)
        case .document: ProductColor(red: 0.08, green: 0.39, blue: 0.78)
        case .archive: ProductColor(red: 0.65, green: 0.43, blue: 0.08)
        case .code: ProductColor(red: 0.15, green: 0.55, blue: 0.30)
        case .data: ProductColor(red: 0.32, green: 0.31, blue: 0.72)
        case .link: ProductColor(red: 0.00, green: 0.48, blue: 0.68)
        case .other: otherVariants[Int(variantSeed % UInt64(otherVariants.count))]
        case .smallerObjects:
            aggregateVariants[Int(variantSeed % UInt64(aggregateVariants.count))]
        }
        let depthOpacity = max(0.82, 1 - Double(max(0, depth - 1)) * 0.025)
        return base.opacity(depthOpacity)
    }
}

