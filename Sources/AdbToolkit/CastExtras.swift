import Foundation
import UIKit

extension CastModel {

    // MARK: - 远程网址直投

    func castRemote(urlString: String, title: String) async {
        guard let device = selectedDevice else {
            show("先选一台设备")
            return
        }
        guard device.controlURL != nil else {
            show("这台设备没有返回控制地址，换一台试试")
            return
        }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https" else {
            show("网址格式不对，需要 http:// 或 https:// 开头")
            return
        }

        isBusy = true
        defer { isBusy = false }

        let kind = Self.kind(for: url)
        let itemTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? url.lastPathComponent : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = MediaItem(title: itemTitle, kind: kind,
                             fileURL: URL(fileURLWithPath: ""), byteSize: -1, remoteURL: url)
        queue.append(item)
        await play(index: queue.count - 1)
    }

    static func kind(for url: URL) -> MediaKind {
        let ext = url.pathExtension.lowercased()
        let videoExt: Set<String> = ["mp4", "mkv", "mov", "webm", "avi", "m4v", "ts", "m3u8", "flv", "wmv"]
        let audioExt: Set<String> = ["mp3", "flac", "aac", "m4a", "ogg", "wav", "opus", "ape"]
        let photoExt: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "bmp", "gif"]
        if videoExt.contains(ext) { return .video }
        if audioExt.contains(ext) { return .audio }
        if photoExt.contains(ext) { return .photo }
        return .video
    }

    // MARK: - 队列

    func enqueue(_ items: [MediaItem]) {
        queue.append(contentsOf: items)
    }

    func playQueueItem(_ item: MediaItem) async {
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return }
        await play(index: index)
    }

    /// 队列拖拽排序：挪完按 id 重新定位当前播放项，别让下标错位
    func moveQueue(from source: IndexSet, to destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
        if let playing = nowPlaying?.id {
            queueIndex = queue.firstIndex(where: { $0.id == playing })
            nowPlaying = queueIndex.flatMap { queue.indices.contains($0) ? queue[$0] : nil }
        }
    }

    func removeQueueItem(at offsets: IndexSet) {
        let playingID = queueIndex.flatMap { queue.indices.contains($0) ? queue[$0].id : nil }
        let removedIDs = offsets.compactMap { queue.indices.contains($0) ? queue[$0].id : nil }
        queue.remove(atOffsets: offsets)
        if queue.isEmpty {
            // 先别清 nowPlayingDeviceID：stopCasting 要靠它找到"正在播的那台"，
            // 清了就只能退回到当前选中设备，选中为空时电视根本收不到停止
            if playingID != nil {
                Task { await stopCasting() }
            } else {
                nowPlaying = nil
                queueIndex = nil
                nowPlayingDeviceID = nil
            }
            return
        }
        // 删的正是正在播的那条：电视那边还在放，界面却指向一条不存在的内容，直接结束投屏
        if let playingID, removedIDs.contains(playingID) {
            Task { await stopCasting() }
            return
        }
        // 删掉的是前面的条目时下标会整体前移，按 id 重新定位才不会指错
        if let playingID {
            queueIndex = queue.firstIndex(where: { $0.id == playingID })
        }
        if let index = queueIndex, index >= queue.count {
            queueIndex = queue.count - 1
        }
    }

    func playNext(auto: Bool) async {
        guard !queue.isEmpty else { return }
        guard let index = queueIndex else {
            await play(index: 0)
            return
        }
        if index + 1 < queue.count {
            await play(index: index + 1)
        } else if repeatMode == .all {
            await play(index: 0)
        } else if !auto {
            show("已经是最后一个")
        } else {
            // 自动播到最后一条又不循环：电视已经停了，界面别继续显示"正在播放"，
            // 轮询也要停掉，否则会一直每秒向电视发请求
            stopPolling()
            nowPlaying = nil
            queueIndex = nil
            nowPlayingDeviceID = nil
            transport = .stopped
            elapsed = 0
            duration = 0
        }
    }

    func playPrevious() async {
        guard !queue.isEmpty else { return }
        guard let index = queueIndex else {
            await play(index: 0)
            return
        }
        if index > 0 {
            await play(index: index - 1)
        } else if repeatMode == .all {
            await play(index: queue.count - 1)
        }
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    // MARK: - 字幕

    func attachSubtitle(localURL: URL) async {
        guard let device = playingDevice,
              let current = nowPlaying,
              queueIndex != nil else {
            show("先投一个视频")
            return
        }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }

        do {
            // 字幕文件也可能几十 MB，读盘挪到后台
            let sourceURL = localURL
            let data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: sourceURL)
            }.value
            let srtURL = try writeTempFile(data: data, extension: "srt")
            let path = server.publish(fileURL: srtURL, mime: "text/srt")
            let port = try await server.start()
            guard let ip = NetworkInfo.wifi()?.ip, port != 0,
                  let subtitleURL = URL(string: "http://\(ip):\(port)\(path)") else {
                show("本机网络地址获取失败")
                return
            }

            var updated = current
            updated.subtitleURL = subtitleURL
            // 中间有 await，队列可能被用户改过，按 id 重新定位，别直接用旧下标
            if let index = queue.firstIndex(where: { $0.id == current.id }) {
                queue[index] = updated
            }
            let mediaURL = currentMediaURL ?? updated.remoteURL
            guard let mediaURL else {
                show("当前媒体地址丢失，重新投一次")
                return
            }
            try await SOAP.cast(item: updated, mediaURL: mediaURL, to: device)
            // 挂字幕要重发 SetAVTransportURI，电视会从头开始播，得拨回原来的进度
            if elapsed > 2 { try? await SOAP.seek(device: device, to: elapsed) }
            nowPlaying = updated
            show("字幕已挂载：\(localURL.lastPathComponent)")
        } catch {
            show(error.localizedDescription)
        }
    }

    // MARK: - 睡眠定时

    func setSleepTimer(minutes: Int?) async {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimerMinutes = minutes
        guard let minutes else { return }
        sleepTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.stopCasting()
            self.show("睡眠定时已到，已停止投屏")
        }
    }
}
