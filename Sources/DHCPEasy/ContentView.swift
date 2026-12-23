import SwiftUI
import AppKit
import DHCPEasyCore

struct ContentView: View {
    @ObservedObject var manager: ServerManager
    @State private var copiedText: String?

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            HStack(spacing: 0) {
                configurationPane
                    .frame(width: 360)
                    .padding(16)
                    .background(Color(nsColor: .windowBackgroundColor))
                Divider()
                VStack(spacing: 0) {
                    leasesPane
                    Divider()
                    logPane
                        .frame(height: 220)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .bottom) {
            if let copiedText {
                Text(copiedText)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 14)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 28, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(statusColor, .blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("DHCP Easy")
                    .font(.headline)
                Text(manager.privilegeMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Label(manager.status.rawValue, systemImage: statusSymbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(statusColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            Button {
                manager.refreshInterfaces()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("刷新网卡")

            Button {
                manager.status == .running || manager.status == .starting ? manager.stopServer() : manager.startOneClick()
            } label: {
                Label(manager.status == .running || manager.status == .starting ? "停止" : "一键启动", systemImage: manager.status == .running || manager.status == .starting ? "stop.fill" : "play.fill")
                    .frame(width: 104)
            }
            .controlSize(.large)
            .keyboardShortcut(.return, modifiers: [.command])
            .disabled(manager.status == .preparing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var configurationPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section("网卡") {
                    Picker("发放 DHCP", selection: $manager.config.interfaceName) {
                        ForEach(manager.interfaces) { iface in
                            Text("\(iface.displayName)  \(iface.name)")
                                .tag(iface.name)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: manager.config.interfaceName) { _, _ in
                        manager.fillFromSelectedInterfaceIfUseful()
                        manager.runStartupChecks()
                    }

                    selectedInterfaceCard

                    Toggle("共享上网", isOn: $manager.config.shareInternet)
                        .toggleStyle(.switch)
                        .onChange(of: manager.config.shareInternet) { _, enabled in
                            if enabled {
                                manager.config.provideGateway = true
                                manager.config.gateway = manager.config.serverIP
                            }
                            manager.runStartupChecks()
                        }

                    if manager.config.shareInternet {
                        Picker("上联网卡", selection: $manager.config.internetInterface) {
                            ForEach(manager.interfaces) { iface in
                                Text("\(iface.displayName)  \(iface.name)")
                                    .tag(iface.name)
                            }
                        }
                    }
                }

                section("地址") {
                    Picker("预设网段", selection: $manager.selectedPreset) {
                        ForEach(ServerManager.NetworkPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: manager.selectedPreset) { _, preset in
                        manager.applyPreset(preset)
                    }

                    fieldRow("服务地址") {
                        OctetIPField($manager.config.serverIP) {
                            manager.syncPoolFromServerIP()
                            manager.runStartupChecks()
                        }
                    }

                    fieldRow("子网掩码") {
                        OctetIPField($manager.config.subnetMask) {
                            manager.syncPoolFromServerIP()
                            manager.runStartupChecks()
                        }
                    }

                    HStack {
                        Text("地址池")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .leading)
                        VStack(spacing: 8) {
                            OctetIPField($manager.config.poolStart) { manager.runStartupChecks() }
                            OctetIPField($manager.config.poolEnd) { manager.runStartupChecks() }
                        }
                        Button {
                            manager.syncPoolFromServerIP()
                            manager.runStartupChecks()
                        } label: {
                            Image(systemName: "wand.and.stars")
                        }
                        .help("根据服务地址自动生成地址池")
                    }

                    Toggle("向客户端发送网关", isOn: $manager.config.provideGateway)
                        .toggleStyle(.checkbox)
                        .disabled(manager.config.shareInternet)
                    if manager.config.provideGateway || manager.config.shareInternet {
                        fieldRow("网关") {
                            OctetIPField($manager.config.gateway) { manager.runStartupChecks() }
                        }
                    }

                    fieldRow("DNS") {
                        OctetIPField($manager.config.dns) { manager.runStartupChecks() }
                    }
                }

                section("检查") {
                    VStack(spacing: 8) {
                        ForEach(manager.startupChecks) { check in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: icon(for: check.level))
                                    .foregroundStyle(color(for: check.level))
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(check.title)
                                        .font(.caption.weight(.semibold))
                                    Text(check.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(8)
                            .background(color(for: check.level).opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                section("高级") {
                    Stepper(value: $manager.config.leaseTime, in: 60...86400, step: 300) {
                        Text("租约 \(manager.config.leaseTime / 60) 分钟")
                    }
                    .onChange(of: manager.config.leaseTime) { _, _ in manager.runStartupChecks() }
                }

                Text("版权所有 © 2026 李金辉。保留所有权利。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
        }
    }

    private var leasesPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("租约")
                    .font(.headline)
                Text("\(manager.leases.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copy(manager.leases.map(\.ipAddress).joined(separator: "\n"), label: "已复制全部地址")
                } label: {
                    Label("复制地址", systemImage: "doc.on.doc")
                }
                .disabled(manager.leases.isEmpty)
                Button {
                    manager.exportLogs()
                } label: {
                    Label("导出日志", systemImage: "square.and.arrow.up")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if manager.leases.isEmpty {
                ContentUnavailableView(
                    manager.status == .running ? "等待客户端获取地址" : "服务未运行",
                    systemImage: manager.status == .running ? "antenna.radiowaves.left.and.right" : "pause.circle",
                    description: Text(manager.status == .running ? "客户端连接后会显示 IP、MAC 和主机名。" : "点击右上角一键启动。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(manager.leases) {
                    TableColumn("IP") { lease in
                        Button(lease.ipAddress) { copy(lease.ipAddress, label: "已复制 IP") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.blue)
                    }
                    TableColumn("") { lease in
                        Button {
                            copy(lease.ipAddress, label: "已复制 IP")
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("复制这个地址")
                    }
                    .width(34)
                    TableColumn("MAC") { lease in
                        Button(lease.macAddress) { copy(lease.macAddress, label: "已复制 MAC") }
                            .buttonStyle(.plain)
                    }
                    TableColumn("主机名") { lease in
                        Text(lease.hostname.isEmpty ? "-" : lease.hostname)
                    }
                    TableColumn("剩余") { lease in
                        Text(formatRemaining(lease.remainingSeconds))
                    }
                    TableColumn("") { lease in
                        Button {
                            manager.releaseLease(lease)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("释放租约")
                    }
                    .width(42)
                }
            }
        }
    }

    private var selectedInterfaceCard: some View {
        let iface = manager.selectedInterface()
        let link = manager.selectedInterfaceLinkStatus()

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(link.active ? "已连接" : "未连接", systemImage: link.active ? "cable.connector" : "cable.connector.slash")
                    .foregroundStyle(link.active ? .green : .orange)
                Spacer()
                Text(manager.interfaceMonitorMessage)
                    .foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))

            interfaceInfoRow("当前地址", value: iface?.ipAddress ?? "无 IPv4 地址")
            interfaceInfoRow("当前掩码", value: iface?.netmask ?? "-")
            interfaceInfoRow("接口名称", value: iface.map { "\($0.displayName) (\($0.name))" } ?? manager.config.interfaceName)
            Divider()
            interfaceInfoRow("启动后设置为", value: "\(manager.config.serverIP) / \(manager.config.subnetMask)")
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var logPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("日志")
                    .font(.headline)
                Spacer()
                Button {
                    copy(manager.logs.map(\.message).joined(separator: "\n"), label: "已复制日志")
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("复制日志")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(manager.logs) { entry in
                            Text("[\(time(entry.timestamp))] \(entry.message)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
                .onChange(of: manager.logs.count) { _, _ in
                    if let last = manager.logs.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
    }

    private var statusColor: Color {
        switch manager.status {
        case .running: return .green
        case .preparing, .starting: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private var statusSymbol: String {
        switch manager.status {
        case .running: return "checkmark.circle.fill"
        case .preparing, .starting: return "clock.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .stopped: return "power.circle"
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private func interfaceInfoRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func icon(for level: StartupCheckLevel) -> String {
        switch level {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func color(for level: StartupCheckLevel) -> Color {
        switch level {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func copy(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedText = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            copiedText = nil
        }
    }

    private func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    private func formatRemaining(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}

struct OctetIPField: View {
    enum Field: Hashable {
        case first, second, third, fourth
    }

    @Binding var ip: String
    @State private var o1 = ""
    @State private var o2 = ""
    @State private var o3 = ""
    @State private var o4 = ""
    @FocusState private var focus: Field?
    let onCommit: () -> Void

    init(_ ip: Binding<String>, onCommit: @escaping () -> Void = {}) {
        self._ip = ip
        self.onCommit = onCommit
    }

    var body: some View {
        HStack(spacing: 2) {
            octet($o1, field: .first, next: .second)
            dot
            octet($o2, field: .second, next: .third)
            dot
            octet($o3, field: .third, next: .fourth)
            dot
            octet($o4, field: .fourth, next: nil)
        }
        .onAppear { parseIP() }
        .onChange(of: ip) { _, _ in parseIP() }
        .onChange(of: o1) { _, _ in changed(.first, next: .second) }
        .onChange(of: o2) { _, _ in changed(.second, next: .third) }
        .onChange(of: o3) { _, _ in changed(.third, next: .fourth) }
        .onChange(of: o4) { _, _ in changed(.fourth, next: nil) }
    }

    private var dot: some View {
        Text(".")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func octet(_ value: Binding<String>, field: Field, next: Field?) -> some View {
        TextField("0", text: value)
            .textFieldStyle(.roundedBorder)
            .font(.system(.caption, design: .monospaced))
            .frame(width: 42)
            .multilineTextAlignment(.center)
            .focused($focus, equals: field)
            .onSubmit { onCommit() }
    }

    private func changed(_ field: Field, next: Field?) {
        syncToBinding()
        guard focus == field, let next, value(for: field).count >= 3 else { return }
        focus = next
    }

    private func parseIP() {
        let parts = ip.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return }
        if o1 != parts[0] { o1 = parts[0] }
        if o2 != parts[1] { o2 = parts[1] }
        if o3 != parts[2] { o3 = parts[2] }
        if o4 != parts[3] { o4 = parts[3] }
    }

    private func syncToBinding() {
        o1 = clean(o1)
        o2 = clean(o2)
        o3 = clean(o3)
        o4 = clean(o4)
        guard !(o1.isEmpty || o2.isEmpty || o3.isEmpty || o4.isEmpty) else { return }
        let nextIP = "\(o1).\(o2).\(o3).\(o4)"
        if nextIP != ip {
            ip = nextIP
            onCommit()
        }
    }

    private func clean(_ value: String) -> String {
        let digits = value.filter(\.isNumber)
        guard !digits.isEmpty else { return "" }
        let prefix = String(digits.prefix(3))
        let intValue = min(Int(prefix) ?? 0, 255)
        return "\(intValue)"
    }

    private func value(for field: Field) -> String {
        switch field {
        case .first: return o1
        case .second: return o2
        case .third: return o3
        case .fourth: return o4
        }
    }
}
