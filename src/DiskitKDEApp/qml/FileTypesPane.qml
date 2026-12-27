import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: pane
    required property var summary
    signal detailInteraction()
    HoverHandler { onHoveredChanged: if (hovered) pane.detailInteraction() }
    function focusTypes() { rows.forceActiveFocus(Qt.TabFocusReason) }
    function emphasizeCurrent() {
        if (rows.currentIndex >= 0 && rows.currentIndex < rows.count)
            session.emphasizeType(pane.summary.rows[rows.currentIndex].type)
    }
    readonly property bool hasEmphasis: summary.emphasizedType !== undefined
        && summary.emphasizedType !== null

    Kirigami.Heading {
        Layout.fillWidth: true
        level: 2
        text: strings.text("workspace.types-title")
        textFormat: Text.PlainText
        elide: Text.ElideRight
    }
    Controls.Label {
        Layout.fillWidth: true
        text: pane.summary.phase === "ready"
            ? strings.format("workspace.types-scope", [strings.bytes(pane.summary.fileBytes), strings.bytes(pane.summary.hierarchyBytes)])
            : strings.text(pane.summary.phase === "empty" ? "file-type.empty"
                : pane.summary.phase === "failed" ? "file-type.failed"
                : pane.summary.phase === "unavailable" ? "file-type.unavailable" : "file-type.computing")
        textFormat: Text.PlainText
        elide: Text.ElideRight
        Accessible.description: text
        HoverHandler { id: scopeHover }
        PlainToolTip { visible: scopeHover.hovered; text: parent.text }
    }
    Controls.Label {
        Layout.fillWidth: true
        text: strings.text("workspace.type-legend")
        textFormat: Text.PlainText
        elide: Text.ElideRight
        HoverHandler { id: legendHover }
        PlainToolTip { visible: legendHover.hovered; text: parent.text }
    }
    Controls.Button {
        objectName: "clearTypeEmphasis"
        text: strings.text("workspace.clear-emphasis")
        icon.name: "edit-clear"
        enabled: pane.hasEmphasis
        onClicked: {
            session.clearTypeEmphasis()
            rows.forceActiveFocus(Qt.TabFocusReason)
        }
    }
    // A row of the list's kind, never shown: the list keeps one row of it
    // (the window's need, Main.qml), while it is empty too.
    Controls.ItemDelegate {
        id: rowMetrics
        visible: false
        Accessible.ignored: true
        contentItem: RowLayout {
            Kirigami.Icon { Layout.preferredWidth: Kirigami.Units.iconSizes.small; Layout.preferredHeight: Kirigami.Units.iconSizes.small }
            ColumnLayout {
                spacing: 0
                Controls.Label { text: " "; textFormat: Text.PlainText }
                Controls.Label { text: " "; textFormat: Text.PlainText }
            }
        }
    }
    Controls.ScrollView {
        id: typesScroll
        Layout.fillWidth: true
        Layout.fillHeight: true
        Layout.minimumHeight: topPadding + bottomPadding + rowMetrics.implicitHeight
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
            objectName: "workspaceTypeRows"
            clip: true
            activeFocusOnTab: true
            reuseItems: true
            model: pane.summary.rows || []
            Accessible.role: Accessible.List
            Accessible.name: strings.text("workspace.types-title")
            // The arrows move and emphasise the type, as in the Results list (D15).
            Keys.onUpPressed: event => { rows.decrementCurrentIndex(); pane.emphasizeCurrent(); event.accepted = true }
            Keys.onDownPressed: event => { rows.incrementCurrentIndex(); pane.emphasizeCurrent(); event.accepted = true }
            Keys.onSpacePressed: event => { pane.emphasizeCurrent(); event.accepted = true }
            Keys.onReturnPressed: event => { pane.emphasizeCurrent(); event.accepted = true }
            Keys.onEnterPressed: event => { pane.emphasizeCurrent(); event.accepted = true }
            Keys.onEscapePressed: event => { session.clearTypeEmphasis(); event.accepted = true }
            delegate: Controls.ItemDelegate {
                required property var modelData
                required property int index
                id: typeRow
                objectName: "workspaceType-" + modelData.type
                width: ListView.view.width
                readonly property var appearance: session.typeAppearance(modelData.type)
                readonly property bool emphasized: pane.summary.emphasizedType === modelData.type
                highlighted: emphasized
                text: (modelData.type === "no type" ? strings.text("file-type.no-extension") : modelData.type)
                // The type between first-strong isolates where it is joined
                // with other text, as the formatter gives {type}.
                readonly property string isolatedText: "\u2068" + text + "\u2069"
                Accessible.role: Accessible.ListItem
                Accessible.selected: emphasized
                Accessible.name: strings.join([isolatedText, appearance.description || "", details.text])
                Accessible.onPressAction: clicked()
                onEmphasizedChanged: session.announceSelection(typeRow)
                onClicked: { rows.currentIndex = index; rows.forceActiveFocus(); session.emphasizeType(modelData.type) }
                contentItem: RowLayout {
                    Rectangle {
                        Layout.preferredWidth: 8
                        Layout.preferredHeight: 8
                        color: Kirigami.Theme.highlightColor
                        border.color: Kirigami.Theme.textColor
                        Accessible.ignored: true
                    }
                    Kirigami.Icon {
                        source: typeRow.appearance.icon
                        fallback: "unknown"
                        Layout.preferredWidth: Kirigami.Units.iconSizes.small
                        Layout.preferredHeight: Kirigami.Units.iconSizes.small
                        Accessible.ignored: true
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0
                        Controls.Label {
                            Layout.fillWidth: true
                            text: typeRow.appearance.description ? strings.message({key: "list.join-dash", arguments: {
                                first: typeRow.isolatedText, second: typeRow.appearance.description}}) : typeRow.text
                            textFormat: Text.PlainText
                            elide: Text.ElideRight
                            color: typeRow.emphasized ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                        }
                        Controls.Label {
                            id: details
                            objectName: "workspaceTypeDetails"
                            Layout.fillWidth: true
                            text: strings.format("workspace.type-details", [
                                modelData.fraction === undefined ? strings.text("tree.unavailable")
                                    : strings.format("file-type.percentage", [modelData.fraction * 100]),
                                strings.bytes(modelData.bytes), strings.message({key: "workspace.files-count", count: modelData.count})])
                            // The exact bytes behind the rounded size.
                            Accessible.description: strings.format("size.bytes", [String(modelData.bytes)])
                            textFormat: Text.PlainText
                            elide: Text.ElideRight
                            color: typeRow.emphasized ? Kirigami.Theme.highlightedTextColor : Kirigami.Theme.textColor
                        }
                    }
                }
                Rectangle {
                    anchors.fill: parent
                    anchors.margins: 1
                    visible: typeRow.ListView.isCurrentItem && rows.activeFocus
                    color: "transparent"
                    border.color: Kirigami.Theme.focusColor
                    border.width: 2
                    Accessible.ignored: true
                }
                PlainToolTip { visible: parent.hovered; text: parent.Accessible.name }
            }
        }
    }
}
