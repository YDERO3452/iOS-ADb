import Foundation
import Swift2RTCOnvif
import SwiftUI

/// 发现列表点选摄像头后：只填账号密码，自动通过 ONVIF 取主/子码流地址并保存、预览。
/// 取不到地址（不支持 ONVIF / 账号密码错 / 无响应等）时给明确原因，并可退回现有手动品牌表流程。
struct CameraOnvifSetupSheet: View {
    let device: DiscoveredCamera
    @ObservedObject var store: CameraStore
    var onSaved: (CameraConfig) -> Void
    var onFallback: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var username = "admin"
    @State private var password = ""
    @State private var busy = false
    @State private var errorTitle: String?
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    deviceCard
                    if let errorTitle, let errorMessage {
                        errorCard(title: errorTitle, message: errorMessage)
                    }
                    MDSection("账号与密码",
                              footer: "密码只保存到本机 Keychain，不进日志。ONVIF 会自动读取视频 Profile 和 rtsp:// 地址，不用再选品牌、拼路径或填端口。") {
                        VStack(alignment: .leading, spacing: 12) {
                            MDFilledField(label: "ONVIF 账号", placeholder: "admin", text: $username)
                            MDFilledField(label: "ONVIF 密码", placeholder: "摄像头 ONVIF 密码",
                                          text: $password, secure: true)
                        }
                        .padding(.vertical, 12)
                        .disabled(busy)
                    }
                    if busy {
                        HStack(spacing: 12) {
                            ProgressView().tint(Color.md3Primary)
                            Text("正在通过 ONVIF 连接并读取码流地址…")
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                    }
                    HStack(spacing: 10) {
                        MDButton(title: busy ? "正在连接…" : "保存并预览",
                                 symbol: "play.fill", style: .filled) {
                            submit()
                        }
                        .disabled(busy)
                        Spacer(minLength: 0)
                    }
                    HStack {
                        MDButton(title: "改用手动品牌设置", symbol: "camera", style: .tonal) {
                            task?.cancel()
                            dismiss()
                            onFallback()
                        }
                        .disabled(busy)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle("连接摄像头")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        task?.cancel()
                        dismiss()
                    }
                    .font(MDType.label)
                    .foregroundStyle(Color.md3Primary)
                }
            }
        }
        .onDisappear {
            task?.cancel()
            task = nil
        }
    }

    private var deviceCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3PrimaryContainer)
                Image(systemName: "video.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.md3OnPrimaryContainer)
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName)
                    .font(MDType.title)
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(device.detail)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
        .accessibilityElement(children: .combine)
    }

    private func errorCard(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Color.md3Error)
                    .accessibilityHidden(true)
                Text(title)
                    .font(MDType.bodyStrong)
                    .foregroundStyle(Color.md3OnSurface)
            }
            Text(message)
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            Text("如果这台摄像头不支持 ONVIF，或者取流失败，可以点下方「改用手动品牌设置」，按品牌表或自定义路径添加。")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ErrorContainer.opacity(0.55)))
    }

    private func submit() {
        guard !busy else { return }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = password
        guard !user.isEmpty else {
            errorTitle = "缺少账号"
            errorMessage = "请填写摄像头的 ONVIF 账号（常见是 admin，或摄像头设置里单独创建的 ONVIF 用户）。"
            return
        }
        guard !pass.isEmpty else {
            errorTitle = "缺少密码"
            errorMessage = "请填写摄像头的 ONVIF 密码。密码只保存在本机 Keychain。"
            return
        }
        errorTitle = nil
        errorMessage = nil
        busy = true
        task = Task { @MainActor in
            let result = await OnvifResolver.resolve(device: device, username: user, password: pass)
            guard !Task.isCancelled else {
                busy = false
                return
            }
            switch result {
            case .success(let resolved):
                let port = URLComponents(string: resolved.mainURL)?.port ?? 554
                let configName = {
                    let candidates = [device.name, resolved.deviceName, device.model, device.ip]
                    return candidates.compactMap { value -> String? in
                        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    }.first ?? device.ip
                }()
                let config = CameraConfig(
                    id: UUID(),
                    name: configName,
                    brand: .onvif,
                    host: device.ip,
                    port: port,
                    channel: 1,
                    username: user,
                    useCustomPath: false,
                    customPath: nil,
                    onvifDeviceURL: device.deviceURL ?? OnvifURLs.deviceService(host: device.ip, port: 80),
                    onvifMainURL: resolved.mainURL,
                    onvifSubURL: resolved.subURL)
                if let error = store.save(config, password: pass, previous: nil) {
                    busy = false
                    errorTitle = "无法保存"
                    errorMessage = error
                    return
                }
                busy = false
                onSaved(config)
            case .failure(let failure):
                busy = false
                errorTitle = failure.title
                errorMessage = failure.message
            }
        }
    }
}
