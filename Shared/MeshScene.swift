//
//  MeshScene.swift
//  SlicerCompanion
//
//  Builds a SceneKit scene (and offscreen snapshots) from a parsed 3MF mesh.
//

import AppKit
import Metal
import SceneKit
import simd

public enum MeshScene {
    /// Vertical field of view of the preview camera, degrees.
    static let fieldOfView: CGFloat = 30
    static let azimuth: Float = 35 * .pi / 180
    static let elevation: Float = 30 * .pi / 180

    /// Builds the scene. The model hangs under a node rotated -90 degrees about X
    /// (3MF is Z-up, SceneKit Y-up); the camera is named `"camera"`.
    ///
    /// `aspect` is width / height of the view the scene will be shown in; the camera
    /// distance is chosen so the model's vertices fit both FOVs with a 10% margin.
    public static func make(from mesh: ThreeMFMesh, aspect: CGFloat = 1) -> SCNScene {
        let scene = SCNScene()
        let root = scene.rootNode

        let model = SCNNode()
        model.name = "model"
        model.eulerAngles.x = -.pi / 2
        for part in mesh.parts {
            let node = SCNNode(geometry: geometry(for: part))
            node.name = "part"
            model.addChildNode(node)
        }
        root.addChildNode(model)

        // Bounds in scene (Y-up) space: (x, y, z) -> (x, z, -y).
        let lo = mesh.boundsMin, hi = mesh.boundsMax
        let centre3MF = (lo + hi) / 2
        let centre = SIMD3<Float>(centre3MF.x, centre3MF.z, -centre3MF.y)
        let target = SCNNode()
        target.name = "target"
        target.simdPosition = centre
        root.addChildNode(target)

        // View basis. `toCamera` points from the target to the camera.
        let toCamera = SIMD3<Float>(
            sin(azimuth) * cos(elevation), sin(elevation), cos(azimuth) * cos(elevation))
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), toCamera))
        let up = simd_cross(toCamera, right)
        let tanV = tan(Float(fieldOfView) / 2 * .pi / 180)
        let tanH = tanV * Float(max(aspect, 0.01))
        // Fit the actual vertices: view-space coordinates (right, up, toward camera)
        // relative to the bounds centre, gathered in one pass.
        var vx = [Float](), vy = [Float](), vz = [Float]()
        let total = mesh.parts.reduce(0) { $0 + $1.vertices.count }
        vx.reserveCapacity(total); vy.reserveCapacity(total); vz.reserveCapacity(total)
        for part in mesh.parts {
            for p in part.vertices {
                let q = SIMD3<Float>(p.x, p.z, -p.y) - centre
                vx.append(simd_dot(q, right))
                vy.append(simd_dot(q, up))
                vz.append(simd_dot(q, toCamera))
            }
        }
        let fit = fitFraming(x: vx, y: vy, z: vz, tanH: tanH, tanV: tanV)
        let distance = fit.distance
        let focus = centre + fit.shiftX * right + fit.shiftY * up
        target.simdPosition = focus
        let radius = max(simd_length(hi - lo) / 2, 0.001)

        let camera = SCNCamera()
        camera.fieldOfView = fieldOfView
        camera.zNear = Double(max(distance - radius * 1.5, distance * 0.01))
        camera.zFar = Double(distance + radius * 2)
        // Initial range above is tight; let SceneKit widen it as the user zooms/orbits.
        camera.automaticallyAdjustsZRange = true
        let cameraNode = SCNNode()
        cameraNode.name = "camera"
        cameraNode.camera = camera
        cameraNode.simdPosition = focus + distance * toCamera
        let look = SCNLookAtConstraint(target: target)
        look.isGimbalLockEnabled = true
        cameraNode.constraints = [look]
        root.addChildNode(cameraNode)

        // Key: upper-left-front. Fill: opposite side at 35%. Ambient 20%.
        root.addChildNode(
            directionalLight(name: "key", intensity: 1000, from: SIMD3(-1, 1, 1), around: centre))
        root.addChildNode(
            directionalLight(name: "fill", intensity: 350, from: SIMD3(1, 0.3, -0.4), around: centre))
        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 200
        let ambientNode = SCNNode()
        ambientNode.name = "ambient"
        ambientNode.light = ambient
        root.addChildNode(ambientNode)

        return scene
    }

    /// Renders the scene offscreen at `size` pixels with 4x multisampling.
    public static func snapshot(of mesh: ThreeMFMesh, size: CGSize, background: NSColor) -> CGImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let scene = make(from: mesh, aspect: size.height > 0 ? size.width / size.height : 1)
        scene.background.contents = background
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = scene.rootNode.childNode(withName: "camera", recursively: false)
        let image = renderer.snapshot(
            atTime: 0, with: size, antialiasingMode: .multisampling4X)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: Helpers

    /// Finds the view-plane shift (sx, sy) and camera distance that centre the projected
    /// silhouette and fit it inside both FOVs with a 10% margin. Coordinates are relative to
    /// the shift origin; `z` points toward the camera.
    static func fitFraming(
        x: [Float], y: [Float], z: [Float], tanH: Float, tanV: Float
    ) -> (shiftX: Float, shiftY: Float, distance: Float) {
        let full = x.count
        guard full > 0 else { return (0, 0, 1) }
        let margin: Float = 1.1

        // Iterating over every vertex is slow for big meshes, and only silhouette-extreme
        // vertices matter. Keep the min/max x and y of each of 256 depth slabs as candidates;
        // the final distance is still computed exactly over all vertices.
        var cx = x, cy = y, cz = z
        if full > 4096 {
            var zLo = Float.infinity, zHi = -Float.infinity
            z.withUnsafeBufferPointer { zp in
                for v in zp { zLo = min(zLo, v); zHi = max(zHi, v) }
            }
            let bins = 256
            var scale: Float = 0
            if zLo.isFinite, zHi.isFinite, zHi > zLo {
                let s = Float(bins - 1) / (zHi - zLo)
                scale = s.isFinite ? s : 0
            }
            var ext = [Int](repeating: -1, count: bins * 4)  // maxX, minX, maxY, minY
            x.withUnsafeBufferPointer { xp in
                y.withUnsafeBufferPointer { yp in
                    z.withUnsafeBufferPointer { zp in
                        ext.withUnsafeMutableBufferPointer { e in
                            var best = [Float](repeating: 0, count: bins * 4)
                            best.withUnsafeMutableBufferPointer { bv in
                                for i in 0..<full {
                                    let f = (zp[i] - zLo) * scale
                                    let bin = f.isFinite ? min(max(Int(min(max(f, 0), Float(bins - 1))), 0), bins - 1) : 0
                                    let k = bin * 4
                                    let xv = xp[i], yv = yp[i]
                                    if e[k] < 0 || xv > bv[k] { e[k] = i; bv[k] = xv }
                                    if e[k + 1] < 0 || xv < bv[k + 1] { e[k + 1] = i; bv[k + 1] = xv }
                                    if e[k + 2] < 0 || yv > bv[k + 2] { e[k + 2] = i; bv[k + 2] = yv }
                                    if e[k + 3] < 0 || yv < bv[k + 3] { e[k + 3] = i; bv[k + 3] = yv }
                                }
                            }
                        }
                    }
                }
            }
            let keep = Set(ext.filter { $0 >= 0 }).sorted()
            cx = keep.map { x[$0] }
            cy = keep.map { y[$0] }
            cz = keep.map { z[$0] }
        }
        let n = cx.count

        func distance(_ x: [Float], _ y: [Float], _ z: [Float], _ sx: Float, _ sy: Float) -> Float {
            var d: Float = 0.01
            let kx = margin / tanH, ky = margin / tanV
            x.withUnsafeBufferPointer { xp in
                y.withUnsafeBufferPointer { yp in
                    z.withUnsafeBufferPointer { zp in
                        for i in 0..<xp.count {
                            d = max(d, zp[i] + abs(xp[i] - sx) * kx, zp[i] + abs(yp[i] - sy) * ky)
                        }
                    }
                }
            }
            return d
        }

        var sx: Float = 0, sy: Float = 0
        for _ in 0..<8 {
            let d = distance(cx, cy, cz, sx, sy)
            // Extremes of the projection at that distance, then re-centre on them.
            var xa = 0, xb = 0, ya = 0, yb = 0
            var uMax = -Float.infinity, uMin = Float.infinity
            var vMax = -Float.infinity, vMin = Float.infinity
            for i in 0..<n {
                let w = 1 / max(d - cz[i], 1e-6)
                let u = (cx[i] - sx) * w, v = (cy[i] - sy) * w
                if u > uMax { uMax = u; xa = i }
                if u < uMin { uMin = u; xb = i }
                if v > vMax { vMax = v; ya = i }
                if v < vMin { vMin = v; yb = i }
            }
            func centred(_ a: Float, _ za: Float, _ b: Float, _ zb: Float) -> Float {
                let wa = d - za, wb = d - zb
                return (a * wb + b * wa) / (wa + wb)
            }
            let nx = centred(cx[xa], cz[xa], cx[xb], cz[xb])
            let ny = centred(cy[ya], cz[ya], cy[yb], cz[yb])
            let moved = abs(nx - sx) + abs(ny - sy)
            sx = nx; sy = ny
            if moved < 1e-4 * d { break }
        }
        return (sx, sy, distance(x, y, z, sx, sy))
    }

    private static func directionalLight(
        name: String, intensity: CGFloat, from direction: SIMD3<Float>, around centre: SIMD3<Float>
    ) -> SCNNode {
        let light = SCNLight()
        light.type = .directional
        light.intensity = intensity
        let node = SCNNode()
        node.name = name
        node.light = light
        node.simdPosition = centre + direction
        node.look(at: SCNVector3(centre.x, centre.y, centre.z))
        return node
    }

    private static func geometry(for part: MeshPart) -> SCNGeometry {
        let v = part.vertices
        var normals = [SIMD3<Float>]()
        normals.reserveCapacity(v.count)
        var i = 0
        while i + 2 < v.count {
            let n = simd_normalize(simd_cross(v[i + 1] - v[i], v[i + 2] - v[i]))
            let safe = n.x.isFinite && n.y.isFinite && n.z.isFinite ? n : SIMD3<Float>(0, 0, 1)
            normals.append(contentsOf: [safe, safe, safe])
            i += 3
        }
        let positionData = v.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = normals.withUnsafeBufferPointer { Data(buffer: $0) }
        let stride = MemoryLayout<SIMD3<Float>>.stride
        let positions = SCNGeometrySource(
            data: positionData, semantic: .vertex, vectorCount: v.count,
            usesFloatComponents: true, componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0, dataStride: stride)
        let normalSource = SCNGeometrySource(
            data: normalData, semantic: .normal, vectorCount: normals.count,
            usesFloatComponents: true, componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0, dataStride: stride)
        let indices = (0..<UInt32(v.count)).map { $0 }
        let element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [positions, normalSource], elements: [element])

        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        material.metalness.contents = 0.0
        material.roughness.contents = 0.55
        let c = part.color
        material.diffuse.contents = NSColor(
            srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
        // Floor the alpha so fully transparent (#RRGGBB00) parts stay visible.
        if c.w < 1 { material.transparency = CGFloat(max(c.w, 0.15)) }
        geometry.materials = [material]
        return geometry
    }
}
