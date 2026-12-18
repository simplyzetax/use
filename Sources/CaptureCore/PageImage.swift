import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension CapturedFrame {
    /// Preserve the original coordinate transform. Fill browser chrome, other
    /// windows and secondary display previews before OCR, recording or upload.
    public func showingOnly(_ desktopRect: CGRect) throws -> CapturedFrame {
        let w = Int(pictureSize.width), h = Int(pictureSize.height)
        let rect = transform.toPictureRect(desktopRect: desktopRect)
            .intersection(transform.primaryRegion.pictureRect)
            .intersection(CGRect(origin: .zero, size: pictureSize))
        guard !rect.isEmpty, let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == w, image.height == h,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CaptureError.encodingFailed }
        let bounds = CGRect(origin: .zero, size: pictureSize)
        context.setFillColor(gray: 0.13, alpha: 1)
        context.fill(bounds)
        let x = ceil(rect.minX), y = ceil(rect.minY)
        let clip = CGRect(x: x, y: pictureSize.height - floor(rect.maxY),
                          width: floor(rect.maxX) - x, height: floor(rect.maxY) - y)
        guard clip.width > 1, clip.height > 1 else { throw CaptureError.encodingFailed }
        context.clip(to: clip)
        context.draw(image, in: bounds)
        let data = NSMutableData()
        guard let masked = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CaptureError.encodingFailed }
        CGImageDestinationAddImage(destination, masked, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.encodingFailed }
        return CapturedFrame(jpegData: data as Data, pictureSize: pictureSize, transform: transform, capturedAt: capturedAt,
            monotonicSeconds: monotonicSeconds, captureMs: captureMs, encodeMs: encodeMs, tileDiffScore: 0,
            cursorPicturePoint: cursorPicturePoint.flatMap { rect.contains($0) ? $0 : nil },
            displaySummary: "Visible page only. Everything outside the page is masked.")
    }
}
