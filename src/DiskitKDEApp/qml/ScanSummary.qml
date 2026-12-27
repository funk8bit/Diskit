import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

RowLayout {
    id: summary
    required property var snapshot
    readonly property var progress: snapshot.progress || ({})
    signal issueFocusHidden()
    function restoreIssueFocus() {
        Qt.callLater(() => {
            // Rescanning clears issues and hides their button. Preserve a
            // newer focus choice, including native dialog focus restoration.
            if (!issueButton.visible && issueButton.activeFocus) summary.issueFocusHidden()
        })
    }
    function categoryName(category) {
        const keys = {permissionDenied: "permission-denied", vanishedOrReplaced: "changed",
            unsupportedMetadata: "metadata", mountBoundary: "mount-boundary",
            externalSymbolicLink: "external-link", cycleOrReference: "repeated-reference",
            providerSizeOmitted: "provider-size", materializationRequired: "not-materialized",
            arithmeticOverflow: "size-overflow", unexpectedTraversalFailure: "traversal",
            recoverableIO: "filesystem-operation", connectionLost: "connection-lost"}
        return strings.text("issue." + (keys[category] || "other"))
    }
    onProgressChanged: { if (!progress.issues) issueDialog.close() }
    Controls.Label {
        objectName: "scanSummary"
        Layout.fillWidth: true
        textFormat: Text.PlainText
        wrapMode: Text.Wrap
        text: strings.format("status.summary", [strings.bytes(summary.progress.bytes || 0),
            summary.progress.nodes || 0, summary.progress.completedContainers || 0,
            strings.sumCounts(summary.progress.completedContainers || 0, summary.progress.pendingContainers || 0),
            summary.snapshot.revision || 0])
    }
    Controls.ToolButton {
        id: issueButton
        objectName: "scanIssues"
        onVisibleChanged: summary.restoreIssueFocus()
        onActiveFocusChanged: if (activeFocus) summary.restoreIssueFocus()
        visible: summary.progress.issues > 0
        text: strings.message({key: "issues.count", count: summary.progress.issues || 0})
        icon.name: "dialog-warning"
        Accessible.description: strings.text("issues.open")
        Controls.ToolTip.visible: hovered
        Controls.ToolTip.text: strings.text("issues.open")
        onClicked: issueDialog.open()
    }
    Kirigami.Dialog {
        id: issueDialog
        objectName: "issueDialog"
        // Close at once: Kirigami fades a closed dialog out, and this modal
        // one took every press in the window until it was gone.
        exit: null
        parent: Controls.Overlay.overlay
        anchors.centerIn: parent
        modal: true
        title: strings.text("issues.heading")
        preferredWidth: Kirigami.Units.gridUnit * 28
        padding: Kirigami.Units.largeSpacing
        standardButtons: Controls.Dialog.Close
        ColumnLayout {
            implicitWidth: Kirigami.Units.gridUnit * 28
            Controls.Label {
                objectName: "issueExplanation"
                Layout.fillWidth: true
                text: strings.text("issues.explanation")
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
            Repeater {
                model: summary.progress.issueCounts || []
                Controls.Label {
                    required property var modelData
                    objectName: "issueCategory_" + modelData.category
                    Layout.fillWidth: true
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    text: strings.format("issues.category-count", [summary.categoryName(modelData.category), modelData.count])
                }
            }
            Controls.Label {
                objectName: "issueUnavailable"
                Layout.fillWidth: true
                visible: !(summary.progress.issueCounts || []).length
                text: strings.text("issues.unavailable")
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
            }
            Repeater {
                model: summary.progress.recoverableIOCodes || []
                Controls.Label {
                    required property var modelData
                    objectName: "issueCode_" + modelData
                    Layout.fillWidth: true
                    text: strings.filesystemError(modelData)
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                }
            }
        }
    }
}
