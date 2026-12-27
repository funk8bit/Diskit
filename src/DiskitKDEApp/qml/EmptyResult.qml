import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Controls.ScrollView {
    id: root
    objectName: "emptyResult"
    signal chooseFolder()
    function focusChooser() { emptyChooser.forceActiveFocus(Qt.TabFocusReason) }
    contentWidth: availableWidth
    clip: true
    Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
    ColumnLayout {
        width: root.availableWidth
        spacing: Kirigami.Units.largeSpacing
        Kirigami.Icon {
            Layout.alignment: Qt.AlignHCenter
            Layout.topMargin: Kirigami.Units.largeSpacing
            Layout.preferredWidth: Kirigami.Units.iconSizes.large
            Layout.preferredHeight: Kirigami.Units.iconSizes.large
            source: "folder-open"
            Accessible.ignored: true
        }
        Kirigami.Heading {
            objectName: "emptyTitle"
            Layout.fillWidth: true
            text: strings.text("empty.title")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
        }
        Controls.Label {
            objectName: "emptyDescription"
            Layout.fillWidth: true
            text: strings.text("empty.description")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
        }
        Controls.Button {
            id: emptyChooser
            objectName: "emptyChooseFolder"
            Layout.alignment: Qt.AlignHCenter
            Layout.maximumWidth: root.availableWidth
            text: strings.actionText("empty.choose-another")
            Accessible.name: strings.actionText("empty.choose-another", false)
            icon.name: "document-open-folder"
            enabled: !(session.snapshot.gathered || {}).running
            onClicked: root.chooseFolder()
        }
        Controls.Label {
            objectName: "emptyCompletion"
            Layout.fillWidth: true
            text: strings.text("empty.completion")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
            horizontalAlignment: Text.AlignHCenter
        }
    }
}
