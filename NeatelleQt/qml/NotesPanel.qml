import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Rectangle {
    id: root
    color: backend.darkMode ? "#0d0d0f" : "#f0f0ec"

    property string pendingDeleteId: ""
    property string pendingDeleteTitle: ""

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        // Header ("Notes" + Compose icon, sits cleanly below traffic lights)
        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: Qt.platform.os === "osx" ? 48 : 18
            Layout.bottomMargin: 12
            Layout.leftMargin: 18
            Layout.rightMargin: 18

            Label {
                text: "Notes"
                font.pixelSize: 16
                font.weight: Font.Medium
                color: backend.darkMode ? "#b8ffffff" : "#18181b"
                Layout.fillWidth: true
            }

            Rectangle {
                width: 34
                height: 34
                radius: 8
                color: composeHover.containsMouse ? (backend.darkMode ? "#14ffffff" : "#10000000") : "transparent"

                Canvas {
                    anchors.centerIn: parent
                    width: 18
                    height: 18
                    onPaint: {
                        var ctx = getContext("2d")
                        ctx.reset()
                        ctx.strokeStyle = backend.darkMode ? "#b8ffffff" : "#18181b"
                        ctx.lineWidth = 1.4
                        ctx.lineCap = "round"
                        ctx.lineJoin = "round"
                        ctx.beginPath()
                        ctx.moveTo(9, 3)
                        ctx.lineTo(4, 3)
                        ctx.quadraticCurveTo(2.5, 3, 2.5, 4.5)
                        ctx.lineTo(2.5, 14)
                        ctx.quadraticCurveTo(2.5, 15.5, 4, 15.5)
                        ctx.lineTo(13.5, 15.5)
                        ctx.quadraticCurveTo(15, 15.5, 15, 14)
                        ctx.lineTo(15, 9)
                        ctx.stroke()
                        ctx.beginPath()
                        ctx.moveTo(14.5, 2.5)
                        ctx.lineTo(15.5, 3.5)
                        ctx.lineTo(8.5, 10.5)
                        ctx.lineTo(7, 11)
                        ctx.lineTo(7.5, 9.5)
                        ctx.closePath()
                        ctx.stroke()
                    }
                }

                MouseArea {
                    id: composeHover
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: backend.createNote()
                }
            }
        }

        ListView {
            id: notesList
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.leftMargin: 12
            Layout.rightMargin: 12
            clip: true
            spacing: 2
            model: backend.notes

            delegate: Rectangle {
                required property var modelData
                width: notesList.width
                height: 44
                radius: 13
                color: modelData.active
                    ? (backend.darkMode ? "#17ffffff" : "#12000000")
                    : "transparent"

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 14
                    anchors.rightMargin: 14
                    spacing: 8

                    Canvas {
                        width: 14
                        height: 16
                        onPaint: {
                            var ctx = getContext("2d")
                            ctx.reset()
                            ctx.strokeStyle = backend.darkMode ? "#8cffffff" : "#71717a"
                            ctx.lineWidth = 1.2
                            ctx.lineJoin = "round"
                            ctx.beginPath()
                            ctx.moveTo(3, 1.5)
                            ctx.lineTo(9, 1.5)
                            ctx.lineTo(12, 4.5)
                            ctx.lineTo(12, 14.5)
                            ctx.lineTo(3, 14.5)
                            ctx.closePath()
                            ctx.stroke()
                            ctx.beginPath()
                            ctx.moveTo(5, 8)
                            ctx.lineTo(10, 8)
                            ctx.moveTo(5, 11)
                            ctx.lineTo(10, 11)
                            ctx.stroke()
                        }
                    }

                    Label {
                        text: modelData.title
                        font.pixelSize: 15
                        font.weight: modelData.active ? Font.Medium : Font.Normal
                        color: modelData.active
                            ? (backend.darkMode ? "#f2ffffff" : "#18181b")
                            : (backend.darkMode ? "#a3ffffff" : "#52525b")
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                    }

                    Label {
                        visible: modelData.pinned
                        text: "📌"
                        font.pixelSize: 10
                        color: backend.darkMode ? "#8cffffff" : "#71717a"
                    }

                    Label {
                        text: modelData.timeLabel
                        font.pixelSize: 11
                        color: backend.darkMode ? "#6bffffff" : "#71717a"
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    acceptedButtons: Qt.LeftButton | Qt.RightButton
                    onClicked: function(mouse) {
                        if (mouse.button === Qt.RightButton) {
                            rowMenu.noteId = modelData.id
                            rowMenu.noteTitle = modelData.title
                            rowMenu.notePinned = modelData.pinned
                            rowMenu.popup()
                        } else {
                            backend.selectNote(modelData.id)
                        }
                    }
                }
            }
        }
    }

    Menu {
        id: rowMenu
        property string noteId: ""
        property string noteTitle: ""
        property bool notePinned: false

        MenuItem {
            text: rowMenu.notePinned ? "Unpin Note" : "Pin Note"
            onTriggered: backend.togglePin(rowMenu.noteId, !rowMenu.notePinned)
        }
        MenuSeparator {}
        MenuItem {
            text: "Delete Note"
            onTriggered: {
                root.pendingDeleteId = rowMenu.noteId
                root.pendingDeleteTitle = rowMenu.noteTitle
                deleteDialog.open()
            }
        }
    }

    Dialog {
        id: deleteDialog
        title: "Delete this note?"
        modal: true
        anchors.centerIn: Overlay.overlay
        standardButtons: Dialog.Cancel | Dialog.Ok

        Label {
            text: "\"" + root.pendingDeleteTitle + "\" will be permanently deleted."
            wrapMode: Text.Wrap
        }

        onAccepted: backend.deleteNote(root.pendingDeleteId)
    }
}
