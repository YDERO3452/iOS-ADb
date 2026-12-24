import SwiftUI

/// 局域网扫描页：Bonjour + SSDP + 子网端口探测三路结果按 IP 归并成主机卡片。
/// 入口在控制台首页「局域网扫描」卡片，不依赖 ADB 设备。
struct LANScannerSheet: View {
    @StateObject private var store = LANScannerStore()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    summaryCard
                    if store.permissionDenied {
                        permissionNotice
                    }
                    if store.isScanning && store.hosts.isEmpty {
                        scanningCard
                    }
                    if !store.hosts.isEmpty {
                        hostsSection
                        if store.isScanning { scanningFooter }
                    } else if !store.isScanning && store.didScan {
                        emptyState
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle("局域网扫描")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if store.isScanning {
                            store.stopScan()
                        } else {
                            store.startScan()
                        }
                    } label: {
                        Image(systemName: store.isScanning ? "stop.circle" : "arrow.clockwise")
                            .foregroundStyle(Color.md3Primary)
                    }
                    .accessibilityLabel(store.isScanning ? "停止扫描" : "重新扫描")
                }
            }
            .navigationDestination(for: LANHost.self) { host in
                LANHostDetailView(host: host)
            }
        }
        .onAppear {
            if !store.didScan && !store.isScanning {
                store.startScan()
            }
        }
    }

    // MARK: - 顶部概览

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3PrimaryContainer)
                    Image(systemName: "wifi")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.md3OnPrimaryContainer)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(store.subtitle)
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                        .fixedSize(horizontal: false, vertical: true)
                    if !store.networkSummary.isEmpty {
                        Text(store.networkSummary)
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if store.isScanning {
                    MDIndeterminateBar()
                        .frame(width: 36)
                }
            }

            if store.isScanning {
                if store.progress > 0.01 && store.progress < 0.999 {
                    ProgressView(value: min(max(store.progress, 0), 1))
                        .progressViewStyle(.linear)
                        .tint(Color.md3Primary)
                }
                MDButton(title: "停止扫描", symbol: "stop.fill", style: .tonal) {
                    store.stopScan()
                }
            } else if store.didScan {
                MDButton(title: "重新扫描", symbol: "arrow.clockwise", style: .tonal) {
                    store.startScan()
                }
            }

            if !store.hosts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        statPill("\(store.hosts.count)", "台设备")
                        statPill("\(store.serviceCount)", "项服务")
                        if store.connectableCount > 0 {
                            statPill("\(store.connectableCount)", "台可连接")
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.large, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private func statPill(_ value: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(value)
                .font(MDType.label)
                .foregroundStyle(Color.md3OnSurface)
            Text(label)
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Capsule().fill(Color.md3ContainerHigh))
    }

    private var permissionNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.md3Error)
                .accessibilityHidden(true)
            Text("本地网络权限被拒绝，Bonjour / WSD / SSDP 结果可能为空；请到系统设置里允许 Adb Toolkit 访问本地网络。")
                .font(MDType.label)
                .foregroundStyle(Color.md3OnErrorContainer)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ErrorContainer))
    }

    private var scanningCard: some View {
        HStack(alignment: .top, spacing: 12) {
            ProgressView()
                .tint(Color.md3Primary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(store.stage.isEmpty ? "正在扫描局域网…" : store.stage)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text("Bonjour（含 TXT）、SSDP、WSD 单播、LLMNR 反向查询和子网端口同时探测，结果按 IP 合并。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private var emptyState: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 22))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("没有发现局域网设备")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text(store.statusMessage
                     ?? "确认手机和设备连接同一个 Wi-Fi，路由器未开启 AP 隔离；部分设备会屏蔽端口探测。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    // MARK: - 主机列表

    private var hostsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("设备")
                .font(MDType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            LazyVStack(spacing: 10) {
                ForEach(store.hosts) { host in
                    NavigationLink(value: host) {
                        hostCard(host)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hostAccessibility(host))
                    .accessibilityHint("查看开放服务")
                }
            }
        }
    }

    private func hostCard(_ host: LANHost) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(host.hasConnectableService
                          ? Color.md3PrimaryContainer
                          : Color.md3ContainerHigh)
                Image(systemName: host.primarySymbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(host.hasConnectableService
                                     ? Color.md3OnPrimaryContainer
                                     : Color.md3OnSurfaceVariant)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.displayName)
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !host.model.isEmpty {
                        Text(host.model)
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if !host.vendor.isEmpty {
                        Text(host.vendor)
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                HStack(spacing: 6) {
                    if host.hasName {
                        Text(host.ip)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                    if host.services.isEmpty {
                        Text("未发现开放服务")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    } else {
                        let kinds = host.tagKinds
                        ForEach(Array(kinds.prefix(2)), id: \.self) { kind in
                            serviceTag(kind)
                        }
                        if kinds.count > 2 {
                            Text("+\(kinds.count - 2)")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.md3Outline)
                .accessibilityHidden(true)
                .padding(.top, 4)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
        .contentShape(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous))
    }

    private func serviceTag(_ kind: LANServiceKind) -> some View {
        Text(kind.tag)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.md3OnSecondaryContainer)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.md3SecondaryContainer))
    }

    private func hostAccessibility(_ host: LANHost) -> String {
        let services: String
        if host.tagKinds.isEmpty {
            services = "未发现开放服务"
        } else {
            services = "服务：" + host.tagKinds.map(\.tag).joined(separator: "、")
        }
        var parts = [host.displayName, host.ip, services]
        if !host.model.isEmpty { parts.append(host.model) }
        if !host.vendor.isEmpty { parts.append("厂商 \(host.vendor)") }
        if !host.mac.isEmpty { parts.append("MAC \(host.mac)") }
        return parts.joined(separator: "，")
    }

    private var scanningFooter: some View {
        HStack(spacing: 10) {
            MDIndeterminateBar()
                .frame(width: 40)
            Text(store.stage.isEmpty ? "仍在扫描，列表会继续更新…" : store.stage)
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - 主机详情

private struct LANHostDetailView: View {
    let host: LANHost
    @State private var connectTarget: LANConnectRequest?
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                headerCard
                MDSection("开放服务", footer: servicesFooter) {
                    if host.sortedServices.isEmpty {
                        emptyServices
                    } else {
                        ForEach(Array(host.sortedServices.enumerated()), id: \.element.id) { index, service in
                            if index > 0 { MDDivider() }
                            serviceRow(service)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(AppBackground())
        .navigationTitle(host.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .fullScreenCover(item: $connectTarget) { target in
            connectSheet(for: target)
        }
    }

    private var servicesFooter: String {
        host.hasConnectableService
            ? "SMB、SSH、VNC/RDP、打印机（631/9100/515）、RTSP 摄像头会预填地址和端口；账号密码仍由各自页面处理并存入 Keychain。"
            : "这里只展示发现结果；未发现可直接连接的 SMB / SSH / 远程桌面 / 打印机 / RTSP 摄像头服务。"
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(host.hasConnectableService
                              ? Color.md3PrimaryContainer
                              : Color.md3ContainerHigh)
                    Image(systemName: host.primarySymbol)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(host.hasConnectableService
                                         ? Color.md3OnPrimaryContainer
                                         : Color.md3OnSurfaceVariant)
                }
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(host.displayName)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(2)
                    Text(host.ip)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    if !host.model.isEmpty {
                        Text(host.model)
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(2)
                    }
                    if !host.vendor.isEmpty || !host.mac.isEmpty {
                        Text([host.vendor, host.mac].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    HStack(spacing: 4) {
                        Text("名称来源")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                        Text(host.nameSource?.title ?? "IP")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.md3OnSecondaryContainer)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.md3SecondaryContainer))
                    }
                }
                Spacer(minLength: 0)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(host.sortedSources), id: \.self) { source in
                        sourceChip(source)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.large, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private var emptyServices: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 22))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("没有发现开放服务")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text("主机在线，但探测列表里的端口没有响应；可能被防火墙拦截，或服务不在常见端口。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func serviceRow(_ service: LANService) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.md3ContainerHigh)
                Image(systemName: service.kind.symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(service.title)
                        .font(MDType.bodyStrong)
                        .foregroundStyle(Color.md3OnSurface)
                    if let port = service.port {
                        Text(":\(port)")
                            .font(MDType.mono)
                            .foregroundStyle(Color.md3Primary)
                    }
                }
                if !service.detailText.isEmpty {
                    Text(service.detailText)
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                HStack(spacing: 4) {
                    ForEach(Array(LANDiscoverySource.allCases.filter { service.sources.contains($0) }),
                            id: \.self) { source in
                        smallSourceTag(source)
                    }
                }
            }
            Spacer(minLength: 4)
            actionButton(for: service)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 64)
    }

    @ViewBuilder
    private func actionButton(for service: LANService) -> some View {
        if let request = LANConnectRequest.make(service: service, host: host.ip) {
            MDTextAction(request.actionTitle) { connectTarget = request }
        } else if service.kind.isWeb, let url = webURL(for: service) {
            MDTextAction("打开") { openURL(url) }
        }
    }

    @ViewBuilder
    private func connectSheet(for target: LANConnectRequest) -> some View {
        switch target.kind {
        case .smb:
            SmbSheet(initialHost: target.host, initialPort: target.port)
        case .ssh:
            SSHSheet(initialHost: target.host, initialPort: target.port)
        case .vnc, .rdp:
            RemoteDesktopSheet(initialHost: target.host,
                               initialPort: target.port,
                               initialKind: target.kind == .vnc ? .vnc : .rdp)
        case .rtsp:
            CameraSheet(initialHost: target.host, initialPort: target.port)
        case .print:
            PrintSheet(initialHost: target.host, initialPort: target.port)
        }
    }

    private func webURL(for service: LANService) -> URL? {
        let scheme = service.kind == .https ? "https" : "http"
        let defaultPort: UInt16 = service.kind == .https ? 443 : 80
        if let port = service.port, port != defaultPort {
            return URL(string: "\(scheme)://\(host.ip):\(port)")
        }
        return URL(string: "\(scheme)://\(host.ip)")
    }

    private func sourceChip(_ source: LANDiscoverySource) -> some View {
        Text(source.title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.md3OnSecondaryContainer)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.md3SecondaryContainer))
    }

    private func smallSourceTag(_ source: LANDiscoverySource) -> some View {
        Text(source.title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.md3OnSurfaceVariant)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .background(RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(Color.md3ContainerHigh))
    }
}
