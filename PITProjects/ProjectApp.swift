import AppKit
import SwiftUI

@MainActor
final class ProjectAppDelegate: NSObject, NSApplicationDelegate {
    var onLaunch: (() -> Void)?
    var onReopen: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        onLaunch?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep the Desktop Quick Widget & Menu Bar helper alive even after closing the main window!
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            onReopen?()
        }
        return true
    }
}

@main
struct ProjectApp: App {
    struct WorkspaceServices {
        let library: ProjectLibrary
        let recorder: ProjectRecorder
        let voice: ProjectVoiceRecorder
        let shelf: DesktopShelfController
        let bridge: BrowserExtensionBridge
    }

    @NSApplicationDelegateAdaptor(ProjectAppDelegate.self) private var appDelegate
    private let workspace: Result<WorkspaceServices, Error>
    @Environment(\.openWindow) private var openWindow

    init() {
        do {
            let root = Self.storageDirectory
            let store = try ProjectStore(rootDirectory: root)
            let library = ProjectLibrary(store: store)
            let recorder = ProjectRecorder(library: library)
            let voice = ProjectVoiceRecorder(library: library)
            let shelf = DesktopShelfController(library: library, recorder: recorder, voice: voice)
            let bridge = BrowserExtensionBridge(library: library, shelf: shelf)
            bridge.start()
            workspace = .success(WorkspaceServices(library: library, recorder: recorder, voice: voice, shelf: shelf, bridge: bridge))
        } catch {
            workspace = .failure(error)
        }
    }

    var body: some Scene {
        Window("pit", id: "projects") {
            Group {
                switch workspace {
                case .success(let services):
                    ProjectWindow(
                        library: services.library,
                        recorder: services.recorder,
                        voice: services.voice,
                        shelf: services.shelf,
                        bridge: services.bridge
                    )
                    .onAppear {
                        appDelegate.onReopen = { openWindow(id: "projects") }
                        services.shelf.bootstrap { openWindow(id: "projects") }
                        services.bridge.start()
                    }
                case .failure(let error):
                    ContentUnavailableView("无法打开项目库", systemImage: "exclamationmark.triangle",
                                           description: Text(error.localizedDescription))
                }
            }
            .frame(minWidth: 820, idealWidth: 1240, minHeight: 540, idealHeight: 780)
            .tint(ProjectAppearance.selectionBlue)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 780)

        MenuBarExtra("pit", systemImage: "tray.and.arrow.down.fill") {
            if case .success(let services) = workspace {
                Button(services.shelf.isVisible ? "隐藏桌面小组件 (⌥⇧P)" : "显示桌面小组件 (⌥⇧P)") {
                    services.shelf.toggle()
                }
                Button(services.shelf.pinMode == .floating ? "切换为：贴在桌面壁纸层" : "切换为：全局置顶悬浮") {
                    services.shelf.togglePinMode()
                }
                Menu("小组件形态（当前：\(services.shelf.style.label)）") {
                    ForEach(DesktopShelfController.WidgetStyle.allCases, id: \.self) { style in
                        Button(services.shelf.style == style ? "✓ \(style.label)" : style.label) {
                            services.shelf.setStyle(style)
                        }
                    }
                }
                Divider()
                Button("一键粘贴剪贴板到 pit (⌥⇧V)") {
                    services.shelf.quickPasteFromAnywhere()
                }
                Button(services.voice.isRecording ? "停止并保存语音灵感 (⌥⇧R)" : "开始语音灵感输入 (⌥⇧R)") {
                    services.shelf.toggleVoiceCapture()
                }
                Button(services.recorder.phase == .recording ? "停止并保存录屏 (⌥⇧S)" : "录制屏幕 / 窗口 (⌥⇧S)") {
                    services.shelf.toggleScreenRecording()
                }
                Divider()
                Button(services.bridge.isExtensionConnected ? "Chrome 插件（已连接 · \(services.bridge.syncedCount) 条）…" : "安装 Chrome 浏览器插件…") {
                    services.shelf.openMainWindow()
                    NotificationCenter.default.post(name: .pitOpenChromeExtensionSheet, object: nil)
                }
                Divider()
                Button(services.shelf.launchAtLogin ? "✓ 开机自动启动（桌面常驻）" : "开机自动启动（桌面常驻）") {
                    services.shelf.toggleLaunchAtLogin()
                }
                Button("打开 pit 主窗口") {
                    services.shelf.openMainWindow()
                }
                Divider()
                Button("退出 pit") {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private static var storageDirectory: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["PIT_PROJECTS_DATA_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return URL.applicationSupportDirectory.appending(path: "PIT Projects", directoryHint: .isDirectory)
    }
}
