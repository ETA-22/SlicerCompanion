import AppKit
import QuickLookThumbnailing
import os.log

private let logger = Logger(
    subsystem: Bundle(for: ThumbnailProvider.self).bundleIdentifier
        ?? "org.slicercompanion.thumbnail",
    category: "ThumbnailProvider"
)

class ThumbnailProvider: QLThumbnailProvider {

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {

        logger.debug(
            "Providing thumbnail for: \(request.fileURL.path, privacy: .public)"
        )

        guard
            let cgImage = try? ThumbnailExtractor.extractThumbnail(
                from: request.fileURL, maxSize: request.maximumSize)
        else {
            if SlicerFileType.from(url: request.fileURL) == .threeMF,
                let reply = meshReply(for: request)
            {
                handler(reply, nil)
                return
            }
            logger.warning("No valid thumbnail found; returning empty reply.")
            handler(nil, nil)
            return
        }

        // Calculate the proper size preserving aspect ratio
        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        let maxSize = request.maximumSize

        let widthRatio = maxSize.width / imageSize.width
        let heightRatio = maxSize.height / imageSize.height
        let scale = min(widthRatio, heightRatio, 1.0)  // Don't upscale

        let thumbnailSize = CGSize(
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )

        let reply = QLThumbnailReply(
            contextSize: thumbnailSize,
            currentContextDrawing: { () -> Bool in
                let image = NSImage(cgImage: cgImage, size: thumbnailSize)
                image.draw(in: CGRect(origin: .zero, size: thumbnailSize))
                return true
            }
        )

        handler(reply, nil)
    }

    /// Renders the 3MF mesh as a square thumbnail when the file has no embedded image.
    private func meshReply(for request: QLFileThumbnailRequest) -> QLThumbnailReply? {
        let url = request.fileURL
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        let side = min(request.maximumSize.width, request.maximumSize.height)
        guard side > 0 else { return nil }
        let pointSize = CGSize(width: side, height: side)
        let pixelSize = CGSize(
            width: (side * request.scale).rounded(.up),
            height: (side * request.scale).rounded(.up))

        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let mesh = try ThreeMFMeshParser.parse(zipData: data)
            guard
                let image = MeshScene.snapshot(
                    of: mesh, size: pixelSize, background: .clear)
            else {
                logger.warning("Mesh snapshot failed; returning empty reply.")
                return nil
            }
            return QLThumbnailReply(
                contextSize: pointSize,
                currentContextDrawing: { () -> Bool in
                    NSImage(cgImage: image, size: pointSize)
                        .draw(in: CGRect(origin: .zero, size: pointSize))
                    return true
                })
        } catch {
            logger.warning(
                "Mesh thumbnail failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
