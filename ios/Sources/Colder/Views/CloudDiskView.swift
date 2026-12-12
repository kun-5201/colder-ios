import SwiftUI

/// 网盘列表页（“我的”页网盘区点进来）：网易/酷狗各一页，登录后看云盘
/// 歌曲（封面/歌名/歌手/时长），点歌走 state.play(track, queue:) 现有
/// 入口（队列 = 整个云盘列表）。未登录/加载失败/云盘为空都如实显示，
/// 不编假数据。QQ/汽水/波点没有可用网盘接口，入口在“我的”页直接标注，
/// 不进这个页面。
struct CloudDiskView: View {
    let platform: Platform
    @EnvironmentObject private var state: ColderState
    @State private var tracks: [Track] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var didLoad = false

    private var loggedIn: Bool { CloudDiskResolver.isLoggedIn(platform) }

    var body: some View {
        Group {
            if !loggedIn {
                emptyState(icon: "person.crop.circle.badge.questionmark",
                           title: "\(platform.displayName)未登录",
                           message: "登录后才能看云盘里的歌。回上一页在“账号”区点\(platform.displayName)登录。")
            } else if isLoading && tracks.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载云盘…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorText, tracks.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.icloud")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(errorText)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("重试") { Task { await load(forceRefresh: true) } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if didLoad && tracks.isEmpty {
                emptyState(icon: "icloud",
                           title: "云盘里还没有歌",
                           message: "在\(platform.displayName)里上传到云盘的歌会出现在这里。")
            } else {
                List {
                    Section {
                        ForEach(tracks) { track in
                            Button { state.play(track, queue: tracks) } label: {
                                HStack(spacing: 8) {
                                    TrackRowView(track: track)
                                    if state.player.currentTrack?.id == track.id {
                                        Image(systemName: state.player.isPlaying ? "speaker.wave.2.fill" : "pause.circle")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("云盘歌曲 \(tracks.count) 首")
                    } footer: {
                        Text("点一首播放，队列是整个云盘列表；下拉可刷新。")
                    }
                }
                .listStyle(.plain)
                .refreshable { await load(forceRefresh: true) }
            }
        }
        .navigationTitle("\(platform.displayName)网盘")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if loggedIn && !didLoad { await load() }
        }
    }

    private func emptyState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.custom("Kun2017-Regular", size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load(forceRefresh: Bool = false) async {
        guard loggedIn, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            tracks = try await CloudDiskResolver.cloudTracks(for: platform,
                                                             forceRefresh: forceRefresh)
            errorText = nil
        } catch {
            // 视图消失/切 tab 的任务取消不是加载失败：静默返回，
            // 不写 errorText、不置 didLoad，下次进页自动重拉。
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                AppLog.info("云盘", "\(platform.displayName)云盘列表加载被取消（视图离开），不报失败")
                return
            }
            errorText = error.localizedDescription
            AppLog.error("云盘", "\(platform.displayName)云盘列表加载失败：\(AppLog.scrub(error.localizedDescription))")
        }
        didLoad = true
    }
}
