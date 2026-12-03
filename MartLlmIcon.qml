import QtQuick
import qs.Commons
import qs.Commons as Commons

// Native vector rendering of the MartLLM routing-fork mark (matching the
// official martllm.com SVG geometry) so it stays razor-sharp at small bar
// sizes and follows Omarchy theme colors live.
Item {
  id: root

  property real iconSize: Style.bar.iconSize
  property color color: Commons.Color.foreground
  property color badgeColor: Commons.Color.urgent
  property bool warning: false

  width: iconSize
  height: iconSize
  implicitWidth: iconSize
  implicitHeight: iconSize

  onColorChanged: canvas.requestPaint()
  onWidthChanged: canvas.requestPaint()
  onHeightChanged: canvas.requestPaint()

  Canvas {
    id: canvas
    anchors.fill: parent
    antialiasing: true

    onPaint: {
      var ctx = getContext("2d")
      ctx.reset()
      var w = width
      var h = height
      if (w <= 0 || h <= 0) return

      // Map viewBox [6.9, 7, 20, 20] into [0..w, 0..h]
      var scale = Math.min(w, h) / 20.0
      var ox = (w - 20.0 * scale) / 2.0 - 6.9 * scale
      var oy = (h - 20.0 * scale) / 2.0 - 7.0 * scale

      function px(x) { return ox + x * scale }
      function py(y) { return oy + y * scale }

      ctx.strokeStyle = root.color
      ctx.fillStyle = root.color
      ctx.lineWidth = Math.max(1.3, 2.0 * scale)
      ctx.lineCap = "round"
      ctx.lineJoin = "round"

      // Stem + upper and lower routing branches
      ctx.beginPath()
      ctx.moveTo(px(9.5), py(16.0))
      ctx.lineTo(px(13.0), py(16.0))
      ctx.lineTo(px(18.0), py(11.0))
      ctx.moveTo(px(13.0), py(16.0))
      ctx.lineTo(px(18.0), py(21.0))
      ctx.stroke()

      // Left filled origin node
      ctx.beginPath()
      ctx.arc(px(10.0), py(16.0), 2.3 * scale, 0, Math.PI * 2)
      ctx.fill()

      // Right upper hollow node
      ctx.beginPath()
      ctx.arc(px(23.0), py(13.0), 2.8 * scale, 0, Math.PI * 2)
      ctx.stroke()

      // Right lower hollow node
      ctx.beginPath()
      ctx.arc(px(23.0), py(21.0), 2.8 * scale, 0, Math.PI * 2)
      ctx.stroke()
    }
  }

  Rectangle {
    visible: root.warning
    width: Math.max(5, Math.round(root.iconSize * 0.36))
    height: width
    radius: width / 2
    color: root.badgeColor
    anchors.right: parent.right
    anchors.bottom: parent.bottom
  }
}
