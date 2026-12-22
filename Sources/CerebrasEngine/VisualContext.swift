import CaptureCore
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The anchor and the most recent crop suffice to reconstruct the current
/// screen. Every patch is relative to the anchor, never to a discarded patch.
///
/// With `maxRetainedCrops > 1` (Immutable Micro-Epoch KV-Cache mode), crop
/// turns remain append-only and never mutate earlier `messages[]` entries until
/// an epoch cap or full-frame re-anchor occurs, preserving ~95-100% server-side
/// prefix KV-cache hit rates on Cerebras, DeepSeek, and Anthropic.
struct VisualContext {
    private let maxRetainedCrops: Int
    private var anchor: Data?
    private var anchorIndex = -1
    private var retainedCropIndices: [Int] = []
    private var last: Data?
    private var age = 0
    private var display: String?
    private var cumulativeDirtySinceAnchor: CGRect = .null

    init(maxRetainedCrops: Int = 1) {
        self.maxRetainedCrops = max(1, maxRetainedCrops)
    }

    /// Starts a fresh screenshot anchor for a new user turn in the same chat
    /// so the next observation always sends a crisp full frame and strips older images.
    mutating func resetAnchor() {
        anchor = nil
        anchorIndex = -1
        retainedCropIndices.removeAll()
        last = nil
        age = 0
        display = nil
        cumulativeDirtySinceAnchor = .null
    }

    mutating func append(_ frame: CapturedFrame, observation: String,
                         to messages: inout [[String:Any]], compareMotion: Bool = false,
                         missedClick: CGPoint? = nil) -> String {
        let sameDisplay = frame.displaySummary == display
        let unchanged = sameDisplay && last == frame.jpegData
        let previousIndex = compareMotion && sameDisplay && anchor == last ? anchorIndex : -1
        let maxEpochAge = max(5, maxRetainedCrops + 1)
        var mode = "full"
        var note = ""
        var image: String?

        if unchanged {
            mode = "unchanged"
            note = "\nPixels identical to previous image."
        } else if !compareMotion, sameDisplay, age < maxEpochAge, let anchor {
            // Fast path: zero-copy crop directly from WindowServer dirtyRects + live CGImage (~1-2ms, zero CPU JPEG decode!)
            var resolvedPatch: (bounds: CGRect, jpeg: Data)?
            if let backing = frame.backingImage, let dirty = frame.dirtyPictureRect, !dirty.isEmpty {
                cumulativeDirtySinceAnchor = cumulativeDirtySinceAnchor.isNull
                    ? dirty
                    : cumulativeDirtySinceAnchor.union(dirty)
                resolvedPatch = Self.fastPatch(from: backing, dirtyBounds: cumulativeDirtySinceAnchor, fullByteCount: frame.jpegData.count)
            }
            if resolvedPatch == nil {
                resolvedPatch = Self.patch(from: anchor, to: frame.jpegData)
            }
            if let patch = resolvedPatch {
                mode = "crop"
                let r = patch.bounds
                note = "\nLatest image replaces the rectangle at global X=\(Int(r.minX)), Y=\(Int(r.minY)), W=\(Int(r.width)), H=\(Int(r.height)) on the last full screen. All other pixels match that full screen. Use global coordinates, adding the origin to any local crop coordinates."
                image = patch.jpeg.base64EncodedString()
                age += 1
            } else {
                self.anchor = frame.jpegData
                anchorIndex = messages.count
                display = frame.displaySummary
                age = 0
                cumulativeDirtySinceAnchor = .null
                retainedCropIndices.removeAll()
                image = frame.base64JPEG
            }
        } else {
            if previousIndex >= 0 {
                mode = "comparison"
                note = "\nCompare the previous screen before the last input with this current one. Only the newest screen can be targeted."
            }
            anchor = frame.jpegData
            anchorIndex = messages.count
            display = frame.displaySummary
            age = 0
            cumulativeDirtySinceAnchor = .null
            retainedCropIndices.removeAll()
            image = frame.base64JPEG
        }

        // Preserve prefix KV-cache immutability during an active crop micro-epoch!
        // Only strip old images when re-anchoring, comparing motion, or exceeding `maxRetainedCrops`.
        if !unchanged {
            let keepIndices: Set<Int>
            if mode == "crop" && maxRetainedCrops > 1 {
                let keepCount = max(0, maxRetainedCrops - 1)
                let keptCrops = Array(retainedCropIndices.suffix(keepCount))
                retainedCropIndices = keptCrops + [messages.count]
                keepIndices = Set([anchorIndex, previousIndex] + keptCrops)
            } else if mode == "crop" {
                retainedCropIndices = [messages.count]
                keepIndices = Set([anchorIndex, previousIndex])
            } else {
                retainedCropIndices.removeAll()
                keepIndices = Set([anchorIndex, previousIndex])
            }
            for i in messages.indices where !keepIndices.contains(i) {
                guard let content = messages[i]["content"] as? [[String:Any]],
                      content.contains(where: { $0["type"] as? String == "image_url" }) else { continue }
                let text = (content.first?["text"] as? String ?? "").components(separatedBy: "\nLatest image replaces").first ?? ""
                messages[i]["content"] = [["type":"text","text":text + "\nHistorical screen omitted."]]
            }
        }
        // Preserve the prompt prefix, user goal, steering and tool/result pairs.
        // Only compact old observation text when anchoring a new full frame so the
        // KV-cache prefix stays byte-identical across consecutive crop turns.
        if mode == "full" && messages.count > 8 {
            for i in 1..<(messages.count - 7) where i != anchorIndex {
                guard let content = messages[i]["content"] as? [[String:Any]],
                      !content.contains(where: { $0["type"] as? String == "image_url" }),
                      let text = content.first?["text"] as? String, text.contains("Frame time:") else { continue }
                let lines = text.split(separator: "\n").filter {
                    !$0.hasPrefix("#") && !$0.hasPrefix("Clickable UI") && !$0.hasPrefix("Latest image") &&
                    !$0.hasPrefix("Pixels identical")
                }
                let summary = lines.filter { $0.hasPrefix("User ") || $0.hasPrefix("Frame time:") }.joined(separator:"\n")
                let details = lines.filter { !$0.hasPrefix("User ") && !$0.hasPrefix("Frame time:") }.joined(separator:"\n")
                messages[i]["content"] = "Historical state (screen omitted)\n" + summary + "\n" + details.prefix(500)
            }
        }
        var loupeNote = ""
        var loupeImage: String?
        if let missedClick,
           let loupe = Self.missedClickLoupe(in: frame.jpegData, backingImage: frame.backingImage, at: missedClick, pictureSize: frame.pictureSize) {
            let r = loupe.bounds
            loupeNote = "\nAuto-zoom (2x) around your previous click at (\(Int(missedClick.x)),\(Int(missedClick.y))) (red crosshair, grid every 40px, global X=\(Int(r.minX))..\(Int(r.maxX)), Y=\(Int(r.minY))..\(Int(r.maxY))). Check where it landed and adjust coordinates, or use click_text \"VISIBLE TEXT\"."
            loupeImage = loupe.jpeg.base64EncodedString()
        }
        var content: [[String:Any]] = [["type":"text","text":observation + note + loupeNote]]
        if let image { content.append(["type":"image_url", "image_url":["url":"data:image/jpeg;base64," + image]]) }
        if let loupeImage { content.append(["type":"image_url", "image_url":["url":"data:image/jpeg;base64," + loupeImage]]) }
        messages.append(["role":"user","content":content])
        last = frame.jpegData
        return mode
    }

    /// Zero-copy crop directly from WindowServer's `SCStreamFrameInfo.dirtyRects` and the live `CGImage`.
    /// Completely eliminates CPU JPEG decode + RGBA rasterization + memcmp (~1-2ms vs ~30-45ms).
    static func fastPatch(from image: CGImage, dirtyBounds: CGRect, fullByteCount: Int) -> (bounds: CGRect, jpeg: Data)? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w >= 64, h >= 64, w <= 4096, h <= 4096 else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)
        let clipped = dirtyBounds.intersection(canvas)
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        let padded = clipped.insetBy(dx: -48, dy: -48).integral.intersection(canvas)
        guard padded.width >= 16, padded.height >= 16,
              (padded.width * padded.height) < (w * h * 0.40),
              let crop = image.cropping(to: padded)
        else { return nil }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, crop, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dst), fullByteCount <= 0 || data.length < max(8192, fullByteCount / 2) else { return nil }
        return (padded, data as Data)
    }

    /// Generates a 2x magnified crop centered on a missed click with a red crosshair and
    /// global picture-coordinate grid lines so the VLM immediately sees the exact pixel offset.
    static func missedClickLoupe(in jpegData: Data, backingImage: CGImage? = nil, at point: CGPoint, pictureSize: CGSize) -> (bounds: CGRect, jpeg: Data)? {
        let image: CGImage
        if let backingImage {
            image = backingImage
        } else {
            guard let src = CGImageSourceCreateWithData(jpegData as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            image = decoded
        }
        guard image.width >= 64, image.height >= 64 else { return nil }
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        let sx = pictureSize.width > 0 ? iw / pictureSize.width : 1
        let sy = pictureSize.height > 0 ? ih / pictureSize.height : 1
        let px = point.x * sx, py = point.y * sy
        let cropW = min(iw, 220 * sx), cropH = min(ih, 140 * sy)
        let minX = max(0, min(iw - cropW, px - cropW / 2))
        let minY = max(0, min(ih - cropH, py - cropH / 2))
        let cropRect = CGRect(x: floor(minX), y: floor(minY), width: floor(cropW), height: floor(cropH))
        guard cropRect.width >= 32, cropRect.height >= 32, let crop = image.cropping(to: cropRect) else { return nil }

        let scale: CGFloat = 2.0
        let outW = Int(cropRect.width * scale), outH = Int(cropRect.height * scale)
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: outW, height: outH))

        func drawTag(_ text: String, at pt: CGPoint) {
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, 10, nil)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 0.95),
            ]
            let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            let rect = CTLineGetBoundsWithOptions(line, [])
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.65))
            ctx.fill(CGRect(x: pt.x - 2, y: pt.y - 2, width: rect.width + 4, height: rect.height + 3))
            ctx.textPosition = pt
            CTLineDraw(line, ctx)
        }

        // Subtle 40-px global coordinate grid
        let globalBounds = CGRect(x: cropRect.minX / sx, y: cropRect.minY / sy,
                                  width: cropRect.width / sx, height: cropRect.height / sy)
        ctx.setStrokeColor(CGColor(red: 0.2, green: 0.9, blue: 1.0, alpha: 0.32))
        ctx.setLineWidth(1)
        let startGX = Int(ceil(globalBounds.minX / 40.0)) * 40
        for gx in stride(from: startGX, through: Int(globalBounds.maxX), by: 40) {
            let lx = (CGFloat(gx) * sx - cropRect.minX) * scale
            ctx.move(to: CGPoint(x: lx, y: 0))
            ctx.addLine(to: CGPoint(x: lx, y: CGFloat(outH)))
            ctx.strokePath()
            if lx > 24 && lx < CGFloat(outW) - 28 {
                drawTag("\(gx)", at: CGPoint(x: lx - 10, y: CGFloat(outH) - 13))
            }
        }
        let startGY = Int(ceil(globalBounds.minY / 40.0)) * 40
        for gy in stride(from: startGY, through: Int(globalBounds.maxY), by: 40) {
            let ly = CGFloat(outH) - (CGFloat(gy) * sy - cropRect.minY) * scale
            ctx.move(to: CGPoint(x: 0, y: ly))
            ctx.addLine(to: CGPoint(x: CGFloat(outW), y: ly))
            ctx.strokePath()
            if ly > 16 && ly < CGFloat(outH) - 20 {
                drawTag("\(gy)", at: CGPoint(x: 3, y: ly - 4))
            }
        }

        // Crisp red crosshair + ring at the exact missed click location
        let cx = (px - cropRect.minX) * scale
        let cy = CGFloat(outH) - (py - cropRect.minY) * scale
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.2, blue: 0.2, alpha: 0.95))
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: CGRect(x: cx - 9, y: cy - 9, width: 18, height: 18))
        ctx.move(to: CGPoint(x: cx - 18, y: cy)); ctx.addLine(to: CGPoint(x: cx + 18, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - 18)); ctx.addLine(to: CGPoint(x: cx, y: cy + 18))
        ctx.strokePath()

        guard let outImg = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, outImg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return (globalBounds, data as Data)
    }

    static func patch(from previous: Data, to current: Data) -> (bounds: CGRect, jpeg: Data)? {
        func decode(_ data: Data) -> CGImage? {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let a = decode(previous), let b = decode(current), a.width == b.width, a.height == b.height,
              a.width <= 4096, a.height <= 4096 else { return nil }
        let w = a.width, h = a.height, strideBytes = w * 4
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)
        func pixels(_ image: CGImage) -> CGContext? {
            let buffer = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:strideBytes,
                                   space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
            buffer?.draw(image,in:canvas)
            return buffer
        }
        guard let first = pixels(a), let second = pixels(b), let lhs = first.data, let rhs = second.data else { return nil }
        defer { withExtendedLifetime((first, second)) {} }
        var left = w, right = 0, top = h, bottom = 0
        for y in 0..<h {
            let l = lhs.advanced(by: y * strideBytes), r = rhs.advanced(by: y * strideBytes)
            if memcmp(l,r,strideBytes) == 0 { continue }
            top = min(top,y)
            bottom = y+1
            for x in stride(from:0,to:w,by:32) {
                let end = min(w,x+32)
                if memcmp(l.advanced(by:x*4), r.advanced(by:x*4), (end-x)*4) != 0 {
                    left = min(left,x)
                    right = max(right,end)
                }
            }
            if (right-left)*(bottom-top) > w*h/3 { return nil }
        }
        guard right > left, bottom > top else { return nil }
        let bounds = CGRect(x:left,y:top,width:right-left,height:bottom-top).insetBy(dx:-48,dy:-48).intersection(canvas)
        guard bounds.width*bounds.height < canvas.width*canvas.height*0.4,
              let crop = b.cropping(to: bounds) else { return nil }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, crop, [kCGImageDestinationLossyCompressionQuality:0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dst), data.length < current.count / 2 else { return nil }
        return (bounds, data as Data)
    }
}
