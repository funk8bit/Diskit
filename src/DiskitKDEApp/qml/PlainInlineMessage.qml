import QtQuick
import org.kde.kirigami as Kirigami

Kirigami.InlineMessage {
    id: message
    property alias plainText: message.text
    // InlineMessage has no textFormat API. Configure its native selectable
    // text control through its public Qt properties, without replacing the
    // native content layout. This also keeps its exported StaticText name plain.
    readonly property var textControl: findTextControl(contentItem)
    function findTextControl(item) {
        if (!item) return null
        if (item.textFormat !== undefined && item.selectByMouse !== undefined) return item
        for (const child of item.children) {
            const result = findTextControl(child)
            if (result) return result
        }
        return null
    }
    Binding {
        target: message.textControl
        property: "textFormat"
        value: TextEdit.PlainText
    }
}
