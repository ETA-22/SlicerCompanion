// mesh-render: renders 3MF files to PNG for checking the 3D preview look.
// Usage: mesh-render <out-dir> <file.3mf>...

import AppKit
import Foundation
import SlicerCompanionLib

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write(Data("usage: mesh-render <out-dir> <file.3mf>...\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

var failures = 0
for path in args.dropFirst(2) {
    let url = URL(fileURLWithPath: path)
    let name = url.deletingPathExtension().lastPathComponent
    let start = Date()
    do {
        let mesh = try ThreeMFMeshParser.parse(zipData: Data(contentsOf: url))
        guard
            let image = MeshScene.snapshot(
                of: mesh, size: CGSize(width: 1024, height: 1024),
                background: NSColor(srgbRed: 0.93, green: 0.93, blue: 0.94, alpha: 1)),
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else {
            print("\(name): render failed")
            failures += 1
            continue
        }
        try png.write(to: outDir.appendingPathComponent("\(name).png"))
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        print("\(name): \(mesh.triangleCount) triangles, \(mesh.parts.count) parts, \(ms) ms")
    } catch {
        print("\(name): \(error)")
        failures += 1
    }
}
exit(failures == 0 ? 0 : 1)
