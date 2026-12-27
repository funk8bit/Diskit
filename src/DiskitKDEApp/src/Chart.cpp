#include "Chart.h"
#include <QPainter>
#include <QPainterPath>
#include <QGuiApplication>
#include <QPalette>
#include <QFontMetricsF>
#include <cmath>
#include <numbers>
#include <optional>

Chart::Chart(QQuickItem *parent) : QQuickPaintedItem(parent),
    m_font(QGuiApplication::font()), m_textColor(QGuiApplication::palette().color(QPalette::WindowText)),
    m_backgroundColor(QGuiApplication::palette().color(QPalette::Window)),
    m_highlightedTextColor(QGuiApplication::palette().color(QPalette::HighlightedText)) {
    setAntialiasing(true);
    m_resizeTimer.setSingleShot(true);
    m_resizeTimer.setInterval(180);
    connect(&m_resizeTimer, &QTimer::timeout, this, &Chart::settleResize);
    for (int depth = 1; depth <= 4; ++depth)
        m_continuationPens[depth - 1] = QPen(Qt::black, 2.0 + depth * 0.45, Qt::DotLine);
    m_hatchEdgeStroke.setWidth(1);
}
void Chart::setDeferResize(bool enabled) {
    if (m_deferResize == enabled) return;
    m_deferResize = enabled;
    if (!enabled) { settleResize(); m_resizeFrame = {}; }
    emit deferResizeChanged();
}
void Chart::settleResize() {
    m_resizeTimer.stop();
    if (!m_resizePending) return;
    m_resizePending = false;
    rebuild();
    emit resizePendingChanged();
}
Chart::~Chart() { du_product_treemap_workspace_destroy(m_workspace); du_product_layout_destroy(m_layout); }
void Chart::setTypeRegions(const QVariantList &value) {
    if (value == m_typeRegions) return;
    m_typeRegions = value;
    m_typeMatches.clear();
    for (const auto &entry : value) {
        const auto region = entry.toMap();
        m_typeMatches.insert(region.value(QStringLiteral("id")).toUInt(), region.value(QStringLiteral("match")).toString());
    }
    update();
    emit typeRegionsChanged();
}
void Chart::setEmphasisColor(const QColor &value) {
    if (value == m_emphasisColor) return;
    m_emphasisColor = value;
    update();
    emit colorsChanged();
}
void Chart::setHighlightedTextColor(const QColor &value) {
    if (value == m_highlightedTextColor) return;
    m_highlightedTextColor = value;
    update();
    emit colorsChanged();
}
void Chart::setEmphasizedBranch(int value) {
    if (value == m_emphasizedBranch) return;
    m_emphasizedBranch = value;
    update();
    emit emphasizedBranchChanged();
}
void Chart::setFont(const QFont &value) {
    if (value == m_font) return;
    m_font = value;
    m_measurementsStale = true;
    rebuildWorkspace();
    if (!m_resizePending) emit layoutChanged();
    update();
    emit fontChanged();
}
void Chart::setTextColor(const QColor &value) {
    if (value == m_textColor) return;
    m_textColor = value;
    update();
    emit colorsChanged();
}
void Chart::setBackgroundColor(const QColor &value) {
    if (value == m_backgroundColor) return;
    m_backgroundColor = value;
    update();
    emit colorsChanged();
}
void Chart::setItems(const QVariantList &items) {
    if (items == m_items) return;
    m_items = items;
    m_inputStale = m_measurementsStale = true;
    m_regionMapsCurrent = false;
    rebuild();
    emit itemsChanged();
}
void Chart::setTreemap(bool value) {
    if (value == m_treemap) return;
    m_treemap = value;
    m_regionMapsCurrent = false;
    rebuild();
    emit treemapChanged();
}
void Chart::setSelected(quint32 value) {
    if (value == m_selected) return;
    m_selected = value;
    refreshOutline();
    update();
    emit selectedChanged();
}
void Chart::setHovered(quint32 value) {
    if (value == m_hovered) return;
    m_hovered = value;
    update();
    emit hoveredChanged();
}
void Chart::geometryChange(const QRectF &next, const QRectF &previous) {
    QQuickPaintedItem::geometryChange(next, previous);
    if (next.size() == previous.size()) return;
    // The preview is the last frame scaled; with none (a change since the last
    // paint dropped it) the chart would paint only its centre button until the
    // resize settled, so it lays out at the new size now.
    if (m_deferResize && m_layout && !m_regions.empty() && !m_resizeFrame.isNull()) {
        const bool wasPending = m_resizePending;
        m_resizePending = true;
        m_resizeTimer.start();
        if (!wasPending) emit resizePendingChanged();
        emit centerBoundsChanged();
        update();
    } else rebuild();
}
void Chart::setCovered(const QVariantList &value) {
    if (value == m_covered) return;
    m_covered = value;
    m_coveredIDs.clear();
    for (const auto &id : value) m_coveredIDs.insert(id.toUInt());
    update();
    emit coverageChanged();
}
void Chart::setOperated(const QVariantList &value) {
    if (value == m_operated) return;
    m_operated = value;
    m_operatedIDs.clear();
    for (const auto &id : value) m_operatedIDs.insert(id.toUInt());
    update();
    emit coverageChanged();
}
void Chart::setGathered(const QVariantList &value) {
    if (value == m_gathered) return;
    m_gathered = value;
    m_gatheredIDs.clear();
    for (const auto &id : value) m_gatheredIDs.insert(id.toUInt());
    update();
    emit coverageChanged();
}
void Chart::rebuild() {
    // A new projection/mode must never display a cached frame from the old one.
    m_resizeFrame = {};
    // Nor nothing: a pending resize settles at the present size.
    if (m_resizePending) { settleResize(); return; }
    // The layout borrows its input only while it is created, and the input
    // comes from the items alone: a resize or mode change reuses it.
    if (m_inputStale) {
        m_inputStale = false;
        m_names.clear();
        m_names.reserve(size_t(m_items.size()));
        m_input.clear();
        m_input.reserve(size_t(m_items.size()));
        for (const auto &value : m_items) {
            const auto item = value.toMap();
            m_names.push_back(item.value(QStringLiteral("name")).toString().toUtf8());
            const auto kind = item.value(QStringLiteral("kind")).toString();
            const int code = kind == "directory" || kind == "fileTypeGroup" ? 1 : kind == "package" ? 2
                : kind == "link" ? 3 : kind == "other" ? 4 : 0;
            m_input.push_back({item.value(QStringLiteral("id")).toUInt(), item.value(QStringLiteral("parent")).toUInt(),
                item.value(QStringLiteral("depth")).toInt(), item.value(QStringLiteral("branch")).toInt(), code,
                item.value(QStringLiteral("hiddenDepth")).toInt(), item.value(QStringLiteral("aggregate")).toBool()
                    ? qBound(1, item.value(QStringLiteral("aggregateMembers")).toInt(), 100000) : 0,
                item.value(QStringLiteral("bytes")).toULongLong(), m_names.back().constData()});
        }
    }
    du_product_layout_destroy(m_layout);
    m_layoutSize = size();
    m_layout = du_product_layout_create(m_input.data(), m_input.size(), m_treemap ? 1 : 0, width(), height());
    m_regions.resize(du_product_layout_count(m_layout));
    m_regions.resize(du_product_layout_copy(m_layout, m_regions.data(), m_regions.size()));
    // The shared layout's region IDs, colours and hidden depths come from the
    // items and the mode alone (HierarchyLayout places every item at any valid
    // size), so a resize between valid sizes keeps both maps.
    const bool mapsCurrent = m_regionMapsCurrent && m_layout;
    m_regionMapsCurrent = m_layout != nullptr;
    QVariantList nodes;
    QVariantMap colors;
    QVariantMap hiddenDepths;
    QSet<quint32> seen;
    for (const auto &region : m_regions) {
        // Export the shared, unselected layout color for linked native rows.
        // Do not duplicate palette/family rules in QML or derive colors from IDs.
        if (!mapsCurrent) {
            colors.insert(QString::number(region.id),
                          QColor::fromRgbF(region.red, region.green, region.blue, region.alpha));
            if (region.hidden_depth > 0)
                hiddenDepths.insert(QString::number(region.id), region.hidden_depth);
        }
        if (!region.interactive || seen.contains(region.id)) continue;
        if (!m_treemap) nodes.append(region.id);
        seen.insert(region.id);
    }
    // The Treemap visits its stops in the item order, each folder or group
    // before its files, as Windows does; the Sunburst keeps the region order.
    // Every region is one of the layout's input items.
    if (m_treemap)
        for (const auto &item : m_input)
            if (seen.contains(item.id)) nodes.append(item.id);
    if (viewBlockStop()) nodes.prepend(m_items.first().toMap().value(QStringLiteral("id")));
    if (!mapsCurrent && colors != m_regionColors) {
        m_regionColors = colors;
        emit regionColorsChanged();
    }
    if (!mapsCurrent && hiddenDepths != m_regionHiddenDepths) {
        m_regionHiddenDepths = hiddenDepths;
        emit regionHiddenDepthsChanged();
    }
    if (nodes != m_navigationNodes) {
        m_navigationNodes = nodes;
        emit navigationNodesChanged();
    }
    DUProductCircle center{};
    const QRectF bounds = du_product_layout_sunburst_center(m_layout, &center)
        ? QRectF(center.x - center.radius, center.y - center.radius, center.radius * 2, center.radius * 2)
        : QRectF();
    if (bounds != m_centerBounds) {
        m_centerBounds = bounds;
        emit centerBoundsChanged();
    }
    rebuildWorkspace();
    update();
    emit layoutChanged();
}
quint32 Chart::hit(qreal x, qreal y) const { return m_resizePending ? 0 : du_product_layout_hit(m_layout, x, y); }
// The Treemap's view block, which has no region of its own, is its first
// keyboard stop, but for the type overview's root, All types.
bool Chart::viewBlockStop() const {
    return m_workspaceEnabled && m_treemap && m_layout && !m_items.isEmpty() && !m_typeOverview;
}
void Chart::setTypeOverview(bool value) {
    if (value == m_typeOverview) return;
    const bool stop = viewBlockStop();
    m_typeOverview = value;
    // Only the view block's stop reads it, so the layout stands.
    if (viewBlockStop() != stop) {
        if (stop) m_navigationNodes.removeFirst();
        else m_navigationNodes.prepend(m_items.first().toMap().value(QStringLiteral("id")));
        emit navigationNodesChanged();
    }
    emit typeOverviewChanged();
}


void Chart::setWorkspace(bool value) {
    if (value == m_workspaceEnabled) return;
    m_workspaceEnabled = value;
    rebuild();
    emit workspaceChanged();
}
void Chart::setSelectionValid(bool value) {
    if (value == m_selectionValid) return;
    m_selectionValid = value;
    refreshOutline();
    update();
    emit selectionValidChanged();
}
void Chart::setHoverValid(bool value) {
    if (value == m_hoverValid) return;
    m_hoverValid = value;
    update();
    emit hoverValidChanged();
}
void Chart::setSelectionAncestry(const QVariantList &value) {
    if (value == m_selectionAncestry) return;
    m_selectionAncestry = value;
    refreshOutline();
    emit selectionAncestryChanged();
}
void Chart::rebuildWorkspace() {
    if (m_resizePending) return;
    du_product_treemap_workspace_destroy(m_workspace);
    m_workspace = nullptr;
    m_labels.clear();
    if (m_workspaceEnabled && m_treemap) {
        // The measurements come from the items' text and the font alone: a
        // resize or mode change keeps them.
        if (m_measurementsStale) {
            m_measurementsStale = false;
            m_measurements.clear();
            m_labelText.clear();
            m_labelFonts.clear();
            // One regular and one bold font, shared by every label.
            auto regular = m_font, bold = m_font;
            regular.setBold(false);
            bold.setBold(true);
            const QFontMetricsF regularMetrics(regular), boldMetrics(bold);
            for (const auto &value : m_items) {
                const auto item = value.toMap();
                const auto id = item.value(QStringLiteral("id")).toUInt();
                const auto text = item.value(QStringLiteral("label"), item.value(QStringLiteral("name"))).toString();
                const auto kind = item.value(QStringLiteral("kind")).toString();
                const bool isBold = kind == "directory" || kind == "fileTypeGroup"
                    || item.value(QStringLiteral("depth")).toInt() == 0;
                const auto &metrics = isBold ? boldMetrics : regularMetrics;
                m_measurements.push_back({id, metrics.horizontalAdvance(text), metrics.height()});
                m_labelText.insert(id, text);
                m_labelFonts.insert(id, isBold ? bold : regular);
            }
        }
        m_workspace = du_product_treemap_workspace_create(m_layout, m_measurements.data(), m_measurements.size());
        m_labels.resize(du_product_treemap_workspace_label_count(m_workspace));
        m_labels.resize(du_product_treemap_workspace_labels(m_workspace, m_labels.data(), m_labels.size()));
    }
    // Made here, where the labels change, rather than per read.
    m_workspaceLabels.clear();
    for (const auto &label : m_labels)
        m_workspaceLabels.append(QVariantMap{{QStringLiteral("id"), label.id},
            {QStringLiteral("bounds"), QRectF(label.x, label.y, label.width, label.height)},
            {QStringLiteral("text"), m_labelText.value(label.id)}});
    refreshOutline();
}
void Chart::refreshOutline() {
    QVariantMap result;
    if (m_workspace && m_selectionValid) {
        std::vector<uint32_t> ancestry;
        for (const auto &id : m_selectionAncestry) ancestry.push_back(id.toUInt());
        DUProductSelectionOutline outline{};
        if (du_product_treemap_workspace_selection(m_workspace, m_selected,
                ancestry.data(), ancestry.size(), &outline)) {
            result.insert("representation", outline.representation);
            if (outline.representation) {
                result.insert("represented", outline.represented_id);
                result.insert("bounds", QRectF(outline.x, outline.y, outline.width, outline.height));
            }
        }
    }
    if (result == m_selectionOutline) return;
    m_selectionOutline = result;
    update();
    emit selectionOutlineChanged();
}
QVariant Chart::hitNode(qreal x, qreal y) const {
    if (m_resizePending) return {};
    if (m_workspaceEnabled && m_treemap) {
        uint32_t id = 0;
        return du_product_treemap_workspace_hit(m_workspace, x, y, &id) ? QVariant(id) : QVariant();
    }
    const auto id = hit(x, y);
    return id ? QVariant(id) : QVariant();
}

QRectF Chart::previewBounds() const {
    if (m_layoutSize.isEmpty()) return {};
    const auto fit = m_layoutSize.scaled(size(), Qt::KeepAspectRatio);
    return QRectF(QPointF((width() - fit.width()) / 2, (height() - fit.height()) / 2), fit);
}
QRectF Chart::centerBounds() const {
    if (!m_resizePending || m_layoutSize.isEmpty()) return m_centerBounds;
    const auto preview = previewBounds();
    const auto scale = preview.width() / m_layoutSize.width();
    return QRectF(preview.topLeft() + m_centerBounds.topLeft() * scale, m_centerBounds.size() * scale);
}
// Shades `area`, everything drawn under a gathered folder: the
// accent at 40%, then a hatch of thin diagonal accent lines, top-left to
// bottom-right, each edged in the on-accent colour, 7 px apart on one grid
// across the chart, so the shade reads where every file shares one colour,
// as on Windows. The pen, brushes,
// paths and stroker are held, recoloured by paintContent.
void Chart::paintGatheredShade(QPainter *painter, const QPainterPath &area) {
    constexpr qreal spacing = 7;
    painter->save();
    painter->fillPath(area, m_tintBrush);
    painter->setClipPath(area, Qt::IntersectClip);
    const auto bounds = area.boundingRect();
    m_hatchLines.clear();
    m_hatchEdges.clear();
    // Each line keeps x - y at a multiple of the spacing.
    for (qreal offset = std::floor((bounds.left() - bounds.bottom()) / spacing) * spacing;
         offset <= bounds.right() - bounds.top(); offset += spacing) {
        m_hatchLines.moveTo(offset + bounds.top(), bounds.top());
        m_hatchLines.lineTo(offset + bounds.bottom(), bounds.bottom());
        m_hatchEdges.moveTo(offset + 2 + bounds.top(), bounds.top());
        m_hatchEdges.lineTo(offset + 2 + bounds.bottom(), bounds.bottom());
    }
    painter->setBrush(Qt::NoBrush);
    painter->setPen(m_hatchPen);
    painter->drawPath(m_hatchLines);
    // Fill the edges' 1 px outline: an unscaled 1 px pen takes Qt's cosmetic
    // line path, which spreads each diagonal over two half-covered pixels, so
    // no pixel showed the on-accent colour.
    painter->fillPath(m_hatchEdgeStroke.createStroke(m_hatchEdges), m_onAccentBrush);
    painter->restore();
}
void Chart::paint(QPainter *painter) {
    if (m_resizePending) {
        if (!m_resizeFrame.isNull()) painter->drawImage(previewBounds(), m_resizeFrame);
        return;
    }
    if (!m_deferResize) { paintContent(painter); return; }
    const qreal ratio = painter->device()->devicePixelRatioF();
    const QSize pixels(qCeil(width() * ratio), qCeil(height() * ratio));
    // One bounded native frame; exceptionally large surfaces keep none, so
    // they lay out at each size rather than retaining an unbounded secondary
    // framebuffer (geometryChange).
    if (pixels.isEmpty() || qint64(pixels.width()) * pixels.height() > 16 * 1024 * 1024) {
        m_resizeFrame = {}; paintContent(painter); return;
    }
    if (m_resizeFrame.size() != pixels || m_resizeFrame.devicePixelRatio() != ratio) {
        m_resizeFrame = QImage(pixels, QImage::Format_ARGB32_Premultiplied);
        m_resizeFrame.setDevicePixelRatio(ratio);
    }
    if (m_resizeFrame.isNull()) { paintContent(painter); return; }
    m_resizeFrame.fill(Qt::transparent);
    { QPainter frame(&m_resizeFrame); paintContent(&frame); }
    painter->drawImage(QPointF(0, 0), m_resizeFrame);
}
void Chart::paintContent(QPainter *painter) {
    const bool workspace = m_workspaceEnabled && m_treemap;
    painter->setRenderHint(QPainter::Antialiasing);
    constexpr double degrees = 180.0 / std::numbers::pi;
    // Directly gathered items no run has changed keep their colour under an
    // accent band: Sunburst segments, Treemap blocks, leaf or folder, and the
    // viewport for a gathered folder in view, which the selection leaves undimmed.
    const auto outlined = [&](quint32 id) { return m_gatheredIDs.contains(id) && !m_operatedIDs.contains(id); };
    // Everything drawn under a gathered folder, a Smaller Objects group in one
    // included (the shared coverage), takes the gathered shade.
    const auto shaded = [&](quint32 id) {
        return m_coveredIDs.contains(id) && !m_gatheredIDs.contains(id) && !m_operatedIDs.contains(id);
    };
    const auto accent = m_emphasisColor.isValid() ? m_emphasisColor : m_textColor;
    // The held pens and brushes, recoloured only when a colour has changed.
    const auto recolour = [](auto &held, const QColor &color) { if (held.color() != color) held.setColor(color); };
    for (auto *pen : {&m_matchPen, &m_bandPen, &m_hatchPen}) recolour(*pen, accent);
    for (auto &pen : m_continuationPens) recolour(pen, m_textColor);
    recolour(m_hoverPen, m_textColor);
    recolour(m_partialBrush, accent);
    recolour(m_unknownBrush, m_textColor);
    auto tint = accent;
    tint.setAlphaF(0.4);
    recolour(m_tintBrush, tint);
    recolour(m_onAccentBrush, m_highlightedTextColor);
    // The gathered segments this paint: the first ones of the held pool.
    qsizetype gatheredSegments = 0;
    m_gatheredBlocks.clear();
    // The map's shaded blocks; the whole view inside a gathered folder.
    m_shadedBlocks.clear();
    const bool shadedView = workspace && !m_items.isEmpty()
        && shaded(m_items.first().toMap().value(QStringLiteral("id")).toUInt());
    if (shadedView) m_shadedBlocks.append(boundingRect());
    if (workspace && !m_items.isEmpty() && outlined(m_items.first().toMap().value(QStringLiteral("id")).toUInt()))
        m_gatheredBlocks.append(boundingRect());
    const auto paintGathered = [&] {
        // The black edges keep the accent visible on chart colours of its own hue.
        static const QPen edge(Qt::black, 4.5);
        const auto band = [&](const QPainterPath &path) {
            painter->setPen(edge); painter->drawPath(path);
            painter->setPen(m_bandPen); painter->drawPath(path);
        };
        painter->save();
        painter->setBrush(Qt::NoBrush);
        for (qsizetype i = 0; i < gatheredSegments; ++i) band(m_gatheredSegments.at(i));
        // One held inset path, cleared per block.
        for (const auto &bounds : std::as_const(m_gatheredBlocks)) {
            const qreal dx = qMin(2.25, bounds.width() / 2), dy = qMin(2.25, bounds.height() / 2);
            m_inset.clear();
            m_inset.addRect(bounds.adjusted(dx, dy, -dx, -dy));
            painter->save();
            painter->setClipRect(bounds, Qt::IntersectClip);
            band(m_inset);
            painter->restore();
        }
        painter->restore();
    };
    // The region strokes: selected or not, container or not.
    static const QPen strokes[2][2] = {{QPen(Qt::white, 0.7), QPen(Qt::white, 1.5)},
                                       {QPen(Qt::black, 0.7), QPen(Qt::black, 1.5)}};
    // One held path for every region, cleared in place; a gathered segment's
    // path goes to the pool by a swap after its last use in its region, and
    // the pool's spare it takes in return is cleared at the next region.
    auto &shape = m_shape;
    // The fills take the two held brushes in turn: the painter and its engine
    // keep the brush of the last fill, so the other one is unshared and takes
    // its new colour in place (a shared one would copy, never change, so
    // either way the fill is right).
    int fillTurn = 0;
    for (const auto &region : m_regions) {
        shape.clear();
        if (region.radial) {
            const QPointF center(width() / 2, height() / 2);
            const auto circle = [&](double radius) {
                return QRectF(center.x() - radius, center.y() - radius, radius * 2, radius * 2);
            };
            shape.moveTo(center + QPointF(std::cos(region.start), std::sin(region.start)) * region.outer);
            shape.arcTo(circle(region.outer), -region.start * degrees, -region.sweep * degrees);
            shape.lineTo(center + QPointF(std::cos(region.start + region.sweep), std::sin(region.start + region.sweep)) * region.inner);
            shape.arcTo(circle(region.inner), -(region.start + region.sweep) * degrees, region.sweep * degrees);
            shape.closeSubpath();
        } else {
            shape.addRect(QRectF(region.x, region.y, region.width, region.height));
        }
        QColor fill = QColor::fromRgbF(region.red, region.green, region.blue, region.alpha);
        const auto match = workspace && !region.container && !m_coveredIDs.contains(region.id)
            && !m_operatedIDs.contains(region.id) ? m_typeMatches.value(region.id) : QString();
        if (match == "none" || match == "partial" || match == "unknown") {
            // Dim against the current native palette, without changing geometry.
            fill = QColor::fromRgbF(fill.redF() * .18 + m_backgroundColor.redF() * .82,
                fill.greenF() * .18 + m_backgroundColor.greenF() * .82,
                fill.blueF() * .18 + m_backgroundColor.blueF() * .82);
        }
        if (m_emphasizedBranch >= 0 && region.item_index < size_t(m_items.size())) {
            const auto item = m_items[region.item_index].toMap();
            if (item.value(QStringLiteral("depth")).toInt() > 0
                && item.value(QStringLiteral("branch")).toInt() == m_emphasizedBranch) fill = fill.darker(160);
        }
        if (!workspace && region.id == m_selected) fill = fill.darker(160);
        else if ((!workspace || m_hoverValid) && region.id == m_hovered) fill = fill.lighter(130);
        // Items a run changed are black.
        if (m_operatedIDs.contains(region.id)) fill = Qt::black;
        if (region.container) painter->setBrush(Qt::NoBrush);
        else {
            auto &brush = m_fillBrushes[fillTurn ^= 1];
            brush.setColor(fill);
            painter->setBrush(brush);
        }
        // Avoid outlining subpixel slices: the stroke otherwise covers their fill.
        const double visibleSpan = region.radial ? region.sweep * region.inner : qMin(region.width, region.height);
        if ((!workspace && region.id == m_selected) || region.container || visibleSpan >= 3.0)
            painter->setPen(strokes[!workspace && region.id == m_selected][region.container ? 1 : 0]);
        else
            painter->setPen(Qt::NoPen);
        painter->drawPath(shape);
        // A Sunburst segment under a gathered folder takes the shade over its
        // fill; the map shades the shaded blocks' union before its labels.
        if (region.radial && shaded(region.id) && region.sweep > 0)
            paintGatheredShade(painter, shape);
        if (workspace && !shadedView && !region.radial && shaded(region.id) && region.width > 0 && region.height > 0)
            m_shadedBlocks.append(QRectF(region.x, region.y, region.width, region.height));
        const bool gathered = outlined(region.id)
            && (region.radial ? region.sweep > 0 : region.width > 0 && region.height > 0);
        if (gathered && !region.radial)
            m_gatheredBlocks.append(QRectF(region.x, region.y, region.width, region.height));
        if (match == "match" || match == "partial" || match == "unknown") {
            painter->save();
            painter->setClipPath(shape, Qt::IntersectClip);
            if (match != "match") {
                // Mixed/unknown regions never acquire a solid matching fill.
                painter->fillPath(shape, match == "partial" ? m_partialBrush : m_unknownBrush);
            } else {
                painter->setBrush(Qt::NoBrush);
                painter->setPen(m_matchPen);
                painter->drawRect(QRectF(region.x, region.y, region.width, region.height).adjusted(1, 1, -1, -1));
            }
            painter->restore();
        }
        // Nothing below uses the shape: a gathered segment's path joins the pool.
        if (gathered && region.radial) {
            if (gatheredSegments == m_gatheredSegments.size()) m_gatheredSegments.emplace_back();
            m_gatheredSegments[gatheredSegments++].swap(shape);
        }
        if (region.radial && region.hidden_depth > 0) {
            // Shared projection metadata tells us that this branch continues
            // beyond the displayed rings. Keep the cue outside its geometry.
            const double radius = region.outer + 2.5;
            m_continuation.clear();
            m_continuation.arcMoveTo(QRectF(width() / 2 - radius, height() / 2 - radius,
                                            radius * 2, radius * 2), -region.start * degrees);
            m_continuation.arcTo(QRectF(width() / 2 - radius, height() / 2 - radius,
                                       radius * 2, radius * 2),
                                 -region.start * degrees, -region.sweep * degrees);
            // No save: nothing after this in a Sunburst region uses the pen or
            // brush, and the next region, or paintGathered, sets its own.
            painter->setBrush(Qt::NoBrush);
            painter->setPen(m_continuationPens[qMin(region.hidden_depth, 4) - 1]);
            painter->drawPath(m_continuation);
        }
        if (!workspace && !region.radial && region.item_index < size_t(m_items.size())) {
            // Draw native text over the shared rectangles; labels never reserve
            // space in, or change hit testing for, the accounting geometry.
            auto labelFont = m_font;
            labelFont.setBold(region.container);
            const QFontMetricsF metrics(labelFont);
            const qreal margin = qMax(4.0, metrics.height() / 4);
            const QRectF bounds(region.x, region.y, region.width, region.height);
            const QRectF label = bounds.adjusted(margin, margin, -margin, -margin);
            if (label.height() < metrics.height()
                || label.width() < metrics.horizontalAdvance(QStringLiteral("MMMM"))) continue;
            const auto name = m_items[region.item_index].toMap().value(QStringLiteral("name")).toString();
            const auto text = metrics.elidedText(name, Qt::ElideMiddle, label.width());
            if (text.isEmpty()) continue;
            painter->save();
            painter->setClipRect(bounds.adjusted(1, 1, -1, -1), Qt::IntersectClip);
            painter->setFont(labelFont);
            painter->setLayoutDirection(QGuiApplication::layoutDirection());
            const bool rtl = painter->layoutDirection() == Qt::RightToLeft;
            const qreal textWidth = qMin(label.width(), metrics.horizontalAdvance(text));
            const QRectF backing(region.container ? bounds.x() + 1 : (rtl ? label.right() - textWidth : label.x()) - 2,
                                 bounds.y() + 1,
                                 region.container ? bounds.width() - 2 : textWidth + 4,
                                 margin + metrics.height() + 2);
            auto background = m_backgroundColor;
            // Container headers cover underlying descendant labels. Leaf text
            // gets a compact backing to remain legible over every branch color.
            background.setAlphaF(region.container ? 1.0 : 0.90);
            painter->fillRect(backing, background);
            painter->setPen(m_textColor);
            painter->drawText(QRectF(label.topLeft(), QSizeF(label.width(), metrics.height())),
                              Qt::TextSingleLine | Qt::AlignVCenter | Qt::AlignAbsolute
                                  | (rtl ? Qt::AlignRight : Qt::AlignLeft), text);
            painter->restore();
        }
    }
    // After every segment, so a later neighbour never covers a band.
    if (!workspace) paintGathered();
    // Paint only shared label targets, after every fill; text and hit rectangles
    // are identical. Native measurement never changes the accounting geometry.
    if (workspace) {
        // Everything drawn under a gathered folder: one shade over the shaded
        // blocks' union, which is the outermost ones', or the whole view inside
        // a gathered folder, before the labels, which cover it, and left out
        // of the selection dim.
        if (!m_shadedBlocks.isEmpty()) {
            m_shades.clear();
            m_shades.setFillRule(Qt::WindingFill);
            for (const auto &bounds : std::as_const(m_shadedBlocks)) m_shades.addRect(bounds);
            paintGatheredShade(painter, m_shades);
        }
        // The text pen once, and a label's font only where it differs from the
        // label's before, outside the save, which scopes each label's clip: a
        // clip is undone only by a restore, and the painter may carry an outer
        // clip.
        painter->setPen(m_textColor);
        std::optional<QFont> labelFont;
        for (const auto &label : m_labels) {
            const QRectF bounds(label.x, label.y, label.width, label.height);
            const auto font = m_labelFonts.value(label.id);
            if (!labelFont || !font.isCopyOf(*labelFont)) {
                painter->setFont(font);
                labelFont = font;
            }
            painter->save();
            painter->setClipRect(bounds, Qt::IntersectClip);
            painter->fillRect(bounds, m_backgroundColor);
            painter->drawText(bounds, Qt::TextSingleLine | Qt::AlignVCenter | Qt::AlignAbsolute
                | (QGuiApplication::isRightToLeft() ? Qt::AlignRight : Qt::AlignLeft), m_labelText.value(label.id));
            painter->restore();
        }
        // The shared outline resolves exact and containing regions identically
        // for tree and map selection. Dim all other pixels, including labels,
        // without changing geometry or introducing native ancestry decisions.
        if (m_selectionOutline.value(QStringLiteral("representation")).toInt() != 0) {
            // Subtracting the union of the selected, gathered and shaded blocks
            // leaves nested blocks undimmed.
            m_undimmed.clear();
            m_undimmed.setFillRule(Qt::WindingFill);
            m_undimmed.addRect(m_selectionOutline.value(QStringLiteral("bounds")).toRectF());
            for (const auto *blocks : {&m_gatheredBlocks, &m_shadedBlocks})
                for (const auto &bounds : *blocks) m_undimmed.addRect(bounds);
            m_outside.clear();
            m_outside.addRect(boundingRect());
            static const QBrush dim(QColor(0, 0, 0, 180));
            painter->fillPath(m_outside.subtracted(m_undimmed), dim);
        }
        // Over the dim and under the selection outline.
        paintGathered();
        if (m_hoverValid) {
            DUProductSelectionOutline hover{};
            if (du_product_treemap_workspace_selection(m_workspace, m_hovered, nullptr, 0, &hover)
                    && hover.representation == 1) {
                const QRectF bounds(hover.x, hover.y, hover.width, hover.height);
                painter->save();
                painter->setClipRect(bounds, Qt::IntersectClip);
                painter->setBrush(Qt::NoBrush);
                painter->setPen(m_hoverPen);
                painter->drawRect(bounds.adjusted(4, 4, -4, -4));
                painter->restore();
            }
        }
        // Two neutral contrasting strokes stay inside the shared container bounds
        // and above labels. Selection does not depend on keyboard/pointer focus.
        if (m_selectionOutline.value(QStringLiteral("representation")).toInt() != 0) {
            const auto bounds = m_selectionOutline.value(QStringLiteral("bounds")).toRectF();
            painter->save();
            painter->setBrush(Qt::NoBrush);
            painter->setClipRect(bounds, Qt::IntersectClip);
            static const QPen outer(Qt::black, 4), inner(Qt::white, 2);
            painter->setPen(outer);
            painter->drawRect(bounds.adjusted(2, 2, -2, -2));
            painter->setPen(inner);
            painter->drawRect(bounds.adjusted(2, 2, -2, -2));
            painter->restore();
        }
    }

}
