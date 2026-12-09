import Cocoa
import Quartz
import SceneKit
import os.log

private let logger = Logger(
    subsystem: "org.slicercompanion", category: "PreviewViewController")

/// SCNScene is not Sendable. The scene is built on a background task and handed to the
/// main actor exactly once, never touched concurrently, so the hand-off is safe.
private struct SceneBox: @unchecked Sendable {
    let scene: SCNScene
}

/// SCNView whose scroll wheel zooms (dollies toward the orbit target) instead of panning,
/// the way 3D viewers behave. Trackpad pinch still zooms and drag still orbits.
private final class ZoomingSCNView: SCNView {
    /// Zoom limits as camera-to-target distances; set from the framed start distance.
    var minDistance: Float = 0.5
    var maxDistance: Float = .greatestFiniteMagnitude

    override func scrollWheel(with event: NSEvent) {
        guard allowsCameraControl, let camera = pointOfView else {
            return super.scrollWheel(with: event)
        }
        // A mouse wheel reports line steps; a trackpad reports precise point deltas.
        let steps = event.hasPreciseScrollingDeltas
            ? Float(event.scrollingDeltaY) / 10
            : Float(event.scrollingDeltaY)
        guard steps != 0 else { return }
        // Scroll up/away = zoom in: each wheel step moves 10% closer to the orbit target.
        let target = SIMD3<Float>(defaultCameraController.target)
        let offset = camera.simdWorldPosition - target
        let distance = simd_length(offset)
        guard distance > 0 else { return }
        let newDistance = min(max(distance * powf(0.9, steps), minDistance), maxDistance)
        camera.simdWorldPosition = target + offset * (newDistance / distance)
    }
}

final class PreviewViewController: NSViewController, QLPreviewingController {

    private static let contentSize = NSSize(width: 800, height: 600)

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: Self.contentSize))
        preferredContentSize = Self.contentSize
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        if SlicerFileType.from(url: url) == .threeMF {
            do {
                let size = view.bounds.size
                let aspect = size.height > 0 ? size.width / size.height : 4.0 / 3.0
                let box = try await Task.detached(priority: .userInitiated) {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    let mesh = try ThreeMFMeshParser.parse(zipData: data)
                    return SceneBox(scene: MeshScene.make(from: mesh, aspect: aspect))
                }.value
                showScene(box.scene)
                return
            } catch {
                logger.error(
                    "3MF mesh preview failed, falling back to thumbnail: \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let image = try await Task.detached(priority: .userInitiated) {
            try ThumbnailExtractor.extractThumbnail(from: url, maxSize: nil)
        }.value
        showImage(image)
    }

    private func install(_ content: NSView) {
        content.frame = view.bounds
        content.autoresizingMask = [.width, .height]
        view.subviews.forEach { $0.removeFromSuperview() }
        view.addSubview(content)
    }

    private func showScene(_ scene: SCNScene) {
        let scnView = ZoomingSCNView(frame: view.bounds)
        scnView.scene = scene
        let cameraNode = scene.rootNode.childNode(withName: "camera", recursively: false)
        scnView.pointOfView = cameraNode
        scnView.allowsCameraControl = true
        // The framing aims the camera at the silhouette centre with a look-at constraint.
        // Bake that aim into the node, drop the constraint and make the same point the
        // camera controller's orbit/zoom target, so orbit, zoom and aim share one centre
        // (otherwise zooming toward the controller's own target visibly re-aims the view).
        if let cameraNode,
           let look = cameraNode.constraints?.compactMap({ $0 as? SCNLookAtConstraint }).first,
           let focusNode = look.target
        {
            let focus = focusNode.simdWorldPosition
            cameraNode.constraints = nil
            cameraNode.simdLook(at: focus, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
            scnView.defaultCameraController.target = SCNVector3(focus)
            // Zoom range: 2% (close-up) to 5× (zoomed out) of the framed start distance.
            let start = simd_distance(cameraNode.simdWorldPosition, focus)
            if start > 0 {
                scnView.minDistance = start * 0.02
                scnView.maxDistance = start * 5
            }
        }
        scnView.antialiasingMode = .multisampling4X
        scnView.backgroundColor = .clear
        install(scnView)
    }

    private func showImage(_ image: CGImage) {
        let imageView = NSImageView(frame: view.bounds)
        imageView.image = NSImage(
            cgImage: image, size: NSSize(width: image.width, height: image.height))
        // Match the old provider: never upscale small thumbnails.
        imageView.imageScaling = .scaleProportionallyDown
        preferredContentSize = NSSize(
            width: min(CGFloat(image.width), Self.contentSize.width),
            height: min(CGFloat(image.height), Self.contentSize.height))
        install(imageView)
    }
}
