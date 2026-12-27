import QtQuick
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami

Controls.ToolTip {
    id: tip
    // Keep arbitrarily long literal paths inside the native window. The
    // scrollable body also exposes its complete text to accessibility.
    property Item targetItem: parent
    // mapToItem alone does not track ancestor layout/reparenting in a binding.
    readonly property var ancestorGeometry: {
        const values = []
        for (let item = targetItem; item; item = item.parent)
            values.push(item.x, item.y, item.width, item.height, item.scale, item.rotation)
        return values
    }
    readonly property point anchorOrigin: ancestorGeometry.length && targetItem && targetItem.Window.window
        ? targetItem.mapToItem(targetItem.Window.window.contentItem, 0, 0) : Qt.point(0, 0)
    readonly property bool hovered: pointer.hovered
    HoverHandler { id: pointer; parent: tip.contentItem }
    property real maximumHeight: parent && parent.Window.window
        ? parent.Window.window.height - 2 * margins : 600
    width: Math.min(label.implicitWidth + leftPadding + rightPadding, Kirigami.Units.gridUnit * 30,
        parent && parent.Window.window ? parent.Window.window.width - 2 * margins : implicitWidth)
    height: Math.min(label.implicitHeight + topPadding + bottomPadding, Math.max(40, maximumHeight))
    timeout: -1
    // The callout lies over the next tree rows or map blocks. The Plasma
    // style fades a closing tooltip out, and a popup takes the presses within
    // it until it is gone, so a click on the row or block the pointer moved to
    // did nothing for that long (Kirigami's longDuration, 200 ms at the default
    // animation speed); it closes at once instead.
    exit: null
    contentItem: Flickable {
        clip: true
        contentWidth: width
        contentHeight: label.height
        boundsBehavior: Flickable.StopAtBounds
        Controls.ScrollBar.vertical: Controls.ScrollBar { }
        Controls.Label {
            id: label
            width: parent.width
            text: tip.text
            textFormat: Text.PlainText
            wrapMode: Text.WrapAnywhere
        }
    }
}
