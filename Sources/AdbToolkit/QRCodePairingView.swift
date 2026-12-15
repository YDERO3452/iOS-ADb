import ADBKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// 二维码配对：本机生成 `WIFI:T:ADB;S:<名>;P:<密码>;;` 二维码，
/// 手机「开发者选项 › 无线调试 › 使用二维码配对设备」扫这个码，
/// 手机广播 `_adb-tls-pairing._tcp`，我们按服务名认领后走 SPAKE2 配对。
struct QRCodePairingView: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss

    /// 二维码配对页的单一状态源：状态文案、颜色和按钮标题都由它推导，避免"已配对"和失败同时出现。
    private enum Phase: Equatable {
        case waiting
        case pairing
        case connecting
        case connected
        case failed
    }

    @State private var serviceName = "adb-" + QRCodePairingView.randomToken(6)
    @State private var password = QRCodePairingView.randomToken(6)
    @State private var status = "等待手机扫码"
    @State private var phase: Phase = .waiting
    @State private var task: Task<Void, Never>?
    /// 重新生成二维码会取消旧任务；旧任务迟到的结果按代号丢弃
    @State private var generation = 0

    private var statusColor: Color {
        switch phase {
        case .connected: return Color.md3Primary
        case .failed: return Color.md3Error
        default: return Color.md3OnSurfaceVariant
        }
    }

    private var buttonTitle: String {
        switch phase {
        case .waiting, .failed: return "重新生成二维码"
        case .pairing: return "配对中…"
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        }
    }

    private var buttonDisabled: Bool {
        switch phase {
        case .pairing, .connecting, .connected: return true
        case .waiting, .failed: return false
        }
    }

    private var payload: String {
        "WIFI:T:ADB;S:\(serviceName);P:\(password);;"
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                MDSection("手机侧操作", footer: "配对一次即可，之后同一网络会自动连上。") {
                    step("1", "开发者选项 › 无线调试")
                    MDDivider()
                    step("2", "点「使用二维码配对设备」")
                    MDDivider()
                    step("3", "扫下方二维码")
                }

                qrCard

                MDSection("状态") {
                    MDRow("当前") {
                        Text(status)
                            .font(MDType.body)
                            .foregroundStyle(statusColor)
                            .multilineTextAlignment(.trailing)
                    }
                    MDDivider()
                    MDRow("服务名") {
                        Text(serviceName)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }

                if phase == .failed, let mismatchHost = adb.identityMismatchHost {
                    MDButton(title: "清除旧配对并重新配对",
                             symbol: "arrow.clockwise",
                             style: .destructive) {
                        if adb.clearStaleServerPin(host: mismatchHost) {
                            regenerate()
                        } else {
                            status = "清除旧设备证书指纹失败，请到「关于 › 清除配对数据」重试"
                        }
                    }
                }

                MDButton(title: buttonTitle,
                         symbol: "qrcode",
                         style: .filled) {
                    regenerate()
                }
                .disabled(buttonDisabled)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(AppBackground())
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top) {
            HStack {
                Text("二维码配对")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDIconAction("xmark", "关闭") {
                    task?.cancel()
                    dismiss()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(AppBackground())
        }
        .onAppear { start() }
        .onDisappear { task?.cancel() }
    }

    private var qrCard: some View {
        VStack(spacing: 12) {
            if let image = Self.qrImage(payload) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 240)
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white))
            } else {
                Text("二维码生成失败")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            Text(payload)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private func step(_ index: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text(index)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.md3Primary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.md3Primary.opacity(0.12)))
            Text(text)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurface)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func start() {
        task?.cancel()
        generation += 1
        let token = generation
        phase = .waiting
        status = "等待手机扫码"
        let service = serviceName
        let secret = password
        task = Task { await run(token: token, serviceName: service, password: secret) }
    }

    private func regenerate() {
        serviceName = "adb-" + Self.randomToken(6)
        password = Self.randomToken(6)
        start()
    }

    private func update(_ token: Int, phase: Phase, status: String) async {
        await MainActor.run {
            guard token == generation else { return }
            self.phase = phase
            self.status = status
        }
    }

    private func run(token: Int, serviceName: String, password: String) async {
        let browser = ADBServiceBrowser()
        do {
            let endpoint = try await browser.discoverPairingService(serviceName: serviceName, timeout: 180)
            await update(token, phase: .pairing,
                         status: "发现 \(endpoint.host):\(endpoint.port)，配对中…")

            let peer = try await ADBPairing.pair(host: endpoint.host,
                                                 port: endpoint.port,
                                                 qrPassword: password)
            // 配对端口的证书是临时的，不能当设备身份；清掉旧指纹，首次连调试端口走 TOFU。
            do {
                try AdbModel.clearPairedDevicePin(host: endpoint.host)
            } catch {
                await update(token, phase: .failed,
                             status: "设备已配对，但清除旧设备证书指纹失败：\(error.localizedDescription)")
                return
            }
            await update(token, phase: .connecting,
                         status: "已配对：\(peer.name)，正在查找调试服务…")

            let connect = try await browser.discoverConnectService(timeout: 20)
            // 配对 host 与调试 host 偶尔写法不同（带不带接口后缀）；连接前再清一次，
            // 防止另一条旧指纹把首次连接误判成身份变化。
            do {
                try AdbModel.clearPairedDevicePin(host: connect.host)
            } catch {
                await update(token, phase: .failed,
                             status: "已配对，但清除旧设备证书指纹失败：\(error.localizedDescription)")
                return
            }
            await update(token, phase: .connecting,
                         status: "正在连接 \(connect.host):\(connect.port)")
            await adb.connect(host: connect.host, port: connect.port)
            // 停在结果页让人看到"已连接"，不自动关；由用户点关闭
            await MainActor.run {
                guard token == generation else { return }
                if adb.connectedHost != nil {
                    phase = .connected
                    status = "已连接 \(connect.host):\(connect.port)"
                } else {
                    phase = .failed
                    status = "配对成功，但连接失败：\(adb.lastError ?? "未知")"
                }
            }
        } catch is CancellationError {
            // 被重新生成/关闭取消：新任务或关闭流程接管状态
        } catch {
            await update(token, phase: .failed, status: "失败：\(error.localizedDescription)")
        }
    }

    private static func randomToken(_ length: Int) -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return String((0..<length).map { _ in chars.randomElement()! })
    }

    private static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
