import Metal
import SceneKit
import XCTest

@testable import SlicerCompanionLib

final class MeshSceneTests: XCTestCase {

    /// A 10 mm cube from (0,0,0) to (10,10,10), red.
    private func cube() -> ThreeMFMesh { box([10, 10, 10]) }

    private func box(_ size: SIMD3<Float>) -> ThreeMFMesh {
        let unit: [SIMD3<Float>] = [
            [0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0],
            [0, 0, 1], [1, 0, 1], [1, 1, 1], [0, 1, 1],
        ]
        let p = unit.map { $0 * size }
        // Outward-facing (counter-clockwise from outside) quads.
        let quads = [[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [2, 3, 7, 6], [1, 2, 6, 5], [3, 0, 4, 7]]
        var soup = [SIMD3<Float>]()
        for q in quads {
            soup += [p[q[0]], p[q[1]], p[q[2]], p[q[0]], p[q[2]], p[q[3]]]
        }
        return ThreeMFMesh(
            parts: [MeshPart(color: [1, 0, 0, 1], vertices: soup)],
            boundsMin: [0, 0, 0], boundsMax: size, triangleCount: 12)
    }

    private func pixel(_ img: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
        return px
    }

    func testSnapshot_drawsModelInCentre() throws {
        XCTAssertNotNil(MTLCreateSystemDefaultDevice(), "no Metal device available")
        let img = try XCTUnwrap(
            MeshScene.snapshot(of: cube(), size: CGSize(width: 256, height: 256), background: .white))
        XCTAssertEqual(img.width, 256)
        XCTAssertEqual(img.height, 256)
        XCTAssertNotEqual(pixel(img, 128, 128), pixel(img, 2, 2))
        XCTAssertEqual(pixel(img, 2, 2), [255, 255, 255, 255])
    }

    func testScene_hasCameraFramingBounds() throws {
        let scene = MeshScene.make(from: cube())
        let camera = try XCTUnwrap(scene.rootNode.childNode(withName: "camera", recursively: false))
        XCTAssertNotNil(camera.camera)
        let look = try XCTUnwrap(camera.constraints?.first as? SCNLookAtConstraint)
        let target = try XCTUnwrap(look.target)
        // Cube centre (5,5,5) in Z-up becomes (5,5,-5) in Y-up scene space.
        XCTAssertLessThan(simd_distance(target.simdWorldPosition, SIMD3<Float>(5, 5, -5)), 1)
        XCTAssertGreaterThan(simd_distance(camera.simdWorldPosition, target.simdWorldPosition), 1)
    }

    /// Projected silhouette of the mesh vertices in NDC, as seen by the scene's camera.
    private func ndc(_ mesh: ThreeMFMesh, aspect: CGFloat = 1) throws
        -> (minX: Float, maxX: Float, minY: Float, maxY: Float)
    {
        let scene = MeshScene.make(from: mesh, aspect: aspect)
        let camera = try XCTUnwrap(scene.rootNode.childNode(withName: "camera", recursively: false))
        let target = try XCTUnwrap((camera.constraints?.first as? SCNLookAtConstraint)?.target)
        let pos = camera.simdWorldPosition
        let f = simd_normalize(target.simdWorldPosition - pos)
        let right = simd_normalize(simd_cross(f, SIMD3<Float>(0, 1, 0)))
        let up = simd_cross(right, f)
        let tanV = tan(Float(MeshScene.fieldOfView) / 2 * .pi / 180)
        var r = (minX: Float.infinity, maxX: -Float.infinity, minY: Float.infinity, maxY: -Float.infinity)
        for part in mesh.parts {
            for c in part.vertices {
                let v = SIMD3<Float>(c.x, c.z, -c.y) - pos
                let depth = simd_dot(v, f)
                let x = simd_dot(v, right) / depth / (tanV * Float(aspect))
                let y = simd_dot(v, up) / depth / tanV
                r = (min(r.minX, x), max(r.maxX, x), min(r.minY, y), max(r.maxY, y))
            }
        }
        return r
    }

    func testFraming_longBoxFillsWidth() throws {
        let e = try ndc(box([200, 20, 20]))
        let limiting = max(e.maxX, -e.minX, e.maxY, -e.minY)
        XCTAssertGreaterThan(limiting, 0.85)
        XCTAssertLessThan(limiting, 0.95)
        XCTAssertGreaterThan(max(e.maxX, -e.minX), 0.85)  // the long axis is the limiting one
    }

    func testFraming_silhouetteCentred() throws {
        for size in [SIMD3<Float>(200, 20, 20), [20, 20, 200], [10, 10, 10], [80, 5, 30]] {
            let e = try ndc(box(size))
            XCTAssertLessThan(abs(e.maxX + e.minX), 0.04, "\(size) horizontal")  // 2% of frame width (2)
            XCTAssertLessThan(abs(e.maxY + e.minY), 0.04, "\(size) vertical")
        }
    }

    func testFraming_wideAspectFitsHeight() throws {
        let e = try ndc(box([20, 20, 200]), aspect: 2)
        let limiting = max(e.maxY, -e.minY)
        XCTAssertGreaterThan(limiting, 0.85)
        XCTAssertLessThan(limiting, 0.95)
        XCTAssertLessThanOrEqual(max(e.maxX, -e.minX), 1)
    }

    func testFraming_flatSquareStillFrames() throws {
        let e = try ndc(box([10, 10, 0]))
        XCTAssertGreaterThan(max(e.maxX, -e.minX), 0.5)
        XCTAssertLessThanOrEqual(max(e.maxX, -e.minX, e.maxY, -e.minY), 1)
    }

    func testFraming_largeMeshFitIsFast() throws {
        var soup = [SIMD3<Float>]()
        for i in 0..<600_000 {
            soup.append(SIMD3(Float(i % 977), Float(i % 331), Float(i % 53)))
        }
        _ = ThreeMFMesh(
            parts: [MeshPart(color: [1, 0, 0, 1], vertices: soup)],
            boundsMin: [0, 0, 0], boundsMax: [976, 330, 52], triangleCount: 200_000)
        let xs = soup.map(\.x), ys = soup.map(\.y), zs = soup.map(\.z)
        let start = Date()
        _ = MeshScene.fitFraming(x: xs, y: ys, z: zs, tanH: 0.268, tanV: 0.268)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.3, "fit of 200k triangles (debug build; ~10x faster in release)")
    }

    func testMake_extremeFiniteBounds_doesNotTrap() {
        var soup = [SIMD3<Float>]()
        for i in 0..<6000 {
            let sign: Float = i % 2 == 0 ? 1 : -1
            soup.append(SIMD3(sign * 3e38, Float(i), sign * 3e38))
        }
        let mesh = ThreeMFMesh(
            parts: [MeshPart(color: [1, 0, 0, 1], vertices: soup)],
            boundsMin: [-3e38, 0, -3e38], boundsMax: [3e38, 6000, 3e38], triangleCount: 2000)
        _ = MeshScene.make(from: mesh)
    }
}
