import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Dialog {
    id: root
    title: "Writing Preferences"
    modal: true
    width: 440
    anchors.centerIn: Overlay.overlay
    standardButtons: Dialog.Close

    ColumnLayout {
        width: parent.width
        spacing: 12

        Label {
            text: "Font family"
            font.weight: Font.Medium
        }
        ComboBox {
            Layout.fillWidth: true
            model: backend.availableFontFamilies
            currentIndex: Math.max(0, backend.availableFontFamilies.indexOf(backend.fontFamily))
            onActivated: backend.fontFamily = currentText
        }

        Label {
            text: "Font size: " + Math.round(backend.fontSize) + " pt"
        }
        Slider {
            Layout.fillWidth: true
            from: 9
            to: 48
            stepSize: 1
            value: backend.fontSize
            onMoved: backend.fontSize = value
        }

        Label {
            text: "Line spacing: " + Math.round(backend.lineSpacing) + " pt"
        }
        Slider {
            Layout.fillWidth: true
            from: 0
            to: 16
            stepSize: 1
            value: backend.lineSpacing
            onMoved: backend.lineSpacing = value
        }

        Label {
            text: "Paragraph spacing: " + Math.round(backend.paragraphSpacing) + " pt"
        }
        Slider {
            Layout.fillWidth: true
            from: 0
            to: 40
            stepSize: 1
            value: backend.paragraphSpacing
            onMoved: backend.paragraphSpacing = value
        }

        Label {
            text: "Maximum editor width: " + Math.round(backend.editorMaxWidth) + " pt"
        }
        Slider {
            Layout.fillWidth: true
            from: 440
            to: 1600
            stepSize: 20
            value: backend.editorMaxWidth
            onMoved: backend.editorMaxWidth = value
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 12

            ColumnLayout {
                Layout.fillWidth: true
                Label { text: "Text alignment" }
                ComboBox {
                    Layout.fillWidth: true
                    model: ["left", "center", "right", "justified"]
                    currentIndex: Math.max(0, model.indexOf(backend.textAlignment))
                    onActivated: backend.textAlignment = currentText
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                Label { text: "Appearance" }
                ComboBox {
                    Layout.fillWidth: true
                    model: ["system", "light", "dark"]
                    currentIndex: Math.max(0, model.indexOf(backend.appearance))
                    onActivated: backend.appearance = currentText
                }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            Item { Layout.fillWidth: true }
            Button {
                text: "Restore Defaults"
                onClicked: backend.resetPreferences()
            }
        }
    }
}
