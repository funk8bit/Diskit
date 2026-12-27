import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtCore
import org.kde.kirigami as Kirigami

Item {
    id: workspace
    required property var snapshot
    property string selectionDisclosure: ""
    property bool treeDetailsActive: true
    signal typesDetailInteraction()
    property bool detailsVisible: false
    // What the details area's panes need, in their smallest presentation and
    // with nothing compact, and the map's own need: one labelled tile (Main.qml).
    property real detailsNeed: 0
    property real detailsFullNeed: 0
    property real detailsMinimumWidth: 0
    property real detailsPreferredWidth: 0
    property real mapNeedWidth: 0
    property real mapNeedHeight: 0
    readonly property alias treePane: tree
    readonly property alias chartHost: chartArea
    readonly property alias detailsHost: detailsArea
    // The tree and the types side by side where both panes' needs and the
    // handle fit, sharing tabs below that; with nothing compact, each pane
    // and the details area at its content's own width.
    readonly property bool compact: width < tree.Layout.minimumWidth + handleMetrics.implicitWidth + types.Layout.minimumWidth
    readonly property real fullWidth: Math.ceil(Math.max(Math.max(tree.Layout.minimumWidth, tree.implicitWidth)
        + handleMetrics.implicitWidth + Math.max(types.Layout.minimumWidth, types.implicitWidth),
        mapNeedWidth + (detailsVisible ? handleMetrics.implicitWidth + detailsPreferredWidth : 0)))
    readonly property real upperFraction: preferences.upperFraction
    readonly property real treeFraction: preferences.treeFraction
    Settings {
        id: preferences
        objectName: "workspacePreferences"
        // Native per-application configuration, independent of scan state.
        location: StandardPaths.writableLocation(StandardPaths.AppConfigLocation) + "/treemap.ini"
        category: "Workspace"
        property real upperFraction: 0.45
        property real treeFraction: 0.70
    }
    function bound(value) { return Number.isFinite(value) ? Math.max(0.2, Math.min(0.8, value)) : 0.45 }
    // Each part of the split keeps what its panes need, so no split puts a
    // pane over the lines below: above, the tree and the types,
    // and the tab bar they share in a narrow workspace; below, the map with
    // its disclosure line and, while it shows a pane, the details area.
    // The details area keeps room to stack its panes wherever the split has it.
    readonly property real upperMinimumHeight: upperArea.Layout.minimumHeight
    readonly property real lowerNeed: Math.max(mapNeedHeight + disclosure.implicitHeight, detailsVisible ? detailsNeed : 0)
    readonly property real mapMinimumHeight: Math.max(lowerNeed, detailsVisible
        && verticalSplit.height - handleMetrics.implicitHeight - upperMinimumHeight >= detailsFullNeed ? detailsFullNeed : 0)
    // The workspace's own needs (Main.qml): now, and with nothing compact.
    readonly property real minimumNeed: upperMinimumHeight + handleMetrics.implicitHeight + lowerNeed
    readonly property real minimumWidthNeed: Math.max(upperArea.Layout.minimumWidth,
        mapNeedWidth + (detailsVisible ? handleMetrics.implicitWidth + detailsMinimumWidth : 0))
    readonly property real fullNeed: Math.max(tree.Layout.minimumHeight, types.Layout.minimumHeight)
        + handleMetrics.implicitHeight + Math.max(mapNeedHeight + disclosure.implicitHeight, detailsFullNeed)
    WorkspaceSplitHandle { id: handleMetrics; visible: false; Accessible.ignored: true; vertical: true; label: "" }
    // A saved split larger than the map's minimum now allows yields to it.
    function applyHeight() {
        upperArea.Controls.SplitView.preferredHeight = Math.max(upperMinimumHeight, Math.min(
            Math.max(0, verticalSplit.height - handleMetrics.implicitHeight) * bound(preferences.upperFraction),
            verticalSplit.height - handleMetrics.implicitHeight - mapMinimumHeight))
    }
    onMapMinimumHeightChanged: if (!verticalSplit.resizing) Qt.callLater(applyHeight)
    function applyWidth() {
        tree.Controls.SplitView.preferredWidth = Math.max(0, upperSplit.width - handleMetrics.implicitWidth) * bound(preferences.treeFraction)
    }
    function savePreferences() {
        preferences.setValue("upperFraction", preferences.upperFraction)
        preferences.setValue("treeFraction", preferences.treeFraction)
        preferences.sync()
    }
    function adjustHeight(delta) { preferences.upperFraction = bound(upperArea.height / Math.max(1, verticalSplit.height - handleMetrics.implicitHeight) + delta); applyHeight(); savePreferences() }
    function adjustWidth(delta) { preferences.treeFraction = bound(tree.width / Math.max(1, upperSplit.width - handleMetrics.implicitWidth) + delta); applyWidth(); savePreferences() }
    function restorePaneFocus() {
        const window = workspace.Window.window
        if (!window || !visible) return
        for (let item = window.activeFocusItem; item; item = item.parent) {
            if ((item === tree || item === types || item === workspaceTabs || item.objectName === "workspaceWidthHandle") && !item.visible) {
                if (compact && workspaceTabs.currentIndex === 1) types.focusTypes()
                else if (item === workspaceTabs && workspaceTabs.currentIndex === 1) types.focusTypes()
                else tree.focusTree()
                return
            }
        }
    }
    onCompactChanged: { Qt.callLater(applyWidth); Qt.callLater(restorePaneFocus) }
    onVisibleChanged: if (visible) { Qt.callLater(applyHeight); Qt.callLater(applyWidth) }
    Component.onCompleted: { Qt.callLater(applyHeight); Qt.callLater(applyWidth) }
    Controls.SplitView {
        id: verticalSplit
        objectName: "workspaceVerticalSplit"
        anchors.fill: parent
        orientation: Qt.Vertical
        onHeightChanged: if (!resizing) Qt.callLater(workspace.applyHeight)
        onResizingChanged: if (!resizing && height > handleMetrics.implicitHeight) {
            preferences.upperFraction = workspace.bound(upperArea.height / (height - handleMetrics.implicitHeight))
            workspace.savePreferences()
        }
        handle: WorkspaceSplitHandle {
            objectName: "workspaceHeightHandle"
            vertical: true
            label: strings.text("workspace.resize-height")
            onAdjust: delta => workspace.adjustHeight(delta)
        }
        ColumnLayout {
            id: upperArea
            objectName: "workspaceUpperArea"
            Controls.SplitView.minimumHeight: workspace.upperMinimumHeight
            Controls.TabBar {
                id: workspaceTabs
                objectName: "workspaceTabs"
                Layout.fillWidth: true
                Layout.minimumWidth: implicitWidth
                visible: workspace.compact
                onVisibleChanged: Qt.callLater(workspace.restorePaneFocus)
                onCurrentIndexChanged: Qt.callLater(workspace.restorePaneFocus)
                Controls.TabButton { objectName: "workspaceTreeTab"; text: strings.text("tree.title") }
                Controls.TabButton { objectName: "workspaceTypesTab"; text: strings.text("workspace.types-title") }
            }
            Controls.SplitView {
                id: upperSplit
                Layout.fillWidth: true
                Layout.fillHeight: true
                // Side by side or one at a time, the larger pane's need. Its
                // narrowest is one pane at a time under the tabs, whichever
                // form shows now: a minimum of both side by side would keep
                // the window from ever narrowing to the tabs.
                Layout.minimumHeight: Math.max(tree.Layout.minimumHeight, types.Layout.minimumHeight)
                Layout.minimumWidth: Math.max(tree.Layout.minimumWidth, types.Layout.minimumWidth, workspaceTabs.implicitWidth)
                onWidthChanged: if (!resizing) Qt.callLater(workspace.applyWidth)
                onResizingChanged: if (!resizing && !workspace.compact && width > handleMetrics.implicitWidth) {
                    preferences.treeFraction = workspace.bound(tree.width / (width - handleMetrics.implicitWidth))
                    workspace.savePreferences()
                }
                // Qt Quick's SplitView lays its items out left to right in
                // either direction. Mirrored, the tree goes after
                // File Types, so it sits on the right, as on macOS and
                // Windows, and the handle's arrows move the divider their own
                // way. The panes stay in their order as children, and so in
                // the Tab order.
                LayoutMirroring.onEnabledChanged: placePanes()
                Component.onCompleted: placePanes()
                function placePanes() { if ((itemAt(0) === tree) === LayoutMirroring.enabled) moveItem(0, 1) }
                handle: WorkspaceSplitHandle {
                    objectName: "workspaceWidthHandle"
                    vertical: false
                    label: strings.text("workspace.resize-width")
                    onAdjust: delta => workspace.adjustWidth(delta)
                }
                TreePane {
                    id: tree
                    objectName: "workspaceTree"
                    detailsActive: workspace.treeDetailsActive
                    Controls.SplitView.minimumWidth: workspace.compact ? 0 : Math.max(Layout.minimumWidth, upperSplit.width * 0.4)
                    Controls.SplitView.fillWidth: workspace.compact
                    visible: !workspace.compact || workspaceTabs.currentIndex === 0
                    onVisibleChanged: Qt.callLater(workspace.restorePaneFocus)
                }
                FileTypesPane {
                    id: types
                    objectName: "workspaceTypes"
                    Controls.SplitView.minimumWidth: workspace.compact ? 0 : Math.max(Layout.minimumWidth, upperSplit.width * 0.2)
                    Controls.SplitView.fillWidth: true
                    summary: session.treemapTypes
                    onDetailInteraction: { tree.hoveredRow = null; workspace.typesDetailInteraction() }
                    visible: !workspace.compact || workspaceTabs.currentIndex === 1
                    onVisibleChanged: Qt.callLater(workspace.restorePaneFocus)
                }
            }
        }
        Controls.SplitView {
            id: lowerSplit
            Controls.SplitView.fillHeight: true
            Controls.SplitView.minimumHeight: workspace.mapMinimumHeight
            // Mirrored, the map goes after the details, so it sits on the
            // right, as upperSplit places the tree. The
            // Tab order keeps the children's order.
            LayoutMirroring.onEnabledChanged: placePanes()
            Component.onCompleted: placePanes()
            function placePanes() { if ((itemAt(0) === mapColumn) === LayoutMirroring.enabled) moveItem(0, 1) }
            ColumnLayout {
                id: mapColumn
                Controls.SplitView.fillWidth: true
                Controls.SplitView.minimumWidth: workspace.mapNeedWidth
                spacing: 0
                Item { id: chartArea; Layout.fillWidth: true; Layout.fillHeight: true }
                Controls.Label {
                    id: disclosure
                    objectName: "mapSelectionDisclosure"
                    Layout.fillWidth: true
                    // Reserve one native text line so selection cannot resize the map.
                    Layout.preferredHeight: implicitHeight
                    text: workspace.selectionDisclosure || " "
                    textFormat: Text.PlainText
                    elide: Text.ElideRight
                    Accessible.name: workspace.selectionDisclosure
                    Accessible.ignored: !workspace.selectionDisclosure
                    PlainToolTip { visible: disclosureHover.hovered && !!workspace.selectionDisclosure; text: workspace.selectionDisclosure }
                    HoverHandler { id: disclosureHover }
                }
            }
            Item {
                id: detailsArea
                // Its content's width yields first, down to its need, where
                // the map would get less than its own: the split gives the
                // map only what this leaves.
                Controls.SplitView.preferredWidth: Math.max(workspace.detailsMinimumWidth, Math.min(workspace.detailsPreferredWidth,
                    lowerSplit.width - workspace.mapNeedWidth - handleMetrics.implicitWidth))
                Controls.SplitView.minimumWidth: workspace.detailsMinimumWidth
                visible: workspace.detailsVisible
            }
        }
    }
}
