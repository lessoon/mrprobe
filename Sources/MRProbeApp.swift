import SwiftUI
import Foundation
import Combine
import UIKit
import Darwin

// Minimal probe: read the system "Now Playing" information through the private
// MediaRemote framework at runtime (no link-time dependency, no Spotify API).
// Build is unsigned + ldid entitlements, installed via TrollStore.

final class MediaRemoteProbe: ObservableObject {
    // void MRMediaRemoteGetNowPlayingInfo(dispatch_queue_t queue, void (^completion)(CFDictionaryRef info));
    typealias GetNowPlayingInfoFn = @convention(c) (DispatchQueue, @escaping ([String: Any]) -> Void) -> Void

    @Published var loaded = false
    @Published var loadError = ""
    @Published var hasInfo = false
    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var duration: Double = 0
    @Published var elapsedAtFetch: Double = 0
    @Published var rate: Double = 0
    @Published var fetchedAt = Date()
    /// The time at which `ElapsedTime` was captured by the system (kMRMediaRemoteNowPlayingInfoTimestamp).
    @Published var anchorTime: Date?
    @Published var timestampRaw = ""
    @Published var updatedAt = Date()
    @Published var updateCount = 0
    @Published var isMusicApp = false
    @Published var rawSummary = ""
    @Published var lastError = ""
    @Published var started = false

    private var getNowPlayingInfo: GetNowPlayingInfoFn?
    private var timer: Timer?

    init() {
        loadFramework()
    }

    func loadFramework() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(path, RTLD_NOW) else {
            var err = "unknown dlopen error"
            if let c = dlerror() { err = String(cString: c) }
            loadError = "dlopen 失败：\(err)"
            return
        }
        guard let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else {
            loadError = "找不到符号 MRMediaRemoteGetNowPlayingInfo"
            return
        }
        getNowPlayingInfo = unsafeBitCast(sym, to: GetNowPlayingInfoFn.self)
        loaded = true
    }

    func start() {
        guard started else {
            started = true
            fetch()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.fetch()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
            return
        }
    }

    func fetch() {
        guard let fn = getNowPlayingInfo else { return }
        fn(DispatchQueue.main) { [weak self] info in
            guard let self = self else { return }
            let now = Date()
            self.updatedAt = now
            self.updateCount += 1
            if info.isEmpty {
                self.hasInfo = false
                self.lastError = "返回空字典：当前没有 Now Playing 信息（或 MediaRemote 拒绝/未返回）"
                return
            }
            self.hasInfo = true
            self.lastError = ""
            self.title = (info["kMRMediaRemoteNowPlayingInfoTitle"] as? String) ?? ""
            self.artist = (info["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
            self.album = (info["kMRMediaRemoteNowPlayingInfoAlbum"] as? String) ?? ""
            self.duration = Self.number(info["kMRMediaRemoteNowPlayingInfoDuration"])
            self.elapsedAtFetch = Self.number(info["kMRMediaRemoteNowPlayingInfoElapsedTime"])
            self.rate = Self.number(info["kMRMediaRemoteNowPlayingInfoPlaybackRate"])
            self.isMusicApp = (info["kMRMediaRemoteNowPlayingInfoIsMusicApp"] as? Bool) ?? false
            self.fetchedAt = now
            let ts = info["kMRMediaRemoteNowPlayingInfoTimestamp"]
            self.timestampRaw = String(describing: ts ?? "")
            self.anchorTime = Self.dateValue(ts)

            var parts: [String] = []
            for key in info.keys.sorted() {
                let value = info[key]
                if let data = value as? Data {
                    parts.append("\(key) = <Data \(data.count) bytes>")
                } else {
                    let text = String(describing: value ?? "")
                    parts.append("\(key) = \(text.prefix(160))")
                }
            }
            self.rawSummary = parts.joined(separator: "\n")
        }
    }

    static func number(_ value: Any?) -> Double {
        if let n = value as? NSNumber { return n.doubleValue }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        return 0
    }

    /// MediaRemote's kMRMediaRemoteNowPlayingInfoTimestamp is an NSDate (sometimes a string).
    static func dateValue(_ value: Any?) -> Date? {
        if let d = value as? Date { return d }
        if let n = value as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue) }
        if let s = value as? String, !s.isEmpty {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
            if let d = f.date(from: s) { return d }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: s) { return d }
            iso.formatOptions = [.withInternetDateTime]
            if let d = iso.date(from: s) { return d }
        }
        return nil
    }
}

struct ContentView: View {
    @StateObject private var probe = MediaRemoteProbe()
    @State private var now = Date()
    private let ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private func fmt(_ seconds: Double) -> String {
        let s = max(0, seconds)
        let m = Int(s) / 60
        let sec = s - Double(m * 60)
        return String(format: "%d:%05.2f", m, sec)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(name).foregroundColor(.secondary).frame(width: 72, alignment: .leading)
            Text(value.isEmpty ? "—" : value).font(.system(.body, design: .monospaced)).textSelection(.enabled)
        }
    }

    private var liveElapsed: Double {
        guard probe.hasInfo else { return 0 }
        // Extrapolate from the system's own capture time (Timestamp), not from when our callback ran.
        let anchor = probe.anchorTime ?? probe.fetchedAt
        let advanced = probe.elapsedAtFetch + probe.rate * now.timeIntervalSince(anchor)
        if probe.duration > 0 { return min(max(0, advanced), probe.duration) }
        return max(0, advanced)
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack {
                        Text("MediaRemote")
                        Spacer()
                        Text(probe.loaded ? "已加载 ✓" : "加载失败 ✗")
                            .foregroundColor(probe.loaded ? .green : .red).fontWeight(.semibold)
                    }
                    if !probe.loadError.isEmpty {
                        Text(probe.loadError).foregroundColor(.red).font(.caption)
                    }
                    row("轮询", "\(probe.updateCount) 次 · 最近 \(probe.updatedAt.formatted(date: .omitted, time: .standard))")
                    if !probe.lastError.isEmpty {
                        Text(probe.lastError).foregroundColor(.orange).font(.caption)
                    }
                    Text("用法：在 Spotify App 播放歌曲（可后台），回到本 App 前台保持打开，每秒刷新一次。")
                        .font(.caption).foregroundColor(.secondary)
                } header: {
                    Text("状态")
                }

                Section {
                    row("标题", probe.title)
                    row("歌手", probe.artist)
                    row("专辑", probe.album)
                    row("时长", probe.duration > 0 ? fmt(probe.duration) : "—")
                    row("进度", probe.hasInfo ? fmt(liveElapsed) + "（按系统时间戳外推）" : "—")
                    row("速率", probe.hasInfo ? String(format: "%.2f", probe.rate) + (probe.rate > 0 ? "（播放中）" : "（暂停）") : "—")
                    row("采样时刻", probe.timestampRaw.isEmpty ? "—" : probe.timestampRaw + (probe.anchorTime != nil ? "（已解析）" : "（未解析，退回本地时间）"))
                    row("采样已过", probe.hasInfo ? String(format: "%.2f 秒", max(0, now.timeIntervalSince(probe.anchorTime ?? probe.fetchedAt))) : "—")
                    row("是否音乐", probe.hasInfo ? (probe.isMusicApp ? "是" : "否") : "—")
                } header: {
                    Text("当前 Now Playing")
                }

                Section {
                    Button {
                        UIPasteboard.general.string = probe.rawSummary.isEmpty ? "(empty)" : probe.rawSummary
                    } label: {
                        Label("复制原始信息（发回诊断）", systemImage: "doc.on.doc")
                    }
                    Text(probe.rawSummary.isEmpty ? "（空）" : probe.rawSummary)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                } header: {
                    Text("原始键值（诊断）")
                }
            }
            .navigationTitle("MRProbe · MediaRemote")
            .onReceive(ticker) { value in now = value }
            .onAppear { probe.start() }
        }
        .navigationViewStyle(.stack)
    }
}

@main
struct MRProbeApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
