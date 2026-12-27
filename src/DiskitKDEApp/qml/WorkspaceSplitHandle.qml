import QtQuick
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami

Rectangle {
    required property bool vertical
    required property string label
    signal adjust(real delta)
    implicitWidth: 8
    implicitHeight: 8
    activeFocusOnTab: true
    color: activeFocus || Controls.SplitHandle.pressed ? Kirigami.Theme.focusColor
        : Controls.SplitHandle.hovered ? Kirigami.Theme.hoverColor : Kirigami.Theme.backgroundColor
    Accessible.role: Accessible.Separator
    Accessible.name: label
    Accessible.description: strings.text("workspace.resize-help")
    Keys.onPressed: event => {
        // Modified arrows belong to window shortcuts such as Alt+Left/Right history.
        if (event.modifiers & (Qt.AltModifier | Qt.ControlModifier | Qt.MetaModifier)) return
        let delta = 0
        if (vertical && event.key === Qt.Key_Up) delta = -0.05
        else if (vertical && event.key === Qt.Key_Down) delta = 0.05
        else if (!vertical && event.key === Qt.Key_Left) delta = LayoutMirroring.enabled ? 0.05 : -0.05
        else if (!vertical && event.key === Qt.Key_Right) delta = LayoutMirroring.enabled ? -0.05 : 0.05
        if (delta !== 0) { adjust(delta); event.accepted = true }
    }
}
