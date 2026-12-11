import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Dialog {
    id: root
    title: "Insert Link"
    modal: true
    width: 420
    anchors.centerIn: Overlay.overlay

    property int targetStart: 0
    property int targetEnd: 0
    property bool hasExistingLink: false

    function openFor(start, end, label, url) {
        targetStart = start
        targetEnd = end
        hasExistingLink = url.length > 0
        labelField.text = label
        urlField.text = url.length > 0 ? url : "https://"
        open()
        urlField.forceActiveFocus()
    }

    ColumnLayout {
        width: parent.width
        spacing: 10

        Label {
            text: "Link text"
        }
        TextField {
            id: labelField
            Layout.fillWidth: true
            placeholderText: "link text"
        }

        Label {
            text: "Destination URL"
        }
        TextField {
            id: urlField
            Layout.fillWidth: true
            placeholderText: "https://example.com"
            onAccepted: {
                backend.insertOrUpdateLink(root.targetStart, root.targetEnd, labelField.text, urlField.text)
                root.close()
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 8
            Item { Layout.fillWidth: true }

            Button {
                visible: root.hasExistingLink
                text: "Remove Link"
                onClicked: {
                    backend.removeLink(root.targetStart, root.targetEnd)
                    root.close()
                }
            }

            Button {
                text: "Cancel"
                onClicked: root.close()
            }

            Button {
                text: "Insert Link"
                onClicked: {
                    backend.insertOrUpdateLink(root.targetStart, root.targetEnd, labelField.text, urlField.text)
                    root.close()
                }
            }
        }
    }
}
