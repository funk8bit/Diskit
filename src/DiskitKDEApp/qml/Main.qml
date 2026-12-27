import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Dialogs
import org.kde.kirigami as Kirigami
import Diskit.Native 1.0

Kirigami.ApplicationWindow {
    id: window
    // The window's size comes from its layout (M12): each region
    // states what its content needs, and the minimum is what the page shows
    // now in its smallest presentation, with the page's own header and
    // padding. Content that shows with a state counts while it shows, and the
    // window grows to it. It opens at what the results view needs with nothing
    // in a compact form: Results and Gathered stacked, the Treemap's tree and
    // types side by side.
    readonly property real pageChromeWidth: mainPage.leftPadding + mainPage.rightPadding
    readonly property real pageChromeHeight: mainPage.topPadding + mainPage.bottomPadding
        + (mainPage.globalToolBarItem ? mainPage.globalToolBarItem.implicitHeight : 0)
    // The page header's own minimum: its title, which elides, and the actions
    // kept visible, icon only, from the row of Kirigami's header that holds
    // its action toolbar (the item with that toolbar's own width properties).
    readonly property Item headerToolBar: {
        const find = item => {
            for (const child of item ? Array.from(item.children) : []) {
                if (child.maximumContentWidth !== undefined && child.visibleWidth !== undefined) return child
                const found = find(child)
                if (found) return found
            }
            return null
        }
        return find(mainPage.globalToolBarItem)
    }
    // Kirigami's toolbar states only its overflow button as its minimum, so
    // the title kept its whole width and the kept actions went to the
    // overflow menu. Its need is each shown action kept visible as an
    // icon-only button, and the overflow button, which the toolbar reserves
    // whenever an action would not fit; the title elides. Taken from the
    // buttons' own size, not the toolbar's minimum, which follows whether
    // the overflow button shows and so changed with the width given here.
    readonly property real headerToolBarNeed: {
        if (!headerToolBar) return 0
        let kept = 0
        for (const action of mainPage.actions)
            if (action.visible && (action.displayHint & Kirigami.DisplayHint.KeepVisible)) ++kept
        const spacing = headerToolBar.contentItem.spacing
        return kept * (toolbarIconMetrics.implicitWidth + spacing)
            + (headerOverflowButton || toolbarIconMetrics).implicitWidth + spacing
    }
    // The toolbar's overflow button: the child of its layout that acts for
    // none of the page's actions. It grows with the desktop's toolbar font
    // while icon-only buttons keep their icon's size; counted as one of
    // those, the header's last kept action went to the overflow menu at a
    // 24 pt toolbar font.
    readonly property Item headerOverflowButton: headerToolBar ? Array.from(headerToolBar.contentItem.children)
        .find(child => !!child.action && !Array.from(mainPage.actions).includes(child.action)) || null : null
    Binding { target: window.headerToolBar; property: "Layout.minimumWidth"; value: window.headerToolBarNeed; when: !!window.headerToolBar }
    // An icon-only toolbar button, never shown: the size of each kept action's.
    Controls.ToolButton { id: toolbarIconMetrics; visible: false; Accessible.ignored: true; display: Controls.AbstractButton.IconOnly; icon.name: "go-up" }
    // The title's loader in that row, the one with the page's title delegate
    // (the navigation buttons beside it are a loader too, and took this
    // minimum). Kirigami states no minimum for the title, and given
    // no width it painted the whole title over the actions: its need is an
    // ellipsis in the title's font, to which it elides.
    readonly property Item headerTitle: headerToolBar ? Array.from(headerToolBar.parent.children)
        .find(child => child.sourceComponent === mainPage.titleDelegate) || null : null
    Kirigami.Heading { id: headerTitleMetrics; visible: false; Accessible.ignored: true }
    FontMetrics { id: headerTitleFont; font: headerTitleMetrics.font }
    // advanceWidth() does not notify: the font is read so the need follows it.
    Binding {
        target: window.headerTitle
        property: "Layout.minimumWidth"
        value: {
            void headerTitleFont.font
            return Math.ceil(headerTitleFont.advanceWidth("\u2026"))
        }
        when: !!window.headerTitle
    }
    // Kirigami's page header keeps Breeze's toolbar height whatever the font,
    // and a larger title crossed its lower edge (24 pt): its height
    // is the larger of that and the title's need inside the header's padding.
    // Nothing is restored on a header the page lets go: the restored height
    // ran that header's own height handler, which reads the page's header,
    // then null (a TypeError at 24 pt).
    Binding {
        target: mainPage.globalToolBarItem
        property: "implicitHeight"
        value: Math.max(mainPage.globalToolBarItem.preferredHeight, Math.ceil(window.headerTitle.implicitHeight
            + mainPage.globalToolBarItem.topPadding + mainPage.globalToolBarItem.bottomPadding))
        when: !!window.headerTitle
        restoreMode: Binding.RestoreNone
    }
    readonly property real headerPadding: headerToolBar
        ? mainPage.globalToolBarItem.leftPadding + mainPage.globalToolBarItem.rightPadding : 0
    readonly property real headerMinimumWidth: headerToolBar ? headerPadding + headerToolBar.parent.Layout.minimumWidth : 0
    // The layout's needs as its items state them now. The window takes them
    // after each layout pass, once the frame's polish has settled every
    // layout: in between, an item whose width just changed and whose text
    // wraps states its need for its old width (none at all before its first
    // pass), and the window would grow to that and keep the size.
    readonly property real layoutMinimumWidth: Math.ceil(Math.max(headerMinimumWidth, pageChromeWidth + pageColumn.Layout.minimumWidth))
    readonly property real layoutMinimumHeight: Math.ceil(pageChromeHeight + pageColumn.Layout.minimumHeight)
    onLayoutMinimumWidthChanged: update()
    onLayoutMinimumHeightChanged: update()
    // With nothing compact: the header's title whole and its actions with
    // their labels (the toolbar's content width in place of its need), the
    // results view's chart area at its preferred width, and the page that
    // shows at its preferred height for that width; no larger than the
    // screen's room (an elided or wrapping text's whole width can pass it),
    // never below the minimum.
    readonly property real defaultWidth: Math.max(minimumWidth, Math.min(Screen.desktopAvailableWidth || Infinity,
        Math.max(headerToolBar ? Math.ceil(headerPadding + headerToolBar.parent.implicitWidth - headerToolBarNeed
            + headerToolBar.maximumContentWidth) : 0, Math.ceil(pageChromeWidth + chartArea.Layout.preferredWidth))))
    readonly property real defaultHeight: Math.max(minimumHeight, Math.min(Screen.desktopAvailableHeight || Infinity,
        Math.ceil(pageChromeHeight + pageColumn.implicitHeight)))
    // The window opens at its default, unless a size was asked for on Qt's
    // command line (-qwindowgeometry), which Qt applies just after the window
    // shows; then the window keeps its size and grows only to its minimum.
    // The width first, after the first layout pass with the page's header;
    // the height after the next, as rows that wrap follow the width.
    property size shownSize
    onVisibleChanged: if (visible && !shownSize.width) shownSize = Qt.size(width, height)
    property int defaultSizeStep: 0
    onAfterAnimating: {
        // Read before the minimum changes, which resizes the window at once.
        const growing = visibility === Window.Windowed && minimumSizeReady && height < layoutMinimumHeight
        if (minimumWidth !== layoutMinimumWidth) minimumWidth = layoutMinimumWidth
        if (minimumHeight !== layoutMinimumHeight) minimumHeight = layoutMinimumHeight
        // A compositor's configure sent before the window grew can set it
        // back below its minimum: ask again, in a window the
        // compositor does not size itself.
        // simplified: three requests for each minimum, so a compositor or a
        // caller that keeps a smaller size wins after that, rather than the
        // two trading sizes every frame.
        if (visibility === Window.Windowed && minimumSizeReady && minimumRequests < 3
                && (width < minimumWidth || height < minimumHeight)) {
            ++minimumRequests
            if (width < minimumWidth) width = minimumWidth
            if (height < minimumHeight) height = minimumHeight
        }
        // Whether Results and Gathered share a tab, from this frame's layout
        // at a height the window keeps: taken at once, a gather that raised
        // the minimum hid Results in a tab for the frames before the window
        // grew to it, and focus left Results.
        if (!growing || minimumRequests >= 3) sidebar.tabbed = sidebar.height < sidebar.stackedNeed
        if (defaultSizeStep >= 2 || !mainPage.globalToolBarItem) return
        if (defaultSizeStep++ === 0) width = defaultWidth
        else height = defaultHeight
        update()
    }
    property bool minimumSizeReady: false
    Component.onCompleted: {
        // Attached ToolTip properties show this engine's one shared tooltip;
        // it closes at once, as PlainToolTip does.
        Controls.ToolTip.toolTip.exit = null
        if (shownSize.width && (width !== shownSize.width || height !== shownSize.height)) defaultSizeStep = 2
        minimumSizeReady = true
        session.enableTreeWorkspace(chartMode.currentIndex === 1)
        if (session.overview) overviewPage.focusChooser()
    }
    property int minimumRequests: 0
    onMinimumWidthChanged: { minimumRequests = 0; if (minimumSizeReady && width < minimumWidth) width = minimumWidth }
    onMinimumHeightChanged: { minimumRequests = 0; if (minimumSizeReady && height < minimumHeight) height = minimumHeight }
    visible: true
    title: Application.displayName
    // Native toolbar buttons lose focus to an ancestor scope when navigation
    // or scan transitions make them unavailable. Recover only focus still in
    // that abandoned scope after the update; newer explicit choices win.
    property var previousFocusItem: null
    onActiveChanged: { if (chooser.acceptedScan) Qt.callLater(chooser.restoreReturnFocus) }
    onActiveFocusItemChanged: {
        if (chooser.acceptedScan) Qt.callLater(chooser.restoreReturnFocus)
        // Focus can come back to a toolbar button hidden while the window was
        // inactive, such as behind the folder chooser. The restore
        // acts only on a hidden item; one hidden later reports it.
        if (activeFocusItem && !activeFocusItem.visible) Qt.callLater(window.restoreToolbarFocus)
        const previous = previousFocusItem
        previousFocusItem = activeFocusItem
        if (!previous || !previous.action) return
        const navigation = previous.action === backAction || previous.action === forwardAction
            || previous.action === parentAction
        const lifecycle = previous.action === volumesAction || previous.action === rescanAction
            || previous.action === cancelAction
        if (!navigation && !lifecycle) return
        // A fast rescan may re-enable its button before the deferred callback.
        // Remember that focus was lost while it was unavailable.
        if (lifecycle && previous.enabled && previous.visible) return
        Qt.callLater(() => {
            if (!previous || (navigation && (previous.enabled || !chart.visible))) return
            for (let item = previous; item; item = item.parent) {
                if (item === window.activeFocusItem) {
                    if (navigation) chart.forceActiveFocus(Qt.TabFocusReason)
                    else if (session.overview) overviewPage.focusChooser()
                    else if (emptyResults.visible) emptyResults.focusChooser()
                    else if (groupingControl.visible) groupingControl.forceActiveFocus(Qt.TabFocusReason)
                    return
                }
            }
        })
    }
    readonly property var state: session.snapshot
    onStateChanged: {
        // Session replacement first publishes an empty snapshot. IDs belong
        // to that session and may identify different files in the next scan.
        if (!state.state && itemMenu) {
            itemMenu.node = 0
            itemMenu.close()
        }
    }
    readonly property bool inlineScanStatus: state.state === "stale"
        || (state.statusMessage || {}).key === "status.access-limited"
    readonly property string metricHelp: state.metric === "reported" ? strings.text("metric.reported.help") : ""
    readonly property bool successfulEmpty: !session.overview && !!state.successfulEmpty
    readonly property var capabilities: state.capabilities || ({})
    readonly property var gathered: state.gathered || ({})
    // Window lifetime only: cancellation and completion remain shared decisions.
    property bool closeAfterOperation: false
    onClosing: event => {
        if (session.operationRunning()) {
            event.accepted = false
            closeAfterOperation = true
            session.gatherCancel()
        }
    }
    onGatheredChanged: {
        if (closeAfterOperation && !session.operationRunning()) Qt.callLater(window.close)
    }
    readonly property bool hasGathered: (gathered.items || []).length > 0 || !!gathered.running
    // Results and Gathered share a tab where the sidebar has no room to stack
    // them at their own needs (sidebar.tabbed).
    readonly property bool compactGathered: sidebar.tabbed
    onHasGatheredChanged: { if (hasGathered) sideTabs.currentIndex = 1 }
    function restoreScanEntryFocus() {
        // Scan entry can hide the focused Home/volume card or recovery button.
        // Wait for the new pane, then recover only focus still in that hidden
        // entry pane. Visible controls and newer explicit choices keep focus.
        for (let item = window.activeFocusItem; item; item = item.parent) {
            if ((item === overviewPage || item === emptyResults) && !item.visible) {
                if (emptyResults.visible) emptyResults.focusChooser()
                else if (groupingControl.visible) groupingControl.forceActiveFocus(Qt.TabFocusReason)
                return
            }
        }
    }
    // Kirigami's toolbar makes a labelled and an icon-only button for each
    // action and shows one, by the header's room, which the window's size
    // from its content changes: focus, which a hidden item keeps, follows
    // the action to its button shown now. A key held on the hidden
    // button is released there first: moving focus cancels its press, and
    // the action never ran.
    function restoreToolbarFocus() {
        const focused = window.activeFocusItem
        if (!focused || focused.visible || focused.pressed || !focused.action || !headerToolBar) return
        let inToolbar = false
        for (let item = focused; item && !inToolbar; item = item.parent) inToolbar = item === headerToolBar
        if (!inToolbar) return
        const shown = item => {
            for (const child of Array.from(item.children)) {
                if (child.visible && child.action === focused.action && child.activeFocusOnTab) return child
                const found = child.visible ? shown(child) : null
                if (found) return found
            }
            return null
        }
        const button = shown(headerToolBar)
        if (button) button.forceActiveFocus(Qt.TabFocusReason)
    }
    Connections {
        target: window.activeFocusItem
        ignoreUnknownSignals: true
        function onVisibleChanged() { if (!target.visible) Qt.callLater(window.restoreToolbarFocus) }
        function onPressedChanged() { if (!target.pressed && !target.visible) Qt.callLater(window.restoreToolbarFocus) }
    }
    function restoreSidebarFocus() {
        // Empty collections and compact tab/resize transitions can hide the
        // focused pane. Once visibility settles, transfer only focus still
        // inside that hidden pane; a newer focus choice elsewhere wins.
        for (let item = window.activeFocusItem; item; item = item.parent) {
            if (item === sideTabs && !sideTabs.visible) {
                // Expanding the window hides compact tabs while both panes
                // remain visible. Continue in the tab's corresponding list.
                if (sideTabs.currentIndex === 1 && gatheredPane.visible) gatheredPane.focusRows()
                else if (resultsPane.visible) resultsPane.focusResults()
                return
            }
            if (item === gatheredPane && !gatheredPane.visible && resultsPane.visible) {
                resultsPane.focusResults()
                return
            }
            if (item === resultsPane && !resultsPane.visible && gatheredPane.visible) {
                gatheredPane.focusRows()
                return
            }
        }
    }
    function restoreWorkspaceFocus() {
        for (let item = window.activeFocusItem; item; item = item.parent) {
            if ((item === treemapWorkspace || item === sidebar) && !item.visible) {
                if (chart.visible) chart.forceActiveFocus(Qt.TabFocusReason)
                return
            }
        }
    }
    property var hoveredNode: 0
    property bool mapHoverValid: false
    // A hovered Results row highlights its item in either chart (D14).
    property bool resultsHoverValid: false
    property bool chartDetailsActive: true
    Connections {
        target: treemapWorkspace.treePane
        function onDetailInteraction() { window.chartDetailsActive = false }
    }
    readonly property var tooltipNode: !chart.workspace || itemMenu.visible ? null
        : chartDetailsActive && chart.detailNode !== null ? chart.detailNode
        : treemapWorkspace.treePane.detailNode !== null ? treemapWorkspace.treePane.detailNode
        : chart.detailNode
    onTooltipNodeChanged: session.requestItemDetails(tooltipNode)
    readonly property var retainedActions: session.treeItemActions
    function itemActionFlags(node) {
        // Track both shared publications and retained-item callback delivery.
        const dependencies = [state, retainedActions]
        return session.actions(node)
    }
    function canOpenItemView(node) {
        const dependencies = [state, retainedActions]
        return session.canOpenView(node)
    }
    function graphItem(node) {
        const row = retainedActions.item || ({})
        return (state.visualization || []).find(item => item.id === node)
            || (state.list || []).find(item => item.id === node)
            || (row.id === node ? Object.assign({}, row, {bytes: row.aggregateBytes,
                incomplete: row.completeness !== "complete"}) : ({}))
    }
    function openItemMenu(anchor, x, y) {
        const node = state.selectedNode
        if (node === undefined || node === null || (!chart.workspace && !node) || graphItem(node).id === undefined) return
        anchor.forceActiveFocus()
        itemMenu.node = node
        itemMenu.keyboardInvocation = true
        itemMenu.popup(anchor, x, y)
    }
    // The file-type graph's root, the type overview's All types or the open
    // group page: aggregate, as every synthetic graph node, but no Smaller
    // Objects group; it is the view, which, like the folder in view, opens
    // nothing.
    function typeRoot(item) { return !!item.aggregate && item.depth === 0 }
    function itemDetails(item) {
        if (item.id === undefined) return strings.text("selection.none")
        const hiddenLevels = chart ? chart.regionHiddenDepths[item.id] || 0 : 0
        return strings.join([strings.message({key: "selection.details", arguments: {name: itemName(item),
            kind: strings.text("item.kind." + (item.kind === "fileTypeGroup" || typeRoot(item) ? "fileTypeGroup"
                : item.aggregate ? "aggregate" : item.kind)),
            size: strings.bytes(item.bytes || 0)}})
            + (item.incomplete ? strings.text("item.incomplete.suffix") : ""),
            item.aggregate && item.aggregateMembers > 0
                ? strings.message({key: "items.count", count: item.aggregateMembers}) : "",
            hiddenLevels > 0 ? strings.message({key: "chart.hidden-levels", count: hiddenLevels}) : ""])
    }
    // A file-type group's name, and a group page root's, is its canonical
    // type, which for files without an extension reads as File Types shows it.
    function itemName(item) {
        if (item.nameMessage) return strings.message(item.nameMessage)
        return (item.kind === "fileTypeGroup" || typeRoot(item)) && item.name === "no type"
            ? strings.text("file-type.no-extension") : (item.name || "")
    }
    // The hover callout: name, kind and size, then the full path (D14).
    function itemCallout(item) {
        if (item.id === undefined) return itemDetails(item)
        const dependencies = [state]
        const path = item.kind === "fileTypeGroup" || typeRoot(item) ? strings.text("workspace.detail-type")
            : item.aggregate ? strings.text("workspace.detail-aggregate") : session.itemPath(item.id)
        return itemDetails(item) + (path ? "\n" + path : "")
    }
    Shortcut {
        sequence: "Ctrl+Shift+G"
        enabled: !session.overview && !window.gathered.running
        onActivated: session.gatherMode(!window.gathered.mode)
    }
    // Kirigami PageRow already registers Back/Forward shortcuts for its own
    // page history. Override those native key events for our shared scan history
    // instead of registering ambiguous duplicate shortcuts.
    function historyKey(event) {
        if (event.modifiers !== Qt.AltModifier) return false
        return (event.key === Qt.Key_Left && !!window.capabilities.canGoBack)
            || (event.key === Qt.Key_Right && !!window.capabilities.canGoForward)
    }
    contentItem.Keys.onShortcutOverride: event => {
        if (window.historyKey(event)) event.accepted = true
    }
    contentItem.Keys.onPressed: event => {
        if (!window.historyKey(event)) return
        if (event.key === Qt.Key_Left) session.back()
        else session.forward()
        event.accepted = true
    }
    // The mouse Back and Forward buttons run history Back and Forward anywhere
    // in the window, each only when enabled, and cancel a pending Gather click,
    // as on Windows. Above the page row, its toolbar included; it
    // takes no other button.
    MouseArea {
        objectName: "historyButtons"
        anchors.fill: parent
        z: 1
        acceptedButtons: Qt.BackButton | Qt.ForwardButton
        onPressed: mouse => {
            session.cancelGatherClick()
            if (mouse.button === Qt.BackButton) { if (window.capabilities.canGoBack) session.back() }
            else if (window.capabilities.canGoForward) session.forward()
        }
    }
    Shortcut {
        objectName: "parentShortcut"
        sequence: "Alt+Up"
        enabled: !!window.capabilities.canGoToParent
        onActivated: session.parentFolder()
    }
    Shortcut {
        sequence: "Ctrl+R"
        enabled: !!window.capabilities.canRescan
        onActivated: session.rescan()
    }
    Shortcut {
        sequence: "Escape"
        enabled: !!window.capabilities.canCancel
        onActivated: session.cancel()
    }
    // Kirigami's stock checkable toolbar accessibility handler only toggles
    // the button. Route assistive activation through the same mode action.
    component LayoutModeButton: Controls.ToolButton {
        display: Controls.AbstractButton.IconOnly
        Accessible.name: text
        Accessible.onPressAction: { if (enabled) action.trigger() }
        Accessible.onToggleAction: { if (enabled) action.trigger() }
        Controls.ToolTip.visible: hovered || activeFocus
        Controls.ToolTip.text: action.tooltip
    }
    Controls.ActionGroup { id: chartActions }
    QtObject {
        id: chartMode
        objectName: "chartMode"
        property int currentIndex: 0
        onCurrentIndexChanged: {
            session.enableTreeWorkspace(currentIndex === 1)
            Qt.callLater(window.restoreWorkspaceFocus)
        }
    }
    Shortcut {
        id: sunburstShortcut
        sequence: "Ctrl+1"
        enabled: !session.overview // The overview offers no chart choice (D26).
        onActivated: chartMode.currentIndex = 0
    }
    Shortcut {
        id: treemapShortcut
        sequence: "Ctrl+2"
        enabled: !session.overview
        onActivated: chartMode.currentIndex = 1
    }
    Shortcut {
        sequence: "F6"
        enabled: !session.overview && !window.successfulEmpty
        onActivated: chart.forceActiveFocus(Qt.ShortcutFocusReason)
    }
    Controls.Menu {
        id: itemMenu
        objectName: "graphContextMenu"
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
        readonly property var item: window.graphItem(node)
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
        Controls.MenuItem {
            // A file-type group's entry opens its group page, or closes the
            // page when one is open; the Other types remainder has no page of
            // its own (D7). A
            // Smaller Objects group's entry opens its member page, or closes it
            // as Collapse when that page is open (D6). The type graph's root
            // is a type group's: on a group page it is that group, whose entry
            // closes the page; on the type overview it opens nothing.
            objectName: "graphGroupAction"
            readonly property bool typeRoot: window.typeRoot(itemMenu.item)
            readonly property bool typeGroup: itemMenu.item.kind === "fileTypeGroup" || typeRoot
            readonly property bool closesPage: typeGroup && !!(window.state.fileTypeGraph || {}).selectedType
            readonly property bool collapses: !typeGroup && !!itemMenu.item.aggregate
                && (window.state.aggregatePage || {}).id === itemMenu.node
            visible: !!itemMenu.item.aggregate || typeGroup
            enabled: typeGroup ? closesPage || (!typeRoot && (itemMenu.item.depth > 1
                || (window.state.fileTypes || []).some(row => row.type === itemMenu.item.name))) : !!itemMenu.item.aggregate
            text: strings.text(closesPage ? "graph.types.all" : typeGroup ? "graph.types.open"
                : collapses ? "aggregate.collapse" : "aggregate.expand")
            onTriggered: closesPage ? session.fileTypeGroup("", 0)
                : collapses ? session.aggregatePage(0, -1) : session.activate(itemMenu.node)
        }
        // The item menu (D4): Open View Here, the double-click action, then
        // Open and Reveal, a separator and the Gather entry; an entry that
        // cannot apply is disabled, never hidden.
        Controls.MenuItem {
            objectName: "graphOpenViewAction"
            text: strings.text("navigation.open-view")
            enabled: !!window.state && window.canOpenItemView(itemMenu.node)
            onTriggered: session.openView(itemMenu.node)
        }
        Controls.MenuItem {
            text: strings.text("open.label")
            Accessible.description: strings.text("open.tooltip")
            enabled: window.state && !!(window.itemActionFlags(itemMenu.node) & 1)
            onTriggered: session.inspect(itemMenu.node, false)
        }
        Controls.MenuItem {
            text: strings.text("reveal.label")
            Accessible.description: strings.text("reveal.tooltip")
            enabled: window.state && !!(window.itemActionFlags(itemMenu.node) & 1)
            onTriggered: session.inspect(itemMenu.node, true)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            objectName: "graphGatherAction"
            text: strings.text(window.itemActionFlags(itemMenu.node) & 4 ? "gathered.remove"
                : window.itemActionFlags(itemMenu.node) & 8 ? "gathered.included" : "gathered.add")
            enabled: window.state && !!(window.itemActionFlags(itemMenu.node) & 2)
            onTriggered: session.gatherToggle(itemMenu.node)
        }
    }
    NativeFolderDialog {
        id: chooser
        objectName: "scanFolderChooser"
        title: strings.text("chooser.title")
        property Item returnFocusItem: null
        property bool acceptedScan: false
        function restoreReturnFocus() {
            // A native widget dialog temporarily removes Quick active focus.
            // Wait for the application window to regain it before recovering
            // a chooser entry hidden by the accepted scan.
            if (!acceptedScan || !window.active) return
            const focused = window.activeFocusItem
            if (!focused) return
            acceptedScan = false
            if (focused !== returnFocusItem || focused.visible) return
            if (emptyResults.visible) emptyResults.focusChooser()
            else if (groupingControl.visible) groupingControl.forceActiveFocus(Qt.TabFocusReason)
        }
        onAccepted: {
            acceptedScan = session.start(selectedFolder, links.checked, volumes.checked)
            Qt.callLater(restoreReturnFocus)
        }
    }
    function chooseFolder() {
        chooser.returnFocusItem = window.activeFocusItem
        chooser.acceptedScan = false
        // Set the native starting location at invocation, so later snapshot
        // updates cannot interrupt browsing inside an open chooser.
        if (!session.overview) chooser.currentFolder = session.scanFolder
        chooser.open()
        // Keep the native path selection explicit at invocation, including
        // reopening after browsing or cancellation.
        if (!session.overview) chooser.selectedFolder = session.scanFolder
    }
    pageStack.initialPage: Kirigami.Page {
        id: mainPage
        // The desktop's own header style, which Auto gives, stated so it never
        // depends on the page row: Kirigami's Page re-emits parentChanged when
        // it completes, after the row has pushed it, and its handler clears the
        // row first, so the style read None for a moment and the header was
        // destroyed and made again; the hidden actions' buttons, still being
        // created, each logged "Could not create delegate for ToolBarLayout".
        globalToolBarStyle: Kirigami.ApplicationHeaderStyle.ToolBar
        title: window.state.rootName || strings.text("window.title")
        DropArea {
            id: folderDrop
            anchors.fill: parent
            enabled: !window.gathered.running
            onEntered: drag => { drag.accepted = drag.hasUrls }
            onDropped: drop => {
                drop.accepted = drop.hasUrls
                    && session.dropFolders(drop.urls, links.checked, volumes.checked)
                // Dropping a folder starts a scan; never authorize the source
                // file manager to move or delete the dropped directory.
                if (drop.accepted) drop.accept(Qt.CopyAction)
            }
        }
        // Keep scan/navigation directly reachable in compact windows. Kirigami
        // uses native icon buttons when their full labels no longer fit.
        actions: [
            Kirigami.Action {
                id: sunburstAction
                objectName: "sunburstAction"
                visible: !session.overview
                displayComponent: LayoutModeButton { action: sunburstAction }
                Controls.ActionGroup.group: chartActions
                displayHint: Kirigami.DisplayHint.KeepVisible
                text: strings.text("chart.mode.sunburst")
                // The desktop's own wording for the shortcut, such as Ctrl+1.
                tooltip: strings.message({key: "action.shortcut-hint", arguments: {action: text, shortcut: sunburstShortcut.nativeText}})
                icon.source: Qt.resolvedUrl("icons/sunburst.svg")
                checkable: true
                checked: chartMode.currentIndex === 0
                onTriggered: chartMode.currentIndex = 0
            },
            Kirigami.Action {
                id: treemapAction
                objectName: "treemapAction"
                visible: !session.overview
                displayComponent: LayoutModeButton { action: treemapAction }
                Controls.ActionGroup.group: chartActions
                displayHint: Kirigami.DisplayHint.KeepVisible
                text: strings.text("chart.mode")
                tooltip: strings.message({key: "action.shortcut-hint", arguments: {action: text, shortcut: treemapShortcut.nativeText}})
                icon.source: Qt.resolvedUrl("icons/treemap.svg")
                checkable: true
                checked: chartMode.currentIndex === 1
                onTriggered: chartMode.currentIndex = 1
            },
            Kirigami.Action { displayHint: Kirigami.DisplayHint.KeepVisible; text: strings.text("scan-folder.compact"); tooltip: strings.text("scan-folder.tooltip"); icon.name: "document-open-folder"; enabled: !window.gathered.running; onTriggered: window.chooseFolder() },
            Kirigami.Action { id: volumesAction; objectName: "volumesAction"; displayHint: Kirigami.DisplayHint.KeepVisible; visible: !session.overview; text: strings.text("navigation.volumes"); tooltip: strings.text("navigation.volumes.tooltip"); icon.name: "drive-harddisk"; enabled: !session.overview && !window.gathered.running && !session.scanActive; onTriggered: session.showVolumes() },
            Kirigami.Action { id: backAction; displayHint: Kirigami.DisplayHint.KeepVisible; visible: !session.overview; text: strings.text("navigation.back"); icon.name: "go-previous"; enabled: !!window.capabilities.canGoBack; onTriggered: session.back() },
            Kirigami.Action { id: forwardAction; displayHint: Kirigami.DisplayHint.KeepVisible; visible: !session.overview; text: strings.text("navigation.forward"); icon.name: "go-next"; enabled: !!window.capabilities.canGoForward; onTriggered: session.forward() },
            Kirigami.Action { id: parentAction; displayHint: Kirigami.DisplayHint.KeepVisible; visible: !session.overview; text: strings.text("navigation.parent"); icon.name: "go-up"; enabled: !!window.capabilities.canGoToParent; onTriggered: session.parentFolder() },
            Kirigami.Action { id: rescanAction; displayHint: Kirigami.DisplayHint.KeepVisible; visible: !session.overview; text: strings.text("rescan.label"); tooltip: strings.text("rescan.tooltip"); icon.name: "view-refresh"; enabled: !!window.capabilities.canRescan; onTriggered: session.rescan() },
            Kirigami.Action { id: cancelAction; displayHint: Kirigami.DisplayHint.KeepVisible; visible: !session.overview; text: strings.text("cancel.label"); tooltip: strings.text("cancel.tooltip"); icon.name: "process-stop"; enabled: !!window.capabilities.canCancel; onTriggered: session.cancel() }
        ]
        ColumnLayout {
            id: pageColumn
            anchors.fill: parent
            PlainInlineMessage {
                id: actionErrorMessage
                objectName: "actionErrorMessage"
                Layout.fillWidth: true
                // Kirigami's close button assigns visible=false. Synchronize
                // on new errors so dismissal cannot remove a visibility binding.
                Component.onCompleted: visible = !!session.actionError.key
                Connections {
                    target: session
                    function onActionErrorChanged() { actionErrorMessage.visible = !!session.actionError.key }
                }
                type: Kirigami.MessageType.Error
                plainText: session.actionError.key ? strings.message(session.actionError) : ""
                showCloseButton: true
                actions: Kirigami.Action {
                    visible: session.actionError.key === "overview.volumes-unavailable"
                    text: strings.text("overview.volumes-retry")
                    icon.name: "view-refresh"
                    onTriggered: { session.clearActionError(); session.refreshVolumes(); overviewPage.focusChooser() }
                }
                onVisibleChanged: { if (!visible) session.clearActionError() }
            }
            Kirigami.InlineMessage {
                objectName: "closingOperation"
                Layout.fillWidth: true
                visible: window.closeAfterOperation
                type: Kirigami.MessageType.Information
                text: strings.text("status.cancelling")
            }
            Kirigami.InlineMessage {
                objectName: "volumesPending"
                Layout.fillWidth: true
                visible: session.overview && session.volumesPending
                type: Kirigami.MessageType.Information
                text: strings.text("overview.volumes-pending")
            }
            Overview {
                id: overviewPage
                dragActive: folderDrop.containsDrag
                scanOptions: scanPolicies
                onChooseFolder: window.chooseFolder()
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: session.overview
                onVisibleChanged: Qt.callLater(window.restoreScanEntryFocus)
                followLinks: links.checked
                crossVolumes: volumes.checked
            }
            // What the window shows for a scan.
            ColumnLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: pageColumn.spacing
                visible: !session.overview
            Item {
                id: statusHost
                Layout.fillWidth: true
                implicitHeight: scanStatus.implicitHeight
                visible: !window.inlineScanStatus
                ScanStatus {
                    id: scanStatus
                    // Keep one status/accessibility instance as retained results
                    // move into the trailing end of the grouping row.
                    parent: window.inlineScanStatus ? inlineStatusHost : statusHost
                    width: parent.width
                    visible: !session.overview
                    snapshot: window.state
                    minimumLineHeight: window.inlineScanStatus ? groupingControl.implicitHeight : 0
                    onChooseFolder: window.chooseFolder()
                    onRescan: session.rescan()
                    onActionFocusHidden: {
                        if (groupingControl.visible && groupingControl.enabled)
                            groupingControl.forceActiveFocus(Qt.TabFocusReason)
                        else if (emptyResults.visible) emptyResults.focusChooser()
                    }
                }
            }
            EmptyResult {
                id: emptyResults
                Layout.fillWidth: true
                Layout.fillHeight: true
                // Its text wraps at the window's width and shows whole.
                Layout.minimumHeight: implicitHeight
                visible: window.successfulEmpty
                onVisibleChanged: Qt.callLater(window.restoreScanEntryFocus)
                onChooseFolder: window.chooseFolder()
            }
            ColumnLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: !window.successfulEmpty
            Controls.ProgressBar { Layout.fillWidth: true; visible: !!window.capabilities.canCancel; indeterminate: true }
            Item {
                Layout.fillWidth: true
                // The row wraps: at its narrowest, its widest control alone.
                Layout.minimumWidth: Math.max(groupingControl.implicitWidth, gatherMode.implicitWidth)
                implicitHeight: Math.max(graphControls.implicitHeight,
                    inlineStatusHost.visible ? inlineStatusHost.implicitHeight : 0)
            Flow {
                id: graphControls
                anchors.left: parent.left
                // The page's width, which the results column takes when shown:
                // that column has none before it first shows, and the window's
                // default counts this row's wrap while the Overview shows.
                width: Math.max(0, pageColumn.width - (inlineStatusHost.visible
                    ? inlineStatusHost.width + Kirigami.Units.largeSpacing : 0))
                spacing: Kirigami.Units.smallSpacing
                objectName: "graphControls"
                Controls.Label {
                    text: strings.text("graph.grouping")
                    height: Math.max(implicitHeight, groupingControl.implicitHeight)
                    verticalAlignment: Text.AlignVCenter
                    width: Math.min(implicitWidth, parent.width)
                    wrapMode: Text.Wrap
                }
                Controls.ComboBox {
                    id: groupingControl
                    objectName: "groupingMode"
                    // The list closes at once, as the menus do: an empty transition, as
                    // the style's background reads `popup.exit.running`.
                    popup.exit: Transition {}
                    function restoreEmptyFocus() {
                        // A rescan can finish empty after focus has returned
                        // here, or the native chooser can reactivate this
                        // control after it became hidden. Check both events;
                        // a newer focus choice elsewhere must still win.
                        if (!visible && activeFocus && emptyResults.visible)
                            emptyResults.focusChooser()
                    }
                    onVisibleChanged: if (!visible) Qt.callLater(restoreEmptyFocus)
                    onActiveFocusChanged: if (activeFocus && !visible) Qt.callLater(restoreEmptyFocus)
                    width: Math.min(implicitWidth, parent.width)
                    model: [strings.text("treemap.colors.hierarchy"), strings.text("graph.grouping.file-type")]
                    currentIndex: window.state.listMode === "fileType" ? 1 : 0
                    Accessible.name: strings.text("graph.grouping")
                    Accessible.onPressAction: { if (enabled) popup.visible ? popup.close() : popup.open() }
                    onActivated: session.fileTypeMode(currentIndex === 1)
                }
                Controls.ToolButton {
                    objectName: "revealItem"
                    text: strings.text("reveal.label")
                    Accessible.description: strings.text("reveal.tooltip")
                    icon.name: "document-open-folder"
                    display: Controls.AbstractButton.IconOnly
                    enabled: window.state.selectedNode !== undefined && window.state.selectedNode !== null && !!(window.itemActionFlags(window.state.selectedNode) & 1)
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: strings.text("reveal.tooltip")
                    onClicked: session.inspect(window.state.selectedNode, true)
                }
                Controls.ToolButton {
                    objectName: "openItem"
                    text: strings.text("open.label")
                    Accessible.description: strings.text("open.tooltip")
                    icon.name: "document-open"
                    display: Controls.AbstractButton.IconOnly
                    enabled: window.state.selectedNode !== undefined && window.state.selectedNode !== null && !!(window.itemActionFlags(window.state.selectedNode) & 1)
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: strings.text("open.tooltip")
                    onClicked: session.inspect(window.state.selectedNode, false)
                }
                Controls.ToolButton {
                    id: itemActions
                    objectName: "itemActions"
                    text: strings.text("selection.actions")
                    icon.name: "view-more-symbolic"
                    display: Controls.AbstractButton.IconOnly
                    enabled: window.state.selectedNode !== undefined && window.state.selectedNode !== null
                        && (chart.workspace || !!window.state.selectedNode)
                        && window.graphItem(window.state.selectedNode).id !== undefined
                    Accessible.description: window.itemDetails(window.graphItem(window.state.selectedNode))
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: text
                    onClicked: window.openItemMenu(itemActions, width / 2, height)
                }
                Controls.ToolButton {
                    id: gatherMode
                    objectName: "gatherMode"
                    width: Math.min(implicitWidth, parent.width)
                    text: strings.text("gathered.mode")
                    icon.name: "edit-select-all"
                    checkable: true
                    checked: !!window.gathered.mode
                    enabled: !window.gathered.running
                    Accessible.description: strings.text("gathered.mode.help")
                    Controls.ToolTip.visible: hovered
                    Controls.ToolTip.text: strings.text("gathered.mode.help")
                    onClicked: session.gatherMode(checked)
                    Accessible.onToggleAction: session.gatherMode(!window.gathered.mode)
                    // Qt Quick buttons take Space, not Return or Enter; row 468 promises all three.
                    Keys.onReturnPressed: { if (enabled) session.gatherMode(!window.gathered.mode) }
                    Keys.onEnterPressed: { if (enabled) session.gatherMode(!window.gathered.mode) }
                }
            }
            Item {
                id: inlineStatusHost
                anchors.right: parent.right
                width: Math.min(scanStatus.lineImplicitWidth, parent.width * 0.45)
                implicitHeight: scanStatus.implicitHeight
                visible: window.inlineScanStatus
            }
            }
            // Measures the style's frame and margins around a label (below); never shown.
            Controls.Button { id: crumbMetrics; visible: false; Accessible.ignored: true; text: breadcrumbBar.crumbSample }
            Controls.ScrollView {
                id: breadcrumbBar
                objectName: "breadcrumbBar"
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                // The path scrolls sideways; its buttons stay whole in height.
                Layout.minimumHeight: implicitHeight
                contentWidth: breadcrumbRow.implicitWidth
                contentHeight: breadcrumbRow.implicitHeight
                clip: true
                Controls.ScrollBar.vertical.policy: Controls.ScrollBar.AlwaysOff
                // The Fusion style's undrawn horizontal bar lay over the buttons'
                // bottom 10 px at any path width: it shows only while the path
                // overflows, below the buttons, as org.kde.desktop places it.
                Controls.ScrollBar.horizontal.policy: contentWidth > availableWidth ? Controls.ScrollBar.AsNeeded : Controls.ScrollBar.AlwaysOff
                bottomPadding: effectiveScrollBarHeight
                readonly property var path: window.state.breadcrumbs || []
                // Keep surviving ancestor buttons and their native focus when
                // navigation changes the path. Store only shared node identity.
                ListModel { id: breadcrumbModel }
                onPathChanged: {
                    let common = 0
                    while (common < breadcrumbModel.count && common < path.length
                        && breadcrumbModel.get(common).nodeID === path[common].id) ++common
                    let removedFocus = false
                    for (let i = common; i < breadcrumbModel.count; ++i) {
                        const button = breadcrumbButtons.itemAt(i)
                        if (button && button.activeFocus) removedFocus = true
                    }
                    if (common < breadcrumbModel.count)
                        breadcrumbModel.remove(common, breadcrumbModel.count - common)
                    for (let i = common; i < path.length; ++i)
                        breadcrumbModel.append({nodeID: path[i].id})
                    // Parent/history shortcuts can remove the focused crumb.
                    // Recover synchronously so a later explicit focus wins.
                    if (removedFocus && breadcrumbModel.count)
                        breadcrumbButtons.itemAt(breadcrumbModel.count - 1).forceActiveFocus(Qt.TabFocusReason)
                }
                function reveal(button) {
                    if (!button || !contentItem) return
                    const left = button.x
                    const right = left + button.width
                    let offset = contentItem.contentX
                    if (left < offset) offset = left
                    else if (right > offset + availableWidth) offset = right - availableWidth
                    contentItem.contentX = Math.max(0, Math.min(offset, contentWidth - availableWidth))
                }
                function revealCurrent() {
                    for (let i = 0; i < breadcrumbButtons.count; ++i) {
                        const button = breadcrumbButtons.itemAt(i)
                        if (button && button.activeFocus) { reveal(button); return }
                    }
                    reveal(breadcrumbButtons.itemAt(breadcrumbButtons.count - 1))
                }
                onAvailableWidthChanged: Qt.callLater(revealCurrent)
                // The style paints a button's label unelided, cut off at both
                // ends when the button is narrower: a crumb's label elides to
                // the room its button leaves for text, the style's frame and
                // margins measured on a button wider than the style's least
                // width.
                readonly property string crumbSample: "MMMMMMMMMMMMMMMM"
                FontMetrics { id: crumbText; font: crumbMetrics.font }
                readonly property real crumbChrome: {
                    void crumbText.font // advanceWidth() does not notify
                    return Math.ceil(crumbMetrics.implicitWidth - crumbText.advanceWidth(crumbMetrics.text))
                }
                Row {
                    id: breadcrumbRow
                    objectName: "breadcrumbRow"
                    spacing: Kirigami.Units.smallSpacing
                    onPositioningComplete: breadcrumbBar.revealCurrent()
                    Repeater {
                        id: breadcrumbButtons
                        model: breadcrumbModel
                        Controls.Button {
                            id: breadcrumbButton
                            objectName: "breadcrumb-" + index
                            required property int index
                            required property var nodeID
                            readonly property var modelData: breadcrumbBar.path[index] || ({name: ""})
                            // ScrollView otherwise consumes Alt+Left/Right.
                            Keys.forwardTo: [window.contentItem]
                            readonly property real widest: Math.min(Kirigami.Units.gridUnit * 12, breadcrumbBar.availableWidth)
                            width: Math.min(implicitWidth, widest)
                            // Native buttons interpret ampersands as mnemonics.
                            text: crumbText.elidedText(modelData.name, Qt.ElideMiddle, widest - breadcrumbBar.crumbChrome)
                                .replace(/&/g, "&&")
                            Accessible.name: modelData.name
                            PlainToolTip {
                                objectName: "breadcrumbToolTip-" + breadcrumbButton.index
                                visible: breadcrumbButton.hovered
                                text: breadcrumbButton.modelData.name
                            }
                            onActiveFocusChanged: { if (activeFocus) breadcrumbBar.reveal(this) }
                            onClicked: session.navigate(nodeID)
                        }
                    }
                }
            }
            Item {
                id: chartArea
                Layout.fillWidth: true
                Layout.fillHeight: true
                // The chart and the panes beside it, as the shown view needs
                // them in its smallest presentation; preferred, either view
                // with nothing in a compact form (the window's default).
                readonly property real sunburstMinimumWidth: chart.minimumSide + sunburstHandle.implicitWidth
                    + sidebar.minimumWidthNeed
                Layout.minimumWidth: chartMode.currentIndex === 0 ? sunburstMinimumWidth : treemapWorkspace.minimumWidthNeed
                Layout.minimumHeight: chartMode.currentIndex === 0 ? Math.max(chart.minimumSide, sidebar.minimumNeed)
                    : treemapWorkspace.minimumNeed
                Layout.preferredWidth: Math.max(chart.minimumSide + sunburstHandle.implicitWidth
                    + sidebar.preferredWidthNeed, treemapWorkspace.fullWidth)
                Layout.preferredHeight: Math.max(chart.minimumSide, sidebar.fullNeed, treemapWorkspace.fullNeed)
                Controls.SplitView {
                    id: sunburstSplit
                    anchors.fill: parent
                    visible: chartMode.currentIndex === 0
                    // Mirrored, the chart goes after the sidebar, so it sits
                    // on the right, as on macOS, the way
                    // TreemapWorkspace.qml's upperSplit places its tree.
                    // The Tab order keeps the children's order.
                    LayoutMirroring.onEnabledChanged: placePanes()
                    Component.onCompleted: placePanes()
                    function placePanes() { if ((itemAt(0) === sunburstChartHost) === LayoutMirroring.enabled) moveItem(0, 1) }
                    Item {
                        id: sunburstChartHost
                        Controls.SplitView.fillWidth: true
                        Controls.SplitView.minimumWidth: chart.minimumSide
                    }
                    Item {
                        id: sunburstSidebarHost
                        // The panes' content width yields first, down to their
                        // need, where the chart would get less than its own:
                        // the split gives the chart only what this leaves.
                        Controls.SplitView.preferredWidth: Math.max(sidebar.minimumWidthNeed, Math.min(sidebar.preferredWidthNeed,
                            sunburstSplit.width - chart.minimumSide - sunburstHandle.implicitWidth))
                        Controls.SplitView.minimumWidth: sidebar.minimumWidthNeed
                    }
                }
                // The style's handle between the chart and the sidebar, never
                // shown: its thickness counts in the area's need.
                Loader { id: sunburstHandle; visible: false; sourceComponent: sunburstSplit.handle }
                TreemapWorkspace {
                    id: treemapWorkspace
                    objectName: "treemapWorkspace"
                    selectionDisclosure: chart.selectionDisclosure
                    anchors.fill: parent
                    visible: chartMode.currentIndex === 1
                    snapshot: window.state
                    treeDetailsActive: !window.chartDetailsActive || chart.detailNode === null
                    onTypesDetailInteraction: { chart.keyboardDetails = false; window.mapHoverValid = false }
                    detailsVisible: window.hasGathered || window.state.listMode === "fileType" || !!window.state.aggregatePage
                    detailsNeed: sidebar.minimumNeed
                    detailsFullNeed: sidebar.fullNeed
                    detailsMinimumWidth: sidebar.minimumWidthNeed
                    detailsPreferredWidth: sidebar.preferredWidthNeed
                    mapNeedWidth: chart.tileWidth
                    mapNeedHeight: chart.tileHeight
                    onVisibleChanged: Qt.callLater(window.restoreWorkspaceFocus)
                }
                HierarchyChart {
                    id: chart
                    objectName: "hierarchyChart"
                    deferResize: true
                    onResizePendingChanged: { if (resizePending) window.mapHoverValid = false }
                    parent: chartMode.currentIndex === 1 ? treemapWorkspace.chartHost : sunburstChartHost
                    anchors.fill: parent
                    // The chart's own need (standing direction on window size):
                    // the Sunburst keeps room for its centre's name and size,
                    // inside the shared layout's centre circle, 30% of the
                    // radius, the radius being half the side less a gutter of
                    // at most 12 px or 5% of the side (HierarchyLayout.swift),
                    // so one ring at least shows around it; the centre button
                    // shows its lines inside its 1 px inset and padding, the
                    // size whole on the chord its two lines leave (the name
                    // elides).
                    // simplified: mirrors the shared layout's proportions; an
                    // upgrade path is a size-for-centre query in that layout.
                    readonly property real centerLines: centerName.implicitHeight + centerSize.implicitHeight
                    readonly property real centerNeed: Math.max(centerLines + sunburstCenter.topPadding
                        + sunburstCenter.bottomPadding, Math.hypot(centerSizeNeed + 8, centerLines)) + 2
                    readonly property real minimumSide: Math.ceil(Math.max(centerNeed / 0.27, centerNeed / 0.3 + 24))
                    // The widest size the centre shows: the most digits of
                    // each unit, so the need does not change as the folder in
                    // view does. simplified: a size past 2^63 bytes, shown in
                    // whole bytes, is wider and elides.
                    FontMetrics { id: centerSizeMetrics; font: centerSize.font }
                    readonly property real centerSizeNeed: {
                        void centerSizeMetrics.font
                        return Math.ceil(["1023", "1048575", "1073741823", "1099511627775", "1125899906842623",
                            "1152921504606846975"].reduce((widest, bytes) => Math.max(widest,
                                centerSizeMetrics.advanceWidth(strings.bytes(bytes))), 0))
                    }
                    // The Treemap keeps one tile with its label, as this chart
                    // labels a tile: a line of bold text and four M widths
                    // inside a margin of a quarter line, at least 4 px (Chart.cpp).
                    FontMetrics { id: tileMetrics; font.family: chart.font.family; font.pointSize: chart.font.pointSize; font.bold: true }
                    readonly property real tileMargin: Math.max(4, tileMetrics.height / 4)
                    readonly property real tileWidth: {
                        void tileMetrics.font
                        return Math.ceil(tileMetrics.advanceWidth("MMMM") + 2 * tileMargin)
                    }
                    readonly property real tileHeight: Math.ceil(tileMetrics.height + 2 * tileMargin)
                    items: (window.state.visualization || []).map(item =>
                        Object.assign({}, item, {name: window.itemName(item),
                            label: strings.message({key: "workspace.map-label", arguments: {
                                name: window.itemName(item), size: strings.bytes(item.bytes || 0)}})}))
                    font: window.font
                    textColor: Kirigami.Theme.textColor
                    backgroundColor: Kirigami.Theme.backgroundColor
                    treemap: chartMode.currentIndex === 1
                    workspace: chartMode.currentIndex === 1
                    typeRegions: workspace && session.treemapTypes.phase === "ready"
                        && session.treemapTypes.emphasizedType !== undefined ? session.treemapTypes.regions || [] : []
                    emphasisColor: Kirigami.Theme.highlightColor
                    highlightedTextColor: Kirigami.Theme.highlightedTextColor
                    // The Results File Types selection darkens its type's group in
                    // the type-grouped overview; a group page emphasises nothing (D12).
                    emphasizedBranch: {
                        const type = resultsPane.typeOverview ? resultsPane.selectedType : ""
                        const group = type ? (window.state.visualization || []).find(item => item.depth === 1
                            && item.kind === "fileTypeGroup" && item.name === type) : undefined
                        return group ? group.branch : -1
                    }
                    typeOverview: !!window.state.fileTypeGraph && !window.state.fileTypeGraph.selectedType
                    function typeDisclosure(node) {
                        const region = typeRegions.find(value => value.id === node)
                        if (!region || region.match === "inactive") return ""
                        return strings.message({key: "workspace.type-" + region.match, arguments: {
                            matching: strings.bytes(region.matchingBytes), total: strings.bytes(region.fileBytes)}})
                    }
                    selected: window.state.selectedNode || 0
                    selectionValid: window.state.selectedNode !== undefined && window.state.selectedNode !== null
                    selectionAncestry: session.treeRows.selectionAncestry
                    hoverValid: window.mapHoverValid || window.resultsHoverValid
                    readonly property string selectionDisclosure: !workspace || !selectionValid ? ""
                        : selectionOutline.representation === 2
                            ? strings.message({key: "workspace.containing-outline", arguments: {
                                name: window.itemName(window.graphItem(selectionOutline.represented))}})
                        : selectionOutline.representation === 0 ? strings.text("workspace.unrepresented") : ""
                    // Focus alone does not change shared selection. An initial
                    // activation/Gather still needs a visible keyboard target.
                    property bool keyboardDetails: false
                    readonly property var detailNode: !visible || resizePending ? null
                        : keyboardDetails && activeFocus ? keyboardNode
                        : window.mapHoverValid ? window.hoveredNode : null
                    readonly property var detailItem: window.graphItem(detailNode)
                    readonly property string fullDetails: detailItem.aggregate
                        ? window.itemDetails(detailItem) + "\n" + strings.text(window.state.listMode === "fileType"
                            ? "workspace.detail-type" : "workspace.detail-aggregate")
                        : session.itemDetails.node === detailNode
                            ? strings.retainedDetails(session.itemDetails, window.state.metric || "allocated") : ""
                    onActiveFocusChanged: if (activeFocus) keyboardDetails = true
                    readonly property bool keyboardSelection: workspace ? selectionValid : selected !== 0
                    readonly property var keyboardNode: keyboardSelection ? selected : navigationNodes.length ? navigationNodes[0] : null
                    hovered: window.hoveredNode
                    // Geometry can change beneath a stationary pointer after
                    // mode changes, navigation, resizing or scan updates.
                    onLayoutChanged: Qt.callLater(chartPointer.refreshHover)
                    covered: window.gathered.covered || []
                    operated: window.gathered.operated || []
                    gathered: (window.gathered.items || []).map(item => item.id)
                    activeFocusOnTab: true
                    Accessible.role: Accessible.Graphic
                    Accessible.name: strings.text("chart.accessible-name")
                    Accessible.description: (keyboardSelection ? "" : strings.text("selection.none") + "\n")
                        + (workspace && detailNode === keyboardNode && fullDetails ? fullDetails : window.itemDetails(window.graphItem(keyboardNode)))
                        + (selectionDisclosure ? "\n" + selectionDisclosure : "")
                        + (typeDisclosure(keyboardNode) ? "\n" + typeDisclosure(keyboardNode) : "")
                    Accessible.onPressAction: activateSelection()
                    Accessible.onScrollLeftAction: moveSelection(-1)
                    Accessible.onScrollUpAction: moveSelection(-1)
                    Accessible.onScrollRightAction: moveSelection(1)
                    Accessible.onScrollDownAction: moveSelection(1)
                    Rectangle {
                        // The painted chart has no native Control background to
                        // indicate keyboard focus. Use the active KDE theme cue.
                        anchors.fill: parent
                        anchors.margins: 1
                        z: 1
                        visible: chart.activeFocus
                        color: "transparent"
                        border.color: Kirigami.Theme.focusColor
                        border.width: 2
                        Accessible.ignored: true
                    }
                    // The type graph's root takes no activation, which ends in
                    // the shared core's error: on an open group page, where it
                    // is the open group, Enter and the accessible press select
                    // it, as a double-click there does; on the type
                    // overview, All types, they do nothing.
                    function activateSelection() {
                        if (!enabled || !visible || resizePending || keyboardNode === null) return
                        if (!window.typeRoot(window.graphItem(keyboardNode))) session.activate(keyboardNode)
                        else if ((window.state.fileTypeGraph || {}).selectedType) session.select(keyboardNode)
                    }
                    // From an edge, a step forward reaches the first item and a
                    // step back the last: Home and End (D11).
                    function moveSelection(step, fromEdge) {
                        const nodes = chart.navigationNodes
                        if (!enabled || !visible || resizePending || !nodes.length) return
                        chart.forceActiveFocus()
                        const index = keyboardSelection && !fromEdge ? nodes.indexOf(selected) : -1
                        const next = index < 0 ? (step > 0 ? 0 : nodes.length - 1)
                            : (index + step + nodes.length) % nodes.length
                        session.select(nodes[next])
                    }
                    // Escape closes an open member page before any other
                    // Escape meaning, the window's scan cancel included (D6),
                    // then hides a shown callout until the pointer moves or
                    // another key shows it again (D11); with none of these and
                    // no scan to cancel, whose shortcut takes it, it deselects.
                    readonly property bool calloutShown: workspaceTip.visible || chartTip.visible
                    Keys.onShortcutOverride: event => {
                        if (event.key === Qt.Key_Escape && (!!window.state.aggregatePage || calloutShown)) event.accepted = true
                    }
                    Keys.onPressed: event => {
                        if (event.key === Qt.Key_Escape && !!window.state.aggregatePage) {
                            session.aggregatePage(0, -1)
                            event.accepted = true
                            return
                        }
                        if (event.key === Qt.Key_Escape && calloutShown) {
                            keyboardDetails = false
                            window.hoveredNode = 0
                            window.mapHoverValid = false
                            event.accepted = true
                            return
                        }
                        if (event.key === Qt.Key_Escape && keyboardSelection && !window.capabilities.canCancel) {
                            session.deselect()
                            event.accepted = true
                            return
                        }
                        if (resizePending) return
                        keyboardDetails = true
                        window.chartDetailsActive = true
                        const nodes = window.state.visualization || []
                        if (!nodes.length) return
                        if (event.key === Qt.Key_Menu || (event.key === Qt.Key_F10 && (event.modifiers & Qt.ShiftModifier))) {
                            window.openItemMenu(chart, chart.width / 2, chart.height / 2)
                            event.accepted = true
                        } else if (event.key === Qt.Key_Space
                            && !(event.modifiers & (Qt.AltModifier | Qt.MetaModifier))) {
                            // Space acts as a click on the current item, a Gather
                            // click in Gather Items mode or with Ctrl; Shift does
                            // not gather (D11). As a click, it does nothing on
                            // the type overview's root, All types.
                            if (keyboardNode !== null && !(window.typeRoot(window.graphItem(keyboardNode))
                                && !(window.state.fileTypeGraph || {}).selectedType)) session.click(keyboardNode,
                                !!window.gathered.mode || !!(event.modifiers & Qt.ControlModifier),
                                Application.styleHints.mouseDoubleClickInterval, false)
                            event.accepted = true
                        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                            activateSelection()
                            event.accepted = true
                        } else if (!(event.modifiers & Qt.AltModifier)
                            && [Qt.Key_Left, Qt.Key_Up, Qt.Key_Right, Qt.Key_Down, Qt.Key_Home, Qt.Key_End].includes(event.key)) {
                            const step = [Qt.Key_Left, Qt.Key_Up, Qt.Key_End].includes(event.key) ? -1 : 1
                            moveSelection(step, event.key === Qt.Key_Home || event.key === Qt.Key_End)
                            event.accepted = true
                        }
                    }
                    MouseArea {
                        id: chartPointer
                        anchors.fill: parent
                        hoverEnabled: true
                        acceptedButtons: Qt.LeftButton | Qt.RightButton
                        function refreshHover() {
                            if (containsMouse) {
                                window.resultsHoverValid = false
                                const node = chart.hitNode(mouseX, mouseY)
                                window.mapHoverValid = node !== undefined && node !== null
                                window.hoveredNode = window.mapHoverValid ? node : 0
                            }
                        }
                        onEntered: { window.chartDetailsActive = true; chart.keyboardDetails = false; refreshHover() }
                        onPositionChanged: { window.chartDetailsActive = true; chart.keyboardDetails = false; refreshHover() }
                        Timer {
                            id: mapHoverDismiss
                            interval: 180
                            onTriggered: if (!chartPointer.containsMouse && !workspaceTip.hovered && !window.resultsHoverValid) {
                                window.hoveredNode = 0; window.mapHoverValid = false
                            }
                        }
                        // A Results row the pointer went straight to has already
                        // taken the hover: leave it.
                        onExited: {
                            if (chart.workspace) mapHoverDismiss.restart()
                            else if (!window.resultsHoverValid) { window.hoveredNode = 0; window.mapHoverValid = false }
                        }
                        // A wheel turn closes a shown callout until the pointer moves (D14).
                        onWheel: wheel => {
                            window.hoveredNode = 0
                            window.mapHoverValid = false
                            wheel.accepted = false
                        }
                        onClicked: mouse => {
                            chart.forceActiveFocus()
                            window.chartDetailsActive = true
                            chart.keyboardDetails = false
                            const node = chart.hitNode(mouse.x, mouse.y)
                            if (node === undefined || node === null) return
                            // The type overview's root, All types, takes no click or right-click.
                            if (window.typeRoot(window.graphItem(node)) && !(window.state.fileTypeGraph || {}).selectedType) return
                            if (mouse.button === Qt.RightButton) {
                                session.select(node)
                                itemMenu.node = node
                                itemMenu.keyboardInvocation = false
                                itemMenu.popup()
                            } else session.click(node, !!window.gathered.mode || !!(mouse.modifiers & Qt.ControlModifier),
                                Application.styleHints.mouseDoubleClickInterval, true, true)
                        }
                        onDoubleClicked: mouse => {
                            const node = chart.hitNode(mouse.x, mouse.y)
                            if (node !== undefined && node !== null && mouse.button === Qt.LeftButton
                                && !window.typeRoot(window.graphItem(node))) session.activate(node, true)
                        }
                        WorkspaceToolTip {
                            id: workspaceTip
                            objectName: "workspaceChartToolTip"
                            onHoveredChanged: {
                                if (hovered) mapHoverDismiss.stop()
                                else if (!chartPointer.containsMouse) mapHoverDismiss.restart()
                            }
                            readonly property bool atPointer: !chart.keyboardDetails && window.mapHoverValid
                            readonly property rect target: {
                                const label = chart.workspaceLabels.find(value => value.id === chart.detailNode)
                                return label ? label.bounds : chart.selectionOutline.bounds || Qt.rect(0, 0, chart.width, 0)
                            }
                            readonly property real anchorX: atPointer ? chartPointer.mouseX : target.x + target.width / 2
                            readonly property real anchorY: atPointer ? chartPointer.mouseY : target.y + target.height
                            readonly property point origin: anchorOrigin
                            readonly property real above: origin.y + (atPointer ? anchorY : target.y) - 14 - margins
                            readonly property real below: window.height - origin.y - anchorY - 14 - margins
                            readonly property bool placeAbove: above >= below
                            maximumHeight: Math.max(above, below)
                            x: Math.max(margins - origin.x, Math.min(anchorX - width / 2,
                                window.width - origin.x - width - margins))
                            y: placeAbove ? (atPointer ? anchorY : target.y) - height - 14 : anchorY + 14
                            visible: chart.workspace && (window.chartDetailsActive || treemapWorkspace.treePane.detailNode === null)
                                && window.tooltipNode === chart.detailNode && chart.detailNode !== null
                                && chart.fullDetails.length > 0 && !itemMenu.visible
                            text: chart.fullDetails + (chart.typeDisclosure(chart.detailNode) ? "\n" + chart.typeDisclosure(chart.detailNode) : "")
                        }
                        PlainToolTip {
                            id: chartTip
                            objectName: "chartToolTip"
                            // Anchor to the pointer, not the full chart. Keep a
                            // clear gap and constrain horizontal placement before
                            // Qt can flip the popup across its full-width parent.
                            x: {
                                const origin = chartPointer.mapToItem(window.contentItem, 0, 0)
                                return Math.max(margins - origin.x, Math.min(chartPointer.mouseX - width / 2,
                                    window.width - origin.x - width - margins))
                            }
                            y: chartPointer.mapToItem(window.contentItem, 0, chartPointer.mouseY).y
                                >= height + 14 + margins
                                ? chartPointer.mouseY - height - 14 : chartPointer.mouseY + 14
                            visible: !chart.resizePending && !chart.workspace && chartPointer.containsMouse && window.mapHoverValid
                            text: window.itemCallout(window.graphItem(window.hoveredNode))
                        }
                    }
                    Controls.RoundButton {
                        id: sunburstCenter
                        objectName: "sunburstCenter"
                        function restoreChartFocus() {
                            Qt.callLater(() => {
                                if ((visible && enabled) || !chart.visible) return
                                // Hiding retains focus; disabling returns it to
                                // a native ancestor scope. Recover only those
                                // cases so a newer explicit focus choice wins.
                                const focused = window.activeFocusItem
                                for (let item = sunburstCenter; item; item = item.parent) {
                                    if (item === focused) {
                                        chart.forceActiveFocus(Qt.TabFocusReason)
                                        return
                                    }
                                }
                            })
                        }
                        onVisibleChanged: if (activeFocus) restoreChartFocus()
                        onActiveFocusChanged: if (!activeFocus) restoreChartFocus()
                        readonly property var item: chart.items.length ? chart.items[0] : ({})
                        readonly property string metric: strings.text((window.state.capacity || {}).allocationExceedsUsed
                            ? "capacity.overlap-note" : window.state.metric === "allocated"
                                ? "metric.allocated" : "metric.reported")
                        readonly property string summary: window.itemDetails(item) + "\n" + metric
                            + (window.metricHelp ? "\n" + window.metricHelp : "")
                        x: chart.centerBounds.x + 1
                        y: chart.centerBounds.y + 1
                        width: Math.max(0, chart.centerBounds.width - 2)
                        height: width
                        radius: width / 2
                        visible: width > 0 && !chart.treemap
                        enabled: !!window.capabilities.canGoToParent
                        hoverEnabled: true
                        // Native button background and focus treatment; the circle
                        // cannot intercept neighboring shared ring targets.
                        containmentMask: QtObject {
                            function contains(point: point): bool {
                                return Math.hypot(point.x - sunburstCenter.radius,
                                    point.y - sunburstCenter.radius) <= sunburstCenter.radius
                            }
                        }
                        padding: 4
                        Accessible.name: strings.text("navigation.parent")
                        // The exact bytes follow the rounded size.
                        // simplified: a JS Number keeps exact digits only to 2^53 bytes (8 PiB);
                        // beyond that, format the native value in C++.
                        Accessible.description: summary + (item.id === undefined ? ""
                            : "\n" + strings.format("size.bytes", [String(item.bytes || 0)]))
                        Accessible.onPressAction: { if (enabled && visible) session.parentFolder() }
                        onClicked: session.parentFolder()
                        // Handled, a double-click's second click is not also a
                        // click, so the pair goes up one level.
                        onDoubleClicked: {}
                        // Do not let chart Space/Enter activation handle button keys.
                        Keys.onReturnPressed: { if (enabled) session.parentFolder() }
                        Keys.onEnterPressed: { if (enabled) session.parentFolder() }
                        contentItem: Item {
                            Column {
                                anchors.centerIn: parent
                                // Bound each text rectangle within the center circle.
                                width: Math.max(0, Math.sqrt(Math.max(0,
                                    sunburstCenter.width * sunburstCenter.width - height * height)) - 8)
                                Controls.Label {
                                    id: centerName
                                    objectName: "sunburstCenterName"
                                    width: parent.width
                                    visible: sunburstCenter.availableHeight >= implicitHeight + centerSize.implicitHeight
                                    text: sunburstCenter.item.name || ""
                                    textFormat: Text.PlainText
                                    elide: Text.ElideMiddle
                                    horizontalAlignment: Text.AlignHCenter
                                    font.bold: true
                                    Accessible.ignored: true
                                }
                                Controls.Label {
                                    id: centerSize
                                    objectName: "sunburstCenterSize"
                                    width: parent.width
                                    visible: sunburstCenter.availableHeight >= implicitHeight
                                    text: strings.bytes(sunburstCenter.item.bytes || 0)
                                    textFormat: Text.PlainText
                                    elide: Text.ElideRight
                                    horizontalAlignment: Text.AlignHCenter
                                    Accessible.ignored: true
                                }
                                Controls.Label {
                                    objectName: "sunburstCenterMetric"
                                    width: parent.width
                                    // Only where the size stays whole beside it.
                                    visible: sunburstCenter.availableHeight >= chart.centerLines + implicitHeight
                                        && Math.sqrt(Math.max(0, sunburstCenter.width * sunburstCenter.width
                                            - Math.pow(chart.centerLines + implicitHeight, 2))) - 8 >= chart.centerSizeNeed
                                    text: sunburstCenter.metric
                                    textFormat: Text.PlainText
                                    elide: Text.ElideRight
                                    horizontalAlignment: Text.AlignHCenter
                                    Accessible.ignored: true
                                }
                            }
                        }
                        PlainToolTip {
                            objectName: "sunburstCenterToolTip"
                            visible: sunburstCenter.hovered || sunburstCenter.activeFocus
                            // The folder in view's callout, then its metric (D14).
                            text: window.itemCallout(sunburstCenter.item) + "\n" + sunburstCenter.metric
                                + (window.metricHelp ? "\n" + window.metricHelp : "") + (sunburstCenter.enabled
                                ? "\n" + strings.text("navigation.parent") : "")
                        }
                    }
                }
                ColumnLayout {
                    id: sidebar
                    parent: chartMode.currentIndex === 1 ? treemapWorkspace.detailsHost : sunburstSidebarHost
                    anchors.fill: parent
                    onVisibleChanged: Qt.callLater(window.restoreWorkspaceFocus)
                    readonly property bool showResults: chartMode.currentIndex === 0
                        || window.state.listMode === "fileType" || !!window.state.aggregatePage
                    // The panes' own needs (their layouts' minimums, the state
                    // lines that show included). Stacked, Results, the handle
                    // and Gathered; sharing a tab, the tab bar and the larger.
                    readonly property real stackedNeed: resultsPane.Layout.minimumHeight + sidebarHandle.implicitHeight
                        + gatheredPane.Layout.minimumHeight
                    readonly property bool bothPanes: showResults && window.hasGathered
                    // Results and Gathered share a tab where the sidebar has no
                    // room to stack them, decided once each frame's layout has
                    // settled (the window's onAfterAnimating).
                    property bool tabbed: false
                    readonly property real minimumNeed: bothPanes
                        ? sideTabs.implicitHeight + spacing + Math.max(resultsPane.Layout.minimumHeight, gatheredPane.Layout.minimumHeight)
                        : showResults ? resultsPane.Layout.minimumHeight : window.hasGathered ? gatheredPane.Layout.minimumHeight : 0
                    // Nothing in a compact form: both panes stacked.
                    readonly property real fullNeed: stackedNeed
                    readonly property real minimumWidthNeed: Math.max(resultsPane.Layout.minimumWidth,
                        gatheredPane.Layout.minimumWidth, bothPanes ? sideTabs.implicitWidth : 0)
                    // With nothing compact: both panes at their content's own width
                    // (the split view between them states none), and the tab bar's,
                    // whether or not Gathered shows, so the chart beside them keeps
                    // its size when a gather starts or ends: it moved under a click
                    // that gathered. Gathered states its own (its layout's implicit
                    // width follows the width it has).
                    readonly property real preferredWidthNeed: Math.max(resultsPane.Layout.minimumWidth,
                        gatheredPane.Layout.minimumWidth, sideTabs.implicitWidth, resultsPane.implicitWidth,
                        gatheredPane.preferredWidthNeed)
                    Controls.TabBar {
                        id: sideTabs
                        objectName: "sidebarTabs"
                        onVisibleChanged: Qt.callLater(window.restoreSidebarFocus)
                        Layout.fillWidth: true
                        visible: sidebar.showResults && window.compactGathered && window.hasGathered
                        Controls.TabButton {
                            text: strings.text("results.mode")
                            Accessible.onPressAction: if (enabled && visible) sideTabs.setCurrentIndex(0)
                        }
                        Controls.TabButton {
                            text: strings.text("gathered.title")
                            Accessible.onPressAction: if (enabled && visible) sideTabs.setCurrentIndex(1)
                        }
                    }
                    // The style's handle between Results and Gathered, never
                    // shown: its thickness counts in stackedNeed.
                    Loader { id: sidebarHandle; visible: false; sourceComponent: sidebarSplit.handle }
                    Controls.SplitView {
                        id: sidebarSplit
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        orientation: Qt.Vertical
                        ResultsPane {
                            id: resultsPane
                            modelActive: sidebar.showResults
                            onVisibleChanged: Qt.callLater(window.restoreSidebarFocus)
                            onRowMenuClosed: Qt.callLater(window.restoreSidebarFocus)
                            Controls.SplitView.fillHeight: true
                            Controls.SplitView.minimumHeight: Layout.minimumHeight
                            visible: sidebar.showResults && (!window.hasGathered || !window.compactGathered || sideTabs.currentIndex === 0)
                            snapshot: window.state
                            chartColors: chart.regionColors
                            hoveredNode: window.hoveredNode
                            onNodeHovered: node => { window.hoveredNode = node; window.resultsHoverValid = node !== 0 }
                        }
                        GatheredPane {
                            id: gatheredPane
                            onVisibleChanged: Qt.callLater(window.restoreSidebarFocus)
                            // Stacked under Results, the preferred height yields
                            // first, down to what the pane needs.
                            Controls.SplitView.preferredHeight: Math.max(Layout.minimumHeight, Math.min(implicitHeight,
                                sidebarSplit.height - resultsPane.Layout.minimumHeight - sidebarHandle.implicitHeight))
                            Controls.SplitView.minimumHeight: Layout.minimumHeight
                            Controls.SplitView.fillHeight: window.compactGathered
                            visible: window.hasGathered && (!sidebar.showResults || !window.compactGathered || sideTabs.currentIndex === 1)
                            snapshot: window.state
                        }
                    }
                }

            }
            CapacityBar {
                Layout.fillWidth: true
                visible: !!window.state.capacity
                capacity: window.state.capacity || ({})
            }

            }
            Controls.Label {
                id: selectionDetails
                Layout.fillWidth: true
                objectName: "selectionDetails"
                textFormat: Text.PlainText
                elide: Text.ElideMiddle
                // One line, as it elides: a name can hold line breaks, and
                // the window grew to every line of one.
                maximumLineCount: 1
                text: strings.format("selection.metric-details", [
                    strings.text(window.state.metric === "reported" ? "metric.reported" : "metric.allocated"),
                    window.itemDetails(window.graphItem(window.state.selectedNode))])
                Accessible.description: window.metricHelp
                HoverHandler { id: detailsHover }
                PlainToolTip {
                    objectName: "selectionDetailsToolTip"
                    visible: detailsHover.hovered
                    text: selectionDetails.text + (window.metricHelp ? "\n" + window.metricHelp : "")
                }
            }
            ScanSummary {
                Layout.fillWidth: true
                visible: !window.successfulEmpty
                snapshot: window.state
                onIssueFocusHidden: {
                    if (groupingControl.visible && groupingControl.enabled)
                        groupingControl.forceActiveFocus(Qt.TabFocusReason)
                    else if (emptyResults.visible) emptyResults.focusChooser()
                }
            }
            }
            GridLayout {
                id: scanPolicies
                parent: overviewPage.scanOptionsHost
                width: parent.width
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                columns: width >= links.implicitWidth + columnSpacing + volumes.implicitWidth ? 2 : 1
                Controls.CheckBox {
                    id: links
                    objectName: "followLinks"
                    Layout.fillWidth: scanPolicies.columns === 1
                    Layout.minimumWidth: 0
                    text: strings.text("policy.links")
                    Binding { target: links.contentItem; property: "wrapMode"; value: Text.Wrap }
                    Accessible.description: strings.text("policy.links.help")
                    PlainToolTip {
                        objectName: "followLinksHelp"
                        visible: links.hovered || links.activeFocus
                        text: strings.text("policy.links.help")
                    }
                }
                Controls.CheckBox {
                    id: volumes
                    objectName: "crossVolumes"
                    Layout.fillWidth: scanPolicies.columns === 1
                    Layout.minimumWidth: 0
                    text: strings.text("policy.volumes")
                    Binding { target: volumes.contentItem; property: "wrapMode"; value: Text.Wrap }
                    Accessible.description: strings.text("policy.volumes.help")
                    PlainToolTip {
                        objectName: "crossVolumesHelp"
                        visible: volumes.hovered || volumes.activeFocus
                        text: strings.text("policy.volumes.help")
                    }
                }
            }
        }
    }
}
