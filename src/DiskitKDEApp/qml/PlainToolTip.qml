import QtQuick
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami

Controls.ToolTip {
    id: tip
    // Paths and filenames are literal data, including markup and ampersands.
    // Keep the native tooltip frame, timing and palette with a plain label.
    width: Math.min(implicitWidth, Kirigami.Units.gridUnit * 20,
        parent && parent.Window.window ? parent.Window.window.width - 2 * margins : implicitWidth)
    // Close at once: the Plasma style fades a closing tooltip out, and it
    // took the presses within it until it was gone, so a press on what it
    // covered did nothing (as with WorkspaceToolTip).
    exit: null
    contentItem: Controls.Label {
        text: tip.text
        textFormat: Text.PlainText
        wrapMode: Text.Wrap
    }
}
