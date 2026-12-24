import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import IPhoneKit

/// A screen recording made from screenshots, for devices whose own recording service isn't
/// available: about one frame a second, each shown for as long as it took to take.
enum ScreenshotRecorder {
    static func record(seconds: Double, to path: String, frame: () throws -> CGImage) throws -> (frames: Int, size: (Int, Int)) {
        let first = try frame()
        let scale = min(1, 1280 / Double(max(first.width, first.height)))
        let w = max(2, Int(Double(first.width) * scale) & ~1), h = max(2, Int(Double(first.height) * scale) & ~1)
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(input) else { throw ToolError("Couldn't set up the video file.") }
        writer.add(input)
        guard writer.startWriting() else { throw ToolError("Couldn't start the video file: \(writer.error.map { String(describing: $0) } ?? "unknown error").") }
        writer.startSession(atSourceTime: .zero)
        let start = Date()
        var frames = 0
        func append(_ img: CGImage, at t: Double) throws {
            guard let pool = adaptor.pixelBufferPool else { throw ToolError("The video encoder has no buffers.") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw ToolError("Couldn't make a video frame.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.01) }
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600))
            frames += 1
        }
        try append(first, at: 0)
        var last = first
        while Date().timeIntervalSince(start) < seconds {
            if let img = try? frame() { last = img }
            try append(last, at: min(Date().timeIntervalSince(start), seconds))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600))
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw ToolError("The video didn't save: \(writer.error.map { String(describing: $0) } ?? "unknown error").") }
        return (frames, (w, h))
    }
}
