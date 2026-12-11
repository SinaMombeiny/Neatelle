import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ApplicationWindow {
    id: window
    visible: true
    width: 1020
    height: 680
    minimumWidth: 700
    minimumHeight: 480
    title: "Neatelle"
    color: backend.darkMode ? "#000000" : "#fafaf8"

    property bool showsNotes: false

    Shortcut {
        sequences: ["Ctrl+P", "Meta+P"]
        onActivated: window.showsNotes = !window.showsNotes
    }

    Shortcut {
        sequences: ["Ctrl+B", "Meta+B"]
        onActivated: backend.toggleBold(editor.selectionStart, editor.selectionEnd)
    }

    Shortcut {
        sequences: ["Ctrl+L", "Meta+L"]
        onActivated: {
            var info = backend.linkInfoAt(editor.selectionStart, editor.selectionEnd)
            linkDialog.openFor(info.start, info.end, info.label, info.url)
        }
    }

    Shortcut {
        sequences: ["Ctrl+,", "Meta+,"]
        onActivated: preferencesDialog.visible = !preferencesDialog.visible
    }

    Shortcut {
        sequences: ["Ctrl++", "Ctrl+=", "Meta++", "Meta+="]
        onActivated: backend.fontSize = Math.min(48, backend.fontSize + 1)
    }

    Shortcut {
        sequences: ["Ctrl+-", "Meta+-"]
        onActivated: backend.fontSize = Math.max(9, backend.fontSize - 1)
    }

    RowLayout {
        anchors.fill: parent
        spacing: 0

        NotesPanel {
            id: notesPanel
            visible: window.showsNotes
            Layout.fillHeight: true
            Layout.preferredWidth: Math.min(310, window.width * 0.36)
        }

        Rectangle {
            visible: window.showsNotes
            Layout.fillHeight: true
            Layout.preferredWidth: 1
            color: backend.darkMode ? "#14ffffff" : "#18000000"
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            ScrollView {
                id: editorScroll
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                anchors.topMargin: 48
                width: Math.min(Math.max(0, parent.width - 96), backend.editorMaxWidth)
                clip: true

                TextArea {
                    id: editor
                    width: editorScroll.availableWidth
                    wrapMode: TextEdit.Wrap
                    textFormat: TextEdit.PlainText
                    selectByMouse: true
                    color: backend.darkMode ? "#d1d1d1" : "#18181b"
                    selectionColor: "#264f78"
                    selectedTextColor: "#ffffff"
                    background: null
                    padding: 0
                    font.family: backend.fontFamily
                    font.pixelSize: backend.fontSize

                    Component.onCompleted: backend.attachDocument(editor.textDocument)

                    onLinkActivated: function(link) {
                        backend.openUrl(link)
                    }

                    MouseArea {
                        anchors.fill: parent
                        acceptedButtons: Qt.NoButton
                        cursorShape: editor.hoveredLink.length > 0 ? Qt.PointingHandCursor : Qt.IBeamCursor
                    }

                    Connections {
                        target: backend
                        function onSelectionRequested(start, end) {
                            editor.select(start, end)
                            editor.forceActiveFocus()
                        }
                    }
                }
            }
        }
    }

    LinkDialog {
        id: linkDialog
    }

    PreferencesDialog {
        id: preferencesDialog
    }
}
