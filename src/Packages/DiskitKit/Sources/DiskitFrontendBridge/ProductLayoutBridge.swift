import Foundation
import DiskitScanner
import DiskitProductCore
import CDiskitProduct

/// The categories in their C ABI order, made once rather than per region.
private let fileTypeCategories = TreemapFileTypeCategory.allCases

private final class ProductLayoutHandle {
    let layout: HierarchyLayout
    let regions: [DUProductRegion]
    init(items: [VisualizationItem], treemap: Bool, width: Double, height: Double) {
        layout = HierarchyLayout(items: items, treemap: treemap, width: width, height: height)
        var indices: [NodeID: UInt32] = [:]
        indices.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            precondition(indices.updateValue(UInt32(index), forKey: item.id) == nil,
                         "Duplicate layout item ID \(item.id.rawValue)")
        }
        regions = layout.regions.map { region in
            var value = DUProductRegion()
            value.id = region.item.id.rawValue; value.item_index = indices[region.item.id] ?? 0
            value.x = region.bounds.x; value.y = region.bounds.y
            value.width = region.bounds.width; value.height = region.bounds.height
            value.start = region.start; value.sweep = region.sweep
            value.inner = region.inner; value.outer = region.outer
            value.red = region.color.red; value.green = region.color.green
            value.blue = region.color.blue; value.alpha = region.color.alpha
            let alternate = region.resolvedColor(fileTypes: true)
            value.type_red = alternate.red; value.type_green = alternate.green
            value.type_blue = alternate.blue; value.type_alpha = alternate.alpha
            value.radial = region.radial ? 1 : 0; value.container = region.container ? 1 : 0
            value.interactive = region.interactive ? 1 : 0
            value.hidden_depth = Int32(region.item.node.hiddenDescendantDepth)
            value.category = Int32(fileTypeCategories.firstIndex(of: region.fileTypeCategory) ?? 10)
            return value
        }
    }
}

@_cdecl("du_product_layout_create")
public func productLayoutCreate(_ input: UnsafePointer<DUProductItem>?, _ count: Int,
                                _ mode: Int32, _ width: Double, _ height: Double) -> UnsafeMutableRawPointer? {
    guard let input, count > 0, count <= 100_000, (mode == 0 || mode == 1),
          width.isFinite, height.isFinite, width > 0, height > 0,
          width <= 1_000_000, height <= 1_000_000 else { return nil }
    let source = UnsafeBufferPointer(start: input, count: count)
    var records: [UInt32: DUProductItem] = [:]
    for item in source {
        guard records[item.id] == nil, item.depth >= 0, item.depth <= 64,
              item.hidden_depth >= 0, item.hidden_depth <= 64 else { return nil }
        records[item.id] = item
    }
    guard source[0].depth == 0, source.dropFirst().allSatisfy({ $0.depth > 0 }) else { return nil }
    var items: [VisualizationItem] = []
    for item in source {
        // The path has one ID per depth, collected leaf first and reversed in place.
        var ancestry: [NodeID] = []
        ancestry.reserveCapacity(Int(item.depth) + 1)
        ancestry.append(NodeID(rawValue: item.id))
        var current = item
        while current.depth > 0 {
            guard let parent = records[current.parent], parent.depth == current.depth - 1 else { return nil }
            ancestry.append(NodeID(rawValue: parent.id)); current = parent
        }
        ancestry.reverse()
        let kind: NodeKind
        switch item.kind {
        case 0: kind = .regularFile
        case 1: kind = .directory
        case 2: kind = .packageDirectory
        case 3: kind = .symbolicLink
        default: kind = .other
        }
        items.append(VisualizationItem(node: PresentedNode(id: NodeID(rawValue: item.id),
            parent: item.depth == 0 ? nil : NodeID(rawValue: item.parent),
            name: item.name.map { String(cString: $0) } ?? "", kind: kind,
            bytes: item.bytes, depth: Int(item.depth), hiddenDescendantDepth: Int(item.hidden_depth)),
            branch: Int(item.branch), ancestry: ancestry,
            aggregateMemberCount: max(0, Int(item.aggregate_members))))
    }
    return Unmanaged.passRetained(ProductLayoutHandle(items: items, treemap: mode == 1,
        width: width, height: height)).toOpaque()
}
@_cdecl("du_product_layout_count")
public func productLayoutCount(_ pointer: UnsafeRawPointer?) -> Int {
    guard let pointer else { return 0 }
    return Unmanaged<ProductLayoutHandle>.fromOpaque(pointer).takeUnretainedValue().regions.count
}
@_cdecl("du_product_layout_copy")
public func productLayoutCopy(_ pointer: UnsafeRawPointer?, _ output: UnsafeMutablePointer<DUProductRegion>?, _ capacity: Int) -> Int {
    guard let pointer, let output else { return 0 }
    let regions = Unmanaged<ProductLayoutHandle>.fromOpaque(pointer).takeUnretainedValue().regions
    guard capacity >= regions.count else { return 0 }
    for (index, region) in regions.enumerated() { output[index] = region }
    return regions.count
}
@_cdecl("du_product_layout_hit")
public func productLayoutHit(_ pointer: UnsafeRawPointer?, _ x: Double, _ y: Double) -> UInt32 {
    guard let pointer else { return 0 }
    return Unmanaged<ProductLayoutHandle>.fromOpaque(pointer).takeUnretainedValue().layout.hitTest(x: x, y: y)?.rawValue ?? 0
}
@_cdecl("du_product_layout_destroy")
public func productLayoutDestroy(_ pointer: UnsafeMutableRawPointer?) {
    if let pointer { Unmanaged<ProductLayoutHandle>.fromOpaque(pointer).release() }
}

@_cdecl("du_product_layout_sunburst_center")
public func productLayoutSunburstCenter(_ pointer: UnsafeRawPointer?, _ output: UnsafeMutablePointer<DUProductCircle>?) -> Int32 {
    guard let pointer, let output,
          let circle = Unmanaged<ProductLayoutHandle>.fromOpaque(pointer).takeUnretainedValue().layout.sunburstCenter else { return 0 }
    output.pointee = DUProductCircle(x: circle.center.x, y: circle.center.y, radius: circle.radius)
    return 1
}

private final class ProductTreemapWorkspaceHandle {
    let geometry: TreemapWorkspaceGeometry
    let labels: [TreemapWorkspaceLabel]
    init(geometry: TreemapWorkspaceGeometry, measurements: [TreemapLabelMeasurement]) {
        self.geometry = geometry
        labels = geometry.labels(measurements: measurements)
    }
}

@_cdecl("du_product_treemap_workspace_create")
public func productTreemapWorkspaceCreate(_ pointer: UnsafeRawPointer?,
    _ input: UnsafePointer<DUProductLabelMeasurement>?, _ count: Int) -> UnsafeMutableRawPointer? {
    guard let pointer, count >= 0, count <= 100_000, input != nil || count == 0,
          let geometry = Unmanaged<ProductLayoutHandle>.fromOpaque(pointer).takeUnretainedValue().layout.treemapWorkspace else { return nil }
    let measurements = UnsafeBufferPointer(start: input, count: count).map {
        TreemapLabelMeasurement(id: NodeID(rawValue: $0.id), width: $0.width, height: $0.height)
    }
    return Unmanaged.passRetained(ProductTreemapWorkspaceHandle(geometry: geometry, measurements: measurements)).toOpaque()
}

@_cdecl("du_product_treemap_workspace_label_count")
public func productTreemapWorkspaceLabelCount(_ pointer: UnsafeRawPointer?) -> Int {
    guard let pointer else { return 0 }
    return Unmanaged<ProductTreemapWorkspaceHandle>.fromOpaque(pointer).takeUnretainedValue().labels.count
}

@_cdecl("du_product_treemap_workspace_labels")
public func productTreemapWorkspaceLabels(_ pointer: UnsafeRawPointer?,
    _ output: UnsafeMutablePointer<DUProductWorkspaceLabel>?, _ capacity: Int) -> Int {
    guard let pointer, let output else { return 0 }
    let labels = Unmanaged<ProductTreemapWorkspaceHandle>.fromOpaque(pointer).takeUnretainedValue().labels
    guard capacity >= labels.count else { return 0 }
    for (index, label) in labels.enumerated() {
        output[index] = DUProductWorkspaceLabel(id: label.id.rawValue, depth: Int32(label.depth),
            container: label.container ? 1 : 0, x: label.bounds.x, y: label.bounds.y,
            width: label.bounds.width, height: label.bounds.height)
    }
    return labels.count
}

@_cdecl("du_product_treemap_workspace_hit")
public func productTreemapWorkspaceHit(_ pointer: UnsafeRawPointer?, _ x: Double,
    _ y: Double, _ output: UnsafeMutablePointer<UInt32>?) -> Int32 {
    guard let pointer, let output else { return 0 }
    let handle = Unmanaged<ProductTreemapWorkspaceHandle>.fromOpaque(pointer).takeUnretainedValue()
    guard let id = handle.geometry.hitTest(x: x, y: y, labels: handle.labels) else { return 0 }
    output.pointee = id.rawValue
    return 1
}

@_cdecl("du_product_treemap_workspace_selection")
public func productTreemapWorkspaceSelection(_ pointer: UnsafeRawPointer?, _ selected: UInt32,
    _ ancestry: UnsafePointer<UInt32>?, _ count: Int, _ output: UnsafeMutablePointer<DUProductSelectionOutline>?) -> Int32 {
    guard let pointer, let output, count >= 0, count <= 100_000, ancestry != nil || count == 0 else { return 0 }
    let handle = Unmanaged<ProductTreemapWorkspaceHandle>.fromOpaque(pointer).takeUnretainedValue()
    let path = UnsafeBufferPointer(start: ancestry, count: count).map(NodeID.init(rawValue:))
    let selection = handle.geometry.selection(NodeID(rawValue: selected), ancestry: path)
    let bounds = selection.bounds ?? .zero
    output.pointee = DUProductSelectionOutline(selected_id: selected,
        represented_id: selection.represented?.rawValue ?? 0, representation: selection.representation.rawValue,
        x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
    return 1
}

@_cdecl("du_product_treemap_workspace_destroy")
public func productTreemapWorkspaceDestroy(_ pointer: UnsafeMutableRawPointer?) {
    if let pointer { Unmanaged<ProductTreemapWorkspaceHandle>.fromOpaque(pointer).release() }
}
