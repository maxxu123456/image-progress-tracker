import CoreGraphics
import CoreImage
import Vision

/// Where a photo is drawn over another one, measured in the other photo's frame.
struct PhotoPlacement: Equatable, Sendable {
    /// Width as a fraction of the other photo's width. The height follows the photo's own shape.
    var width: CGFloat
    /// Center as a fraction of the other photo's width and height, from its top left.
    var center: CGPoint

    /// Fitted inside the other photo and centered: what laying one print on another looks like.
    static func fitted(_ photo: CGSize, over other: CGSize) -> PhotoPlacement {
        let width = min(1, (photo.width / photo.height) / (other.width / other.height))
        return PhotoPlacement(width: width, center: CGPoint(x: 0.5, y: 0.5))
    }

    func rect(of photo: CGSize, over other: CGSize) -> CGRect {
        let size = CGSize(width: other.width * width, height: other.width * width * photo.height / photo.width)
        return CGRect(x: other.width * center.x - size.width / 2, y: other.height * center.y - size.height / 2,
                      width: size.width, height: size.height)
    }
}

/// Lines up two progress photos, so that fading between them shows what
/// changed instead of how the camera moved. It only moves and resizes: a
/// stretched or tilted photo would look like a change that never happened.
enum PhotoAligner {
    /// Nil when nothing lines the photos up better than leaving them alone.
    static func placement(of after: CGImage, over before: CGImage) async -> PhotoPlacement? {
        let frame = CGSize(width: before.width, height: before.height)
        let photo = CGSize(width: after.width, height: after.height)
        guard min(frame.width, frame.height, photo.width, photo.height) >= 64 else { return nil }
        let start = PhotoPlacement.fitted(photo, over: frame)

        let beforeSubject = await subject(in: before)
        let afterSubject = await subject(in: after).map { box in
            let rect = start.rect(of: photo, over: frame)
            return CGRect(x: (rect.minX + box.minX * rect.width) / frame.width, y: (rect.minY + box.minY * rect.height) / frame.height,
                          width: box.width * rect.width / frame.width, height: box.height * rect.height / frame.height)
        }
        let subjects = [beforeSubject, afterSubject].compactMap(\.self)
        let growth: CGFloat? = if let beforeSubject, let afterSubject { growth(from: beforeSubject, to: afterSubject) } else { nil }
        let hasGrown = abs((growth ?? 1) - 1) > 0.25

        // The scenery says whether the camera stayed put. If it did, a subject of
        // a different size really grew or shrank, and resizing it would hide that.
        // The bigger the difference, the less it takes to believe that.
        let scenery = matchScenery(before: before, after: after, start: start, around: subjects)
        if let scenery, scenery.agreement >= (hasGrown ? 0.3 : 0.65) {
            var placement = scenery.placement
            if let beforeSubject, let afterSubject, isSame(beforeSubject, afterSubject) {
                // Clearly elsewhere in the same scenery: it was put down in another place, so follow it.
                let moved = matched(afterSubject, to: beforeSubject, from: start, scale: 1)
                if max(abs(moved.center.x - placement.center.x), abs(moved.center.y - placement.center.y)) > 0.03 { placement = moved }
            }
            return placement == start ? nil : placement
        }

        // A subject that fills the frame leaves no scenery around it, so compare all of it.
        if scenery == nil, !hasGrown, let whole = matchScenery(before: before, after: after, start: start, around: []), whole.agreement >= 0.65 {
            return whole.placement == start ? nil : whole.placement
        }

        guard let beforeSubject, let afterSubject, let growth, (0.5...2).contains(growth) else { return nil }
        // With nothing to say the camera moved, a much bigger subject may simply have grown.
        let placement = matched(afterSubject, to: beforeSubject, from: start, scale: scenery == nil && hasGrown ? 1 : 1 / growth)
        return better(placement, than: start, before, after, inside: beforeSubject) ? placement : nil
    }

    // MARK: Subject

    /// The box around the main person or thing, as fractions of the photo from its top left.
    private static func subject(in image: CGImage) async -> CGRect? {
        let handler = ImageRequestHandler(image)
        guard let result = try? await handler.perform(GenerateForegroundInstanceMaskRequest()) else { return nil }
        return result.allInstances.compactMap { instance in
            (try? result.generateMask(for: IndexSet(integer: instance))).flatMap(extent)
        }.max { $0.area < $1.area }?.box
    }

    /// One thing that kept its size and shape, near where it was. A plant that
    /// got bushier on one side, a subject cut off by the edge, or the other one
    /// of two pots must not drag the photo along.
    private static func isSame(_ before: CGRect, _ after: CGRect) -> Bool {
        abs(after.width / before.width - 1) < 0.1 && abs(after.height / before.height - 1) < 0.07 && before.intersects(after)
    }

    private static func extent(of mask: CVPixelBuffer) -> (area: Int, box: CGRect)? {
        let image = CIImage(cvPixelBuffer: mask)
        let scale = min(1, 512 / max(image.extent.width, image.extent.height))
        let width = Int(image.extent.width * scale), height = Int(image.extent.height * scale)
        guard width > 8, height > 8 else { return nil }
        var pixels = [Float](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes {
            context.render(image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)), toBitmap: $0.baseAddress!, rowBytes: width * 4,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .Rf, colorSpace: nil)
        }
        var area = 0, minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            for x in 0..<width where pixels[y * width + x] > 0.5 {
                area += 1
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        // A speck says nothing about where the photo was taken from.
        guard area > width * height / 100 else { return nil }
        return (area, CGRect(x: CGFloat(minX) / CGFloat(width), y: CGFloat(minY) / CGFloat(height),
                             width: CGFloat(maxX - minX + 1) / CGFloat(width), height: CGFloat(maxY - minY + 1) / CGFloat(height)))
    }

    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// How much bigger the subject is in the later photo. Height first: spread
    /// arms and leaves change a width more easily. Nil when the photo's edge
    /// cuts the subject off both ways, because then neither can be measured.
    private static func growth(from before: CGRect, to after: CGRect) -> CGFloat? {
        func isWhole(_ low: CGFloat, _ high: CGFloat) -> Bool { low > 0.01 && high < 0.99 }
        if isWhole(before.minY, before.maxY), isWhole(after.minY, after.maxY) { return after.height / before.height }
        if isWhole(before.minX, before.maxX), isWhole(after.minX, after.maxX) { return after.width / before.width }
        return nil
    }

    private static func matched(_ subject: CGRect, to other: CGRect, from start: PhotoPlacement, scale: CGFloat) -> PhotoPlacement {
        PhotoPlacement(width: start.width * scale, center: CGPoint(
            x: anchor(other.minX, other.maxX, subject.minX, subject.maxX, start.center.x, scale),
            y: anchor(other.minY, other.maxY, subject.minY, subject.maxY, start.center.y, scale)))
    }

    /// Where the photo's center goes so the subject's middle lands on the other
    /// subject's middle, or its one visible end does when the other is cut off.
    private static func anchor(_ low: CGFloat, _ high: CGFloat, _ otherLow: CGFloat, _ otherHigh: CGFloat, _ center: CGFloat, _ scale: CGFloat) -> CGFloat {
        let lowIsVisible = low > 0.01 && otherLow > 0.01, highIsVisible = high < 0.99 && otherHigh < 0.99
        let (target, source) = switch (lowIsVisible, highIsVisible) {
        case (true, false): (low, otherLow)
        case (false, true): (high, otherHigh)
        default: ((low + high) / 2, (otherLow + otherHigh) / 2)
        }
        return target + (center - source) * scale
    }

    // MARK: Scenery

    /// The small shift that best lines up everything around the subjects, and
    /// how well it does. Nil when there is too little scenery to tell.
    private static func matchScenery(before: CGImage, after: CGImage, start: PhotoPlacement, around subjects: [CGRect]) -> (placement: PhotoPlacement, agreement: Double)? {
        // Photos of different shapes were not taken the same way.
        guard abs(CGFloat(before.width) / CGFloat(before.height) - CGFloat(after.width) / CGFloat(after.height)) < 0.01,
              let edges = Edges(before, after, start) else { return nil }
        // Even, so the search includes not moving at all.
        let reach = Int(CGFloat(max(edges.width, edges.height)) * 0.03) * 2
        var best: (x: Int, y: Int, agreement: Double)?
        func consider(_ x: Int, _ y: Int, stride: Int) {
            guard let found = edges.agreement(shiftedBy: (x, y), outside: subjects, stride: stride) else { return }
            if found > best?.agreement ?? -1 { best = (x, y, found) }
        }
        // Every other shift on every other pixel, then the exact shift on all of them.
        for y in stride(from: -reach, through: reach, by: 2) {
            for x in stride(from: -reach, through: reach, by: 2) { consider(x, y, stride: 2) }
        }
        guard let rough = best else { return nil }
        best = nil
        for y in rough.y - 2...rough.y + 2 {
            for x in rough.x - 2...rough.x + 2 { consider(x, y, stride: 1) }
        }
        guard let best else { return nil }
        let center = CGPoint(x: start.center.x + CGFloat(best.x) / CGFloat(edges.width), y: start.center.y + CGFloat(best.y) / CGFloat(edges.height))
        return (PhotoPlacement(width: start.width, center: center), best.agreement)
    }

    // MARK: Checking

    private static func better(_ new: PhotoPlacement, than old: PhotoPlacement, _ before: CGImage, _ after: CGImage, inside region: CGRect) -> Bool {
        guard let new = Edges(before, after, new)?.agreement(inside: region) else { return false }
        return new > (Edges(before, after, old)?.agreement(inside: region) ?? -1) + 0.02
    }

    /// Small gray copies of two photos, one laid over the other. Edges are
    /// compared instead of colors because they survive a change of light.
    struct Edges {
        let width: Int, height: Int
        private let first: [Float], second: [Float]
        /// The part of the first photo the second one covers.
        private let covered: CGRect

        init?(_ before: CGImage, _ after: CGImage, _ placement: PhotoPlacement) {
            let scale = 320 / CGFloat(max(before.width, before.height))
            let size = CGSize(width: (CGFloat(before.width) * scale).rounded(), height: (CGFloat(before.height) * scale).rounded())
            width = Int(size.width)
            height = Int(size.height)
            covered = placement.rect(of: CGSize(width: after.width, height: after.height), over: size)
            guard width > 16, height > 16,
                  let first = Self.gray(before, in: CGRect(origin: .zero, size: size), width, height),
                  let second = Self.gray(after, in: covered, width, height) else { return nil }
            self.first = first
            self.second = second
        }

        /// 1 when the same edges are in the same places, about 0 for unrelated
        /// pictures, nil when too little is left to compare.
        func agreement(shiftedBy shift: (x: Int, y: Int) = (0, 0), inside region: CGRect? = nil, outside holes: [CGRect] = [], stride step: Int = 1) -> Double? {
            func pixels(_ rect: CGRect) -> CGRect {
                CGRect(x: rect.minX * CGFloat(width), y: rect.minY * CGFloat(height), width: rect.width * CGFloat(width), height: rect.height * CGFloat(height))
                    .insetBy(dx: -6, dy: -6)
            }
            // Clear of the outermost pixels, which the blur leaves empty.
            let frame = CGRect(x: 3, y: 3, width: width - 6, height: height - 6)
            var area = frame.intersection(covered.insetBy(dx: 3, dy: 3).offsetBy(dx: CGFloat(shift.x), dy: CGFloat(shift.y))).intersection(frame.offsetBy(dx: CGFloat(shift.x), dy: CGFloat(shift.y)))
            if let region { area = area.intersection(pixels(region)) }
            guard !area.isNull, area.width >= 8, area.height >= 8 else { return nil }
            let holes = holes.map(pixels)

            var both = 0.0, firstOnly = 0.0, secondOnly = 0.0, count = 0
            for y in Swift.stride(from: Int(area.minY.rounded(.up)), to: Int(area.maxY), by: step) {
                // The holes are boxes, so a row is a few whole runs of pixels.
                let blocked = holes.filter { $0.minY <= CGFloat(y) && CGFloat(y) < $0.maxY }
                for x in Swift.stride(from: Int(area.minX.rounded(.up)), to: Int(area.maxX), by: step) {
                    if blocked.contains(where: { $0.minX <= CGFloat(x) && CGFloat(x) < $0.maxX }) { continue }
                    count += 1
                    let i = y * width + x, j = (y - shift.y) * width + x - shift.x
                    // As wide as the steps between the shifts tried, so none falls through.
                    for next in [step, step * width] {
                        let a = Double(first[i + next] - first[i - next]), b = Double(second[j + next] - second[j - next])
                        both += a * b
                        firstOnly += a * a
                        secondOnly += b * b
                    }
                }
            }
            let whole = region.map { Double(pixels($0).width * pixels($0).height) } ?? Double(width * height)
            guard Double(count * step * step) > whole * (region == nil ? 0.1 : 0.35), firstOnly > 0, secondOnly > 0 else { return nil }
            return both / (firstOnly * secondOnly).squareRoot()
        }

        /// In shades of gray, slightly blurred so edges a pixel apart still meet. Rows run from the top.
        private static func gray(_ image: CGImage, in rect: CGRect, _ width: Int, _ height: Int) -> [Float]? {
            var bytes = [UInt8](repeating: 0, count: width * height)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height))
                return true
            }
            guard drawn else { return nil }
            var result = [Float](repeating: 0, count: width * height)
            for y in 1..<height - 1 {
                for x in 1..<width - 1 {
                    let i = y * width + x
                    var sum: Float = 0
                    for row in [i - width, i, i + width] { sum += Float(bytes[row - 1]) + 2 * Float(bytes[row]) + Float(bytes[row + 1]) }
                    result[i] = sum
                }
            }
            return result
        }
    }
}
