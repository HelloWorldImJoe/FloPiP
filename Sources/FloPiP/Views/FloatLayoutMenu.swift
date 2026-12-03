import ScreenCaptureKit
import SwiftUI

struct FloatLayoutMenu: View {
    @ObservedObject var manager: PiPManager

    var body: some View {
        Menu("浮窗布局") {
            Button("保存当前布局…") { manager.promptToSaveLayout() }
                .disabled(manager.sessions.isEmpty || manager.isRestoringLayout)
            Button("找回屏幕外的浮窗") { manager.recoverOffscreenFloats() }
                .disabled(manager.sessions.isEmpty)
            if !manager.layouts.isEmpty {
                Divider()
                ForEach(manager.layouts) { layout in
                    Menu(layout.name) {
                        Button("恢复 \(layout.entries.count) 个浮窗") { manager.restoreLayout(layout) }
                            .disabled(manager.isRestoringLayout)
                        Button("删除布局", role: .destructive) { manager.removeLayout(layout) }
                    }
                }
            }
            if !manager.pendingLayoutEntries.isEmpty {
                Divider()
                Menu("待恢复来源（\(manager.pendingLayoutEntries.count)）") {
                    Button("重试未找到的来源") { manager.retryMissingLayoutSources() }
                        .disabled(manager.isRestoringLayout)
                    Button("刷新可绑定窗口") { Task { await manager.refreshShareableContent() } }
                    ForEach(manager.pendingLayoutEntries) { entry in
                        if case let .window(bundleID, _, _, _, _) = entry.source {
                            let candidates = manager.availableWindows.filter { $0.owningApplication?.bundleIdentifier == bundleID }
                            if !candidates.isEmpty {
                                Menu("重新绑定：\(entry.title)") {
                                    ForEach(candidates, id: \.windowID) { candidate in
                                        Button(candidate.title ?? candidate.owningApplication?.applicationName ?? "窗口") {
                                            manager.rebindLayoutWindow(entry, to: candidate)
                                        }
                                    }
                                }
                            } else { Text(entry.title) }
                        } else { Text(entry.title) }
                    }
                }
            }
        }
    }
}
