import ADBKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// 二维码配对：本机生成 `WIFI:T:ADB;S:<名>;P:<密码>;;` 二维码，
/// 手机「开发者选项 › 无线调试 › 使用二维码配对设备」扫这个码，
/// 手机广播 `_adb-tls-pairing._tcp`，我们按服务名认领后走 SPAKE2 配对。
struct QRCodePairingView: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss

    @State private var serviceName = "adb-" + QRCodePairingView.randomToken(6)
    @State private var password = QRCodePairingView.randomToken(6)
    @State private var status = "等待手机扫码"
    @State private var busy = false
    @State private var paired = false
    @State private var task: Task<Void, Never>?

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
                            .foregroundStyle(paired ? Color.md3Primary : Color.md3OnSurfaceVariant)
                            .multilineTextAlignment(.trailing)
                    }
                    MDDivider()
                    MDRow("服务名") {
                        Text(serviceName)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }

                MDButton(title: busy ? "配对中…" : (paired ? "已配对" : "重新生成二维码"),
                         symbol: "qrcode",
                         style: .filled) {
                    regenerate()
                }
                .disabled(busy)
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
        busy = true
        paired = false
        status = "等待手机扫码"
        task = Task { await run() }
    }

    private func regenerate() {
        serviceName = "adb-" + Self.randomToken(6)
        password = Self.randomToken(6)
        start()
    }

    private func run() async {
        let browser = ADBServiceBrowser()
        do {
            let endpoint = try await browser.discoverPairingService(serviceName: serviceName, timeout: 180)
            await MainActor.run { status = "发现 \(endpoint.host):\(endpoint.port)，配对中…" }

            let peer = try await ADBPairing.pair(host: endpoint.host,
                                                 port: endpoint.port,
                                                 qrPassword: password)
            do {
                try AdbModel.pinPairedDevice(host: endpoint.host, peer: peer)
            } catch {
                await MainActor.run {
                    status = "设备已配对，但保存设备证书指纹失败：\(error.localizedDescription)"
                    busy = false
                }
                return
            }
            await MainActor.run { status = "配对成功：\(peer.name)" }

            let connect = try await browser.discoverConnectService(timeout: 20)
            await MainActor.run {
                status = "正在连接 \(connect.host):\(connect.port)"
                paired = true
                busy = false
            }
            await adb.connect(host: connect.host, port: connect.port)
            // 停在结果页让人看到"已连接"，不自动关；由用户点关闭
            await MainActor.run {
                status = adb.connectedHost != nil
                    ? "已连接 \(connect.host):\(connect.port)"
                    : "已配对，连接失败：\(adb.lastError ?? "未知")"
            }
        } catch is CancellationError {
            await MainActor.run { busy = false }
        } catch {
            await MainActor.run {
                status = "失败：\(error.localizedDescription)"
                busy = false
            }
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
