import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import QtQuick.Dialogs
import Diskit.Native 1.0
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: pane
    function focusRows() { gatheredRows.forceActiveFocus(Qt.TabFocusReason) }
    required property var snapshot
    readonly property var gathered: snapshot.gathered || ({})
    // Its content with nothing in a compact form, from its controls' own
    // sizes whatever its width or state: the heading beside a labelled Clear,
    // Move and Run on one row. Its layout's implicit width follows the width
    // it has (Clear's label, the controls' wrap), so it grew when the pane
    // first showed and moved the chart beside the sidebar.
    readonly property real preferredWidthNeed: Math.max(Layout.minimumWidth,
        headingText.implicitWidth + headingRow.spacing + clearLabelled.implicitWidth,
        action.implicitWidth + operationControls.columnSpacing + runGathered.implicitWidth)
    // Keep native delegates (and their keyboard focus) for surviving IDs.
    // Replacing the entire array resets ListView's cursor to the first item.
    ListModel { id: collectionRows }
    onGatheredChanged: {
        const items = gathered.items || []
        const retained = new Set(items.map(item => item.id))
        const focusedRow = gatheredRows.currentItem
        const remove = focusedRow ? focusedRow.removeControl : null
        const restoreRemove = remove && remove.activeFocus && retained.has(focusedRow.nodeID)
        const focusReason = restoreRemove ? remove.focusReason : Qt.OtherFocusReason
        for (let index = collectionRows.count - 1; index >= 0; --index)
            if (!retained.has(collectionRows.get(index).nodeID)) collectionRows.remove(index)
        for (let index = 0; index < items.length; ++index) {
            let existing = index
            while (existing < collectionRows.count
                && collectionRows.get(existing).nodeID !== items[index].id) ++existing
            if (existing === collectionRows.count) collectionRows.insert(index, {nodeID: items[index].id})
            else if (existing !== index) collectionRows.move(existing, index, 1)
        }
        // Incremental removal can leave an out-of-range cursor until polish.
        // Empty collections must have no keyboard target immediately.
        if (!items.length) gatheredRows.currentIndex = -1
        if (restoreRemove) Qt.callLater(() => {
            // callLater can run before ListView applies its batched model
            // changes. Apply those changes before checking the surviving
            // delegate, otherwise the next polish can take focus back again.
            gatheredRows.forceLayout()
            // ListView can focus the delegate when its index shifts. Restore
            // its surviving Remove button only if focus is still on that row.
            if (focusedRow && remove && gatheredRows.currentItem === focusedRow
                && focusedRow.activeFocus && remove.enabled)
                remove.forceActiveFocus(focusReason)
        })
    }
    readonly property string processingText: strings.message({key: "gathered.processing",
        arguments: {completed: String(gathered.completed || 0), total: String(gathered.total || 0)}})
    readonly property var prompt: gathered.prompt || ({})
    readonly property var pendingPrompt: gathered.prompt || null
    onPendingPromptChanged: {
        if (pendingPrompt && pendingPrompt.id !== decision.promptID) {
            decision.promptID = pendingPrompt.id
            applyAll.checked = false
            decision.open()
            if (decision.opened) cancelDecision.forceActiveFocus(Qt.PopupFocusReason)
        } else if (!pendingPrompt) decision.close()
    }
    NativeFolderDialog {
        id: destination
        objectName: "moveFolderChooser"
        title: strings.text("gathered.destination.title")
        onAccepted: session.gatherRun("move", selectedFolder)
    }
    Controls.Dialog {
        id: decision
        objectName: "gatherDecision"
        // Close at once: the Plasma style fades a closed dialog out, and a
        // modal one took every press in the window until it was gone.
        exit: null
        property var promptID: 0
        property var answeredID: 0
        property bool returnFocusPending: false
        parent: Controls.Overlay.overlay
        anchors.centerIn: parent
        // Inside the popup's own margins, as its height: the window's style
        // keeps a popup that margin from the window's edges, and a wider one
        // ran past the window's edge.
        width: Math.min(540, parent ? parent.width - Math.max(leftMargin, Kirigami.Units.largeSpacing)
            - Math.max(rightMargin, Kirigami.Units.largeSpacing) : 540)
        height: Math.min(implicitHeight, parent ? parent.height
            - Math.max(topMargin, Kirigami.Units.largeSpacing)
            - Math.max(bottomMargin, Kirigami.Units.largeSpacing) : implicitHeight)
        modal: true
        focus: true
        onOpened: {
            returnFocusPending = false
            cancelDecision.forceActiveFocus(Qt.PopupFocusReason)
        }
        function restoreReturnFocus() {
            if (!returnFocusPending || visible || !runGathered.enabled) return
            returnFocusPending = false
            // Native Move selection can leave no QML return-focus target.
            // This deferred repair can also run after cancellation and a
            // newer focus choice. Recover only a hidden/disabled target or
            // the native ancestor fallback, preserving any usable control.
            const window = pane.Window.window
            const focused = window ? window.activeFocusItem : null
            let needsFocus = !focused || !focused.visible || !focused.enabled
            for (let ancestor = pane; ancestor && !needsFocus; ancestor = ancestor.parent)
                needsFocus = ancestor === focused
            if (needsFocus && pane.visible && runGathered.enabled)
                runGathered.forceActiveFocus(focused === cancelGathered ? Qt.TabFocusReason : Qt.PopupFocusReason)
        }
        onClosed: {
            // Popup teardown and the shared operation's final publication can
            // finish in either order. Wait for both before repairing focus.
            returnFocusPending = true
            Qt.callLater(restoreReturnFocus)
        }
        // Escape rejects through the shared cancellation decision. Outside
        // clicks must leave a pending filesystem decision open.
        closePolicy: Controls.Popup.CloseOnEscape
        onRejected: {
            if (pane.gathered.running && pane.prompt.id === promptID)
                answer("cancel", false)
        }
        // One answer per prompt: a key or dismissal after an answer, before
        // the shared core's next snapshot arrives, sends nothing more (D18).
        function answer(choice, all) {
            if (answeredID === promptID) return
            answeredID = promptID
            session.gatherDecide(promptID, choice, all)
        }
        title: strings.text(pane.prompt.kind === "delete" ? "gathered.confirm-delete.title" : "gathered.collision.title")
        // Popup is not an Item; its native content parent owns the Dialog role.
        Binding {
            target: decision.contentItem ? decision.contentItem.parent : null
            property: "Accessible.description"
            value: decisionText.text
        }
        contentItem: ColumnLayout {
            // Cancel is the default button (D18): Return and Enter cancel from
            // any focus in the prompt; a destructive answer needs a click, or a
            // focus move and Space.
            Shortcut {
                sequences: ["Return", "Enter"]
                enabled: decision.opened
                onActivated: decision.answer("cancel", false)
            }
            Controls.ScrollView {
                id: decisionScroll
                objectName: "decisionScroll"
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.preferredHeight: decisionText.implicitHeight
                Layout.minimumHeight: 0
                clip: true
                activeFocusOnTab: true
                contentWidth: availableWidth
                Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
                Controls.Label {
                    id: decisionText
                    objectName: "decisionText"
                    width: decisionScroll.availableWidth
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    text: strings.message({key: pane.prompt.kind === "delete" ? "gathered.confirm-delete.body" : "gathered.collision.body", arguments: {name: pane.prompt.name || ""}})
                        + (pane.prompt.kind === "delete" && pane.prompt.directory ? strings.text("gathered.confirm-delete.directory") : "")
                        + (pane.prompt.kind === "collision" && !pane.prompt.replacementAllowed ? strings.text("gathered.collision.no-replace") : "")
                }
            }
            Controls.CheckBox { id: applyAll; objectName: "applyAll"; text: strings.text("gathered.apply-all") }
        }
        footer: Flow {
            spacing: Kirigami.Units.smallSpacing
            padding: Kirigami.Units.smallSpacing
            enabled: !!pane.gathered.running && pane.prompt.id === decision.promptID
            Controls.Button {
                objectName: "confirmDelete"
                visible: pane.prompt.kind === "delete"
                text: strings.text("action.delete")
                icon.name: "edit-delete"
                onClicked: decision.answer("delete", applyAll.checked)
            }
            Controls.Button {
                objectName: "replaceCollision"
                visible: pane.prompt.kind === "collision"
                enabled: !!pane.prompt.replacementAllowed
                text: strings.text("action.replace")
                onClicked: decision.answer("replace", applyAll.checked)
            }
            Controls.Button {
                objectName: "keepBothCollision"
                visible: pane.prompt.kind === "collision"
                text: strings.text("action.keep-both")
                onClicked: decision.answer("keepBoth", applyAll.checked)
            }
            Controls.Button {
                objectName: "skipDecision"
                text: strings.text("action.skip")
                onClicked: decision.answer("skip", applyAll.checked)
            }
            Controls.Button {
                id: cancelDecision
                objectName: "cancelDecision"
                text: strings.text("action.cancel")
                onClicked: decision.answer("cancel", false)
            }
        }
    }
    Kirigami.Separator { id: topSeparator; Layout.fillWidth: true }
    // The Clear button with its label, never shown: labelled where it fits
    // beside the heading and count at their own width, icon only below that.
    Controls.ToolButton { id: clearLabelled; visible: false; Accessible.ignored: true; icon.name: "edit-clear-list"; text: strings.text("gathered.clear") }
    RowLayout {
        id: headingRow
        ColumnLayout {
            id: headingText
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            spacing: 0
            Kirigami.Heading {
                objectName: "gatheredHeading"
                Layout.fillWidth: true
                level: 2
                text: strings.text("gathered.title")
                wrapMode: Text.Wrap
            }
            Controls.Label {
                objectName: "gatheredCount"
                Layout.fillWidth: true
                text: strings.message({key: "items.count", count: (pane.gathered.items || []).length})
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
        }
        Controls.ToolButton {
            objectName: "clearGathered"
            text: strings.text("gathered.clear")
            icon.name: "edit-clear-list"
            display: headingRow.width >= headingText.implicitWidth + headingRow.spacing + clearLabelled.implicitWidth
                ? Controls.AbstractButton.TextBesideIcon : Controls.AbstractButton.IconOnly
            Controls.ToolTip.visible: hovered
            Controls.ToolTip.text: text
            enabled: !pane.gathered.running
            onClicked: session.gatherClear()
        }
    }
    Controls.Label {
        objectName: "gatheredStatus"
        Layout.fillWidth: true
        visible: text.length > 0
        text: pane.gathered.errorMessage ? "" : pane.gathered.running ? pane.processingText
            : pane.snapshot.stale ? strings.text("gathered.stale")
            : pane.snapshot.state !== "complete" && pane.snapshot.state !== "stale"
                ? strings.text("gathered.requires-completion") : ""
        textFormat: Text.PlainText
        wrapMode: Text.Wrap
    }
    // A row of the list's kind, never shown: the list keeps one row of it
    // (the window's need, Main.qml), while it is empty too. The pane's other
    // lines count in its layout's minimum while they show.
    Controls.ItemDelegate {
        id: rowMetrics
        visible: false
        contentItem: RowLayout {
            ColumnLayout {
                Controls.Label { text: strings.text("gathered.top-level"); textFormat: Text.PlainText }
                Controls.Label { text: strings.text("gathered.top-level"); textFormat: Text.PlainText }
            }
            Controls.ToolButton { icon.name: "list-remove"; display: Controls.AbstractButton.IconOnly }
        }
    }
    Controls.ScrollView {
        id: listScroll
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.minimumHeight: topPadding + bottomPadding + Math.max(rowMetrics.implicitHeight, gatheredRows.firstRowHeight)
        // Rows fill the list's width: no horizontal scrolling. The style's
        // undrawn bar took the hover and press of the bottom row's lower
        // edge. The vertical bar, likewise over the rows' trailing
        // edge, shows only while they overflow, beside them.
        Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
        Controls.ScrollBar.vertical.policy: gatheredRows.contentHeight > gatheredRows.height ? Controls.ScrollBar.AsNeeded : Controls.ScrollBar.AlwaysOff
        leftPadding: mirrored ? effectiveScrollBarWidth : 0
        rightPadding: mirrored ? 0 : effectiveScrollBarWidth
        ListView {
            id: gatheredRows
            objectName: "gatheredRows"
            // The first row's own height, which its details can wrap taller.
            property real firstRowHeight: 0
            activeFocusOnTab: true
            keyNavigationEnabled: true
            // Preserve shared Back/Forward shortcuts before ListView consumes
            // horizontal keys, just as in Ranked Items.
            Keys.forwardTo: [pane.Window.window.contentItem]
            onHeightChanged: Qt.callLater(() => {
                // A resize or expanding status message can shrink the viewport
                // after keyboard navigation has positioned its current row.
                if (activeFocus && visible && currentIndex >= 0)
                    positionViewAtIndex(currentIndex, ListView.Contain)
            })
            Keys.onPressed: event => {
                if (count && !(event.modifiers & (Qt.AltModifier | Qt.ControlModifier | Qt.MetaModifier))
                    && [Qt.Key_Home, Qt.Key_End, Qt.Key_PageUp, Qt.Key_PageDown].includes(event.key)) {
                    if (event.key === Qt.Key_Home || event.key === Qt.Key_End) {
                        currentIndex = event.key === Qt.Key_Home ? 0 : count - 1
                    } else {
                        // Estimate a viewport from the current native delegate,
                        // leaving one row of overlap as the window resizes.
                        const rowHeight = currentItem ? currentItem.height + spacing : height
                        const step = Math.max(1, Math.floor(height / Math.max(1, rowHeight)) - 1)
                        currentIndex = Math.max(0, Math.min(count - 1,
                            Math.max(0, currentIndex) + (event.key === Qt.Key_PageDown ? step : -step)))
                    }
                    positionViewAtIndex(currentIndex, ListView.Contain)
                    event.accepted = true
                }
            }
            currentIndex: -1
            Accessible.role: Accessible.List
            Accessible.name: strings.text("gathered.title")
            Keys.onDeletePressed: {
                if (currentItem && !pane.gathered.running) session.gatherRemove(currentItem.modelData.id)
            }
            clip: true
            model: collectionRows
            delegate: Controls.ItemDelegate {
                id: gatheredRow
                objectName: "gatheredRow-" + index
                required property var nodeID
                property alias removeControl: removeGathered
                // Keep exact byte values and all presentation fields in the
                // shared snapshot; this native model stores only row identity.
                readonly property var modelData: (pane.gathered.items || []).find(item => item.id === nodeID) || ({})
                required property int index
                readonly property string locationText: modelData.relativeParentPath || strings.text("gathered.top-level")
                readonly property string kindText: strings.text(modelData.directory ? "item.kind.directory" : "item.kind.file")
                // The bridge's English `message` is diagnostic; without a
                // catalog message the outcome is its status alone.
                readonly property string outcomeText: !modelData.status ? ""
                    : modelData.localizedMessage ? strings.message({key: "gathered.outcome", arguments: {
                        status: strings.text("item.status." + modelData.status),
                        message: strings.message(modelData.localizedMessage)}})
                    : strings.text("item.status." + modelData.status)
                readonly property string details: [locationText, outcomeText]
                    .filter(text => text.length > 0).join("\n")
                highlighted: ListView.isCurrentItem
                Accessible.onPressAction: gatheredRow.clicked()
                Accessible.role: Accessible.ListItem
                Accessible.selectable: true
                Accessible.selected: ListView.isCurrentItem
                Accessible.onSelectedChanged: session.announceSelection(gatheredRow)
                Accessible.name: strings.message({key: "list.join", arguments: {
                    first: modelData.name, second: strings.bytes(modelData.bytes)}})
                Accessible.description: details + "\n" + kindText
                onActiveFocusChanged: { if (activeFocus) gatheredRows.currentIndex = index }
                onClicked: { gatheredRows.currentIndex = index; gatheredRows.forceActiveFocus() }
                width: ListView.view.width
                Binding { target: gatheredRows; property: "firstRowHeight"; value: gatheredRow.height; when: gatheredRow.index === 0 }
                PlainToolTip {
                    objectName: "gatheredToolTip-" + gatheredRow.index
                    visible: gatheredRow.hovered && !removeGathered.hovered && !removeGathered.activeFocus
                    text: strings.message({key: "gathered.row", arguments: {
                        name: gatheredRow.modelData.name,
                        size: strings.bytes(gatheredRow.modelData.bytes),
                        path: gatheredRow.locationText}})
                        + (gatheredRow.outcomeText ? "\n" + gatheredRow.outcomeText : "")
                }
                contentItem: RowLayout {
                    Kirigami.Icon {
                        objectName: "gatheredKindIcon"
                        Layout.preferredWidth: Kirigami.Units.iconSizes.small
                        Layout.preferredHeight: Kirigami.Units.iconSizes.small
                        source: modelData.directory ? "folder" : "text-x-generic"
                        // The row describes the kind once for assistive technology.
                        Accessible.ignored: true
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        Controls.Label {
                            Layout.fillWidth: true
                            text: strings.message({key: "gathered.row-summary", arguments: {
                                name: modelData.name, size: strings.bytes(modelData.bytes)}})
                            textFormat: Text.PlainText
                            elide: Text.ElideMiddle
                            // One line, as it elides: a name can hold line
                            // breaks, and the list keeps its first row whole.
                            maximumLineCount: 1
                            color: gatheredRow.highlighted ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.positiveTextColor
                        }
                        Controls.Label {
                            objectName: "gatheredDetails"
                            Layout.fillWidth: true
                            text: gatheredRow.details
                            textFormat: Text.PlainText
                            wrapMode: Text.Wrap
                        }
                    }
                    Controls.ToolButton {
                        id: removeGathered
                        objectName: "removeGathered-" + gatheredRow.index
                        readonly property string removalLabel: strings.message({key: "gathered.remove.accessible", arguments: {name: modelData.name}})
                        text: removalLabel.replace(/&/g, "&&")
                        Accessible.name: removalLabel
                        icon.name: "list-remove"
                        display: Controls.AbstractButton.IconOnly
                        enabled: !pane.gathered.running
                        PlainToolTip {
                            objectName: "removeGatheredToolTip-" + gatheredRow.index
                            visible: removeGathered.hovered || removeGathered.activeFocus
                            text: removeGathered.removalLabel
                        }
                        onActiveFocusChanged: {
                            if (activeFocus) {
                                const reason = focusReason
                                gatheredRows.currentIndex = gatheredRow.index
                                // Selection focuses the delegate; keep keyboard
                                // focus on the requested native Remove control.
                                forceActiveFocus(reason)
                            }
                        }
                        onClicked: session.gatherRemove(modelData.id)
                    }
                }
            }
        }
    }
    PlainInlineMessage {
        objectName: "gatheredError"
        Layout.fillWidth: true
        visible: !!pane.gathered.errorMessage
        type: Kirigami.MessageType.Error
        plainText: pane.gathered.errorMessage ? strings.message(pane.gathered.errorMessage) : ""
    }
    Controls.ProgressBar {
        id: progress
        objectName: "gatheredProgress"
        Layout.fillWidth: true
        visible: !!pane.gathered.running
        from: 0
        to: pane.gathered.total || 1
        value: pane.gathered.completed || 0
        Accessible.name: pane.processingText
    }
    GridLayout {
        id: operationControls
        Layout.fillWidth: true
        // The controls wrap: at the pane's narrowest, each on its own row.
        Layout.minimumWidth: Math.max(action.implicitWidth, runGathered.implicitWidth,
            cancelGathered.visible ? cancelGathered.implicitWidth : 0)
        // Keep the selector and active-operation Cancel usable when translated
        // labels or larger native fonts no longer fit on one line.
        readonly property real buttonsWidth: runGathered.implicitWidth
            + (cancelGathered.visible ? columnSpacing + cancelGathered.implicitWidth : 0)
        columns: width >= action.implicitWidth + columnSpacing + buttonsWidth ? 3
            : width >= buttonsWidth ? 2 : 1
        Controls.ComboBox {
            id: action
            objectName: "gatherAction"
            // The list closes at once, as the menus do: an empty transition, as
            // the style's background reads `popup.exit.running`.
            popup.exit: Transition {}
            Layout.fillWidth: true
            Layout.minimumWidth: 0
            Layout.columnSpan: operationControls.columns === 3 ? 1 : operationControls.columns
            enabled: !pane.gathered.running
            model: [strings.text("gathered.move"), strings.text("gathered.trash"), strings.text("gathered.delete")]
            Accessible.name: strings.text("gathered.action.accessible")
            Accessible.onPressAction: { if (enabled) popup.visible ? popup.close() : popup.open() }
        }
        Controls.Button {
            id: runGathered
            objectName: "runGathered"
            Layout.fillWidth: operationControls.columns === 1
            Layout.minimumWidth: 0
            text: strings.text("gathered.run")
            enabled: !!pane.gathered.canRun
            onEnabledChanged: if (enabled && decision.returnFocusPending)
                Qt.callLater(decision.restoreReturnFocus)
            Accessible.description: strings.text("gathered.run.help")
            PlainToolTip {
                objectName: "runGatheredHelp"
                visible: runGathered.hovered || runGathered.activeFocus
                text: strings.text("gathered.run.help")
            }
            onClicked: {
                if (action.currentIndex === 0) destination.open()
                else session.gatherRun(action.currentIndex === 1 ? "trash" : "delete")
            }
        }
        Controls.Button {
            id: cancelGathered
            objectName: "cancelGathered"
            onVisibleChanged: Qt.callLater(() => {
                // Completion hides Cancel but leaves the collection available
                // for retry. Repair only focus still on that hidden button.
                if (!visible && activeFocus && pane.visible && runGathered.enabled)
                    runGathered.forceActiveFocus(Qt.TabFocusReason)
            })
            Layout.fillWidth: operationControls.columns === 1
            Layout.minimumWidth: 0
            visible: !!pane.gathered.running
            text: strings.text("gathered.cancel")
            onClicked: session.gatherCancel()
        }
    }
}
