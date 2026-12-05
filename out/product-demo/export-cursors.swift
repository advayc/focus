import AppKit

_ = NSApplication.shared
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
struct CursorGeometry: Codable {
    let width: Double
    let height: Double
    let x: Double
    let y: Double
}
var geometry: [String: CursorGeometry] = [:]
for (name, cursor) in [("arrow", NSCursor.arrow), ("hand", NSCursor.pointingHand)] {
    let image = cursor.image
    let bitmap = image.representations.compactMap { $0 as? NSBitmapImageRep }
        .max { $0.pixelsWide < $1.pixelsWide }!
    let png = bitmap.representation(using: .png, properties: [:])!
    try png.write(to: directory.appendingPathComponent("cursor-\(name).png"))
    geometry[name] = CursorGeometry(width: image.size.width, height: image.size.height,
                                    x: cursor.hotSpot.x, y: cursor.hotSpot.y)
}
try JSONEncoder().encode(geometry).write(to: directory.appendingPathComponent("cursor-geometry.json"))
