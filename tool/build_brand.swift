// Generate all desktop, browser and debug icons from the same geometry.
// From the repository root: swift tool/build_brand.swift
import AppKit

// An open octagon, split into two brackets around a forward slash.
typealias Polygon = [(Int, Int)]
let shapes: [Polygon] = [
  [(28, 5), (15, 5), (3, 17), (3, 47), (15, 59), (21, 59), (23, 51),
   (19, 51), (11, 43), (11, 21), (19, 13), (26, 13)],
  [(43, 5), (49, 5), (61, 17), (61, 47), (49, 59), (36, 59), (38, 51),
   (45, 51), (53, 43), (53, 21), (45, 13), (41, 13)],
  [(34, 16), (42, 16), (30, 48), (22, 48)]
]
let mark = shapes.map { polygon in
  "M" + polygon.map { "\($0.0) \($0.1)" }.joined(separator: "L") + "Z"
}.joined()
let svg = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <path fill="currentColor" d="\(mark)"/>
</svg>

"""
try svg.write(toFile: "assets/branding/logo.svg", atomically: true, encoding: .utf8)

func png(_ side: Int, inset: CGFloat = 2, debug: Bool = false) -> Data {
  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side,
    pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  let context = NSGraphicsContext(bitmapImageRep: bitmap)!
  NSGraphicsContext.current = context
  let cg = context.cgContext
  cg.translateBy(x: 0, y: CGFloat(side))
  cg.scaleBy(x: CGFloat(side) / 64, y: -CGFloat(side) / 64)
  let size = 64 - 2 * inset
  let tile = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: size, height: size),
                          xRadius: size * 0.225, yRadius: size * 0.225)
  func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
      green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
  }
  NSGradient(starting: color(0x252939), ending: color(0x0c0d13))!.draw(in: tile, angle: 80)
  color(0x343747).setStroke()
  tile.lineWidth = 0.45
  tile.stroke()
  let scale = size * (side <= 32 ? 0.81 : 0.745) / 64
  cg.translateBy(x: 32 * (1 - scale), y: 32 * (1 - scale))
  cg.scaleBy(x: scale, y: scale)
  let path = NSBezierPath()
  for polygon in shapes {
    for (i, p) in polygon.enumerated() {
      let point = NSPoint(x: p.0, y: p.1)
      if i == 0 { path.move(to: point) } else { path.line(to: point) }
    }
    path.close()
  }
  NSGradient(starting: color(debug ? 0x98fff1 : 0xffe89b),
             ending: color(debug ? 0x5299fb : 0xffa143))!.draw(in: path, angle: 65)
  NSGraphicsContext.restoreGraphicsState()
  return bitmap.representation(using: .png, properties: [:])!
}

func write(_ data: Data, _ name: String) throws {
  try data.write(to: URL(fileURLWithPath: name))
}
func icon(debug: Bool) -> Data {
  let sizes = [16, 24, 32, 48, 64, 128, 256]
  var data = Data()
  func append<T: FixedWidthInteger>(_ value: T) {
    withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
  }
  append(UInt16(0))
  append(UInt16(1))
  append(UInt16(sizes.count))
  var images = Data()
  for side in sizes {
    let image = png(side, debug: debug)
    let byte = UInt8(side % 256)
    data.append(contentsOf: [byte, byte, 0, 0])
    append(UInt16(1))
    append(UInt16(32))
    append(UInt32(image.count))
    append(UInt32(6 + 16 * sizes.count + images.count))
    images.append(image)
  }
  data.append(images)
  return data
}
try write(png(128), "assets/branding/app_icon.png")
for debug in [false, true] {
  let suffix = debug ? "-Dev" : ""
  for side in [16, 32, 64, 128, 256, 512, 1024] {
    try write(png(side, inset: 6, debug: debug),
      "macos/Runner/Assets.xcassets/AppIcon\(suffix).appiconset/app_icon_\(side).png")
  }
  try write(icon(debug: debug), "windows/runner/resources/app_icon\(debug ? "_dev" : "").ico")
}
for side in [16, 32, 48, 128] {
  try write(png(side), "browser_extension/icons/icon-\(side).png")
}
try write(png(32), "web/favicon.png")
for side in [192, 512] {
  try write(png(side), "web/icons/Icon-\(side).png")
  try write(png(side, inset: 0), "web/icons/Icon-maskable-\(side).png")
}
