import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import Vision

/// 提供基于 ScreenCaptureKit 内存流抽帧的零弹窗截屏悬浮、剪贴板贴图、图片保存与 Vision 原生中英文 OCR 取词服务
/// 彻底移除外部 /usr/sbin/screencapture 调用，杜绝因 Ad-hoc 重编译导致的系统 TCC 录屏权限循环弹窗
@MainActor
final class ScreenshotPinService {
    static let shared = ScreenshotPinService()

    private let imageContext = CIContext(options: nil)

    private init() {}

    /// 通过已授权的 SCContentFilter（来自 SCContentSharingPicker 或缓存的 SCDisplay）直接抽取单帧高清截图
    /// 使用 1 帧 SCStream 管道而非 legacy CGWindowListCreateImage / screencapture，完全不触发额外的系统权限弹窗
    func captureSingleFrame(
        filter: SCContentFilter,
        cropRect: CGRect? = nil,
        baseSize: CGSize
    ) async -> NSImage? {
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let config = SCStreamConfiguration()

        if let crop = cropRect, crop.width > 10, crop.height > 10 {
            config.sourceRect = crop
            config.width = max(Int(crop.width * scale), 64)
            config.height = max(Int(crop.height * scale), 64)
        } else {
            let validW = max(baseSize.width, 200)
            let validH = max(baseSize.height, 140)
            config.width = Int(validW * scale)
            config.height = Int(validH * scale)
        }

        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.queueDepth = 3

        let collector = SingleFrameCollector()
        let stream = SCStream(filter: filter, configuration: config, delegate: collector)
        let sampleQueue = DispatchQueue(label: "com.openfloatmac.singleframe.\(UUID().uuidString)", qos: .userInteractive)

        do {
            try stream.addStreamOutput(collector, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
        } catch {
            return nil
        }

        let pixelBuffer = await collector.waitForFirstFrame(timeoutNanoseconds: 1_500_000_000)
        try? await stream.stopCapture()

        guard let buffer = pixelBuffer else { return nil }
        return imageFromPixelBuffer(buffer)
    }

    /// 从系统剪贴板读取图片；若剪贴板中是文本，则自动渲染为高对比度卡片贴图
    func imageFromClipboard() -> (image: NSImage, title: String)? {
        let pasteboard = NSPasteboard.general

        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let firstImage = images.first,
           firstImage.size.width > 4, firstImage.size.height > 4 {
            return (firstImage, "剪贴板贴图 (\(Int(firstImage.size.width))×\(Int(firstImage.size.height)))")
        }

        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            if let textImage = renderTextCardImage(text: text) {
                let preview = String(text.prefix(16)).replacingOccurrences(of: "\n", with: " ")
                return (textImage, "文本贴图: \(preview)")
            }
        }

        return nil
    }

    /// 将一段文本渲染为高清深色悬浮贴图
    private func renderTextCardImage(text: String) -> NSImage? {
        let maxWidth: CGFloat = 560
        let padding: CGFloat = 20
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]

        let attrString = NSAttributedString(string: text, attributes: attrs)
        let bounding = attrString.boundingRect(
            with: NSSize(width: maxWidth - padding * 2, height: 1600),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let cardWidth = min(max(ceil(bounding.width) + padding * 2, 240), maxWidth)
        let cardHeight = min(max(ceil(bounding.height) + padding * 2, 100), 900)
        let size = NSSize(width: cardWidth, height: cardHeight)

        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.15, alpha: 1.0).setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        attrString.draw(in: NSRect(x: padding, y: padding, width: cardWidth - padding * 2, height: cardHeight - padding * 2))
        image.unlockFocus()
        return image
    }

    func cgImageFromPixelBuffer(_ pixelBuffer: CVPixelBuffer, normalizedCrop: CGRect? = nil) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let region = normalizedCrop.map { crop in
            CGRect(x: image.extent.minX + crop.minX * image.extent.width,
                   y: image.extent.minY + (1 - crop.maxY) * image.extent.height,
                   width: crop.width * image.extent.width, height: crop.height * image.extent.height)
                .integral.intersection(image.extent)
        } ?? image.extent
        guard !region.isEmpty else { return nil }
        // 非延迟渲染：返回独立图像，而不是继续依赖流的像素缓冲区。
        return imageContext.createCGImage(image, from: region, format: .RGBA8,
                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false)
    }

    func imageFromPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> NSImage? {
        guard let image = cgImageFromPixelBuffer(pixelBuffer) else { return nil }
        return pinImage(from: image)
    }

    func pinImage(from image: CGImage) -> NSImage {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale,
                                                 height: CGFloat(image.height) / scale))
    }

    func copyImageToClipboard(_ image: CGImage) -> Bool {
        guard let data = pngData(for: image) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setData(data, forType: .png)
    }

    /// 面板弹出之前就已经冻结 CGImage，确认保存时不再向采集流取帧。
    func saveImageAsPNG(_ image: CGImage, suggestedName: String) async throws -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(suggestedName).png"
        panel.canCreateDirectories = true
        // 悬浮窗可在 App 未激活时响应点击，显式让文件选择面板显示在前面。
        NSApp.activate()
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        guard response == .OK, let url = panel.url else { return false }
        guard let data = pngData(for: image) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
        return true
    }

    private func pngData(for image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Vision 只接收按钮动作已经冻结的图像，并在后台识别。
    func performOCROnImage(_ image: CGImage) async throws -> String? {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }.value
    }

}

/// 用于从 SCStream 中极速抽取首帧完整画面的轻量收集器
private final class SingleFrameCollector: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CVPixelBuffer?, Never>?
    private var hasResumed = false

    func waitForFirstFrame(timeoutNanoseconds: UInt64) async -> CVPixelBuffer? {
        return await withCheckedContinuation { cont in
            lock.lock()
            self.continuation = cont
            lock.unlock()

            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                self.finish(with: nil)
            }
        }
    }

    private func finish(with buffer: CVPixelBuffer?) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed, let cont = continuation else { return }
        hasResumed = true
        continuation = nil
        cont.resume(returning: buffer)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let rawStatus = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        finish(with: pixelBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        finish(with: nil)
    }
}
