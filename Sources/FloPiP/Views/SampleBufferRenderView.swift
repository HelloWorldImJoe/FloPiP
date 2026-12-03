import AppKit
import AVFoundation
import CoreMedia
import CoreVideo

/// 同时支持 GPU 视频流 (AVSampleBufferDisplayLayer) 与高分静态截屏贴图 (CALayer) 的双模渲染视图
final class SampleBufferRenderView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let staticImageLayer = CALayer()
    private(set) var currentVideoDimensions: CGSize = CGSize(width: 1280, height: 800)
    // 只记录已提交给渲染器的帧，不记录被丢弃的采集帧。
    private var presentedPixelBuffer: CVPixelBuffer?
    private var presentedStillImage: CGImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayer()
    }

    private func setupLayer() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.clear.cgColor
        displayLayer.frame = bounds
        displayLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(displayLayer)

        staticImageLayer.contentsGravity = .resizeAspect
        staticImageLayer.backgroundColor = NSColor.clear.cgColor
        staticImageLayer.frame = bounds
        staticImageLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        staticImageLayer.isHidden = true
        layer?.addSublayer(staticImageLayer)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        staticImageLayer.frame = bounds
        CATransaction.commit()
    }

    /// 渲染静态截屏贴图（高 DPI Retina 零失真展示）
    func displayStaticImage(_ image: NSImage) {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
        displayStillFrame(cgImage)
    }

    func displayStillFrame(_ image: CGImage) {
        currentVideoDimensions = CGSize(width: image.width, height: image.height)
        presentedStillImage = image
        presentedPixelBuffer = nil
        staticImageLayer.contents = image
        staticImageLayer.contentsScale = window?.backingScaleFactor ?? 2
        displayLayer.isHidden = true
        staticImageLayer.isHidden = false
    }

    /// 采集流的时钟不用于预览排程：恢复后直接显示新帧，不等待旧时间戳。
    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        guard renderer.isReadyForMoreMediaData else { return }
        // DisplayImmediately 属于逐样本附件，不是 buffer 级附件。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let entry = CFArrayGetValueAtIndex(attachments, 0) {
            let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(entry).takeUnretainedValue()
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        renderer.enqueue(sampleBuffer)
        presentedPixelBuffer = buffer
        if presentedStillImage != nil {
            presentedStillImage = nil
            staticImageLayer.isHidden = true
            staticImageLayer.contents = nil
            displayLayer.isHidden = false
        }
        currentVideoDimensions = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    }

    /// 在按钮动作内冻结内容像素，不捕获工具栏、圆角或缩放黑边。
    func capturePresentedFrame() -> CGImage? {
        if let presentedStillImage { return presentedStillImage }
        guard let presentedPixelBuffer else { return nil }
        return ScreenshotPinService.shared.cgImageFromPixelBuffer(presentedPixelBuffer)
    }

    func flush() {
        presentedPixelBuffer = nil
        presentedStillImage = nil
        staticImageLayer.contents = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    /// 计算在 .resizeAspect 模式下，实际画面在当前 View 中的绘制矩形（剔除上下或左右黑边）
    func activeVideoRect() -> CGRect {
        guard currentVideoDimensions.width > 0, currentVideoDimensions.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        return AVMakeRect(aspectRatio: currentVideoDimensions, insideRect: bounds)
    }

    /// 将视图内的本地坐标 (AppKit 左下角原点) 转换为实际视频画面内的归一化坐标 (0...1, 左上角为 0,0)
    func normalizedVideoPoint(from viewPoint: NSPoint) -> CGPoint? {
        let videoRect = activeVideoRect()
        guard videoRect.width > 1, videoRect.height > 1,
              videoRect.contains(viewPoint) else {
            return nil
        }
        let normX = (viewPoint.x - videoRect.minX) / videoRect.width
        let normY = 1.0 - ((viewPoint.y - videoRect.minY) / videoRect.height)
        return CGPoint(x: normX, y: normY)
    }
}
