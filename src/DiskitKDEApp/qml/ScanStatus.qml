import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: status
    required property var snapshot
    property real minimumLineHeight: 0
    signal chooseFolder()
    signal rescan()
    signal actionFocusHidden()
    function restoreActionFocus() {
        Qt.callLater(() => {
            // Moving status between its full-width and inline hosts can
            // return focus after visibility changes. Recover only this
            // hidden action, preserving a newer focus choice elsewhere.
            if ((!staleRefresh.visible && staleRefresh.activeFocus)
                || (!failedChooser.visible && failedChooser.activeFocus)) status.actionFocusHidden()
        })
    }
    readonly property bool warning: !!snapshot.stale || !!snapshot.errorMessage
    // Layouts round the allocated width to pixels; round up so fractional
    // font advances cannot push elapsed time onto another line.
    readonly property real lineImplicitWidth: Math.ceil(statusLabel.implicitWidth
        + (staleRefresh.visible ? staleRefresh.implicitWidth + statusLine.spacing : 0)
        + (elapsedLabel.visible ? elapsedLabel.implicitWidth + statusLine.spacing : 0))
    Flow {
        id: statusLine
        Layout.fillWidth: true
        spacing: Kirigami.Units.largeSpacing
        Controls.ToolButton {
            id: staleRefresh
            objectName: "staleStatusRescan"
            onVisibleChanged: status.restoreActionFocus()
            onActiveFocusChanged: if (activeFocus) status.restoreActionFocus()
            visible: status.snapshot.state === "stale"
            enabled: !!(status.snapshot.capabilities || {}).canRescan
            icon.name: "view-refresh"
            display: Controls.AbstractButton.IconOnly
            text: strings.text("status.stale.rescan")
            PlainToolTip {
                visible: parent.hovered || parent.activeFocus
                text: strings.text("status.stale.rescan")
            }
            onClicked: status.rescan()
        }
        Controls.Label {
            id: statusLabel
            objectName: "scanStatus"
            width: Math.min(implicitWidth, statusLine.width)
            height: Math.max(implicitHeight, status.minimumLineHeight, staleRefresh.visible ? staleRefresh.implicitHeight : 0)
            verticalAlignment: Text.AlignVCenter
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            // While stale, the line names what changed; the tooltip and
            // accessible description repeat the cause and explain it.
            readonly property bool staleCause: status.snapshot.state === "stale"
                && !!status.snapshot.staleStatusMessage && !!status.snapshot.staleCauseMessage
            readonly property string staleHelp: staleCause
                ? strings.message(status.snapshot.staleCauseMessage) + "\n" + strings.text("status.stale-help")
                : ""
            text: staleCause ? strings.message(status.snapshot.staleStatusMessage)
                : status.snapshot.statusMessage ? strings.message(status.snapshot.statusMessage) : strings.text("bridge.ready")
            Accessible.description: staleHelp
            HoverHandler { id: statusHover }
            PlainToolTip {
                visible: statusLabel.staleCause && statusHover.hovered
                text: statusLabel.staleHelp
            }
        }
        Controls.Label {
            id: elapsedLabel
            objectName: "scanElapsed"
            width: Math.min(implicitWidth, statusLine.width)
            height: Math.max(implicitHeight, status.minimumLineHeight, staleRefresh.visible ? staleRefresh.implicitHeight : 0)
            verticalAlignment: Text.AlignVCenter
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            visible: status.snapshot.elapsedMilliseconds !== undefined && status.snapshot.state !== "ready"
            text: strings.elapsed(status.snapshot.elapsedMilliseconds || 0)
        }

    }
    Controls.Label {
        objectName: "scanGuidance"
        Layout.fillWidth: true
        textFormat: Text.PlainText
        wrapMode: Text.Wrap
        // The issue button already opens the limited-access explanation/details.
        visible: !!status.snapshot.guidanceMessage && !status.warning
            && status.snapshot.guidanceMessage.key !== "guidance.access-limited"
        text: status.snapshot.guidanceMessage ? strings.message(status.snapshot.guidanceMessage) : ""
    }
    PlainInlineMessage {
        objectName: "scanGuidanceWarning"
        Layout.fillWidth: true
        visible: !!status.snapshot.errorMessage
        type: status.snapshot.errorMessage ? Kirigami.MessageType.Error : Kirigami.MessageType.Warning
        plainText: status.snapshot.guidanceMessage ? strings.message(status.snapshot.guidanceMessage) : ""
    }
    Controls.Button {
        id: failedChooser
        objectName: "failedChooseFolder"
        onVisibleChanged: status.restoreActionFocus()
        onActiveFocusChanged: if (activeFocus) status.restoreActionFocus()
        Layout.maximumWidth: status.width
        visible: !!status.snapshot.failedWithoutResults
        enabled: !(status.snapshot.gathered || {}).running
        text: strings.actionText("failed.choose-another")
        Accessible.name: strings.actionText("failed.choose-another", false)
        icon.name: "document-open-folder"
        Accessible.description: strings.text("scan-folder.tooltip")
        PlainToolTip {
            visible: parent.hovered || parent.activeFocus
            text: strings.text("scan-folder.tooltip")
        }
        onClicked: status.chooseFolder()
    }
}
