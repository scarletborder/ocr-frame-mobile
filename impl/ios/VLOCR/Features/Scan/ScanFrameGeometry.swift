import Foundation

enum ScanFrameGeometry {
    static let manualQuad = [CGPoint(x: 0.03, y: 0.03), CGPoint(x: 0.97, y: 0.03),
                             CGPoint(x: 0.97, y: 0.97), CGPoint(x: 0.03, y: 0.97)]

    static func isValid(_ points: [CGPoint]) -> Bool {
        guard points.count == 4, points.allSatisfy({
            $0.x.isFinite && $0.y.isFinite && (0...1).contains($0.x) && (0...1).contains($0.y)
        }) else { return false }
        var area: CGFloat = 0
        for index in points.indices {
            let start = points[index]
            let end = points[(index + 1) % 4]
            let next = points[(index + 2) % 4]
            let cross = (end.x - start.x) * (next.y - end.y) - (end.y - start.y) * (next.x - end.x)
            guard cross > 0.0001 else { return false }
            area += start.x * end.y - end.x * start.y
        }
        return area >= 0.02
    }

    static func aspectFillRect(image: CGSize, viewport: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0 else { return .zero }
        let scale = max(viewport.width / image.width, viewport.height / image.height)
        let width = image.width * scale
        let height = image.height * scale
        return CGRect(x: (viewport.width - width) / 2, y: (viewport.height - height) / 2,
                      width: width, height: height)
    }
}
