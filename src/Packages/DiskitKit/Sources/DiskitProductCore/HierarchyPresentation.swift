import Foundation
import DiskitScanner

// Extracted from the accepted macOS presentation implementation. Keep this
// target independent of UI frameworks.
public struct ProductPoint: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}
public struct ProductSize: Hashable, Sendable {
    public var width: Double
    public var height: Double
    public static let zero = Self(width: 0, height: 0)
}
public struct ProductRect: Hashable, Sendable {
    public var origin: ProductPoint
    public var size: ProductSize
    public init(x: Double, y: Double, width: Double, height: Double) {
        origin = ProductPoint(x: x, y: y); size = ProductSize(width: width, height: height)
    }
    public init(origin: ProductPoint, size: ProductSize) { self.origin = origin; self.size = size }
    public static let zero = Self(x: 0, y: 0, width: 0, height: 0)
    public var x: Double { origin.x }
    public var y: Double { origin.y }
    public var width: Double { size.width }
    public var height: Double { size.height }
    public var minX: Double { x }
    public var minY: Double { y }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var standardized: Self { self }
    public func contains(_ point: ProductPoint) -> Bool {
        width > 0 && height > 0 && point.x >= minX && point.x < maxX && point.y >= minY && point.y < maxY
    }
    public func insetBy(dx: Double, dy: Double) -> Self {
        Self(x: x + dx, y: y + dy, width: max(0, width - 2 * dx), height: max(0, height - 2 * dy))
    }
}
public struct PresentedNode: Hashable, Sendable {
    public let id: NodeID
    public let parent: NodeID?
    public let name: String
    public let kind: NodeKind
    public let bytes: UInt64
    public let depth: Int
    public var hasHiddenDescendants: Bool
    public var hiddenDescendantDepth: Int
    public init(id: NodeID, parent: NodeID?, name: String, kind: NodeKind,
                bytes: UInt64, depth: Int, hiddenDescendantDepth: Int = 0) {
        self.id = id; self.parent = parent; self.name = name; self.kind = kind
        self.bytes = bytes; self.depth = depth
        self.hiddenDescendantDepth = hiddenDescendantDepth
        hasHiddenDescendants = hiddenDescendantDepth > 0
    }
}
public struct VisualizationItem: Hashable, Sendable {
    public var node: PresentedNode
    public let branch: Int
    public let ancestry: [NodeID]
    public let aggregateMemberCount: Int
    public var id: NodeID { node.id }
    public var parent: NodeID? { node.parent }
    public var weight: UInt64 { node.bytes }
    public init(node: PresentedNode, branch: Int, ancestry: [NodeID], aggregateMemberCount: Int = 0) {
        self.node = node; self.branch = branch; self.ancestry = ancestry
        self.aggregateMemberCount = aggregateMemberCount
    }
}
public enum TreemapFileTypeCategory: String, CaseIterable, Hashable, Sendable {
    case folder, application, image, video, audio, document, archive, code, data, link, other, smallerObjects
}
public enum PresentationPolicy {
    public static let hierarchyDepth = 12
    public static let listDepth = 3
    public static let smallObjectFraction = 0.0001
}
public enum SunburstDepthPolicy {
    public static let baselineDepth = 5
    public static let maximumDepth = 8
    public static let meaningfulRootFraction = 0.005

    public static func maximumDepth(in items: [VisualizationItem]) -> Int {
        guard let root = items.first(where: { $0.node.depth == 0 }) else { return 0 }
        let deepestAvailable = items.map(\.node.depth).max() ?? 0
        var result = min(baselineDepth, deepestAvailable)
        guard root.weight > 0, deepestAvailable > baselineDepth else { return result }

        let upperBound = min(maximumDepth, deepestAvailable)
        for depth in (baselineDepth + 1)...upperBound {
            let hasMeaningfulNode = items.contains { item in
                item.node.depth == depth
                    && Double(item.weight) / Double(root.weight) >= meaningfulRootFraction
            }
            guard hasMeaningfulNode else { break }
            result = depth
        }
        return result
    }
}

public enum VisualizationDepthProjection {
    public static func make(
        items: [VisualizationItem],
        maximumDepth: Int
    ) -> [VisualizationItem] {
        var maximumProjectedDepthByAncestor: [NodeID: Int] = [:]
        maximumProjectedDepthByAncestor.reserveCapacity(items.count)
        for item in items {
            let projectedDepth = item.node.depth
                + (item.node.hasHiddenDescendants ? item.node.hiddenDescendantDepth : 0)
            for ancestor in item.ancestry {
                maximumProjectedDepthByAncestor[ancestor] = max(
                    maximumProjectedDepthByAncestor[ancestor] ?? 0,
                    projectedDepth
                )
            }
        }
        return items.filter { $0.node.depth <= maximumDepth }.map { item in
            var node = item.node
            let deepest = maximumProjectedDepthByAncestor[item.id] ?? node.depth
            if node.depth == maximumDepth, deepest > node.depth {
                node.hasHiddenDescendants = true
                node.hiddenDescendantDepth = deepest - node.depth
            }
            return VisualizationItem(
                node: node,
                branch: item.branch,
                ancestry: item.ancestry,
                aggregateMemberCount: item.aggregateMemberCount
            )
        }
    }
}

public struct TreemapBlock: Identifiable, Hashable, Sendable {
    public let item: VisualizationItem
    public let rect: ProductRect
    public let isIndividuallyInteractive: Bool
    public let colorBranch: Int

    public var id: NodeID { item.id }
}

public struct TreemapContainer: Identifiable, Hashable, Sendable {
    public let id: NodeID
    public let name: String
    public let rect: ProductRect
    public let depth: Int
}


public enum TreemapFileTypeClassifier {
    private static let applications: Set<String> = [
        "app", "appex", "bundle", "component", "framework", "kext", "plugin", "prefpane", "pkg"
    ]
    private static let images: Set<String> = [
        "ai", "avif", "bmp", "dng", "gif", "heic", "heif", "ico", "jpeg", "jpg", "png",
        "psd", "raw", "svg", "tif", "tiff", "webp"
    ]
    private static let videos: Set<String> = [
        "3gp", "avi", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "webm", "wmv"
    ]
    private static let audio: Set<String> = [
        "aac", "aiff", "alac", "flac", "m4a", "mid", "midi", "mp3", "ogg", "opus", "wav", "wma"
    ]
    private static let documents: Set<String> = [
        "csv", "doc", "docx", "epub", "key", "keynote", "md", "numbers", "odt", "pages", "pdf",
        "ppt", "pptx", "rtf", "rtfd", "text", "txt", "xls", "xlsx"
    ]
    private static let archives: Set<String> = [
        "7z", "bz2", "dmg", "gz", "img", "iso", "mpq", "rar", "sparsebundle", "sparseimage", "tar", "tgz",
        "txz", "xz", "zip", "zst"
    ]
    private static let code: Set<String> = [
        "c", "cc", "cmake", "cpp", "css", "go", "h", "hh", "hpp", "html", "java", "js", "jsx",
        "kt", "kts", "m", "mm", "php", "pl", "py", "rb", "rs", "sh", "swift", "ts", "tsx",
        "vue", "xml", "zsh"
    ]
    private static let data: Set<String> = [
        "bin", "blob", "cache", "ckpt", "dat", "db", "index", "json", "log", "model", "ndjson",
        "pak", "parquet", "plist", "safetensors", "sqlite", "sqlite3", "sql", "toml", "tsv",
        "weights", "yaml", "yml"
    ]

    public static func category(for item: VisualizationItem) -> TreemapFileTypeCategory {
        kindCategory(of: item) ?? fileCategory(pathExtension: pathExtension(of: item))
    }

    public static func colorVariantSeed(for item: VisualizationItem) -> UInt64 {
        colorVariantSeed(for: item, pathExtension: pathExtension(of: item))
    }

    /// `category(for:)` and `colorVariantSeed(for:)` from one reading of the
    /// name's extension.
    static func categoryAndColorVariantSeed(for item: VisualizationItem)
        -> (category: TreemapFileTypeCategory, variantSeed: UInt64) {
        let pathExtension = pathExtension(of: item)
        return (kindCategory(of: item) ?? fileCategory(pathExtension: pathExtension),
                colorVariantSeed(for: item, pathExtension: pathExtension))
    }

    private static func pathExtension(of item: VisualizationItem) -> String {
        (item.node.name as NSString).pathExtension.lowercased()
    }

    /// The category that doesn't depend on the name, or nil for a regular file.
    private static func kindCategory(of item: VisualizationItem) -> TreemapFileTypeCategory? {
        if item.aggregateMemberCount > 0 { return .smallerObjects }
        switch item.node.kind {
        case .directory:
            return .folder
        case .packageDirectory:
            return .application
        case .symbolicLink:
            return .link
        case .other:
            return .other
        case .regularFile:
            return nil
        }
    }

    private static func fileCategory(pathExtension: String) -> TreemapFileTypeCategory {
        if applications.contains(pathExtension) { return .application }
        if images.contains(pathExtension) { return .image }
        if videos.contains(pathExtension) { return .video }
        if audio.contains(pathExtension) { return .audio }
        if documents.contains(pathExtension) { return .document }
        if archives.contains(pathExtension) { return .archive }
        if code.contains(pathExtension) { return .code }
        if data.contains(pathExtension) { return .data }
        return .other
    }

    private static func colorVariantSeed(for item: VisualizationItem, pathExtension: String) -> UInt64 {
        guard !pathExtension.isEmpty else {
            return UInt64(item.parent?.rawValue ?? item.id.rawValue)
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in pathExtension.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}

/// Treemaps defer color-family assignment through an unbranched leading path,
/// then assign deliberately separated families to the meaningful sibling split
/// in descending weight order. Large branches split into new families again
/// below that level; small local groups retain their ancestor's family.
public enum TreemapColorFamilies {
    private static let dominantShare = 0.95

    public static func make(items: [VisualizationItem]) -> [NodeID: Int] {
        guard let root = items.first(where: { $0.node.depth == 0 }) else { return [:] }
        return rankedChildren(of: items, root: root).families
    }

    /// The items below `root` grouped by parent, each group ranked by weight,
    /// then ID, and the families assigned from them. A layout places each group
    /// in this order too, so one grouping and one sort of each group serve both.
    static func rankedChildren(of items: [VisualizationItem], root: VisualizationItem)
        -> (children: [NodeID?: [VisualizationItem]], families: [NodeID: Int]) {
        var children = Dictionary(grouping: items.filter { $0.node.depth > 0 }, by: \.parent)
        // Dominance sums each group in the items' order, so the leading path
        // is found before the groups are ranked.
        let leadingPath = leadingPath(below: root, in: children)
        // In place, by index: holding a view of the values would copy them.
        var index = children.values.startIndex
        while index != children.values.endIndex {
            children.values[index].sort {
                if $0.weight != $1.weight { return $0.weight > $1.weight }
                return $0.id < $1.id
            }
            children.values.formIndex(after: &index)
        }
        let rootChildren = children[root.id] ?? []
        var result: [NodeID: Int] = [:]
        result.reserveCapacity(items.count)

        func assignSubtree(_ item: VisualizationItem, family: Int) {
            result[item.id] = family
            let descendants = children[item.id] ?? []
            // A root such as /usr must not paint most of the viewport one hue.
            // Repartition branches occupying at least 2% of the displayed tree;
            // below that scale preserve local grouping instead of coloring noise.
            let separates = descendants.count > 1 && Double(item.weight) >= Double(root.weight) * 0.02
            for (rank, child) in descendants.enumerated() {
                assignSubtree(child, family: separates ? family + rank + 1 : family)
            }
        }

        var nextLevel = rootChildren
        for dominant in leadingPath {
            var rank = 0
            for sibling in nextLevel where sibling.id != dominant.id {
                rank += 1
                assignSubtree(sibling, family: rank)
            }
            nextLevel = children[dominant.id] ?? []
        }
        guard !leadingPath.isEmpty else {
            for (family, child) in rootChildren.enumerated() {
                assignSubtree(child, family: family)
            }
            return (children, result)
        }
        for item in leadingPath {
            result[item.id] = 0
        }
        for (family, child) in nextLevel.enumerated() {
            assignSubtree(child, family: family)
        }
        return (children, result)
    }

    /// The chain of dominant children below `root`, from the unranked groups.
    private static func leadingPath(below root: VisualizationItem,
                                    in children: [NodeID?: [VisualizationItem]]) -> [VisualizationItem] {
        var path: [VisualizationItem] = []
        var level = children[root.id] ?? []
        while let dominant = dominantChild(in: level) {
            path.append(dominant)
            level = children[dominant.id] ?? []
        }
        return path
    }

    private static func dominantChild(in siblings: [VisualizationItem]) -> VisualizationItem? {
        guard let largest = siblings.max(by: { $0.weight < $1.weight }) else { return nil }
        if siblings.count == 1 { return largest }
        let total = siblings.reduce(0.0) { $0 + Double($1.weight) }
        guard total > 0, Double(largest.weight) / total >= dominantShare else { return nil }
        return largest
    }
}

public struct TreemapLayoutResult: Hashable, Sendable {
    public let revision: Revision
    public let viewport: ProductRect
    public let blocks: [TreemapBlock]
    public let containers: [TreemapContainer]
}


public enum TreemapLayout {
    private struct WeightedEntry {
        let item: VisualizationItem?
        let area: Double
        let order: Int
    }
    private typealias Placement = (entry: WeightedEntry, rect: ProductRect)

    public static func make(
        items: [VisualizationItem],
        in viewport: ProductRect,
        minimumBlockSize: Double,
        revision: Revision
    ) -> TreemapLayoutResult {
        layout(items: items, in: viewport, minimumBlockSize: minimumBlockSize, revision: revision,
               keepsContainerItems: false).result
    }

    /// `make`'s result with the colour families it assigned and, if asked, the
    /// item of each container in `result.containers` order, which a caller
    /// also needs for the containers.
    static func layout(
        items: [VisualizationItem],
        in viewport: ProductRect,
        minimumBlockSize: Double,
        revision: Revision,
        keepsContainerItems: Bool
    ) -> (result: TreemapLayoutResult, colorFamilies: [NodeID: Int], containerItems: [VisualizationItem]) {
        let viewport = sanitized(viewport)
        guard viewport.width > 0,
              viewport.height > 0,
              let root = items.first(where: { $0.node.depth == 0 }) else {
            return (TreemapLayoutResult(
                revision: revision,
                viewport: viewport,
                blocks: [],
                containers: []
            ), [:], [])
        }
        let minimumBlockSize = minimumBlockSize.isFinite ? max(0, minimumBlockSize) : 0
        // Each group already ranked by weight, then ID: the order placed here.
        let (children, colorFamilies) = TreemapColorFamilies.rankedChildren(of: items, root: root)
        var output: [TreemapBlock] = []
        var containers: [TreemapContainer] = []
        var containerItems: [VisualizationItem] = []
        // Each container's scratch, held for the whole layout. The entries and
        // the squarify row are dead before appendChildren recurses, so one of
        // each serves every container. A container's placements are read
        // across the recursion, so each depth holds its own: at most one array
        // per container depth, each as large as the largest sibling set laid
        // out at that depth, plus its remainder.
        var entries: [WeightedEntry] = []
        var row: [WeightedEntry] = []
        var placementsByDepth: [[Placement]] = []

        func appendChildren(of parent: VisualizationItem, in parentRect: ProductRect, depth: Int) {
            let childItems = children[parent.id] ?? []
            guard !childItems.isEmpty else { return }
            let childTotal = childItems.reduce(0.0) { $0 + Double($1.weight) }
            let total = max(max(Double(parent.weight), childTotal), 1)
            let parentArea = parentRect.width * parentRect.height
            entries.removeAll(keepingCapacity: true)
            for (offset, item) in childItems.enumerated() {
                entries.append(WeightedEntry(
                    item: item,
                    area: parentArea * Double(Double(item.weight) / total),
                    order: offset
                ))
            }
            let representedArea = entries.reduce(Double.zero) { $0 + $1.area }
            let remainder = max(0, parentArea - representedArea)
            if remainder > 0 {
                entries.append(WeightedEntry(item: nil, area: remainder, order: entries.count))
            }
            entries.sort {
                if $0.area != $1.area { return $0.area > $1.area }
                return $0.order < $1.order
            }

            if placementsByDepth.count == depth { placementsByDepth.append([]) }
            squarify(entries: entries, in: parentRect, row: &row, into: &placementsByDepth[depth])
            for placement in placementsByDepth[depth] {
                guard let item = placement.entry.item else { continue }
                let rect = placement.rect
                let hasProjectedChildren = !(children[item.id] ?? []).isEmpty
                if item.node.kind == .directory, hasProjectedChildren {
                    containers.append(TreemapContainer(
                        id: item.id,
                        name: item.node.name,
                        rect: rect,
                        depth: item.node.depth
                    ))
                    if keepsContainerItems { containerItems.append(item) }
                    appendChildren(of: item, in: rect, depth: depth + 1)
                    continue
                }
                let interactive = rect.width >= minimumBlockSize
                    && rect.height >= minimumBlockSize
                    && rect.width > 0 && rect.height > 0
                output.append(TreemapBlock(
                    item: item,
                    rect: rect,
                    isIndividuallyInteractive: interactive,
                    colorBranch: colorFamilies[item.id] ?? max(0, item.branch)
                ))
            }
        }

        appendChildren(of: root, in: viewport, depth: 0)
        return (TreemapLayoutResult(
            revision: revision,
            viewport: viewport,
            blocks: output,
            containers: containers
        ), colorFamilies, containerItems)
    }

    public static func hitTest(_ point: ProductPoint, in result: TreemapLayoutResult) -> TreemapBlock? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return maximum(of: result.blocks,
                       where: { $0.isIndividuallyInteractive && contains(point, block: $0, viewport: result.viewport) }) {
                if $0.item.node.depth != $1.item.node.depth {
                    return $0.item.node.depth < $1.item.node.depth
                }
                let leftArea = $0.rect.width * $0.rect.height
                let rightArea = $1.rect.width * $1.rect.height
                if leftArea != rightArea { return leftArea > rightArea }
                return $0.id > $1.id
            }
    }

    public static func hitTestContainerBorder(
        _ point: ProductPoint,
        in result: TreemapLayoutResult,
        borderWidth: Double = 5,
        headerHeight: Double = 22
    ) -> TreemapContainer? {
        guard point.x.isFinite, point.y.isFinite,
              borderWidth.isFinite, borderWidth > 0,
              headerHeight.isFinite, headerHeight >= 0 else { return nil }
        return maximum(of: result.containers, where: { container in
                guard container.rect.contains(point) else { return false }
                if container.rect.width >= 48, container.rect.height >= 24,
                   point.y <= container.rect.minY + min(headerHeight, container.rect.height) {
                    return true
                }
                let inset = min(
                    borderWidth,
                    max(0, min(container.rect.width, container.rect.height) / 2)
                )
                return !container.rect.insetBy(dx: inset, dy: inset).contains(point)
            }) {
                if $0.depth != $1.depth { return $0.depth < $1.depth }
                let leftArea = $0.rect.width * $0.rect.height
                let rightArea = $1.rect.width * $1.rect.height
                if leftArea != rightArea { return leftArea > rightArea }
                return $0.id > $1.id
            }
    }

    /// `elements.filter(isIncluded).max(by:)` in one pass, without the
    /// filtered array: of equal elements the first is kept, as `max` keeps it.
    private static func maximum<Element>(
        of elements: [Element],
        where isIncluded: (Element) -> Bool,
        by areInIncreasingOrder: (Element, Element) -> Bool
    ) -> Element? {
        var result: Element?
        for element in elements where isIncluded(element) {
            if let current = result, !areInIncreasingOrder(current, element) { continue }
            result = element
        }
        return result
    }

    private static func sanitized(_ rect: ProductRect) -> ProductRect {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else { return .zero }
        return rect.standardized
    }

    private static func contains(
        _ point: ProductPoint,
        block: TreemapBlock,
        viewport: ProductRect
    ) -> Bool {
        let rect = block.rect
        let includesMaximumX = rect.maxX == viewport.maxX
        let includesMaximumY = rect.maxY == viewport.maxY
        return point.x >= rect.minX
            && (point.x < rect.maxX || (includesMaximumX && point.x == rect.maxX))
            && point.y >= rect.minY
            && (point.y < rect.maxY || (includesMaximumY && point.y == rect.maxY))
    }

    /// Places `entries` in `rect`, replacing `output`'s contents. `row` is the
    /// caller's held scratch; its contents on entry don't matter.
    private static func squarify(
        entries: [WeightedEntry],
        in rect: ProductRect,
        row: inout [WeightedEntry],
        into output: inout [Placement]
    ) {
        output.removeAll(keepingCapacity: true)
        row.removeAll(keepingCapacity: true)
        var remaining = rect
        // The row's sum, minimum and maximum, kept as it grows: the same
        // additions in the same order as reducing the row, and the choices
        // `min()` and `max()` make.
        var rowArea = Double.zero
        var rowMinimum = Double.zero
        var rowMaximum = Double.zero
        var index = 0

        while index < entries.count {
            let next = entries[index]
            // Entries without a positive area are placed after the others.
            guard next.area > 0 else {
                index += 1
                continue
            }
            let side = min(remaining.width, remaining.height)
            if row.isEmpty || worst(sum: rowArea + next.area,
                                    minimum: next.area < rowMinimum ? next.area : rowMinimum,
                                    maximum: rowMaximum < next.area ? next.area : rowMaximum, side: side)
                <= worst(sum: rowArea, minimum: rowMinimum, maximum: rowMaximum, side: side) {
                if row.isEmpty {
                    rowMinimum = next.area
                    rowMaximum = next.area
                } else {
                    if next.area < rowMinimum { rowMinimum = next.area }
                    if rowMaximum < next.area { rowMaximum = next.area }
                }
                rowArea += next.area
                row.append(next)
                index += 1
            } else {
                remaining = layout(row: row, area: rowArea, in: remaining, into: &output)
                row.removeAll(keepingCapacity: true)
                rowArea = .zero
            }
        }
        if !row.isEmpty {
            remaining = layout(row: row, area: rowArea, in: remaining, into: &output)
        }
        for entry in entries where entry.area <= 0 {
            output.append((entry, ProductRect(origin: remaining.origin, size: .zero)))
        }
    }

    /// The worst aspect ratio of a non-empty row with these area statistics.
    private static func worst(sum: Double, minimum: Double, maximum: Double, side: Double) -> Double {
        guard side > 0, sum > 0, minimum > 0 else { return .infinity }
        let sideSquared = side * side
        let sumSquared = sum * sum
        return max(sideSquared * maximum / sumSquared, sumSquared / (sideSquared * minimum))
    }

    /// Appends the row's placements, given its area sum, to `output` and
    /// returns the space left.
    private static func layout(
        row: [WeightedEntry],
        area rowArea: Double,
        in rect: ProductRect,
        into output: inout [Placement]
    ) -> ProductRect {
        guard rowArea > 0, rect.width > 0, rect.height > 0 else {
            for entry in row { output.append((entry, ProductRect(origin: rect.origin, size: .zero))) }
            return rect
        }
        if rect.width >= rect.height {
            let width = min(rect.width, rowArea / rect.height)
            var y = rect.minY
            for (index, entry) in row.enumerated() {
                let height = index == row.indices.last
                    ? max(0, rect.maxY - y)
                    : min(max(0, entry.area / width), max(0, rect.maxY - y))
                output.append((entry, ProductRect(x: rect.minX, y: y, width: width, height: height)))
                y += height
            }
            return ProductRect(x: rect.minX + width, y: rect.minY, width: max(0, rect.width - width), height: rect.height)
        }

        let height = min(rect.height, rowArea / rect.width)
        var x = rect.minX
        for (index, entry) in row.enumerated() {
            let width = index == row.indices.last
                ? max(0, rect.maxX - x)
                : min(max(0, entry.area / height), max(0, rect.maxX - x))
            output.append((entry, ProductRect(x: x, y: rect.minY, width: width, height: height)))
            x += width
        }
        return ProductRect(x: rect.minX, y: rect.minY + height, width: rect.width, height: max(0, rect.height - height))
    }
}

