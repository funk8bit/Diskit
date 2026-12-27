import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: capacityBar
    required property var capacity
    readonly property bool allocationOverlap: !!capacity.allocationExceedsUsed
    readonly property var segments: [
        {key: "capacity.accounted", bytes: capacity.accountedBytes || 0, color: Kirigami.Theme.highlightColor},
        {key: "capacity.unfinished", bytes: capacity.unfinishedBytes || 0, color: Kirigami.Theme.neutralTextColor},
        {key: "capacity.unaccounted", bytes: capacity.unaccountedBytes || 0, color: Kirigami.Theme.disabledTextColor},
        {key: "capacity.free", bytes: capacity.freeBytes || 0, color: Kirigami.Theme.positiveTextColor}
    ]
    Row {
        Layout.fillWidth: true
        Layout.preferredHeight: Kirigami.Units.smallSpacing * 2
        Repeater {
            model: capacityBar.segments
            Rectangle {
                required property var modelData
                objectName: modelData.key + ".segment"
                width: parent.width * modelData.bytes / Math.max(1, capacityBar.capacity.capacityBytes || 0)
                height: parent.height
                color: modelData.color
            }
        }
    }
    Controls.ScrollView {
        id: legendScroll
        objectName: "capacityLegend"
        Layout.fillWidth: true
        Layout.preferredHeight: legend.implicitHeight
        contentWidth: availableWidth
        contentHeight: legend.implicitHeight
        clip: true
        activeFocusOnTab: contentHeight > availableHeight
        Accessible.onScrollDownAction: legendScroll.Controls.ScrollBar.vertical.increase()
        Accessible.onScrollUpAction: legendScroll.Controls.ScrollBar.vertical.decrease()
        Accessible.name: strings.message({key: "capacity.accessible-description", arguments: {
            accounted: strings.bytes(capacityBar.capacity.accountedBytes || 0),
            unfinished: strings.bytes(capacityBar.capacity.unfinishedBytes || 0),
            unaccounted: strings.bytes(capacityBar.capacity.unaccountedBytes || 0),
            free: strings.bytes(capacityBar.capacity.freeBytes || 0)}})
            + (capacityBar.allocationOverlap ? "\n" + strings.text("capacity.overlap-explanation") : "")
        Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
        Flow {
            id: legend
            width: legendScroll.availableWidth
            spacing: Kirigami.Units.largeSpacing
            Repeater {
                model: capacityBar.segments
                Controls.Label {
                    required property var modelData
                    objectName: modelData.key
                    visible: modelData.bytes > 0
                    width: Math.min(implicitWidth, legend.width)
                    wrapMode: Text.Wrap
                    textFormat: Text.PlainText
                    text: strings.message({key: "capacity.segment", arguments: {
                        label: strings.text(modelData.key), size: strings.bytes(modelData.bytes)}})
                    Accessible.name: text
                }
            }
            Controls.Label {
                objectName: "capacityOverlap"
                visible: capacityBar.allocationOverlap
                width: Math.min(implicitWidth, legend.width)
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: strings.text("capacity.overlap-explanation")
                color: Kirigami.Theme.neutralTextColor
                Accessible.name: text
            }
        }
    }
}
