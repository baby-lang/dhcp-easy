import SwiftUI
import AppKit
import DHCPEasyCore

@main
struct DHCPEasyApp: App {
    @NSApplicationDelegateAdaptor(DHCPEasyAppDelegate.self) private var appDelegate

    init() {
        if CommandLine.arguments.contains("--server-mode") {
            runDaemonMode(args: CommandLine.arguments)
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(manager: appDelegate.serverManager)
                .frame(minWidth: 920, idealWidth: 1060, minHeight: 680, idealHeight: 760)
        }
        .defaultSize(width: 1060, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 DHCP Easy") {
                    AboutPanel.show()
                }
            }
        }
    }
}

final class DHCPEasyAppDelegate: NSObject, NSApplicationDelegate {
    private(set) lazy var serverManager = ServerManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        serverManager.shutdownDaemon()
        Thread.sleep(forTimeInterval: 0.2)
    }
}

final class AboutPanel: NSWindowController {
    private static var shared: AboutPanel?

    static func show() {
        if shared == nil { shared = AboutPanel() }
        shared?.showWindow(nil)
        shared?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 260),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "关于 DHCP Easy"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = NSHostingView(rootView: VStack(spacing: 14) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 54))
                .symbolRenderingMode(.hierarchical)
            Text("DHCP Easy")
                .font(.title2.weight(.semibold))
            Text("一键准备网卡、启动 DHCP、查看租约。")
                .foregroundStyle(.secondary)
            Text("Version 1.0")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text("版权所有 © 2026 李金辉。保留所有权利。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }.padding(32))
    }

    required init?(coder: NSCoder) { fatalError() }
}
