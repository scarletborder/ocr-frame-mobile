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

    // MARK: - 实时框 → 照片

    /// 四角围成的面积占整图比例（0…1）。`isValid` 只看「是不是一个像样的四边形」，
    /// 这里回答的是「它框住了多少画面」，用于识别「退化成整张图」的检测结果。
    static func areaRatio(_ points: [CGPoint]) -> CGFloat {
        guard points.count == 4 else { return 0 }
        return min(abs(shoelace(points)) / 2, 1)
    }

    private static func shoelace(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        var sum: CGFloat = 0
        for index in points.indices {
            let start = points[index]
            let end = points[(index + 1) % points.count]
            sum += start.x * end.y - end.x * start.y
        }
        return sum
    }

    /// 两个四边形的交并比（0…1），用来判断「重检测结果」和「用户看到的实时框」是否一致。
    static func intersectionOverUnion(_ lhs: [CGPoint], _ rhs: [CGPoint]) -> CGFloat {
        guard lhs.count == 4, rhs.count == 4 else { return 0 }
        let union = areaRatio(lhs) + areaRatio(rhs) - intersectionArea(lhs, rhs)
        guard union > 0.0001 else { return 0 }
        return intersectionArea(lhs, rhs) / union
    }

    /// 把实时预览帧上的归一化四角映射到照片的归一化坐标。
    ///
    /// 同一台设备的视频帧与照片视野通常同机位，但画幅可能不同（例如视频输出 16:9、照片 4:3，
    /// 相当于视频在纵向做了居中裁切）。这里按宽高比推断是「纵向裁切」还是「横向裁切」，
    /// 用居中假设还原到照片坐标；比例异常（不是常见的裁切关系）时返回 nil，宁可不猜。
    static func mapLiveQuad(_ quad: [CGPoint], liveSize: CGSize, photoSize: CGSize) -> [CGPoint]? {
        guard quad.count == 4,
              liveSize.width > 0, liveSize.height > 0,
              photoSize.width > 0, photoSize.height > 0 else { return nil }
        let liveRatio = liveSize.width / liveSize.height
        let photoRatio = photoSize.width / photoSize.height
        guard liveRatio.isFinite, photoRatio.isFinite, photoRatio > 0 else { return nil }
        // 一横一竖说明视频帧没跟着设备转正（或来源完全不同），比例映射不成立，不猜。
        guard (liveRatio > 1) == (photoRatio > 1) else { return nil }
        let ratio = liveRatio / photoRatio
        guard ratio > 0.4, ratio < 2.5 else { return nil }

        var mapped = quad
        if ratio > 1.001 {
            // 视频帧更宽扁：它在纵向上只覆盖照片的中间一段 → 纵向还原。
            let k = 1 / ratio
            mapped = quad.map { CGPoint(x: $0.x, y: (1 - k) / 2 + $0.y * k) }
        } else if ratio < 0.999 {
            // 视频帧更瘦高：它在横向上只覆盖照片的中间一段 → 横向还原。
            let k = ratio
            mapped = quad.map { CGPoint(x: (1 - k) / 2 + $0.x * k, y: $0.y) }
        }
        mapped = mapped.map { CGPoint(x: min(max($0.x, 0), 1), y: min(max($0.y, 0), 1)) }
        guard isValid(mapped) else { return nil }
        return mapped
    }

    /// 两个凸四边形（顶点顺序一致、顺时针）的交集面积，用 Sutherland–Hodgman 裁剪后求面积。
    private static func intersectionArea(_ subject: [CGPoint], _ clip: [CGPoint]) -> CGFloat {
        var output = subject
        for index in clip.indices {
            let edgeStart = clip[index]
            let edgeEnd = clip[(index + 1) % clip.count]
            let input = output
            output = []
            guard !input.isEmpty else { break }
            for vertexIndex in input.indices {
                let current = input[vertexIndex]
                let previous = input[(vertexIndex + input.count - 1) % input.count]
                let currentInside = cross(edgeStart, edgeEnd, current) >= 0
                let previousInside = cross(edgeStart, edgeEnd, previous) >= 0
                if currentInside {
                    if !previousInside, let point = intersection(previous, current, edgeStart, edgeEnd) {
                        output.append(point)
                    }
                    output.append(current)
                } else if previousInside, let point = intersection(previous, current, edgeStart, edgeEnd) {
                    output.append(point)
                }
            }
        }
        guard output.count >= 3 else { return 0 }
        return min(abs(shoelace(output)) / 2, 1)
    }

    private static func cross(_ a: CGPoint, _ b: CGPoint, _ point: CGPoint) -> CGFloat {
        (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
    }

    private static func intersection(_ p1: CGPoint, _ p2: CGPoint,
                                    _ p3: CGPoint, _ p4: CGPoint) -> CGPoint? {
        let denominator = (p1.x - p2.x) * (p3.y - p4.y) - (p1.y - p2.y) * (p3.x - p4.x)
        guard abs(denominator) > 0.000001 else { return nil }
        let a = p1.x * p2.y - p1.y * p2.x
        let b = p3.x * p4.y - p3.y * p4.x
        return CGPoint(x: (a * (p3.x - p4.x) - (p1.x - p2.x) * b) / denominator,
                       y: (a * (p3.y - p4.y) - (p1.y - p2.y) * b) / denominator)
    }
}
