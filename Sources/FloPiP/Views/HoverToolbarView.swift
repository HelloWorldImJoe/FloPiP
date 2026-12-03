import SwiftUI

/// Shared with the AppKit hit-test view so the entire enlarged control stays clickable.
enum HoverToolbarMetrics {
    static let topInset: CGFloat = 12
    static let bottomInset: CGFloat = 12
    static let controlSize: CGFloat = 32
    static let topBand: CGFloat = topInset + controlSize + 8
    static let bottomBand: CGFloat = bottomInset + controlSize + 16
}

/// 鼠标移入画中画或截屏贴图窗口时淡入显示的悬浮工具栏。
struct HoverToolbarView: View {
    @ObservedObject var session: CaptureSessionModel
    private let availableFPS = [1, 5, 15, 30, 60]
    private let sideInset: CGFloat = 12

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    titleArea
                        .layoutPriority(-1)
                        .allowsHitTesting(false)
                    Spacer(minLength: 0)
                        .allowsHitTesting(false)
                    ViewThatFits(in: .horizontal) {
                        topActions(showLabels: true)
                        topActions(showLabels: false)
                    }
                }
                .padding(.horizontal, sideInset)
                .padding(.top, HoverToolbarMetrics.topInset)
                .padding(.bottom, 8)
                .background {
                    LinearGradient(colors: [.black.opacity(0.88), .clear], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                }

                Spacer(minLength: 0).allowsHitTesting(false)

                HStack(spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        bottomActions(compact: false)
                        bottomActions(compact: true)
                    }
                    Spacer(minLength: 0).allowsHitTesting(false)
                }
                .padding(.leading, sideInset)
                .padding(.trailing, 24) // 给右下角的缩放手柄留空。
                .padding(.bottom, HoverToolbarMetrics.bottomInset)
            }
            .opacity(session.isHovering ? 1 : 0)
            .allowsHitTesting(session.isHovering)
            .animation(.easeInOut(duration: 0.16), value: session.isHovering)
            .environment(\.colorScheme, .dark)

            if session.toastMessage == nil && (session.isCaptureInterrupted || session.isPreviewExpanded) {
                VStack {
                    Spacer()
                    Label(session.isCaptureInterrupted ? session.captureBadge : (session.isPreviewPinned ? "预览已固定 · Esc 收起" : "点击固定预览"),
                          systemImage: session.isCaptureInterrupted ? "arrow.triangle.2.circlepath" : "viewfinder")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.80), in: Capsule())
                        .padding(.bottom, session.isHovering ? HoverToolbarMetrics.bottomBand : 8)
                }
                .allowsHitTesting(false)
            }

            if let toast = session.toastMessage {
                Text(toast)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.85), in: Capsule())
                    .padding(.horizontal, sideInset)
                    .allowsHitTesting(false)
            }
        }
    }

    private var titleArea: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.white.opacity(0.7))
            Circle()
                .fill(session.isVNCSession || session.isPaused || session.isCaptureInterrupted ? Color.orange
                      : session.isStaticScreenshot ? Color.purple
                      : session.isInteractiveMode ? Color.cyan : Color.green)
                .frame(width: 8, height: 8)
            Text(session.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            if session.isCaptureInterrupted {
                Text(session.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.white)
        .accessibilityHidden(true)
    }

    private func topActions(showLabels: Bool) -> some View {
        HStack(spacing: showLabels ? 7 : 3) {
            Menu {
                Button(session.isPreviewPinned ? "收起放大预览" : "固定放大预览") { session.onPreviewRequested?() }
                Divider()
                Button("自动贴合比例（消除黑边）") { session.onFitAspectRatioRequested?() }
                Divider()
                Button("小尺寸 (320pt 宽)") { session.onResizePresetRequested?(320) }
                Button("标准尺寸 (480pt 宽)") { session.onResizePresetRequested?(480) }
                Button("大尺寸 (720pt 宽)") { session.onResizePresetRequested?(720) }
                Button("特大尺寸 (960pt 宽)") { session.onResizePresetRequested?(960) }
            } label: {
                menuLabel("尺寸")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("悬浮窗尺寸")
            .help("调整悬浮窗尺寸或贴合画面比例")

            if showLabels {
                if session.supportsSourceParking {
                    action(session.sourceParkingTitle,
                           icon: session.isSourceParked ? "macwindow.badge.minus" : "display",
                           active: session.isSourceParked) { session.toggleSourceParking() }
                        .disabled(session.isChangingSourceParking)
                }
                if canRevealSource {
                    action("跳转到源窗口", icon: "arrow.up.forward.app") { session.bringSourceToFront() }
                }
                action(session.floatAboveFullScreen ? "切换为普通置顶" : "在全屏应用之上置顶",
                       icon: session.floatAboveFullScreen ? "pin.fill" : "pin", active: session.floatAboveFullScreen) {
                    session.floatAboveFullScreen.toggle()
                }
            } else {
                Menu {
                    if canRevealSource {
                        Button("跳转到源窗口") { session.bringSourceToFront() }
                    }
                    if session.supportsSourceParking {
                        Button(session.sourceParkingTitle) { session.toggleSourceParking() }
                            .disabled(session.isChangingSourceParking)
                    }
                    Toggle("全屏之上置顶", isOn: $session.floatAboveFullScreen)
                } label: {
                    chip(icon: "ellipsis", text: nil, active: session.floatAboveFullScreen)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("更多窗口操作")
                .help("更多窗口操作")
            }
            if !session.isStaticScreenshot {
                let mode = session.isInteractiveMode ? "互动中" : "拖动模式"
                action(session.isInteractiveMode ? "切换到拖动模式" : "开启互动模式",
                       icon: session.isInteractiveMode ? "hand.tap.fill" : "hand.tap",
                       text: showLabels ? mode : nil, active: session.isInteractiveMode) {
                    session.isInteractiveMode.toggle()
                }
            }
            action(session.isClickThrough ? "关闭鼠标穿透" : "开启鼠标穿透",
                   icon: "cursorarrow.click.badge.clock", text: showLabels ? "穿透" : nil,
                   active: session.isClickThrough) { session.isClickThrough.toggle() }
            action("关闭悬浮窗", icon: "xmark") { session.onCloseRequested?() }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var canRevealSource: Bool {
        !session.isStaticScreenshot && !session.isVNCSession && session.sourcePID != nil
    }

    private func bottomActions(compact: Bool) -> some View {
        HStack(spacing: compact ? 2 : 7) {
            if !session.isStaticScreenshot {
                action(session.isPaused ? "恢复画面更新" : "暂停画面更新",
                       icon: session.isPaused ? "play.fill" : "pause.fill") { session.isPaused.toggle() }
                if !compact {
                    Menu {
                        fpsChoices
                    } label: {
                        menuLabel("\(session.fps) FPS")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .accessibilityLabel("帧率")
                    .help("调整帧率")

                    action("定格为贴图", icon: "camera.viewfinder") { session.freezeCurrentFrameAsPin() }
                }
            }

            action("截取点击时的画面并识别文字", icon: compact ? nil : "text.viewfinder", text: "OCR") {
                session.recognizeTextWithOCR()
            }
            .accessibilityIdentifier("pip.snapshot.ocr")
            action("复制图片", icon: "document.on.document") { session.copyCurrentFrameToClipboard() }
                .accessibilityIdentifier("pip.snapshot.copy")
            action("保存 PNG", icon: "square.and.arrow.down") { session.saveCurrentFrameAsPNG() }
                .accessibilityIdentifier("pip.snapshot.save")

            if compact {
                Menu {
                    if !session.isStaticScreenshot {
                        Menu("帧率") { fpsChoices }
                        Button("定格为贴图") { session.freezeCurrentFrameAsPin() }
                        Divider()
                    }
                    Menu("透明度") {
                        ForEach([25, 50, 75, 100], id: \.self) { percent in
                            Button("\(percent)%") { session.opacity = Double(percent) / 100 }
                        }
                    }
                } label: {
                    chip(icon: "ellipsis", text: nil)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("更多画面操作")
                .help("更多画面操作")
            } else {
                Slider(value: $session.opacity, in: 0.25...1) {
                    Image(systemName: "sun.min.fill")
                }
                .frame(width: 74, height: HoverToolbarMetrics.controlSize)
                .tint(.white)
                .accessibilityLabel("窗口透明度")
                .help("调节窗口透明度")
            }
        }
        .padding(.horizontal, compact ? 4 : 8)
        .padding(.vertical, 8)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.17), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var fpsChoices: some View {
        Picker("帧率", selection: $session.fps) {
            ForEach(availableFPS, id: \.self) { rate in Text("\(rate) FPS").tag(rate) }
        }
        .pickerStyle(.inline)
    }

    private func menuLabel(_ title: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 12, weight: .semibold))
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
        }
        .padding(.horizontal, 7)
        .frame(height: HoverToolbarMetrics.controlSize)
        .foregroundStyle(.white)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }

    private func action(_ label: String, icon: String?, text: String? = nil, active: Bool = false,
                        onPress: @escaping () -> Void) -> some View {
        Button(action: onPress) { chip(icon: icon, text: text, active: active) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .help(label)
    }

    private func chip(icon: String?, text: String?, active: Bool = false) -> some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 14, weight: .medium)) }
            if let text { Text(text).font(.system(size: 12, weight: .semibold)) }
        }
        .padding(.horizontal, text == nil ? 0 : icon == nil ? 3 : 7)
        .frame(minWidth: HoverToolbarMetrics.controlSize)
        .frame(height: HoverToolbarMetrics.controlSize)
        .foregroundStyle(.white)
        .background(active ? Color.blue.opacity(0.85) : .white.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }
}
