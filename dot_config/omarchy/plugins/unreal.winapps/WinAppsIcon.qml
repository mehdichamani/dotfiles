import QtQuick
import qs.Commons
import qs.Ui

// Nerd Font Windows glyph (md-microsoft_windows). The disposable VM gets a
// small clock badge so the three bar states (off / permanent / temporary)
// can be told apart by shape alone, without color.
Item {
  id: root

  property real iconSize: Style.font.icon
  property color color: Color.foreground
  property bool tempBadge: false

  width: iconSize
  height: iconSize
  implicitWidth: iconSize
  implicitHeight: iconSize

  Text {
    anchors.centerIn: parent
    text: "󰖳"
    textFormat: Text.PlainText
    color: root.color
    font.family: Style.font.family
    font.pixelSize: root.iconSize
    horizontalAlignment: Text.AlignHCenter
    verticalAlignment: Text.AlignVCenter
  }

  Rectangle {
    visible: root.tempBadge
    width: Math.max(7, parent.width * 0.46)
    height: width
    radius: height / 2
    color: Color.background
    border.color: root.color
    border.width: 1
    anchors.right: parent.right
    anchors.bottom: parent.bottom

    Text {
      anchors.centerIn: parent
      text: "󰥔"
      textFormat: Text.PlainText
      color: root.color
      font.family: Style.font.family
      font.pixelSize: Math.max(5, parent.height * 0.62)
      horizontalAlignment: Text.AlignHCenter
      verticalAlignment: Text.AlignVCenter
    }
  }
}
