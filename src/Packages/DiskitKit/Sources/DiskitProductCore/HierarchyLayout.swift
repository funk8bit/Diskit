import Foundation
import DiskitScanner

public struct HierarchyRegion: Sendable {
    public let item: VisualizationItem
    public let bounds: ProductRect
    public var start: Double = 0
    public var sweep: Double = 0
    public var inner: Double = 0
    public var outer: Double = 0
    public var radial = false
    public var container = false
    public var interactive = true
    public let color: ProductColor
    fileprivate let treemapTypeColor: ProductColor
    /// The file-type category behind `treemapTypeColor`, worked out with it.
    package let fileTypeCategory: TreemapFileTypeCategory

    /// File-category coloring is a treemap preference. Sunburst always varies
    /// by branch and ring depth, including after switching from a type-colored treemap.
    public func resolvedColor(fileTypes: Bool) -> ProductColor {
        fileTypes && !radial ? treemapTypeColor : color
    }
}

/// Immutable, viewport-specific output. Native frontends cache this value
/// across hover/selection redraws; none of the algorithms depend on a toolkit.
public struct HierarchyLayout: Sendable {
    public let regions: [HierarchyRegion]
    /// Focus-summary/navigation space, including a root with no descendants.
    public let sunburstCenter: (center: ProductPoint, radius: Double)?
    /// Opt-in workspace metadata; existing renderers and Sunburst keep their hit policy.
    public let treemapWorkspace: TreemapWorkspaceGeometry?
    private let treemap: TreemapLayoutResult?
    private let center: ProductPoint
    public init(items: [VisualizationItem], treemap: Bool, width: Double, height: Double) {
        let center = ProductPoint(x: width / 2, y: height / 2)
        self.center = center
        let viewport = ProductRect(x: 0, y: 0, width: width, height: height)
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              (width * height).isFinite, !items.isEmpty else {
            regions = []; self.treemap = nil; sunburstCenter = nil; treemapWorkspace = nil; return
        }
        func color(_ item: VisualizationItem, family: Int) -> ProductColor {
            let c = TreemapHierarchyPalette.components(family: family, depth: item.node.depth)
            return ProductColor(red: c.red, green: c.green, blue: c.blue)
        }
        // The category and the colour from one reading of the name's extension.
        func typeColor(_ item: VisualizationItem) -> (color: ProductColor, category: TreemapFileTypeCategory) {
            let type = TreemapFileTypeClassifier.categoryAndColorVariantSeed(for: item)
            return (TreemapFileTypePalette.color(type.category, depth: item.node.depth, variantSeed: type.variantSeed),
                    type.category)
        }
        if treemap {
            sunburstCenter = nil
            // The layout's own colour families and container items serve the
            // containers too.
            let (result, families, containerItems) = TreemapLayout.layout(items: items, in: viewport,
                minimumBlockSize: 2, revision: Revision(rawValue: 0), keepsContainerItems: true)
            self.treemap = result
            treemapWorkspace = items.first(where: { $0.node.depth == 0 }).map {
                TreemapWorkspaceGeometry(result: result, root: $0)
            }
            // Containers are overlays: draw after leaf fills, and use the same
            // shared border/header hit policy as macOS.
            var regions: [HierarchyRegion] = []
            regions.reserveCapacity(result.blocks.count + result.containers.count)
            for block in result.blocks {
                let type = typeColor(block.item)
                regions.append(HierarchyRegion(item: block.item, bounds: block.rect,
                    interactive: block.isIndividuallyInteractive,
                    color: color(block.item, family: block.colorBranch), treemapTypeColor: type.color,
                    fileTypeCategory: type.category))
            }
            for (container, item) in zip(result.containers, containerItems) {
                let type = typeColor(item)
                regions.append(HierarchyRegion(item: item, bounds: container.rect, container: true,
                    color: color(item, family: families[item.id] ?? item.branch), treemapTypeColor: type.color,
                    fileTypeCategory: type.category))
            }
            self.regions = regions
        } else {
            self.treemap = nil
            treemapWorkspace = nil
            let projected = VisualizationDepthProjection.make(items: items,
                maximumDepth: SunburstDepthPolicy.maximumDepth(in: items))
            let children = Dictionary(grouping: projected.filter { $0.node.depth > 0 }, by: \.parent)
            let maximumDepth = max(1, projected.map(\.node.depth).max() ?? 1)
            // Reserve a bounded gutter for continuation strokes and native
            // capacity rings instead of losing 10% of a large chart's diameter.
            let side = min(width, height)
            let radius = side / 2 - min(12, side * 0.05)
            sunburstCenter = (center, radius * 0.30)
            let ring = 0.70 / Double(maximumDepth)
            var output: [HierarchyRegion] = []
            func sum(_ values: [VisualizationItem]) -> UInt64 {
                values.reduce(0) { previous, item in
                    let next = previous.addingReportingOverflow(item.weight)
                    return next.overflow ? .max : next.partialValue
                }
            }
            func append(_ item: VisualizationItem, start: Double, sweep: Double) {
                let inner = radius * (0.30 + Double(item.node.depth - 1) * ring)
                let outer = radius * (0.30 + Double(item.node.depth) * ring)
                let type = typeColor(item)
                output.append(HierarchyRegion(item: item,
                    bounds: ProductRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2),
                    start: start, sweep: sweep, inner: inner, outer: outer, radial: true,
                    interactive: sweep > 0, color: PresentationColors.sunburst(branch: item.branch, depth: item.node.depth),
                    treemapTypeColor: type.color, fileTypeCategory: type.category))
                let descendants = children[item.id] ?? []
                let total = max(1, max(item.weight, sum(descendants)))
                var cursor = start
                for child in descendants {
                    let span = sweep * Double(child.weight) / Double(total)
                    append(child, start: cursor, sweep: span); cursor += span
                }
            }
            if let root = projected.first(where: { $0.node.depth == 0 }) {
                let descendants = children[root.id] ?? []
                let total = max(1, max(root.weight, sum(descendants)))
                var cursor = -Double.pi / 2
                for child in descendants {
                    let span = 2 * Double.pi * Double(child.weight) / Double(total)
                    append(child, start: cursor, sweep: span); cursor += span
                }
            }
            regions = output
        }
    }
    public func hitTest(x: Double, y: Double) -> NodeID? {
        guard x.isFinite, y.isFinite else { return nil }
        let point = ProductPoint(x: x, y: y)
        if let treemap {
            return TreemapLayout.hitTestContainerBorder(point, in: treemap)?.id
                ?? TreemapLayout.hitTest(point, in: treemap)?.id
        }
        let radius = hypot(x - center.x, y - center.y)
        var angle = atan2(y - center.y, x - center.x)
        if angle < -Double.pi / 2 { angle += 2 * Double.pi }
        return regions.first {
            $0.interactive && radius >= $0.inner && radius <= $0.outer
                && angle >= $0.start && angle < $0.start + $0.sweep
        }?.item.id
    }
}

public enum PresentationColors {
    private static let sunburstColors: [ProductColor] = [
        .init(red: 0.18, green: 0.52, blue: 0.96), .init(red: 0.08, green: 0.72, blue: 0.78),
        .init(red: 0.20, green: 0.76, blue: 0.48), .init(red: 0.72, green: 0.82, blue: 0.20),
        .init(red: 0.98, green: 0.68, blue: 0.16), .init(red: 0.96, green: 0.38, blue: 0.28),
        .init(red: 0.90, green: 0.28, blue: 0.62), .init(red: 0.62, green: 0.34, blue: 0.92),
        .init(red: 0.38, green: 0.42, blue: 0.94)
    ]
    public static func sunburst(branch: Int, depth: Int) -> ProductColor {
        let index = ((max(0, branch) % 9) * 3 + max(0, depth - 1)) % 9
        return sunburstColors[index].opacity(max(0.78, 1 - Double(depth - 1) * 0.035))
    }
}
