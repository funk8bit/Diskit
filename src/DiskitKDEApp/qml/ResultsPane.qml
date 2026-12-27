import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: pane
    function focusResults() { rows.forceActiveFocus(Qt.TabFocusReason) }
    function restoreReturnFocus(button) {
        // Returning from a member page hides its navigation button. Repair
        // only focus still on that hidden control after publication/layout;
        // an explicit newer focus choice must win.
        Qt.callLater(() => {
            if (!button.visible && button.activeFocus && rows.visible) focusResults()
        })
    }
    property var chartColors: ({})
    required property var snapshot
    // Treemap hierarchy uses its tree; do not materialize the dormant ranked list.
    // Sunburst and explicit member/type pages keep their existing model.
    property bool modelActive: true
    onSnapshotChanged: {
        // Discard session-local action targets at the shared-session reset.
        if (!snapshot.state && rowMenu) {
            rowMenu.node = 0
            rowMenu.close()
        }
        placeRankedRows()
    }
    Component.onCompleted: placeRankedRows()
    // While a scan runs, rows already shown keep their places as their values
    // update, and new rows follow in the scan's order; the scan's own order
    // applies when it ends, and at once for another view, page or sort
    // ("Keep rows in place").
    property var rankedRows: []
    property string rankedView: ""
    function placeRankedRows() {
        const list = snapshot.list || []
        const page = snapshot.aggregatePage || ({})
        const types = snapshot.fileTypeGraph || ({})
        const view = JSON.stringify([snapshot.focusedNode, !!snapshot.ascending, snapshot.listMode || "",
            page.id, page.page, types.selectedType || "", types.page])
        if ((snapshot.state === "scanning" || snapshot.state === "cancelling") && view === rankedView) {
            const fresh = new Map(list.map(item => [item.id, item]))
            const kept = rankedRows.filter(item => fresh.has(item.id)).map(item => fresh.get(item.id))
            const shown = new Set(kept.map(item => item.id))
            rankedRows = kept.concat(list.filter(item => !shown.has(item.id)))
        } else rankedRows = list
        rankedView = view
    }
    readonly property var retainedActions: session.treeItemActions
    function itemActionFlags(node) {
        const dependencies = [snapshot, retainedActions]
        return session.actions(node)
    }
    property var hoveredNode: 0
    signal nodeHovered(var node)
    // The row menu's fade-out in the Plasma style can outlast a Gather that
    // hides this pane in a short window, so focus returns into the hidden
    // list after the window's repair ran.
    signal rowMenuClosed()
    readonly property bool typeMode: snapshot.listMode === "fileType"
    readonly property var typePage: snapshot.fileTypeGraph || ({})
    readonly property var aggregate: snapshot.aggregatePage || ({})
    readonly property bool typeOverview: typeMode && !typePage.selectedType
    readonly property bool aggregateOpen: !!snapshot.aggregatePage
    // The File Types row a click selected, by type; the chart emphasises it (D12).
    property string selectedType: ""
    readonly property var gathered: snapshot.gathered || ({})
    function typeName(type) {
        return type === "no type" ? strings.text("file-type.no-extension") : type || ""
    }
    function nameText(item) {
        return typeOverview ? typeName(item.type) : (item.nameMessage ? strings.message(item.nameMessage) : item.name)
    }
    function kindText(item) {
        return strings.text("item.kind." + (item.aggregate ? "aggregate" : item.kind))
            + (item.incomplete ? strings.text("item.incomplete.suffix") : "")
    }
    // An incomplete or grouped row's detail: its kind and its count of items.
    function detailText(item) {
        return strings.join([kindText(item), item.aggregate && item.aggregateMembers > 0
            ? strings.message({key: "items.count", count: item.aggregateMembers}) : ""])
    }
    // A row's detail wraps between words, never inside one (its smallest
    // presentation): the list keeps the widest word of any shown row's
    // detail, as the Overview's cards do, beside the widest size a row shows,
    // as the Sunburst centre takes it (Main.qml).
    // simplified: a size past 2^63 bytes, shown in whole bytes, is wider.
    FontMetrics { id: rowText; font: rowMetrics.font }
    readonly property real detailNeed: {
        // advanceWidth() does not notify: read the font (Overview.qml).
        void rowText.font
        let widest = 0
        if (!typeOverview)
            for (const item of rankedRows)
                if (item.incomplete || item.aggregate)
                    for (const word of detailText(item).split(/\s+/))
                        widest = Math.max(widest, rowText.advanceWidth(word))
        return Math.ceil(widest)
    }
    readonly property real sizeNeed: {
        void rowText.font
        return Math.ceil(["1023", "1048575", "1073741823", "1099511627775", "1125899906842623",
            "1152921504606846975"].reduce((widest, bytes) => Math.max(widest, rowText.advanceWidth(strings.bytes(bytes))), 0))
    }
    // The rows with nothing elided, the list's preferred width (the sidebar's,
    // Main.qml): the widest name and kind shown, the name being the row's
    // primary content, and the wider Gathered status whether or not a row is
    // gathered, so a gather does not move the chart beside the sidebar.
    readonly property real fullRowNeed: {
        void rowText.font
        let name = 0, kind = 0
        for (const item of !modelActive ? [] : typeOverview ? (snapshot.fileTypes || []) : rankedRows) {
            name = Math.max(name, rowText.advanceWidth(nameText(item)))
            if (!typeOverview && !item.incomplete && !item.aggregate) kind = Math.max(kind, rowText.advanceWidth(kindText(item)))
        }
        return Math.ceil(name) + Math.ceil(kind) + Math.ceil(Math.max(rowText.advanceWidth(strings.text("gathered.item")),
            rowText.advanceWidth(strings.text("gathered.included"))))
    }
    // Space acts as a click on the current row, a Gather click in Gather Items
    // mode or with Ctrl; Shift does not gather and types only select (D15).
    function keyClick(row, modifiers) {
        rows.currentIndex = row.index
        if (typeOverview) selectedType = row.modelData.type
        else session.click(row.modelData.id, !!gathered.mode || !!(modifiers & Qt.ControlModifier),
            Application.styleHints.mouseDoubleClickInterval, false)
    }
    Controls.Menu {
        id: rowMenu
        objectName: "rowContextMenu"
        // The Plasma style's Menu list takes Up and Down itself once an action
        // has focus, moving neither the highlight nor focus; the Menu's own
        // navigation moves both and passes separators.
        Component.onCompleted: contentItem.keyNavigationEnabled = false
        // Close at once: the Plasma style fades a closed menu out, and it took
        // the presses within it until it was gone (a right-click there was
        // lost, a click chose the dismissed menu's item).
        exit: null
        property var node: 0
        property bool keyboardInvocation: false
        readonly property var item: (pane.snapshot.visualization || []).find(item => item.id === node) || (pane.snapshot.list || []).find(item => item.id === node) || ({})
        onOpened: {
            if (!keyboardInvocation) return
            for (let i = 0; i < count; ++i) {
                const action = itemAt(i)
                // A separator takes no focus.
                if (action.visible && action.enabled && action.activeFocusOnTab) {
                    currentIndex = i
                    action.forceActiveFocus(Qt.PopupFocusReason)
                    break
                }
            }
        }
        onClosed: {
            // A replaced delegate can invalidate Qt's saved return focus.
            // Recover only the window fallback; preserve newer focus choices.
            const window = pane.Window.window
            if (window && window.activeFocusItem === window.contentItem && rows.visible)
                rows.forceActiveFocus(Qt.PopupFocusReason)
            pane.rowMenuClosed()
        }
        Controls.MenuItem {
            // A Smaller Objects group's entry opens its member page, or closes
            // it as Collapse when that page is open (D6).
            readonly property bool collapses: !!rowMenu.item.aggregate && pane.aggregate.id === rowMenu.node
            visible: !!rowMenu.item.aggregate || rowMenu.item.kind === "fileTypeGroup"
            enabled: !!rowMenu.item.aggregate || rowMenu.item.kind === "fileTypeGroup"
            text: strings.text(rowMenu.item.kind === "fileTypeGroup" ? "graph.types.open"
                : collapses ? "aggregate.collapse" : "aggregate.expand")
            onTriggered: collapses ? session.aggregatePage(0, -1) : session.activate(rowMenu.node)
        }
        // The item menu (D4): Open View Here, the double-click action, then
        // Open and Reveal, a separator and the Gather entry; an entry that
        // cannot apply is disabled, never hidden.
        Controls.MenuItem {
            objectName: "rowOpenViewAction"
            text: strings.text("navigation.open-view")
            enabled: !!pane.snapshot && session.canOpenView(rowMenu.node)
            onTriggered: session.openView(rowMenu.node)
        }
        Controls.MenuItem {
            text: strings.text("open.label")
            Accessible.description: strings.text("open.tooltip")
            enabled: pane.snapshot && !!(pane.itemActionFlags(rowMenu.node) & 1)
            onTriggered: session.inspect(rowMenu.node, false)
        }
        Controls.MenuItem {
            text: strings.text("reveal.label")
            Accessible.description: strings.text("reveal.tooltip")
            enabled: pane.snapshot && !!(pane.itemActionFlags(rowMenu.node) & 1)
            onTriggered: session.inspect(rowMenu.node, true)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            objectName: "rowGatherAction"
            text: strings.text(pane.itemActionFlags(rowMenu.node) & 4 ? "gathered.remove"
                : pane.itemActionFlags(rowMenu.node) & 8 ? "gathered.included" : "gathered.add")
            enabled: pane.snapshot && !!(pane.itemActionFlags(rowMenu.node) & 2)
            onTriggered: session.gatherToggle(rowMenu.node)
        }
    }

    // The All Types button with its label, never shown: labelled where it
    // fits beside the heading's own width, icon only below that.
    Controls.ToolButton { id: allTypesLabelled; visible: false; Accessible.ignored: true; icon.name: "go-up"; text: strings.text("graph.types.all") }
    RowLayout {
        id: headingRow
        Layout.fillWidth: true
        Kirigami.Heading {
            id: resultsHeading
            objectName: "resultsHeading"
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            level: 2
            text: strings.text(pane.typeMode ? "results.mode.file-type" : "results.mode")
            wrapMode: Text.Wrap
        }
        Controls.ToolButton {
            id: allTypesButton
            objectName: "allTypes"
            visible: pane.typeMode && !!pane.typePage.selectedType
            onVisibleChanged: pane.restoreReturnFocus(allTypesButton)
            icon.name: "go-up"
            text: strings.text("graph.types.all")
            display: headingRow.width >= resultsHeading.implicitWidth + headingRow.spacing + allTypesLabelled.implicitWidth
                + (closeAggregateButton.visible ? headingRow.spacing + closeAggregateButton.implicitWidth : 0)
                ? Controls.AbstractButton.TextBesideIcon : Controls.AbstractButton.IconOnly
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: text
            onClicked: session.fileTypeGroup("", 0)
        }
        Controls.ToolButton {
            id: closeAggregateButton
            objectName: "closeAggregate"
            visible: pane.aggregateOpen
            onVisibleChanged: pane.restoreReturnFocus(closeAggregateButton)
            icon.name: "go-previous"
            text: strings.text("aggregate.close")
            display: Controls.AbstractButton.IconOnly
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: text
            onClicked: session.aggregatePage(0, -1)
        }
    }
    Controls.ComboBox {
        Layout.fillWidth: true
        Layout.minimumWidth: implicitWidth
        visible: !pane.typeMode && !pane.aggregateOpen
        // The list closes at once, as the menus do: an empty transition, as
        // the style's background reads `popup.exit.running`.
        popup.exit: Transition {}
        model: [strings.text("sort.largest"), strings.text("sort.smallest")]
        currentIndex: pane.snapshot.ascending ? 1 : 0
        Accessible.name: strings.text("ranked.column")
        Accessible.onPressAction: { if (enabled) popup.visible ? popup.close() : popup.open() }
        onActivated: session.sort(currentIndex === 1)
    }
    PlainInlineMessage {
        Layout.fillWidth: true
        visible: pane.typeMode && pane.snapshot.fileTypeState !== "ready"
        plainText: pane.snapshot.fileTypeErrorMessage ? strings.message(pane.snapshot.fileTypeErrorMessage)
            : strings.text(pane.snapshot.fileTypeState === "empty" ? "file-type.empty"
                : pane.snapshot.fileTypeState === "failed" ? "file-type.failed"
                : pane.snapshot.fileTypeState === "unavailable" ? "file-type.unavailable" : "file-type.computing")
        type: pane.snapshot.fileTypeState === "failed" ? Kirigami.MessageType.Error : Kirigami.MessageType.Information
    }
    Controls.Label {
        Layout.fillWidth: true
        visible: pane.aggregateOpen && pane.aggregate.state !== "ready"
        text: strings.text(pane.aggregate.state === "failed" ? "aggregate.failed" : "aggregate.loading")
        wrapMode: Text.Wrap
    }
    // A row of the list's kind, never shown: the list keeps one row of it
    // (the window's need, Main.qml), while it is empty too, and the row's
    // icon, colour mark and size beside a name elided to nothing and the
    // detail's widest word.
    Controls.ItemDelegate {
        id: rowMetrics
        visible: false
        Accessible.ignored: true
        contentItem: RowLayout {
            id: rowMetricsRow
            Rectangle { id: rowMetricsMark; implicitWidth: Kirigami.Units.smallSpacing; implicitHeight: Kirigami.Units.iconSizes.small }
            Kirigami.Icon { id: rowMetricsIcon; implicitWidth: Kirigami.Units.iconSizes.small; implicitHeight: implicitWidth }
            ColumnLayout {
                Layout.fillWidth: true
                Controls.Label { Layout.fillWidth: true; text: " "; textFormat: Text.PlainText }
            }
            Controls.Label { text: strings.bytes(0); textFormat: Text.PlainText }
        }
    }
    Controls.ScrollView {
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.minimumHeight: topPadding + bottomPadding + rowMetrics.implicitHeight
        // That row's width from its parts: under the Plasma style a binding on
        // the hidden row layout's own minimum width is never told it changed
        // (a host experiment), so the list kept its paddings' width,
        // and where no scroll bar came to read it again a row's size passed
        // the list's side (24 pt).
        Layout.minimumWidth: leftPadding + rightPadding + rowMetrics.leftPadding + rowMetrics.rightPadding
            + rowMetricsMark.implicitWidth + rowMetricsIcon.implicitWidth + pane.detailNeed + pane.sizeNeed
            + 3 * rowMetricsRow.spacing
        // A gathered row's six parts whole beside the scroll bar, whose width
        // counts whether or not it shows: it shows when a gather shortens the
        // list, which would move the chart.
        Layout.preferredWidth: Controls.ScrollBar.vertical.implicitWidth + rowMetrics.leftPadding + rowMetrics.rightPadding
            + rowMetricsMark.implicitWidth + rowMetricsIcon.implicitWidth + pane.fullRowNeed + pane.sizeNeed
            + 5 * rowMetricsRow.spacing
        // Rows fill the list's width: no horizontal scrolling. The style's
        // undrawn bar took the hover and press of the bottom row's lower
        // edge. The vertical bar, likewise over the rows' trailing
        // edge, shows only while they overflow, beside them.
        Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
        Controls.ScrollBar.vertical.policy: rows.contentHeight > rows.height ? Controls.ScrollBar.AsNeeded : Controls.ScrollBar.AlwaysOff
        leftPadding: mirrored ? effectiveScrollBarWidth : 0
        rightPadding: mirrored ? 0 : effectiveScrollBarWidth
        ListView {
            id: rows
            objectName: "resultRows"
            clip: true
            activeFocusOnTab: true
            Accessible.role: Accessible.List
            Accessible.name: strings.text(pane.typeMode ? "results.mode.file-type" : "results.mode")
            model: !pane.modelActive ? [] : pane.typeOverview ? (pane.snapshot.fileTypes || []) : pane.rankedRows
            currentIndex: -1
            keyNavigationEnabled: true
            property bool keyboardNavigation: false
            function restoreSelectionCursor() {
                if (!activeFocus || pane.typeOverview) return
                const selectedIndex = pane.rankedRows.findIndex(
                    item => item.id === pane.snapshot.selectedNode)
                if (selectedIndex >= 0) {
                    currentIndex = selectedIndex
                    positionViewAtIndex(currentIndex, ListView.Contain)
                }
            }
            onModelChanged: {
                // Replacing rows is presentation, not a new selection command.
                // Restore the cursor after ListView has applied the new order.
                keyboardNavigation = false
                Qt.callLater(restoreSelectionCursor)
                // A selected type stays selected while it is listed.
                if (pane.typeOverview && !(pane.snapshot.fileTypes || []).some(item => item.type === pane.selectedType))
                    pane.selectedType = ""
            }
            onHeightChanged: Qt.callLater(() => {
                // Gathering can shrink this viewport after the keyboard has
                // already positioned its destination. Keep the focused cursor
                // visible once the native layout has settled.
                if (activeFocus && visible && currentIndex >= 0)
                    positionViewAtIndex(currentIndex, ListView.Contain)
            })
            // Let the window's shared-history handler see Alt+Left/Right before
            // ListView consumes horizontal navigation keys.
            Keys.forwardTo: [pane.Window.window.contentItem]
            // Escape closes an open member page before any other Escape
            // meaning, the window's scan cancel included (D6).
            Keys.onShortcutOverride: event => {
                if (event.key === Qt.Key_Escape && pane.aggregateOpen) event.accepted = true
            }
            onActiveFocusChanged: {
                // Resume at linked chart selection without issuing new input.
                restoreSelectionCursor()
            }
            onCurrentIndexChanged: {
                const keyboard = keyboardNavigation
                keyboardNavigation = false
                // Keyboard movement selects a type as a click does (D12), and a
                // row without ever gathering, in Gather Items mode too (D15).
                if (keyboard && activeFocus && currentItem && pane.typeOverview) pane.selectedType = currentItem.modelData.type
                else if (keyboard && activeFocus && currentItem) session.select(currentItem.modelData.id)
            }
            Keys.onPressed: event => {
                if (event.key === Qt.Key_Escape && pane.aggregateOpen) {
                    session.aggregatePage(0, -1)
                    event.accepted = true
                    return
                }
                // With no scan to cancel, whose shortcut takes it.
                if (event.key === Qt.Key_Escape && !pane.typeOverview && pane.snapshot.selectedNode !== undefined
                    && pane.snapshot.selectedNode !== null) {
                    session.deselect()
                    event.accepted = true
                    return
                }
                // Let ListView decide which modified keys move its cursor.
                // Only key-caused changes select. Clear unused intent at a
                // list boundary.
                keyboardNavigation = [Qt.Key_Up, Qt.Key_Down, Qt.Key_Home, Qt.Key_End,
                        Qt.Key_PageUp, Qt.Key_PageDown].includes(event.key)
                if (keyboardNavigation) Qt.callLater(() => { rows.keyboardNavigation = false })
                if (currentItem && event.key === Qt.Key_Space && !(event.modifiers & (Qt.AltModifier | Qt.MetaModifier))) {
                    pane.keyClick(currentItem, event.modifiers)
                    event.accepted = true
                    return
                }
                const boundaryArrow = (event.key === Qt.Key_Up && currentIndex === 0)
                    || (event.key === Qt.Key_Down && currentIndex === count - 1)
                if (count && !(event.modifiers & (Qt.AltModifier | Qt.ControlModifier | Qt.MetaModifier))
                    && (boundaryArrow || [Qt.Key_Home, Qt.Key_End, Qt.Key_PageUp, Qt.Key_PageDown].includes(event.key))) {
                    const previousIndex = currentIndex
                    if (event.key === Qt.Key_Home || event.key === Qt.Key_End) {
                        currentIndex = event.key === Qt.Key_Home ? 0 : count - 1
                    } else if (!boundaryArrow) {
                        // Estimate a viewport from the current row. Keep one row of overlap
                        // between pages, including when the viewport resizes.
                        const rowHeight = currentItem ? currentItem.height + spacing : 1
                        const step = Math.max(1, Math.floor(height / Math.max(1, rowHeight)) - 1)
                        currentIndex = Math.max(0, Math.min(count - 1,
                            Math.max(0, currentIndex) + (event.key === Qt.Key_PageDown ? step : -step)))
                    }
                    positionViewAtIndex(currentIndex, ListView.Contain)
                    // Native focus can establish the first cursor before the
                    // shared selection exists. An unchanged boundary key still
                    // selects that row, without toggling Gather.
                    if (currentIndex === previousIndex && currentItem && pane.typeOverview)
                        pane.selectedType = currentItem.modelData.type
                    else if (currentIndex === previousIndex && currentItem && !pane.typeOverview
                        && pane.snapshot.selectedNode !== currentItem.modelData.id)
                        session.select(currentItem.modelData.id)
                    event.accepted = true
                }
                if (currentItem && !pane.typeOverview && (event.key === Qt.Key_Menu
                    || (event.key === Qt.Key_F10 && (event.modifiers & Qt.ShiftModifier)))) {
                    currentItem.openContextMenu()
                    event.accepted = true
                }
            }
            Keys.onReturnPressed: {
                if (currentItem) currentItem.activate()
            }
            Keys.onEnterPressed: {
                if (currentItem) currentItem.activate()
            }
            delegate: Controls.ItemDelegate {
                id: row
                objectName: "resultRow-" + index
                required property var modelData
                required property int index
                width: ListView.view.width
                readonly property string itemName: pane.nameText(modelData)
                readonly property string percentageText: pane.typeOverview
                    ? strings.format("file-type.percentage", [modelData.percentage]) : ""
                readonly property string kindText: !pane.typeOverview ? pane.kindText(modelData) : ""
                readonly property string detailText: !pane.typeOverview ? pane.detailText(modelData) : ""
                readonly property bool included: !pane.typeOverview && (pane.gathered.covered || []).includes(modelData.id)
                readonly property bool directlyGathered: !pane.typeOverview && (pane.gathered.items || []).some(item => item.id === modelData.id)
                // The room beside the name that the parts keeping their width
                // leave (colour mark, icon, percentage, size, the gaps between
                // the parts shown, the detail's widest word): the kind, then
                // the Gathered status, take it whole while it holds them, and
                // the name gives way first.
                readonly property real roomBesideName: {
                    const kept = [resultMark, resultIcon, resultPercentage, resultSize].filter(part => part.visible)
                    const shown = kept.length + 1 + [resultKind, resultGatherStatus].filter(part => part.visible).length
                    return availableWidth - kept.reduce((sum, part) => sum + Math.ceil(part.implicitWidth), 0)
                        - (shown - 1) * rowContent.spacing - (resultDetail.visible ? pane.detailNeed : 0)
                }
                function activate(doubleClick = false) {
                    if (pane.typeOverview) session.fileTypeGroup(modelData.type, 0)
                    else session.activate(modelData.id, doubleClick)
                }
                function openContextMenu(atPointer = false) {
                    if (pane.typeOverview) return
                    rows.forceActiveFocus()
                    rows.currentIndex = index
                    session.select(modelData.id)
                    rowMenu.node = modelData.id
                    rowMenu.keyboardInvocation = !atPointer
                    if (atPointer) rowMenu.popup()
                    else {
                        // Delegates are replaced when results refresh. Anchor
                        // the menu to the surviving view so an update cannot
                        // dismiss an in-progress keyboard action.
                        const position = row.mapToItem(rows, row.width / 2, row.height / 2)
                        rowMenu.popup(rows, position.x, position.y)
                    }
                }
                highlighted: pane.typeOverview ? pane.selectedType === modelData.type : pane.snapshot.selectedNode === modelData.id || included
                palette.highlight: included ? Kirigami.Theme.positiveBackgroundColor : Kirigami.Theme.highlightColor
                // The row of the hovered item, lighter than a selected one:
                // above the background, which some styles hide on a row not
                // highlighted, and below the content.
                Rectangle {
                    z: -0.5
                    anchors.fill: parent
                    visible: !pane.typeOverview && !row.highlighted && pane.hoveredNode === row.modelData.id
                    color: Kirigami.Theme.highlightColor
                    opacity: 0.25
                }
                text: itemName
                Accessible.onPressAction: {
                    if (modelData.aggregate || pane.typeOverview) {
                        rows.forceActiveFocus()
                        rows.currentIndex = index
                        row.activate()
                    } else row.clicked()
                }
                Accessible.role: Accessible.ListItem
                Accessible.selectable: true
                Accessible.selected: pane.typeOverview ? pane.selectedType === modelData.type : pane.snapshot.selectedNode === modelData.id
                Accessible.onSelectedChanged: session.announceSelection(row)
                Accessible.name: pane.typeOverview
                    ? strings.message({key: "file-type.row-accessible", arguments: {
                        type: itemName, percent: percentageText, size: strings.bytes(modelData.bytes)}})
                    : strings.join([itemName, strings.bytes(modelData.bytes)])
                Accessible.description: pane.typeOverview ? strings.text("graph.types.select")
                    : strings.join([detailText, modelData.relativeParentPath || "",
                        directlyGathered ? strings.text("gathered.remove")
                        : included ? strings.text("gathered.included") : modelData.aggregate
                            ? strings.text("aggregate.expand") : ""])
                onHoveredChanged: {
                    if (!pane.typeOverview && (hovered || pane.hoveredNode === modelData.id))
                        pane.nodeHovered(hovered ? modelData.id : 0)
                }
                Component.onDestruction: { if (pane.hoveredNode === modelData.id) pane.nodeHovered(0) }
                contentItem: RowLayout {
                    id: rowContent
                    Rectangle {
                        id: resultMark
                        objectName: "resultColor"
                        // A missing region has no color to promise. Actual-file
                        // pages use node IDs; type overview summaries do not.
                        visible: !pane.typeOverview && pane.chartColors[row.modelData.id] !== undefined
                        color: visible ? pane.chartColors[row.modelData.id] : "transparent"
                        implicitWidth: Kirigami.Units.smallSpacing
                        implicitHeight: Kirigami.Units.iconSizes.small
                        radius: 1
                        Accessible.ignored: true
                    }
                    Kirigami.Icon {
                        id: resultIcon
                        source: pane.typeOverview ? "view-filter" : row.modelData.aggregate ? "view-more-symbolic"
                            : row.modelData.kind === "directory" ? "folder" : "text-x-generic"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: implicitWidth
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        Layout.minimumWidth: resultDetail.visible ? pane.detailNeed : 0
                        Controls.Label {
                            objectName: "resultName"
                            Layout.fillWidth: true
                            text: row.itemName
                            textFormat: Text.PlainText
                            elide: Text.ElideMiddle
                        }
                        Controls.Label {
                            id: resultDetail
                            objectName: "resultDetail"
                            Layout.fillWidth: true
                            visible: !pane.typeOverview && (!!row.modelData.incomplete || !!row.modelData.aggregate)
                            text: row.detailText
                            textFormat: Text.PlainText
                            wrapMode: Text.Wrap
                        }
                    }
                    Controls.Label {
                        id: resultKind
                        objectName: "resultKind"
                        // Complete ordinary rows keep their original height so
                        // compact keyboard paging still shows several entries.
                        // Whole, in whole pixels, while the row has room for it.
                        Layout.fillWidth: true
                        Layout.preferredWidth: Math.ceil(implicitWidth)
                        Layout.maximumWidth: Layout.preferredWidth
                        Layout.minimumWidth: Math.max(0, Math.min(Layout.preferredWidth, row.roomBesideName))
                        visible: !pane.typeOverview && !row.modelData.incomplete && !row.modelData.aggregate
                        text: row.kindText
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                    }
                    Controls.Label {
                        id: resultGatherStatus
                        objectName: "resultGatherStatus"
                        // Gathering during keyboard paging must not grow the
                        // destination row after ListView has positioned it: one
                        // line, whole while the row has room for it after the kind.
                        Layout.fillWidth: true
                        Layout.preferredWidth: Math.ceil(implicitWidth)
                        Layout.maximumWidth: Layout.preferredWidth
                        Layout.minimumWidth: Math.max(0, Math.min(Layout.preferredWidth,
                            row.roomBesideName - (resultKind.visible ? resultKind.Layout.minimumWidth : 0)))
                        visible: !pane.typeOverview && (row.directlyGathered || row.included)
                        text: visible ? strings.text(row.directlyGathered ? "gathered.item" : "gathered.included") : ""
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                    }
                    Controls.Label {
                        id: resultPercentage
                        objectName: "fileTypePercentage"
                        visible: pane.typeOverview
                        textFormat: Text.PlainText
                        text: row.percentageText
                    }
                    Controls.Label {
                        id: resultSize
                        objectName: "resultSize"
                        // Whole: the name and detail give way (the list's need above).
                        Layout.minimumWidth: implicitWidth
                        text: strings.bytes(row.modelData.bytes)
                        // The exact bytes behind the rounded size.
                        Accessible.description: strings.format("size.bytes", [String(row.modelData.bytes)])
                    }
                }
                onClicked: {
                    rows.forceActiveFocus()
                    rows.currentIndex = index
                    // A click selects the type; a double-click or Enter opens its group page (D12).
                    // A click on the selected type keeps it; one on another
                    // selected row unselects it (Session::click).
                    if (pane.typeOverview) pane.selectedType = modelData.type
                    else session.click(modelData.id, !!pane.gathered.mode,
                        Application.styleHints.mouseDoubleClickInterval)
                }
                onDoubleClicked: activate(true)
                // The focused current row would take Space as a native button
                // click, which reads the pointer's Gather modifier.
                Keys.onPressed: event => {
                    if (event.key !== Qt.Key_Space || (event.modifiers & (Qt.AltModifier | Qt.MetaModifier))) return
                    pane.keyClick(row, event.modifiers)
                    event.accepted = true
                }
                TapHandler {
                    acceptedButtons: Qt.RightButton
                    onTapped: row.openContextMenu(true)
                }
                // Name and full path, or a type's description (D14).
                readonly property string typeDescription: pane.typeOverview
                    ? session.typeAppearance(modelData.type).description
                        || strings.text(modelData.type === "no type" ? "file-type.description-no-extension" : "file-type.description-file")
                    : ""
                PlainToolTip {
                    objectName: "resultToolTip-" + row.index
                    visible: row.hovered
                    text: pane.typeOverview
                        ? strings.message({key: "file-type.label-description", arguments: {type: row.itemName, description: row.typeDescription}})
                        : row.itemName + "\n" + (row.modelData.aggregate ? strings.text("workspace.detail-aggregate")
                            : session.itemPath(row.modelData.id) || row.modelData.relativeParentPath || "")
                }
            }
        }
    }
    RowLayout {
        Layout.fillWidth: true
        visible: pane.aggregateOpen || (pane.typeMode && !!pane.typePage.selectedType)
        readonly property var pageState: pane.aggregateOpen ? pane.aggregate : pane.typePage
        id: paging
        function restoreBoundaryFocus(button) {
            // Disabling a focused boundary button gives focus to its native
            // scope. Continue in the results only if focus is still there;
            // a newer explicit control/row/chart choice takes precedence.
            Qt.callLater(() => {
                if (button.enabled || !rows.visible) return
                const focused = pane.Window.window.activeFocusItem
                for (let ancestor = button.parent; ancestor; ancestor = ancestor.parent) {
                    if (ancestor === focused) {
                        pane.focusResults()
                        return
                    }
                }
            })
        }
        Controls.ToolButton {
            id: previousPageButton
            objectName: "previousPage"
            onActiveFocusChanged: if (!activeFocus) paging.restoreBoundaryFocus(previousPageButton)
            icon.name: "go-previous"
            text: strings.text("graph.page.previous")
            display: Controls.AbstractButton.IconOnly
            enabled: paging.pageState.page > 0
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: text
            onClicked: pane.aggregateOpen ? session.aggregatePage(pane.aggregate.id, pane.aggregate.page - 1)
                : session.fileTypeGroup(pane.typePage.selectedType, pane.typePage.page - 1)
        }
        Controls.Label {
            objectName: "pageSummary"
            Layout.fillWidth: true
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            text: strings.message({key: pane.aggregateOpen ? "aggregate.page" : "graph.page",
                arguments: {type: pane.typeName(pane.typePage.selectedType),
                    page: String((paging.pageState.page || 0) + 1), pages: String(paging.pageState.pages || 1)}})
        }
        Controls.ToolButton {
            id: nextPageButton
            objectName: "nextPage"
            onActiveFocusChanged: if (!activeFocus) paging.restoreBoundaryFocus(nextPageButton)
            icon.name: "go-next"
            text: strings.text("graph.page.next")
            display: Controls.AbstractButton.IconOnly
            enabled: paging.pageState.page + 1 < paging.pageState.pages
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: text
            onClicked: pane.aggregateOpen ? session.aggregatePage(pane.aggregate.id, pane.aggregate.page + 1)
                : session.fileTypeGroup(pane.typePage.selectedType, pane.typePage.page + 1)
        }
    }
}
