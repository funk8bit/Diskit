#pragma once
#include "DiskitProduct.h"
#include <QQuickPaintedItem>
#include <QVariantList>
#include <vector>
#include <QSet>
#include <QFont>
#include <QColor>
#include <QImage>
#include <QTimer>
#include <QPen>
#include <QBrush>
#include <QPainterPath>

class Chart : public QQuickPaintedItem {
    Q_OBJECT
    Q_PROPERTY(QVariantList items READ items WRITE setItems NOTIFY itemsChanged)
    Q_PROPERTY(bool treemap READ treemap WRITE setTreemap NOTIFY treemapChanged)
    Q_PROPERTY(quint32 selected READ selected WRITE setSelected NOTIFY selectedChanged)
    Q_PROPERTY(quint32 hovered READ hovered WRITE setHovered NOTIFY hoveredChanged)
    Q_PROPERTY(QVariantList covered READ covered WRITE setCovered NOTIFY coverageChanged)
    Q_PROPERTY(QVariantList operated READ operated WRITE setOperated NOTIFY coverageChanged)
    // The directly gathered items; those no run has changed take the accent band.
    Q_PROPERTY(QVariantList gathered READ gathered WRITE setGathered NOTIFY coverageChanged)
    Q_PROPERTY(QFont font READ font WRITE setFont NOTIFY fontChanged)
    Q_PROPERTY(QColor textColor READ textColor WRITE setTextColor NOTIFY colorsChanged)
    Q_PROPERTY(QColor backgroundColor READ backgroundColor WRITE setBackgroundColor NOTIFY colorsChanged)
    Q_PROPERTY(QRectF centerBounds READ centerBounds NOTIFY centerBoundsChanged)
    Q_PROPERTY(QVariantList navigationNodes READ navigationNodes NOTIFY navigationNodesChanged)
    Q_PROPERTY(QVariantMap regionColors READ regionColors NOTIFY regionColorsChanged)
    Q_PROPERTY(QVariantMap regionHiddenDepths READ regionHiddenDepths NOTIFY regionHiddenDepthsChanged)
    Q_PROPERTY(bool workspace READ workspace WRITE setWorkspace NOTIFY workspaceChanged)
    Q_PROPERTY(bool selectionValid READ selectionValid WRITE setSelectionValid NOTIFY selectionValidChanged)
    Q_PROPERTY(bool hoverValid READ hoverValid WRITE setHoverValid NOTIFY hoverValidChanged)
    Q_PROPERTY(QVariantList selectionAncestry READ selectionAncestry WRITE setSelectionAncestry NOTIFY selectionAncestryChanged)
    Q_PROPERTY(QVariantMap selectionOutline READ selectionOutline NOTIFY selectionOutlineChanged)
    Q_PROPERTY(QVariantList workspaceLabels READ workspaceLabels NOTIFY layoutChanged)
    Q_PROPERTY(QVariantList typeRegions READ typeRegions WRITE setTypeRegions NOTIFY typeRegionsChanged)
    Q_PROPERTY(QColor emphasisColor READ emphasisColor WRITE setEmphasisColor NOTIFY colorsChanged)
    // The text colour on the emphasis (accent) colour: the gathered shade's
    // hatch lines are edged in it.
    Q_PROPERTY(QColor highlightedTextColor READ highlightedTextColor WRITE setHighlightedTextColor NOTIFY colorsChanged)
    // The branch of a type group the Results File Types view selected, or -1:
    // that group and its files are darkened (D12).
    Q_PROPERTY(int emphasizedBranch READ emphasizedBranch WRITE setEmphasizedBranch NOTIFY emphasizedBranchChanged)
    // The items are the file-type graph's type overview, whose root, All
    // types, nothing acts on: it is no keyboard stop, as on Windows.
    Q_PROPERTY(bool typeOverview READ typeOverview WRITE setTypeOverview NOTIFY typeOverviewChanged)
    Q_PROPERTY(bool deferResize READ deferResize WRITE setDeferResize NOTIFY deferResizeChanged)
    Q_PROPERTY(bool resizePending READ resizePending NOTIFY resizePendingChanged)
public:
    bool deferResize() const { return m_deferResize; }
    void setDeferResize(bool enabled);
    bool resizePending() const { return m_resizePending; }
    explicit Chart(QQuickItem *parent = nullptr);
    ~Chart() override;
    QVariantList items() const { return m_items; }
    void setItems(const QVariantList &items);
    bool treemap() const { return m_treemap; }
    void setTreemap(bool value);
    quint32 selected() const { return m_selected; }
    void setSelected(quint32 value);
    quint32 hovered() const { return m_hovered; }
    void setHovered(quint32 value);
    QVariantList covered() const { return m_covered; }
    QVariantList operated() const { return m_operated; }
    void setCovered(const QVariantList &value);
    void setOperated(const QVariantList &value);
    QVariantList gathered() const { return m_gathered; }
    void setGathered(const QVariantList &value);
    QFont font() const { return m_font; }
    void setFont(const QFont &value);
    QColor textColor() const { return m_textColor; }
    void setTextColor(const QColor &value);
    QColor backgroundColor() const { return m_backgroundColor; }
    void setBackgroundColor(const QColor &value);
    void paint(QPainter *painter) override;
    QRectF centerBounds() const;
    QVariantList navigationNodes() const { return m_navigationNodes; }
    QVariantMap regionColors() const { return m_regionColors; }
    QVariantMap regionHiddenDepths() const { return m_regionHiddenDepths; }
    bool workspace() const { return m_workspaceEnabled; }
    void setWorkspace(bool value);
    bool selectionValid() const { return m_selectionValid; }
    void setSelectionValid(bool value);
    bool hoverValid() const { return m_hoverValid; }
    void setHoverValid(bool value);
    QVariantList selectionAncestry() const { return m_selectionAncestry; }
    void setSelectionAncestry(const QVariantList &value);
    QVariantMap selectionOutline() const { return m_selectionOutline; }
    QVariantList workspaceLabels() const { return m_workspaceLabels; }
    QVariantList typeRegions() const { return m_typeRegions; }
    void setTypeRegions(const QVariantList &value);
    QColor emphasisColor() const { return m_emphasisColor; }
    void setEmphasisColor(const QColor &value);
    QColor highlightedTextColor() const { return m_highlightedTextColor; }
    void setHighlightedTextColor(const QColor &value);
    int emphasizedBranch() const { return m_emphasizedBranch; }
    void setEmphasizedBranch(int value);
    bool typeOverview() const { return m_typeOverview; }
    void setTypeOverview(bool value);
    Q_INVOKABLE QVariant hitNode(qreal x, qreal y) const;
    Q_INVOKABLE quint32 hit(qreal x, qreal y) const;
signals:
    void deferResizeChanged();
    void resizePendingChanged();
    void typeRegionsChanged();
    void emphasizedBranchChanged();
    void typeOverviewChanged();
    void workspaceChanged();
    void selectionValidChanged();
    void hoverValidChanged();
    void selectionAncestryChanged();
    void selectionOutlineChanged();
    void layoutChanged();
    void itemsChanged();
    void treemapChanged();
    void selectedChanged();
    void hoveredChanged();
    void coverageChanged();
    void fontChanged();
    void colorsChanged();
    void centerBoundsChanged();
    void navigationNodesChanged();
    void regionColorsChanged();
    void regionHiddenDepthsChanged();
protected:
    void geometryChange(const QRectF &next, const QRectF &previous) override;
private:
    void paintContent(QPainter *painter);
    void paintGatheredShade(QPainter *painter, const QPainterPath &area);
    QRectF previewBounds() const;
    QSizeF m_layoutSize;
    void settleResize();
    QTimer m_resizeTimer;
    QImage m_resizeFrame;
    bool m_deferResize = false;
    bool m_resizePending = false;
    void rebuild();
    bool viewBlockStop() const;
    void rebuildWorkspace();
    void refreshOutline();
    QVariantList m_items;
    QRectF m_centerBounds;
    QVariantList m_navigationNodes;
    QVariantMap m_regionColors;
    QVariantMap m_regionHiddenDepths;
    QFont m_font;
    QColor m_textColor;
    QColor m_backgroundColor;
    bool m_treemap = false;
    quint32 m_selected = 0;
    quint32 m_hovered = 0;
    QVariantList m_covered;
    QVariantList m_operated;
    QSet<quint32> m_coveredIDs;
    QSet<quint32> m_operatedIDs;
    QVariantList m_gathered;
    QSet<quint32> m_gatheredIDs;
    bool m_workspaceEnabled = false;
    bool m_selectionValid = false;
    bool m_hoverValid = false;
    QVariantList m_selectionAncestry;
    QVariantMap m_selectionOutline;
    void *m_workspace = nullptr;
    std::vector<DUProductWorkspaceLabel> m_labels;
    // The workspaceLabels value, made once per workspace rebuild, not per read.
    QVariantList m_workspaceLabels;
    QHash<quint32, QString> m_labelText;
    QHash<quint32, QFont> m_labelFonts;
    QVariantList m_typeRegions;
    QHash<quint32, QString> m_typeMatches;
    QColor m_emphasisColor;
    QColor m_highlightedTextColor;
    int m_emphasizedBranch = -1;
    bool m_typeOverview = false;
    void *m_layout = nullptr;
    std::vector<DUProductRegion> m_regions;
    // Held layout input and label measurements, refilled only when the items
    // (or, for the measurements, the font) change; the input's names point
    // into m_names.
    std::vector<QByteArray> m_names;
    std::vector<DUProductItem> m_input;
    std::vector<DUProductLabelMeasurement> m_measurements;
    bool m_inputStale = true;
    bool m_measurementsStale = true;
    // regionColors and regionHiddenDepths were made from the current items and
    // mode with a valid layout.
    bool m_regionMapsCurrent = false;
    // Held for paintContent: pens and brushes in the accent, text
    // and on-accent colours, recoloured only when a colour changes; two fill
    // brushes taken in turn; paths and the hatch stroker cleared and reused.
    QPen m_matchPen{Qt::black, 2}, m_bandPen{Qt::black, 2.5}, m_hatchPen{Qt::black, 1.5};
    QPen m_hoverPen{Qt::black, 1.5, Qt::DotLine};
    QPen m_continuationPens[4]; // hidden depth 1, 2, 3 and 4 or more
    QBrush m_partialBrush{Qt::black, Qt::BDiagPattern}, m_unknownBrush{Qt::black, Qt::Dense7Pattern};
    QBrush m_tintBrush{Qt::black}, m_onAccentBrush{Qt::black};
    QBrush m_fillBrushes[2]{QBrush(Qt::SolidPattern), QBrush(Qt::SolidPattern)};
    QPainterPath m_continuation, m_hatchLines, m_hatchEdges;
    QPainterPathStroker m_hatchEdgeStroke;
    // Held for paintContent, cleared or refilled per paint: the
    // region path, the gathered segments' paths (a pool, in use up to a count
    // kept per paint), the gathered and shaded blocks, and the map's inset,
    // shade, undimmed and outside paths.
    QPainterPath m_shape, m_inset, m_shades, m_undimmed, m_outside;
    QList<QPainterPath> m_gatheredSegments;
    QList<QRectF> m_gatheredBlocks, m_shadedBlocks;
};
