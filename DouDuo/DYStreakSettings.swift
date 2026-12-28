import SwiftUI

/// 「更多 → 设置 → 私信 → 自动续火花」
struct DYStreakSettingsScreen: View {
    @StateObject private var keeper = DYStreakKeeper.shared
    @State private var busy = false

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "flame.fill", tint: DDSettingTint.orange, title: "每日自动续火花",
                             subtitle: keeper.after22Only ? "22:00 后前台刷视频时低频自动补续" : "前台空闲时低频自动补续") {
                    Toggle("每日自动续火花", isOn: Binding(get: { keeper.enabled },
                                                       set: { keeper.setEnabled($0) }))
                        .labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.streak.enabled")
                }
                DDSettingRow(icon: "moon.stars.fill", tint: DDSettingTint.blue, title: "仅 22:00 后自动续",
                             subtitle: "白天正常聊过的自动跳过，减少发送量") {
                    Toggle("仅 22:00 后自动续", isOn: Binding(get: { keeper.after22Only },
                                                          set: { keeper.setAfter22Only($0) }))
                        .labelsHidden().tint(Color(uiColor: .systemGreen))
                        .accessibilityIdentifier("settings.streak.after22")
                }
                TextField("要发的内容（可用 / 分隔多句随机发）", text: $keeper.text)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("settings.streak.text")
            } header: { Text("自动续火花") } footer: {
                Text("支持用「/」分隔多句候选（如 Halo～ / 打个卡 / 晚安～），每次随机挑一句；"
                     + "每人随机间隔 20～55 秒，复用单张常驻私信页自然发送，不刷底层接口。"
                     + "新登录 30 分钟内受保护不自动发；遇登录异常立即熔断停发，不会自动重试。")
            }

            Section {
                NavigationLink {
                    DYStreakTargetsScreen()
                } label: {
                    DDSettingRow(icon: "person.fill", tint: DDSettingTint.green, title: "目标会话",
                                 subtitle: "已选 \(keeper.targets.count) 个") {
                        EmptyView()
                    }
                }
                .accessibilityIdentifier("settings.streak.target")
            } header: { Text("目标") }

            Section {
                Button {
                    guard !busy else { return }
                    busy = true
                    Task {
                        await keeper.runNow()
                        busy = false
                    }
                } label: {
                    HStack {
                        Text(keeper.running ? "正在执行续火花…" : "立即续一次（测试）").foregroundStyle(.primary)
                        Spacer()
                        if busy || keeper.running { ProgressView() }
                    }
                }
                .disabled(busy || keeper.running || keeper.targets.isEmpty)
                .accessibilityIdentifier("settings.streak.run")
            } footer: {
                if let r = keeper.lastResult { Text(r) }
            }
        }
        .onAppear { keeper.syncOwner() }
        .navigationTitle("自动续火花")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 选多个要续火花的会话。优先读取本地已同步会话缓存，缓存为空再回退拉取。
struct DYStreakTargetsScreen: View {
    @StateObject private var keeper = DYStreakKeeper.shared
    @State private var loading = false
    @State private var query = ""

    private var rows: [DYStreakTarget] {
        let all = keeper.choices
        let filtered = query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
        return filtered.filter { keeper.isSelected($0.id) } + filtered.filter { !keeper.isSelected($0.id) }
    }

    var body: some View {
        List {
            Section {
                Button("全选有火花的人") { batch(false) }
                Button("全选今日待续") { batch(true) }
                Button("取消全选") { keeper.clearSelection() }
                    .disabled(keeper.targets.isEmpty)
            } footer: {
                Text("按消息页已同步的火花筛选好友单聊，匹配成功会替换原名单（如有熄灭或漏选可手动微调）。建议首次测试先只勾 2～3 人观察。")
            }
            .disabled(loading || keeper.running)
            Section {
                Text("已选择 \(keeper.targets.count) 个会话")
                if !keeper.selectionNote.isEmpty { Text(keeper.selectionNote).font(.footnote) }
                if loading { ProgressView() }
                if rows.isEmpty {
                    Button {
                        reload()
                    } label: {
                        HStack {
                            Text(loading ? "正在读取会话…" : "重新读取会话列表")
                            Spacer()
                            if loading { ProgressView() }
                        }
                    }
                    .disabled(loading)
                }
                ForEach(rows) { row in
                    Button {
                        keeper.select(row)
                    } label: {
                        HStack(spacing: 12) {
                            Text(row.name).font(.body).lineLimit(1)
                            if let badge = keeper.badges[row.id] { DYStreakBadge(streak: badge) }
                            if let state = keeper.checkedToday[row.id] { Text(state).font(.caption) }
                            Spacer(minLength: 8)
                            Image(systemName: keeper.isSelected(row.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(keeper.isSelected(row.id) ? Color(uiColor: .systemGreen) : Color.secondary.opacity(0.4))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(loading || keeper.running || keeper.resolvedSelfUID == 0)
                    .accessibilityIdentifier("settings.streak.row.\(row.id.suffix(6))")
                }
            } footer: {
                Text("多选：点同一个取消，点别的加入。支持单聊和群聊；自动发送需在首页刷视频时（未停留在消息页）进行。")
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索会话")
        .navigationTitle("目标会话")
        .navigationBarTitleDisplayMode(.inline)
        .task { reload() }
    }

    private func batch(_ today: Bool) {
        guard !loading else { return }
        loading = true
        Task {
            await keeper.selectMatching(today: today)
            loading = false
        }
    }

    private func reload() {
        guard !loading else { return }
        loading = true
        Task {
            await keeper.loadChoices()
            loading = false
        }
    }
}
