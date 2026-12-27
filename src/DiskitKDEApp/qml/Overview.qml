import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: overview
    property var volumes: session.volumes
    property bool followLinks: false
    property bool crossVolumes: false
    property bool dragActive: false
    property Item scanOptions: null
    readonly property Item scanOptionsHost: optionsHost
    signal chooseFolder
    function capacityText(volume) {
        const capacity = volume.capacity || ({});
        return capacity.usedBytes !== undefined ? strings.format("volume.capacity", [strings.bytes(capacity.usedBytes), strings.bytes(capacity.freeBytes)]) : strings.text("volume.capacity-unavailable");
    }
    function availableText(volume) {
        const capacity = volume.capacity || ({});
        return capacity.availableBytes !== undefined ? strings.format("volume.available", [strings.bytes(capacity.availableBytes)]) : "";
    }
    function metadataText(volume) {
        return volume.home ? strings.text("overview.home.help")
            : strings.message({key: "volume.metadata", arguments: {
                format: volume.format || strings.text("volume.format-unknown"),
                access: strings.text(volume.readOnly ? "volume.read-only" : "volume.read-write"),
                location: strings.text("volume." + (volume.location || "unknown"))}});
    }
    // A card's texts that wrap need the widest word of any card's: they break
    // between words, never inside one, their smallest presentation (at no
    // width they painted past the card). Taken from every volume, not the
    // cards the view has made, so the need does not change as it scrolls.
    Controls.Label { id: cardTextMetrics; visible: false; Accessible.ignored: true }
    FontMetrics { id: cardText; font: cardTextMetrics.font }
    readonly property real cardTextNeed: {
        // advanceWidth() does not notify: read the font, so the need follows
        // a font change (at a larger font the words broke inside).
        void cardText.font;
        let widest = 0;
        for (const volume of volumes || [])
            for (const text of [metadataText(volume), capacityText(volume), availableText(volume)])
                for (const word of text.split(/\s+/))
                    widest = Math.max(widest, cardText.advanceWidth(word));
        return Math.ceil(widest);
    }
    function focusChooser() {
        dropTarget.forceActiveFocus(Qt.TabFocusReason);
    }
    // The heading, the drop target, the access help and the scan options stay
    // in view; only the volume cards scroll, inside their own view, which
    // keeps one row of cards: with them, the page's need (M12).
    spacing: 0
    ColumnLayout {
        Layout.fillWidth: true
        spacing: Kirigami.Units.largeSpacing
        Kirigami.Heading {
            Layout.fillWidth: true
            text: strings.text("overview.title")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
        Controls.Label {
            Layout.fillWidth: true
            text: strings.text("overview.description")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
        GridLayout {
            Layout.fillWidth: true
            Layout.topMargin: Kirigami.Units.largeSpacing
            Layout.bottomMargin: Kirigami.Units.largeSpacing
            columns: volumeRows.columns
            columnSpacing: volumeRows.cardSpacing
            rowSpacing: Kirigami.Units.largeSpacing
            Controls.ItemDelegate {
                id: dropTarget
                objectName: "overviewDropTarget"
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                padding: Kirigami.Units.largeSpacing * 2
                highlighted: overview.dragActive
                text: strings.text("overview.drop")
                Accessible.role: Accessible.Button
                Accessible.name: text
                Accessible.description: strings.text("scan-folder.tooltip")
                Accessible.onPressAction: overview.chooseFolder()
                onClicked: overview.chooseFolder()
                contentItem: ColumnLayout {
                    spacing: Kirigami.Units.largeSpacing
                    Rectangle {
                        Layout.alignment: Qt.AlignHCenter
                        implicitWidth: Kirigami.Units.iconSizes.large
                        implicitHeight: implicitWidth
                        radius: width / 2
                        color: "transparent"
                        border.color: Kirigami.Theme.highlightColor
                        border.width: 2
                        Kirigami.Icon {
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            source: "list-add"
                            color: Kirigami.Theme.highlightColor
                        }
                    }
                    Controls.Label {
                        Layout.fillWidth: true
                        text: dropTarget.text
                        textFormat: Text.PlainText
                        font.bold: true
                        wrapMode: Text.Wrap
                        horizontalAlignment: Text.AlignHCenter
                    }
                    Controls.Label {
                        Layout.fillWidth: true
                        text: strings.text("scan-folder.tooltip")
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                        horizontalAlignment: Text.AlignHCenter
                        color: Kirigami.Theme.disabledTextColor
                    }
                }
            }
            ColumnLayout {
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                RowLayout {
                    Layout.fillWidth: true
                    Kirigami.Icon {
                        source: "security-high"
                        implicitWidth: Kirigami.Units.iconSizes.smallMedium
                        implicitHeight: implicitWidth
                    }
                    Kirigami.Heading {
                        objectName: "overviewAccessHeading"
                        Layout.fillWidth: true
                        level: 3
                        text: strings.text("overview.access")
                        textFormat: Text.PlainText
                        wrapMode: Text.Wrap
                    }
                }
                Controls.Label {
                    objectName: "overviewAccessHelp"
                    Layout.fillWidth: true
                    text: strings.text("overview.access.help")
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                }
            }
        }
        Kirigami.Heading {
            Layout.fillWidth: true
            Layout.bottomMargin: Kirigami.Units.largeSpacing
            level: 3
            text: strings.text("overview.locations")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
    }
    Controls.ScrollView {
        Layout.fillWidth: true
        Layout.fillHeight: true
        // One row of cards, each at its own narrowest: the page's need.
        Layout.minimumHeight: topPadding + bottomPadding + volumeRows.cellHeight
        Layout.minimumWidth: leftPadding + rightPadding + volumeRows.cardMinimumWidth + volumeRows.cardSpacing
        contentWidth: availableWidth
        // Nothing scrolls sideways. The Fusion style's undrawn horizontal bar
        // took the hover and presses of the last shown card's bottom.
        Controls.ScrollBar.horizontal.policy: Controls.ScrollBar.AlwaysOff
        GridView {
            id: volumeRows
            objectName: "volumeRows"
            readonly property real cardSpacing: Kirigami.Units.largeSpacing * 2
            // Two columns where two cards fit at their narrowest, one below
            // and while no card is made yet.
            readonly property int columns: cardMinimumWidth > 0 && width >= 2 * (cardMinimumWidth + cardSpacing) ? 2 : 1
            cellWidth: width / columns
            // Wrapped metadata/capacity may be taller in another language. Let
            // native delegates determine the shared row height without clipping.
            // Every card is made, not only those in view, and the cards' height
            // and narrowest width are measured once per frame, after the
            // frame's polish has laid the cards out (a layout's own minimum is
            // current only then, and does not notify), as the window takes its
            // minimum (Main.qml); not bound to the cards: with only some made,
            // or bound, the shared height changed which cards the view made,
            // which changed the height, without end inside one layout pass.
            // The cache holds every card's row: from the cards' count and the
            // measured height, not the view's own content height, which the
            // view estimates again as it lays out (a polish loop).
            // simplified: keeps every volume's card; a volume list too long
            // for that would take each card's height from its data instead.
            cacheBuffer: count * cellHeight
            property real cardHeight: 0
            // A card's icon, padding and Scan button, beside text that wraps.
            property real cardMinimumWidth: 0
            function measureCards() {
                const cards = Array.from(contentItem.children).filter(item => item.objectName.startsWith("volumeRow-"));
                cardHeight = Math.max(0, ...cards.map(item => item.implicitHeight));
                cardMinimumWidth = Math.max(0, ...cards.map(item => item.leftPadding + item.rightPadding
                    + item.contentItem.Layout.minimumWidth));
            }
            Connections {
                target: volumeRows.Window.window
                function onAfterAnimating() { volumeRows.measureCards() }
            }
            cellHeight: cardHeight + cardSpacing
            activeFocusOnTab: true
            keyNavigationEnabled: false
            // Header/footer controls share this view's focus scope. Their
            // unhandled keys must not navigate or activate an older card.
            Keys.enabled: {
                let item = volumeRows.Window.window ? volumeRows.Window.window.activeFocusItem : null;
                if (item === volumeRows) return true;
                while (item) {
                    if (item === volumeRows.currentItem) return true;
                    item = item.parent;
                }
                return false;
            }
            function keepCurrentVisible() {
                if (activeFocus && visible && currentIndex >= 0)
                    positionViewAtIndex(currentIndex, GridView.Contain);
            }
            onHeightChanged: Qt.callLater(keepCurrentVisible)
            onCellWidthChanged: Qt.callLater(keepCurrentVisible)
            onCellHeightChanged: Qt.callLater(keepCurrentVisible)
            Keys.onPressed: event => {
                if (!count || event.modifiers & (Qt.AltModifier | Qt.ControlModifier | Qt.MetaModifier))
                    return;
                let next = currentIndex;
                const page = Math.max(columns, (Math.floor(height / Math.max(1, cellHeight)) - 1) * columns);
                const rtl = effectiveLayoutDirection === Qt.RightToLeft;
                switch (event.key) {
                case Qt.Key_Home:
                    next = 0;
                    break;
                case Qt.Key_End:
                    next = count - 1;
                    break;
                case Qt.Key_PageUp:
                    next = Math.max(0, currentIndex) - page;
                    break;
                case Qt.Key_PageDown:
                    next = Math.max(0, currentIndex) + page;
                    break;
                case Qt.Key_Up:
                    next = currentIndex < 0 ? 0 : currentIndex - columns;
                    break;
                case Qt.Key_Down:
                    next = currentIndex < 0 ? 0 : currentIndex + columns;
                    break;
                case Qt.Key_Left:
                    next = currentIndex < 0 ? 0 : currentIndex + (rtl ? 1 : -1);
                    break;
                case Qt.Key_Right:
                    next = currentIndex < 0 ? 0 : currentIndex + (rtl ? -1 : 1);
                    break;
                default:
                    return;
                }
                currentIndex = Math.max(0, Math.min(count - 1, next));
                positionViewAtIndex(currentIndex, GridView.Contain);
                event.accepted = true;
            }
            currentIndex: -1
            Accessible.role: Accessible.List
            Accessible.name: strings.text("overview.locations")
            Keys.onReturnPressed: {
                if (currentItem)
                    currentItem.scan();
            }
            Keys.onEnterPressed: {
                if (currentItem)
                    currentItem.scan();
            }
            clip: true
            model: overview.volumes
            delegate: Controls.ItemDelegate {
                id: volumeRow
                objectName: "volumeRow-" + index
                required property var modelData
                required property int index
                readonly property string title: modelData.home ? strings.text("overview.home") : modelData.name
                readonly property var capacity: modelData.capacity || ({})
                readonly property bool capacityKnown: capacity.usedBytes !== undefined
                readonly property string capacityText: overview.capacityText(modelData)
                readonly property string availableText: overview.availableText(modelData)
                readonly property string metadataText: overview.metadataText(modelData)
                function scan() {
                    session.start(modelData.path, overview.followLinks, overview.crossVolumes);
                }
                highlighted: GridView.isCurrentItem
                Accessible.onPressAction: scan()
                Accessible.role: Accessible.ListItem
                Accessible.selectable: true
                Accessible.selected: GridView.isCurrentItem
                Accessible.onSelectedChanged: session.announceSelection(volumeRow)
                Accessible.name: strings.message({key: "list.join", arguments: {first: title, second: modelData.root}})
                Accessible.description: modelData.home ? metadataText : strings.join([metadataText, capacityText, availableText])
                onActiveFocusChanged: {
                    if (activeFocus)
                        volumeRows.currentIndex = index;
                }
                // A click only makes the card current (D21), for Enter and Space.
                onClicked: {
                    volumeRows.currentIndex = index;
                    forceActiveFocus(Qt.MouseFocusReason);
                }
                Keys.onSpacePressed: scan()
                width: volumeRows.cellWidth - volumeRows.cardSpacing
                height: volumeRows.cellHeight - volumeRows.cardSpacing
                padding: Kirigami.Units.largeSpacing
                contentItem: ColumnLayout {
                    spacing: Kirigami.Units.smallSpacing
                    RowLayout {
                        Layout.fillWidth: true
                        Layout.maximumHeight: implicitHeight
                        Kirigami.Icon {
                            source: modelData.home ? "user-home" : modelData.location === "provider" ? "folder-network" : "drive-harddisk"
                            implicitWidth: Kirigami.Units.iconSizes.medium
                            implicitHeight: implicitWidth
                        }
                        ColumnLayout {
                            Layout.fillWidth: true
                            Controls.Label {
                                Layout.fillWidth: true
                                textFormat: Text.PlainText
                                text: volumeRow.title
                                font.bold: true
                                elide: Text.ElideMiddle
                            }
                            Controls.Label {
                                Layout.fillWidth: true
                                textFormat: Text.PlainText
                                text: modelData.root
                                elide: Text.ElideMiddle
                                color: volumeRow.highlighted ? volumeRow.palette.highlightedText : Kirigami.Theme.disabledTextColor
                            }
                            Controls.Label {
                                objectName: "volumeMetadata-" + index
                                Layout.fillWidth: true
                                Layout.minimumWidth: overview.cardTextNeed
                                textFormat: Text.PlainText
                                text: volumeRow.metadataText
                                wrapMode: Text.Wrap
                                color: volumeRow.highlighted ? volumeRow.palette.highlightedText : Kirigami.Theme.disabledTextColor
                            }
                        }
                        Controls.Button {
                            text: strings.text("volume.scan")
                            icon.name: "media-playback-start"
                            Accessible.name: volumeRow.modelData.home ? strings.text("overview.scan-home-accessible")
                                : strings.message({key: "volume.scan-accessible", arguments: {root: volumeRow.modelData.root}})
                            onActiveFocusChanged: {
                                if (activeFocus) {
                                    const reason = focusReason;
                                    volumeRows.currentIndex = volumeRow.index;
                                    // GridView focuses its current delegate when selection
                                    // changes; retain focus on the requested native button.
                                    forceActiveFocus(reason);
                                }
                            }
                            onClicked: volumeRow.scan()
                        }
                    }
                    Controls.ProgressBar {
                        objectName: "volumeUsage-" + index
                        Layout.fillWidth: true
                        visible: volumeRow.capacityKnown
                        value: volumeRow.capacityKnown ? Number(volumeRow.capacity.usedBytes) / Number(volumeRow.capacity.capacityBytes) : 0
                        Accessible.name: volumeRow.capacityText
                    }
                    Controls.Label {
                        objectName: "volumeCapacity-" + index
                        Layout.fillWidth: true
                        Layout.minimumWidth: overview.cardTextNeed
                        textFormat: Text.PlainText
                        text: volumeRow.capacityText
                        visible: !volumeRow.modelData.home
                        wrapMode: Text.Wrap
                    }
                    Controls.Label {
                        objectName: "volumeAvailable-" + index
                        Layout.fillWidth: true
                        Layout.minimumWidth: overview.cardTextNeed
                        textFormat: Text.PlainText
                        text: volumeRow.availableText
                        visible: text.length > 0
                        wrapMode: Text.Wrap
                        color: volumeRow.highlighted ? volumeRow.palette.highlightedText : Kirigami.Theme.disabledTextColor
                    }
                    Item {
                        Layout.fillHeight: true
                    }
                }
            }
        }
    }
    ColumnLayout {
        Layout.fillWidth: true
        spacing: Kirigami.Units.smallSpacing
        visible: overview.scanOptions !== null
        Kirigami.Heading {
            Layout.fillWidth: true
            level: 3
            text: strings.text("overview.scan-options")
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
        Item {
            id: optionsHost
            Layout.fillWidth: true
            implicitHeight: overview.scanOptions ? overview.scanOptions.implicitHeight : 0
        }
    }
}
