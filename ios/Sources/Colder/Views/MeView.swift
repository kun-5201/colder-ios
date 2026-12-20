import SwiftUI

/// “我的”页（用户 2026-12-20 定）：只留三项——我的下载、
/// 日志、关于；版本号显示在关于行右侧外面，不用点进去。
/// 其余入口全删（账号/自动领取/网盘/音源/播放/定时/歌词/
/// 缓存等不再显示）。自动领取逻辑保留后台自动执行
/// （打开软件/播放达标触发），无入口、无开关。
struct MeView: View {
    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        DownloadsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.down.circle")
                                .foregroundStyle(.teal)
                            Text("我的下载")
                            Spacer()
                            Text("\(DownloadStore.shared.records.count) 首")
                                .foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink {
                        LogView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .foregroundStyle(.secondary)
                            Text("日志")
                        }
                    }
                    NavigationLink {
                        AboutView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                            Text("关于 colder")
                            Spacer()
                            // 版本号在关于行右侧外面（不用点进去），
                            // 读 Bundle 版本自动跟随新版。
                            Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("我的")
        }
        .withMiniPlayerBar()
    }
}

/// 关于页：显示版本号，其他页面不加。
private struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("colder")
                .font(.custom("Kun2017-Regular", size: 44))
            Text("音乐")
                .font(.custom("Kun2017-Regular", size: 15))
                .foregroundStyle(.secondary)
            Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                .font(.custom("Kun2017-Regular", size: 15))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .navigationTitle("关于 colder")
        .navigationBarTitleDisplayMode(.inline)
    }
}
