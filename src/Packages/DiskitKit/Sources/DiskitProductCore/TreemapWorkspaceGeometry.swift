import DiskitScanner

/// Native typography measures the complete name/size label at its normal font size.
/// No text is interpreted here. Native painting must use precisely the measured text
/// (literal names, including markup/RTL), with the returned rectangle and identity.
public struct TreemapLabelMeasurement: Hashable, Sendable {
    public let id: NodeID
    public let width: Double
    public let height: Double
    public init(id: NodeID, width: Double, height: Double) {
        self.id = id; self.width = width; self.height = height
    }
}

public struct TreemapWorkspaceLabel: Hashable, Sendable {
    public let id: NodeID
    public let bounds: ProductRect
    public let depth: Int
    public let container: Bool
}

public struct TreemapSelectionOutline: Hashable, Sendable {
    public enum Representation: Int32, Sendable {
        case unrepresented = 0, exact = 1, containingAncestor = 2
    }
    public let selected: NodeID
    public let represented: NodeID?
    public let bounds: ProductRect?
    /// A containing outline must be disclosed as such; it is not the selected item.
    public let representation: Representation
}

/// Immutable metadata over the existing squarified geometry. Selection, hover and
/// emphasis never invoke layout. The root has its own full-viewport bounds, even
/// when empty; containers are overlays, not additional byte area.
public struct TreemapWorkspaceGeometry: Sendable {
    private struct Region: Sendable {
        let id: NodeID
        let bounds: ProductRect
        let depth: Int
        let container: Bool
        let interactive: Bool
        /// A block for a depth-limited directory, painted as a leaf.
        var hiddenDescendants = false
    }
    private let result: TreemapLayoutResult
    private let root: VisualizationItem
    private let regions: [NodeID: Region]
    private let blockAncestry: [NodeID: [NodeID]]
    /// Bounds label-placement work and native text materialization on dense maps.
    public static let maximumLabels = 512

    public init(result: TreemapLayoutResult, root: VisualizationItem) {
        self.result = result; self.root = root
        // Every placed item and the root have their own ID: a repeat stops the
        // process, as building these maps from unique keys did.
        var regions: [NodeID: Region] = [:]
        regions.reserveCapacity(result.blocks.count + result.containers.count + 1)
        var blockAncestry: [NodeID: [NodeID]] = [:]
        blockAncestry.reserveCapacity(result.blocks.count)
        for block in result.blocks {
            precondition(regions.updateValue(Region(id: block.id, bounds: block.rect,
                depth: block.item.node.depth, container: false,
                interactive: block.isIndividuallyInteractive,
                hiddenDescendants: block.item.node.hasHiddenDescendants), forKey: block.id) == nil,
                "Duplicate treemap block ID \(block.id.rawValue)")
            blockAncestry[block.id] = block.item.ancestry
        }
        for container in result.containers {
            precondition(regions.updateValue(Region(id: container.id, bounds: container.rect,
                depth: container.depth, container: true,
                interactive: container.rect.width > 0 && container.rect.height > 0), forKey: container.id) == nil,
                "Treemap container ID \(container.id.rawValue) repeats a block's or another container's")
        }
        precondition(regions.updateValue(Region(id: root.id, bounds: result.viewport, depth: 0,
            container: true, interactive: true), forKey: root.id) == nil,
            "Treemap root ID \(root.id.rawValue) repeats a placed item's")
        self.regions = regions
        self.blockAncestry = blockAncestry
    }

    /// Ancestors first, then largest regions at each depth. Labels move down past
    /// earlier overlays; neither bounds nor fills move. Unfittable labels are omitted,
    /// never shrunk. Measurements are keyed by identity, independent of input order.
    /// Ambiguous duplicate measurements are omitted rather than choosing one.
    public func labels(measurements: [TreemapLabelMeasurement]) -> [TreemapWorkspaceLabel] {
        var measured: [NodeID: TreemapLabelMeasurement] = [:]
        var duplicates = Set<NodeID>()
        for value in measurements {
            if measured.updateValue(value, forKey: value.id) != nil { duplicates.insert(value.id) }
        }
        var candidates = regions.values.filter { region in
            guard region.interactive, !duplicates.contains(region.id), let text = measured[region.id] else { return false }
            return text.width.isFinite && text.height.isFinite && text.width > 0 && text.height > 0
                && text.width <= region.bounds.width - 8 && text.height <= region.bounds.height - 8
        }
        candidates.sort {
            if $0.depth != $1.depth { return $0.depth < $1.depth }
            let left = $0.bounds.width * $0.bounds.height, right = $1.bounds.width * $1.bounds.height
            if left != right { return left > right }
            return $0.id < $1.id
        }
        var labels: [TreemapWorkspaceLabel] = []
        for region in candidates {
            if labels.count == Self.maximumLabels { break }
            guard let text = measured[region.id] else { continue }
            let area = region.bounds.insetBy(dx: 4, dy: 4)
            var y = area.minY
            // Each collision advances below an earlier label. At most labels.count
            // advances are possible, including coincident ancestor rectangles.
            while y + text.height <= area.maxY {
                let rect = ProductRect(x: area.minX, y: y, width: text.width, height: text.height)
                // The lowest colliding label's bottom, in one pass over the labels.
                var bottom: Double?
                for label in labels where rect.minX < label.bounds.maxX + 2 && rect.maxX + 2 > label.bounds.minX
                    && rect.minY < label.bounds.maxY + 2 && rect.maxY + 2 > label.bounds.minY {
                    let next = label.bounds.maxY + 2
                    if let current = bottom, !(current < next) { continue }
                    bottom = next
                }
                if let bottom {
                    y = bottom
                } else {
                    labels.append(.init(id: region.id, bounds: rect, depth: region.depth, container: region.container))
                    break
                }
            }
        }
        return labels
    }

    /// Use labels returned for this geometry/measurement set. Actual label targets
    /// precede borders, then leaves. There are no invisible directory header bands.
    public func hitTest(x: Double, y: Double, labels: [TreemapWorkspaceLabel]) -> NodeID? {
        let point = ProductPoint(x: x, y: y)
        guard x.isFinite, y.isFinite, result.viewport.contains(point) else { return nil }
        if let label = labels.first(where: { $0.bounds.contains(point) }) { return label.id }
        if let container = TreemapLayout.hitTestContainerBorder(point, in: result, headerHeight: 0) {
            return container.id
        }
        if !result.viewport.insetBy(dx: 5, dy: 5).contains(point) { return root.id }
        return TreemapLayout.hitTest(point, in: result)?.id
    }

    /// For an item omitted from the map, ancestry is the current guarded retained
    /// tree reply, including displayed root and selected ID. Unknown/out-of-scope
    /// paths produce explicit unrepresented metadata, never an invented exact hit.
    public func selection(_ selected: NodeID, ancestry: [NodeID] = []) -> TreemapSelectionOutline {
        if let region = regions[selected], region.interactive {
            return .init(selected: selected, represented: selected, bounds: region.bounds, representation: .exact)
        }
        let path = blockAncestry[selected] ?? ancestry
        if path.first == root.id, path.last == selected, Self.isUnique(path) {
            for ancestor in path.dropLast().reversed() {
                if let region = regions[ancestor], region.interactive, region.container {
                    return .init(selected: selected, represented: ancestor, bounds: region.bounds,
                        representation: .containingAncestor)
                }
                // A depth-limited directory may be painted as a leaf block.
                if let region = regions[ancestor], region.interactive, region.hiddenDescendants {
                    return .init(selected: selected, represented: ancestor, bounds: region.bounds,
                        representation: .containingAncestor)
                }
            }
        }
        return .init(selected: selected, represented: nil, bounds: nil, representation: .unrepresented)
    }

    /// Whether no ID repeats. A path from a layout is a few dozen IDs at most.
    /// simplified: pairwise, without allocating, O(n²) up to 128 IDs (8,128
    /// comparisons); a longer path, which only a caller's invalid ancestry can
    /// be, uses a set.
    private static func isUnique(_ path: [NodeID]) -> Bool {
        guard path.count <= 128 else { return Set(path).count == path.count }
        // While loops: range loops allocate in unoptimized builds.
        var later = 1
        while later < path.count {
            var earlier = 0
            while earlier < later {
                if path[earlier] == path[later] { return false }
                earlier += 1
            }
            later += 1
        }
        return true
    }
}
