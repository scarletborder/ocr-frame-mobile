import CoreImage
import ImageIO
import UIKit
import Vision

final class ScanFrameDetector: @unchecked Sendable {
    private let engine: VLOCRScanEngine?
    private let context = CIContext(options: [.cacheIntermediates: false])

    var source: CaptureFrameMode { engine == nil ? .vision : .docaligner }

    init(engine: VLOCRScanEngine? = nil) {
        self.engine = engine
    }

    func detect(_ image: CIImage, stillPhoto: Bool = false) throws -> [CGPoint]? {
        let extent = image.extent
        let longest = max(extent.width, extent.height)
        guard longest.isFinite, longest > 0 else { return nil }
        let limit: CGFloat = source == .docaligner ? 512 : (stillPhoto ? 960 : 640)
        let scale = min(1, limit / longest)
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let thumbnail = context.createCGImage(resized, from: resized.extent.integral) else { return nil }

        let points: [CGPoint]
        if let engine {
            let result: [NSValue]? = try engine.detectCorners(thumbnail)
            guard let result else { return nil }
            points = result.map(\.cgPointValue)
        } else {
            let request = VNDetectDocumentSegmentationRequest()
            try VNImageRequestHandler(cgImage: thumbnail, options: [:]).perform([request])
            guard let observation = request.results?.first as? VNRectangleObservation else { return nil }
            points = [observation.topLeft, observation.topRight, observation.bottomRight, observation.bottomLeft]
                .map { CGPoint(x: $0.x, y: 1 - $0.y) }
        }
        return ScanFrameGeometry.isValid(points) ? points : nil
    }

    static func decodePhoto(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 4000,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
