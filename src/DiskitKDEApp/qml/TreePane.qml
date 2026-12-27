import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: pane
    // The workspace owns enable/disable; mounting a pane only materializes its
    // current rows. Compact tabs must keep this pane mounted to retain pages.
    Component.onCompleted: session.treeRows.active = true
    Component.onDestruction: session.treeRows.active = false
    property bool detailsActive: true
    signal detailInteraction()
    property var hoveredRow: null
    Timer {
        id: hoverDismiss
        interval: 180
        onTriggered: if (pane.hoveredRow && !pane.hoveredRow.hovered && !pane.hoveredRow.tooltipHovered) pane.hoveredRow = null
    }
    property string clickedRow: "" // The row the last click landed on, by identity.
    // Only the hovered row shows its details, never focus or the keyboard
    // selection.
    readonly property var detailRow: visible && !itemMenu.visible ? hoveredRow : null
    readonly property var detailNode: detailRow && !detailRow.entry.pager && !detailRow.entry.placeholder ? detailRow.entry.id : null
    readonly property var workspace: session.treeWorkspace.state
    readonly property var actionState: session.treeItemActions
    readonly property bool actionsReady: actionState.node !== undefined && actionState.node === workspace.selected
    readonly property int actionFlags: actionsReady ? actionState.flags : 0
    readonly property real metricWidth: fontMetrics.averageCharacterWidth * 15
    readonly property real percentWidth: fontMetrics.averageCharacterWidth * 13
    FontMetrics { id: fontMetrics; font: headerName.font }
    function focusTree() { rows.forceActiveFocus(); restoreCursor() }
    function restoreCursor() {
        const selected = session.treeRows.selectedRow
        if (selected >= 0) {
            rows.currentIndex = selected
            Qt.callLater(pane.revealCursor)
        } else if (rows.currentIndex >= rows.count) rows.currentIndex = rows.count - 1
    }
    function revealCursor() {
        if (rows.currentIndex >= 0) rows.positionViewAtIndex(rows.currentIndex, ListView.Contain)
    }
    function sort(field) {
        session.treeSort(field, workspace.sort === field ? !workspace.ascending : field === "name")
    }
    // The active header's direction for assistive technology; its arrow
    // icon alone is not exposed.
    function sortDirection(field) {
        return workspace.sort === field ? strings.text(workspace.ascending ? "sort.ascending" : "sort.descending") : ""
    }
    // Space acts as a click on the current row, a Gather click in Gather Items
    // mode or with Ctrl; Shift does not gather; a pager row loads (D15).
    function keyClick(row, modifiers) {
        rows.currentIndex = row.index
        if (row.entry.pager) row.activate()
        else if (!row.entry.placeholder && row.entry.id !== undefined)
            session.click(row.entry.id, !!session.snapshot.gathered.mode || !!(modifiers & Qt.ControlModifier),
                Application.styleHints.mouseDoubleClickInterval, false)
    }
    function showActions(node, anchor, x, y, atPointer) {
        itemMenu.node = node
        itemMenu.generation = pane.workspace.generation
        itemMenu.keyboardInvocation = !atPointer
        if (atPointer) itemMenu.popup()
        else itemMenu.popup(anchor, x, y)
    }
    Connections {
        target: session.treeRows
        // Keep the native cursor synchronous with accepted shared selection.
        // Deferring it lets the next key act on an older row; only scrolling
        // needs to wait for ListView to finish materializing delegates.
        function onPresentationChanged() { pane.restoreCursor() }
    }
    Connections {
        target: session.treeWorkspace
        function onStateChanged() {
            if (itemMenu.visible && (pane.workspace.generation !== itemMenu.generation
                || pane.workspace.selected !== itemMenu.node)) itemMenu.close()
        }
    }
    Controls.Menu {
        id: itemMenu
        objectName: "treeContextMenu"
        // The Plasma style's Menu list takes Up and Down itself once an action
        // has focus, moving neither the highlight nor focus; the Menu's own
        // navigation moves both and passes separators.
        Component.onCompleted: contentItem.keyNavigationEnabled = false
        // Close at once: the Plasma style fades a closed menu out, and it took
        // the presses within it until it was gone (a right-click there was
        // lost, a click chose the dismissed menu's item).
        exit: null
        property var node: null
        property var generation: null
        property bool keyboardInvocation: false
        function focusFirst() {
            if (!visible || !keyboardInvocation || currentIndex >= 0) return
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
        onOpened: focusFirst()
        onClosed: {
            const window = pane.Window.window
            if (window && window.activeFocusItem === window.contentItem && rows.visible)
                rows.forceActiveFocus(Qt.PopupFocusReason)
        }
        Connections {
            target: session
            function onTreeItemActionsChanged() { Qt.callLater(itemMenu.focusFirst) }
        }
        // The item menu (D4): Open View Here, the double-click action, then
        // Open and Reveal, a separator and the Gather entry.
        Controls.MenuItem {
            objectName: "treeOpenViewAction"
            text: strings.text("navigation.open-view")
            enabled: pane.actionsReady && pane.actionState.node === itemMenu.node && !!pane.actionState.openView
            onTriggered: session.openView(itemMenu.node)
        }
        Controls.MenuItem {
            objectName: "treeOpenAction"
            text: strings.text("open.label")
            enabled: pane.actionsReady && pane.actionState.node === itemMenu.node && !!(pane.actionFlags & 1)
            onTriggered: session.inspect(itemMenu.node, false)
        }
        Controls.MenuItem {
            objectName: "treeRevealAction"
            text: strings.text("reveal.label")
            enabled: pane.actionsReady && pane.actionState.node === itemMenu.node && !!(pane.actionFlags & 1)
            onTriggered: session.inspect(itemMenu.node, true)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            objectName: "treeGatherAction"
            text: strings.text(pane.actionFlags & 4 ? "gathered.remove" : pane.actionFlags & 8 ? "gathered.included" : "gathered.add")
            enabled: pane.actionsReady && pane.actionState.node === itemMenu.node && !!(pane.actionFlags & 2)
            onTriggered: session.gatherToggle(itemMenu.node)
        }
    }
    RowLayout {
        id: treeHeader
        Layout.fillWidth: true
        Controls.ToolButton {
            id: headerName
            objectName: "treeSortName"
            Layout.fillWidth: true
            Layout.minimumWidth: implicitWidth
            text: strings.text("tree.name")
            icon.name: pane.workspace.sort === "name" ? (pane.workspace.ascending ? "arrow-up" : "arrow-down") : ""
            Accessible.description: pane.sortDirection("name")
            onClicked: pane.sort("name")
        }
        Controls.ToolButton {
            objectName: "treeSortPercent"
            Layout.preferredWidth: pane.percentWidth
            text: strings.text("tree.percent-parent")
            icon.name: pane.workspace.sort === "percentOfParent" ? (pane.workspace.ascending ? "arrow-up" : "arrow-down") : ""
            Accessible.description: pane.sortDirection("percentOfParent")
            onClicked: pane.sort("percentOfParent")
        }
        Controls.ToolButton {
            objectName: "treeSortSize"
            Layout.preferredWidth: pane.metricWidth
            text: strings.text(session.snapshot.metric === "reported" ? "metric.reported" : "metric.allocated")
            icon.name: pane.workspace.sort === "size" ? (pane.workspace.ascending ? "arrow-up" : "arrow-down") : ""
            Accessible.description: pane.sortDirection("size")
            onClicked: pane.sort("size")
        }
    }
    Controls.ScrollView {
        id: treeScroll
        Layout.fillWidth: true
        Layout.fillHeight: true
        // One row, at a row's own height (the delegate's below, with its
        // 2 px paddings): the window's need for the tree (Main.qml).
        Layout.minimumHeight: topPadding + bottomPadding
            + Math.max(fontMetrics.height, Kirigami.Units.iconSizes.small) + 4
        // Rows fill the list's width and elide: no horizontal scrolling. The
        // Fusion style shows both bars at any content size, undrawn, over the
        // list's edges, where they took the hover and presses of the bottom
        // row's lower edge and of the rows' trailing
        // edge. The vertical bar shows only while the rows overflow, beside
        // them, as org.kde.desktop places it.
        Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
        Controls.ScrollBar.vertical.policy: rows.contentHeight > rows.height ? Controls.ScrollBar.AsNeeded : Controls.ScrollBar.AlwaysOff
        leftPadding: mirrored ? effectiveScrollBarWidth : 0
        rightPadding: mirrored ? 0 : effectiveScrollBarWidth
        ListView {
            id: rows
            objectName: "treeRows"
            clip: true
            activeFocusOnTab: true
            model: session.treeRows
            reuseItems: true
            currentIndex: -1
            keyNavigationEnabled: false
            Accessible.role: Accessible.Tree
            Accessible.name: strings.text("tree.title")
            onActiveFocusChanged: if (activeFocus) pane.restoreCursor()
            // Escape hides a shown callout before the window's scan cancel,
            // until the pointer shows it again (D11).
            readonly property bool calloutShown: pane.detailsActive && pane.detailNode !== null
                && session.itemDetails.node === pane.detailNode
            Keys.onShortcutOverride: event => {
                if (event.key === Qt.Key_Escape && calloutShown) event.accepted = true
            }
            Keys.onPressed: event => {
                if (event.key === Qt.Key_Escape && calloutShown) {
                    pane.hoveredRow = null
                    event.accepted = true
                    return
                }
                // With no scan to cancel, whose shortcut takes it.
                if (event.key === Qt.Key_Escape && session.snapshot.selectedNode !== undefined
                    && session.snapshot.selectedNode !== null) {
                    session.deselect()
                    event.accepted = true
                    return
                }
                if (currentItem && (event.key === Qt.Key_Menu
                    || (event.key === Qt.Key_F10 && (event.modifiers & Qt.ShiftModifier)))) {
                    currentItem.openContextMenu(false)
                    event.accepted = true
                    return
                }
                if (currentItem && event.key === Qt.Key_Space && !(event.modifiers & (Qt.AltModifier | Qt.MetaModifier))) {
                    pane.keyClick(currentItem, event.modifiers)
                    event.accepted = true
                    return
                }
                if (event.modifiers & (Qt.AltModifier | Qt.ControlModifier | Qt.MetaModifier)) return
                let target = currentIndex
                if (event.key === Qt.Key_Up) target = Math.max(0, currentIndex - 1)
                else if (event.key === Qt.Key_Down) target = Math.min(count - 1, currentIndex + 1)
                else if (event.key === Qt.Key_Home) target = 0
                else if (event.key === Qt.Key_End) target = count - 1
                else if (event.key === Qt.Key_PageUp || event.key === Qt.Key_PageDown) {
                    const step = Math.max(1, Math.floor(height / Math.max(1, currentItem ? currentItem.height : 1)) - 1)
                    target = Math.max(0, Math.min(count - 1, currentIndex + (event.key === Qt.Key_PageDown ? step : -step)))
                } else {
                    const item = session.treeRows.row(currentIndex)
                    const expandKey = LayoutMirroring.enabled ? Qt.Key_Left : Qt.Key_Right
                    const collapseKey = LayoutMirroring.enabled ? Qt.Key_Right : Qt.Key_Left
                    if (!item.pager && event.key === expandKey && item.hasChildren) {
                        if (!item.expanded) session.treeExpand(item.id, true)
                        else target = Math.min(count - 1, currentIndex + 1)
                    } else if (!item.pager && event.key === collapseKey) {
                        if (item.expanded) session.treeExpand(item.id, false)
                        else for (let i = currentIndex - 1; i >= 0; --i) {
                            const parent = session.treeRows.row(i)
                            if (!parent.pager && parent.depth < item.depth) { target = i; break }
                        }
                    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                        if (currentItem) currentItem.activate()
                    } else return
                }
                if (target >= 0 && target < count && target !== currentIndex) {
                    currentIndex = target
                    const item = session.treeRows.row(target)
                    if (!item.pager) session.treeSelect(item.id)
                    positionViewAtIndex(target, ListView.Contain)
                } else if (target >= 0 && target < count && [Qt.Key_Up, Qt.Key_Down, Qt.Key_Home, Qt.Key_End,
                        Qt.Key_PageUp, Qt.Key_PageDown].includes(event.key)) {
                    // A movement key also shows a row that is already current but
                    // scrolled away, as when a page loads above the current pager row.
                    positionViewAtIndex(target, ListView.Contain)
                }
                event.accepted = true
            }
            delegate: Controls.ItemDelegate {
                id: row
                required property var entry
                required property int index
                objectName: entry.pager ? "treePage-" + entry.id : "treeRow-" + entry.id
                width: ListView.view.width
                // Uniform tree rows must not depend on ListView.count while
                // the native model is inserting/recycling its last delegate.
                topPadding: 2
                bottomPadding: 2
                // Avoid a desktop-style implicitHeight/content-layout cycle
                // when a recycled row gains a second disclosure line.
                implicitHeight: Math.max(fontMetrics.height * (entry.outsidePage ? 2 : 1)
                    + (entry.outsidePage ? Kirigami.Units.smallSpacing : 0),
                    Kirigami.Units.iconSizes.small, entry.pager ? Kirigami.Units.gridUnit * 2 : 0)
                    + topPadding + bottomPadding
                highlighted: !!entry.selected
                // Leaving keeps a shown callout for the dismissal delay, so the
                // pointer can reach it; details not yet shown are dropped at
                // once, never shown after the pointer left the row.
                onHoveredChanged: {
                    if (hovered) { hoverDismiss.stop(); pane.hoveredRow = row; pane.detailInteraction() }
                    else if (pane.hoveredRow === row) { if (rowTip.visible) hoverDismiss.restart(); else pane.hoveredRow = null }
                }
                ListView.onPooled: if (pane.hoveredRow === row) pane.hoveredRow = null
                Component.onDestruction: if (pane.hoveredRow === row) pane.hoveredRow = null
                readonly property bool tooltipHovered: rowTip.hovered
                readonly property string fullDetails: session.itemDetails.node === entry.id
                    ? strings.retainedDetails(session.itemDetails, session.snapshot.metric || "allocated") : ""
                readonly property string itemName: entry.placeholder ? strings.text("tree.current-folder") : entry.name || ""
                readonly property string percentage: entry.fractionOfParent === undefined
                    ? strings.text("tree.unavailable") : strings.format("file-type.percentage", [entry.fractionOfParent * 100])
                readonly property string sizeText: entry.aggregateBytes === undefined
                    ? strings.text("tree.unavailable") : strings.bytes(entry.aggregateBytes)
                function select() {
                    rows.forceActiveFocus()
                    rows.currentIndex = index
                    if (!entry.pager) session.treeSelect(entry.id)
                }
                // A folder row opens; a file row opens its parent, file selected.
                function activate(doubleClick = false) {
                    if (entry.pager) session.treeRows.page(entry.id, !!entry.hasNext && !entry.failed)
                    else session.activate(entry.id, doubleClick)
                }
                // A click on a pager button is a click on its row, so a
                // double-click's second press, on a row the new page put
                // there, opens nothing (D13).
                function clickPage(next) {
                    pane.clickedRow = objectName
                    session.treeRows.page(entry.id, next)
                }
                function openContextMenu(atPointer) {
                    if (entry.pager || entry.placeholder) return
                    select()
                    const position = row.mapToItem(rows, row.width / 2, row.height)
                    pane.showActions(entry.id, rows, position.x, position.y, atPointer)
                }
                Accessible.role: entry.pager ? Accessible.ListItem : Accessible.TreeItem
                Accessible.selectable: !entry.pager
                Accessible.selected: !!entry.selected
                Accessible.name: entry.pager ? strings.text("tree.next-page") : strings.join([itemName, percentage, sizeText])
                Accessible.description: strings.join([fullDetails, entry.outsidePage ? strings.text("tree.outside-page") : "",
                    entry.hasChildren ? strings.text(entry.expanded ? "tree.collapse" : "tree.expand") : "",
                    entry.completeness && entry.completeness !== "complete" ? strings.text("tree.incomplete") : ""])
                Accessible.onPressAction: entry.pager ? activate() : select()
                onClicked: {
                    pane.clickedRow = objectName
                    rows.forceActiveFocus()
                    // A click anywhere on a pager row loads its page (D13).
                    if (entry.pager) { activate(); return }
                    rows.currentIndex = index
                    session.click(entry.id, !!session.snapshot.gathered.mode, Application.styleHints.mouseDoubleClickInterval,
                        true, false, true)
                }
                // A pager double-click loads one page: its second press, on the
                // row the new page put there, neither loads nor opens (D13).
                onDoubleClicked: if (!entry.pager && pane.clickedRow === objectName) activate(true)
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
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Item { Layout.preferredWidth: Math.min(row.entry.depth || 0, 8) * Kirigami.Units.gridUnit }
                    Controls.ToolButton {
                        id: disclosure
                        implicitWidth: Math.max(fontMetrics.height, Kirigami.Units.iconSizes.small)
                        implicitHeight: implicitWidth
                        padding: 0
                        icon.width: Kirigami.Units.iconSizes.small
                        icon.height: Kirigami.Units.iconSizes.small
                        objectName: "treeDisclosure-" + row.entry.id
                        visible: !row.entry.pager
                        enabled: !!row.entry.hasChildren
                        icon.name: row.entry.expanded ? "arrow-down" : (LayoutMirroring.enabled ? "arrow-left" : "arrow-right")
                        text: strings.text(row.entry.expanded ? "tree.collapse" : "tree.expand")
                        display: Controls.AbstractButton.IconOnly
                        focusPolicy: Qt.NoFocus
                        opacity: enabled ? 1 : 0
                        onClicked: {
                            rows.forceActiveFocus()
                            rows.currentIndex = row.index
                            session.treeExpand(row.entry.id, !row.entry.expanded)
                        }
                    }
                    Kirigami.Icon {
                        visible: !row.entry.pager
                        source: row.entry.kind === "directory" || row.entry.kind === "package" ? "folder" : "text-x-generic"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: implicitWidth
                        Accessible.ignored: true
                    }
                    ColumnLayout {
                        visible: !row.entry.pager
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        Controls.Label {
                            Layout.fillWidth: true
                            text: row.itemName
                            textFormat: Text.PlainText
                            elide: Text.ElideMiddle
                        }
                        Controls.Label {
                            visible: !!row.entry.outsidePage
                            Layout.fillWidth: true
                            text: strings.text("tree.outside-page")
                            textFormat: Text.PlainText
                            elide: Text.ElideRight
                        }
                    }
                    Item {
                        visible: !row.entry.pager
                        Layout.preferredWidth: pane.percentWidth
                        implicitHeight: percentText.implicitHeight
                        Rectangle {
                            anchors.verticalCenter: parent.verticalCenter
                            width: parent.width * Math.max(0, Math.min(1, row.entry.fractionOfParent || 0))
                            height: parent.height
                            color: Kirigami.Theme.highlightColor
                            opacity: 0.18
                            Accessible.ignored: true
                        }
                        Controls.Label { id: percentText; anchors.fill: parent; text: row.percentage; textFormat: Text.PlainText }
                    }
                    Controls.Label {
                        visible: !row.entry.pager
                        Layout.preferredWidth: pane.metricWidth
                        text: row.sizeText
                        textFormat: Text.PlainText
                    }
                    Controls.Label {
                        visible: !!row.entry.loading || !!row.entry.failed
                        Layout.fillWidth: true
                        Layout.minimumWidth: 0
                        text: row.entry.failed ? strings.message(row.entry.errorMessage) : strings.text("tree.loading")
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                    }
                    Controls.Button {
                        id: firstPage
                        objectName: "treeFirstPage-" + row.entry.id
                        visible: !!row.entry.pager && (!!row.entry.later || !!row.entry.failed)
                        enabled: !row.entry.loading
                        text: strings.text(row.entry.failed ? "tree.retry" : "tree.first-page")
                        onClicked: row.clickPage(false)
                        // Handled, a double-click's second press is no click
                        // (Qt's AbstractButton), so it loads no other page (D13).
                        onDoubleClicked: pane.clickedRow = row.objectName
                    }
                    Controls.Button {
                        objectName: "treeNextPage-" + row.entry.id
                        visible: !!row.entry.pager && !!row.entry.hasNext && !row.entry.failed
                        enabled: !row.entry.loading
                        text: strings.text("tree.next-page")
                        onClicked: row.clickPage(true)
                        onDoubleClicked: pane.clickedRow = row.objectName
                    }
                }
                WorkspaceToolTip {
                    id: rowTip
                    readonly property var host: row.Window.window
                    readonly property point origin: anchorOrigin
                    readonly property real above: origin.y - 8 - margins
                    readonly property real below: host ? host.height - origin.y - row.height - 8 - margins : 0
                    maximumHeight: Math.max(above, below)
                    x: host ? Math.max(margins - origin.x, Math.min((row.width - width) / 2,
                        host.width - origin.x - width - margins)) : 0
                    y: above >= below ? -height - 8 : row.height + 8
                    onHoveredChanged: {
                        if (hovered) hoverDismiss.stop()
                        else if (pane.hoveredRow === row) hoverDismiss.restart()
                    }
                    objectName: "treeToolTip-" + row.entry.id
                    visible: pane.detailsActive && pane.detailRow === row && row.fullDetails.length > 0
                    text: row.fullDetails
                    timeout: -1
                }
            }
        }
    }
    // A failed selection reveal keeps the previous path and shows its error
    // with Retry, like a child page's pager row.
    RowLayout {
        id: revealFailure
        objectName: "treeRevealFailure"
        Layout.fillWidth: true
        visible: Object.keys(session.treeRows.revealError).length > 0
        Controls.Label {
            objectName: "treeRevealError"
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            text: strings.message(session.treeRows.revealError)
            textFormat: Text.PlainText
            elide: Text.ElideRight
        }
        Controls.Button {
            objectName: "treeRevealRetry"
            text: strings.text("tree.retry")
            onClicked: session.treeRows.retryReveal()
        }
    }
}
