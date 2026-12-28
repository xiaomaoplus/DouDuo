import Foundation
import SwiftUI
import UIKit
import WebKit

/// 一个「每天要续火花」的会话。只存会话 id（imapi 里的原值，不带 `conversation:` 前缀）和当时的名字，
/// 名字只用于设置页显示與网页列表精确兜底，发送优先按会话 id 定位 DOM 行。
struct DYStreakTarget: Codable, Identifiable, Equatable {
    let id: String
    var name: String
}

/// 每日自动续火花（V4 防踢重构版）。
///
/// 核心防风控设计（对齐桌面稳跑脚本）：
/// 1. 复用后台单张常驻正常尺寸 `/chat` 网页（`DYChatWebSession`），绝不新建第二张 `1×1` 透明隐藏网页；用户在看消息页时自动礼让。
/// 2. 发送全程 0 次 `imapi` 请求：滚动点击真实会话行、DOM 气泡判今日已聊、聚焦自然输入发送、观察网页气泡确认送达。
/// 3. 默认仅 22:00 后在前台运行（白天聊过的自然跳过），新登录 30 分钟冷静期保护，每实际发出 1 条随机间隔 20~55 秒，支持 `/` 分隔多句随机文案。
/// 4. 彻底废除 30s/2m/10m 失败自动重试定时器；单会话异常记当日跳过不死磕；遇未登录/会话作废立即全局硬熔断，绝不连环踢新号。
@MainActor
final class DYStreakKeeper: ObservableObject {
    static let shared = DYStreakKeeper()

    private enum Keys {
        static let enabled = "douduo_streak_auto_v2"
        static let after22Only = "douduo_streak_after22_v1"
        static let text = "douduo_streak_text_v2"
        static let targets = "douduo_streak_targets_v2"
        static let target = "douduo_streak_target_v2"
        static let done = "douduo_streak_done_v2"
        static let skipped = "douduo_streak_skipped_v1"
        static let loginAt = "douduo_streak_login_at_v1"
        static let lastScope = "douduo_streak_last_scope_v1"
        static let legacyTargets = "douduo_streak_targets_v1"
        static let legacyText = "douduo_streak_text_v1"
    }

    static let defaultText = "Halo～ / 打个卡 / 晚安～"
    /// 新登录 / 刚切号后的静默保护期（秒），防止刚登几十秒发自动化私信触发抖音新会话风控秒踢
    static let freshLoginCooldown: TimeInterval = 30 * 60
    /// 实际发出一条后，距离下一位的随机等待区间（秒）
    static let interSendDelayRange: ClosedRange<Int> = 20...55

    @Published private(set) var enabled: Bool
    @Published private(set) var after22Only: Bool
    @Published var text: String { didSet { defaults.set(text, forKey: Keys.text) } }
    @Published private(set) var targets: [DYStreakTarget] = []
    @Published private(set) var choices: [DYStreakTarget] = []
    @Published private(set) var running = false
    @Published private(set) var lastResult: String?

    @Published private(set) var badges: [String: DYConversationStreak] = [:]
    @Published private(set) var checkedToday: [String: String] = [:]
    @Published private(set) var selectionNote = ""

    private let defaults = UserDefaults.standard
    private var scheduled: Task<Void, Never>?
    private var activeRunTask: Task<Void, Never>?
    private var owner: UInt64 = 0
    /// 当前触发了硬熔断的账号 scope；换新登录 scope 前不再自动运行
    private var circuitBrokenScope: String?
    private var bootstrapped = false

    private init() {
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false
        after22Only = defaults.object(forKey: Keys.after22Only) as? Bool ?? true
        text = defaults.string(forKey: Keys.text)
            ?? defaults.string(forKey: Keys.legacyText)
            ?? Self.defaultText
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Keys.enabled)
        if value {
            circuitBrokenScope = nil
            scheduleNextRun()
        } else {
            abortActiveRun()
            cancelNextRun()
        }
    }

    func setAfter22Only(_ value: Bool) {
        after22Only = value
        defaults.set(value, forKey: Keys.after22Only)
        if enabled { scheduleNextRun() }
    }

    /// 优先取原生 IM 已确认的 selfUID，未拉过原生列表时回退 DYAccountStore 记录的当前账号 UID（无需额外打 imapi）
    var resolvedSelfUID: UInt64 {
        let native = DYNativeIM.shared.selfUID
        if native > 0 { return native }
        if let idStr = DYAccountStore.shared.currentID, let parsed = UInt64(idStr), parsed > 0 {
            return parsed
        }
        return 0
    }

    /// 登录成功或切换账号时调用：刷新 30 分钟新会话保护期并解除旧熔断
    func noteFreshLogin() {
        let now = Date().timeIntervalSince1970
        defaults.set(now, forKey: Keys.loginAt)
        let scope = DYMessageCache.shared.accountScope
        if !scope.isEmpty { defaults.set(scope, forKey: Keys.lastScope) }
        circuitBrokenScope = nil
        abortActiveRun()
        DYLiveModel.log("DDSTREAK reason=fresh-login cooldown=\(Int(Self.freshLoginCooldown))s")
    }

    /// 检测到登录丢失或被服务端作废时立即硬熔断：打断正在排队的发送，绝不重试踢新号
    func abortForSessionLoss(reason: String) {
        let scope = DYMessageCache.shared.accountScope
        circuitBrokenScope = scope.isEmpty ? "lost" : scope
        abortActiveRun()
        lastResult = "检测到登录状态失效，已自动暂停本轮续火花"
        DYLiveModel.log("DDSTREAK reason=circuit-break why=\(reason)")
    }

    private func abortActiveRun() {
        activeRunTask?.cancel()
        activeRunTask = nil
        running = false
    }

    private func observeScopeForCooldown() {
        let scope = DYMessageCache.shared.accountScope
        guard !scope.isEmpty else { return }
        let prev = defaults.string(forKey: Keys.lastScope) ?? ""
        if prev != scope {
            defaults.set(scope, forKey: Keys.lastScope)
            // 首次记录老登录不强行卡 30 分钟；只有明确换过 scope（之前存过另一个非空 scope）才记新会话冷却
            if !prev.isEmpty {
                defaults.set(Date().timeIntervalSince1970, forKey: Keys.loginAt)
                circuitBrokenScope = nil
                DYLiveModel.log("DDSTREAK reason=scope-changed cooldown-armed")
            }
        }
    }

    private func remainingCooldownSeconds() -> Int {
        let ts = defaults.double(forKey: Keys.loginAt)
        guard ts > 0 else { return 0 }
        let elapsed = Date().timeIntervalSince1970 - ts
        let left = Self.freshLoginCooldown - elapsed
        return left > 0 ? Int(ceil(left)) : 0
    }

    // MARK: - 账号与目标名单管理

    private var targetsKey: String { Keys.targets + "." + String(owner) }

    func syncOwner() {
        observeScopeForCooldown()
        let uid = resolvedSelfUID
        guard uid != owner else { return }
        owner = uid
        choices = []; badges = [:]; checkedToday = [:]; selectionNote = ""
        abortActiveRun()
        lastResult = nil
        if let data = defaults.data(forKey: targetsKey),
           let stored = try? JSONDecoder().decode([DYStreakTarget].self, from: data) {
            targets = stored
        } else {
            targets = []
            guard uid > 0 else { return }
            let decoder = JSONDecoder()
            var old = defaults.data(forKey: Keys.targets).flatMap { try? decoder.decode([DYStreakTarget].self, from: $0) } ?? []
            if defaults.data(forKey: Keys.targets) == nil, let data = defaults.data(forKey: Keys.target),
               let single = try? decoder.decode(DYStreakTarget.self, from: data) { old = [single] }
            targets = old.filter {
                let parts = $0.id.split(separator: ":")
                return parts.count == 4 && parts[1] == "1" && (UInt64(parts[2]) == uid || UInt64(parts[3]) == uid)
            }
            if let encoded = try? JSONEncoder().encode(targets) { defaults.set(encoded, forKey: targetsKey) }
        }
    }

    /// 只读扫描后台私信网页 DOM 中的火花容器，补齐原生私信模式下缓存里缺失的火花数据（0 次网络请求）
    private func syncWebStreaks() async -> [String: DYConversationStreak] {
        let cache = DYMessageCache.shared
        var merged: [String: DYConversationStreak] = [:]
        for row in cache.snapshot.conversations {
            if let s = row.streak { merged[Self.rawID(row.id)] = s }
        }
        guard let web = cache.chatModel.web else { return merged }
        let js = #"""
        (() => {
          const inStranger = e => !!e.closest('[class*="StrangerConversationList"]');
          const convOf = e => {
            const k = Object.keys(e).find(k => k.startsWith('__reactFiber'));
            let f = k ? e[k] : null;
            for (let i = 0; f && i < 6; i++, f = f.return) if (f.memoizedProps?.conversation) return f.memoizedProps.conversation;
            return null;
          };
          const out = {};
          for (const e of document.querySelectorAll('[data-e2e="conversation-item"]')) {
            if (inStranger(e)) continue;
            const c = convOf(e);
            const id = typeof c?.id === 'string' && c.id ? c.id : '';
            if (!id) continue;
            const flame = e.querySelector('[class*="commonStreakstreakContainer"]');
            if (!flame) continue;
            const img = flame.querySelector('img');
            out[id] = {
              text: (flame.textContent || '').trim(),
              icon: img?.src || null,
              statusLabel: [flame.title, flame.getAttribute('aria-label'), img?.alt, img?.title].filter(Boolean).join(' ')
            };
          }
          return JSON.stringify(out);
        })()
        """#
        if let raw = try? await web.evaluateJavaScript(js) as? String,
           let data = raw.data(using: .utf8),
           let scraped = try? JSONDecoder().decode([String: DYConversationStreak].self, from: data),
           !scraped.isEmpty {
            var dirty = false
            for (id, streak) in scraped {
                merged[id] = streak
                let fullID = "conversation:" + id
                if let idx = cache.snapshot.conversations.firstIndex(where: { $0.id == fullID }),
                   cache.snapshot.conversations[idx].streak != streak {
                    cache.snapshot.conversations[idx].streak = streak
                    dirty = true
                }
            }
            if dirty { cache.save() }
        }
        return merged
    }

    func selectMatching(today: Bool) async {
        syncOwner()
        let cache = DYMessageCache.shared
        let generation = cache.scopeGeneration
        let uid = owner
        guard uid > 0, uid == resolvedSelfUID else { selectionNote = "请登录后刷新会话"; return }
        let dayStart = Calendar.current.startOfDay(for: Date())
        func current() -> Bool {
            !Task.isCancelled && owner == uid && resolvedSelfUID == uid &&
            cache.scopeGeneration == generation && Calendar.current.isDateInToday(dayStart)
        }
        selectionNote = "正在核对火花…"
        let syncedStreaks = await syncWebStreaks()
        guard current() else { return }
        if !syncedStreaks.isEmpty {
            for (k, v) in syncedStreaks { badges[k] = v }
        }
        guard !syncedStreaks.isEmpty else {
            selectionNote = "还没读到消息页的火花图标，请先打开一次消息页后再试"
            return
        }
        let list = try? await DYNativeIM.shared.loadConversations(maxPages: 3)
        guard current() else { return }
        let live = Dictionary((list ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let cached = Dictionary(cache.snapshot.conversations.map { (Self.rawID($0.id), $0) }, uniquingKeysWith: { a, _ in a })
        var result: [DYStreakTarget] = []
        checkedToday = [:]
        for choice in choices {
            guard current() else { return }
            let id = choice.id
            let streak = syncedStreaks[id] ?? cached[id]?.streak
            guard streak?.explicitlyActive == true else { continue }
            let row = cached[id]
            if let row {
                guard !row.stranger, !cache.isUnfollowed(row), cache.hiddenConversations[row.id] == nil else { continue }
            }
            if let c = live[id] {
                guard c.type == 1, c.mode == 0, !c.hiddenInMainList else { continue }
                if today {
                    if hasSucceeded(id) { checkedToday[id] = "今日已续"; continue }
                    selectionNote = "正在核对今日消息：\(choice.name)"
                    let messages = try? await DYNativeIM.shared.recentMessages(c, limit: 30)
                    guard current() else { return }
                    // 拉长间隔至 650ms，避免连续高频打 cmd=301 触发 IM 风控
                    try? await Task.sleep(for: .milliseconds(650))
                    guard let messages, !messages.isEmpty else { checkedToday[id] = "待核实"; continue }
                    let start = dayStart.timeIntervalSince1970 * 1000
                    if messages.contains(where: { $0.sender == uid && !$0.isSystem && Double($0.createdMS) >= start }) {
                        checkedToday[id] = "今日已发"; continue
                    }
                    guard messages.contains(where: { $0.createdMS > 0 && Double($0.createdMS) < start }) else {
                        checkedToday[id] = "待核实"; continue
                    }
                    checkedToday[id] = "今日待续"
                }
            } else {
                guard !today, row?.kind == 1 else { continue }
            }
            result.append(choice)
        }
        guard current() else { return }
        guard !result.isEmpty else {
            selectionNote = today ? "没有需要今日续火花的匹配好友，原名单未改动" : "当前未匹配到带有效火花的好友单聊，原名单未改动"
            return
        }
        targets = result
        persistSelection()
        selectionNote = "已基于消息页火花勾选 \(result.count) 人（如有熄灭或漏选可手动微调）"
    }

    func clearSelection() {
        targets = []; selectionNote = ""
        persistSelection()
    }

    func isSelected(_ conversationID: String) -> Bool {
        targets.contains { $0.id == conversationID }
    }

    func select(_ choice: DYStreakTarget) {
        guard owner != 0, owner == resolvedSelfUID else { syncOwner(); return }
        selectionNote = ""
        if let idx = targets.firstIndex(where: { $0.id == choice.id }) {
            targets.remove(at: idx)
        } else {
            targets.append(choice)
        }
        persistSelection()
    }

    private func persistSelection() {
        guard owner > 0, owner == resolvedSelfUID else { return }
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: targetsKey) }
        scheduleNextRun()
    }

    func loadChoices() async {
        syncOwner()
        let generation = DYMessageCache.shared.scopeGeneration
        var freshBadges: [String: DYConversationStreak] = [:]
        var cached: [DYStreakTarget] = []
        var names: [String: String] = [:]
        for row in DYMessageCache.shared.snapshot.conversations where row.kind == 1 || row.kind == 2 {
            let id = Self.rawID(row.id)
            freshBadges[id] = row.streak
            names[id] = row.name
            cached.append(DYStreakTarget(id: id, name: row.name))
        }
        if !cached.isEmpty {
            // 优先直接用本地已同步好的会话缓存展示，减少不必要的 imapi 翻页；缓存为空时才走一次只读拉取
            choices = cached
            DYLiveModel.log("DDSTREAK reason=choices-from-cache cached=\(cached.count)")
        } else {
            do {
                let list = try await DYNativeIM.shared.loadConversations(maxPages: 3)
                guard generation == DYMessageCache.shared.scopeGeneration else { return }
                syncOwner()
                var seen = Set<String>()
                let live = list.filter { ($0.type == 1 || $0.type == 2) && seen.insert($0.id).inserted }.map { c in
                    DYStreakTarget(id: c.id, name: c.name.isEmpty ? (names[c.id] ?? "会话 \(c.id.suffix(6))") : c.name)
                }
                choices = live
                DYLiveModel.log("DDSTREAK reason=choices live=\(live.count)")
            } catch {
                guard generation == DYMessageCache.shared.scopeGeneration else { return }
                choices = cached
                DYLiveModel.log("DDSTREAK reason=fail stage=choices err=\(error.localizedDescription)")
            }
        }
        let scraped = await syncWebStreaks()
        for (k, v) in scraped { freshBadges[k] = v }
        badges = freshBadges
        for i in targets.indices {
            if let hit = choices.first(where: { $0.id == targets[i].id }), hit.name != targets[i].name {
                targets[i] = hit
            }
        }
        if owner > 0, owner == resolvedSelfUID, let data = try? JSONEncoder().encode(targets) {
            defaults.set(data, forKey: targetsKey)
        }
    }

    static func rawID(_ id: String) -> String {
        id.hasPrefix("conversation:") ? String(id.dropFirst("conversation:".count)) : id
    }

    // MARK: - 22:00 不定时调度与前台触发

    func isInAutoTimeWindow(_ date: Date = Date()) -> Bool {
        guard after22Only else { return true }
        let hour = Calendar.current.component(.hour, from: date)
        return hour >= 22
    }

    /// 排下一次自动触发时刻：开启「仅 22:00 后」时排在 22:02~22:25 的随机时刻，避开整点机刷特征
    func scheduleNextRun() {
        guard enabled else { return }
        scheduled?.cancel()
        scheduled = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let now = Date()
                let cal = Calendar.current
                let targetHour = self.after22Only ? 22 : 0
                let randMinute = Int.random(in: 2...24)
                let randSecond = Int.random(in: 5...55)
                let comps = DateComponents(hour: targetHour, minute: randMinute, second: randSecond)
                guard let next = cal.nextDate(after: now, matching: comps, matchingPolicy: .nextTime) else { return }
                try? await Task.sleep(for: .seconds(max(5, next.timeIntervalSince(now))))
                guard !Task.isCancelled else { return }
                await self.tick(reason: "scheduled")
            }
        }
    }

    func cancelNextRun() {
        scheduled?.cancel()
        scheduled = nil
    }

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        scheduleNextRun()
        try? await Task.sleep(for: .seconds(6))
        await tick(reason: "launch")
    }

    private func pickCandidateMessage() -> String? {
        let separators = CharacterSet(charactersIn: "/｜|\n")
        let candidates = text
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return candidates.randomElement()
    }

    private func hasSendCredential() async -> Bool {
        if DYNativeTicket.hasTicket { return true }
        return await DYLoginState.hasSession()
    }

    func tick(reason: String = "auto") async {
        syncOwner()
        guard enabled else {
            DYLiveModel.log("DDSTREAK reason=skip-off why=\(reason)")
            return
        }
        guard !targets.isEmpty else {
            DYLiveModel.log("DDSTREAK reason=skip-no-target why=\(reason)")
            return
        }
        guard !running else { return }
        guard UIApplication.shared.applicationState == .active else {
            DYLiveModel.log("DDSTREAK reason=skip-background why=\(reason)")
            return
        }
        guard isInAutoTimeWindow() else {
            DYLiveModel.log("DDSTREAK reason=skip-before-22h why=\(reason)")
            return
        }
        let scope = DYMessageCache.shared.accountScope
        if let broken = circuitBrokenScope, (broken == "lost" || broken == scope) {
            DYLiveModel.log("DDSTREAK reason=skip-circuit-broken why=\(reason)")
            return
        }
        if await DYSessionWatch.shared.currentIsRevoked() {
            abortForSessionLoss(reason: "revoked-check")
            return
        }
        let cooldown = remainingCooldownSeconds()
        if cooldown > 0 {
            let mins = max(1, (cooldown + 59) / 60)
            lastResult = "新登录保护期（约剩 \(mins) 分钟），暂缓自动发送"
            DYLiveModel.log("DDSTREAK reason=skip-cooldown left=\(cooldown)s why=\(reason)")
            return
        }
        if DYChatWebSession.shared.messagesAreVisible {
            DYLiveModel.log("DDSTREAK reason=skip-messages-open why=\(reason)")
            return
        }
        guard resolvedSelfUID > 0, await hasSendCredential() else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-no-session why=\(reason)")
            return
        }
        await executeBatch(manual: false, reason: reason)
    }

    /// 设置页「立即续一次」：不受 22:00 时间窗和 30 分钟冷却限制，但仍遵守今日幂等、单网页礼让与硬熔断
    func runNow() async {
        syncOwner()
        guard !running else { return }
        guard !targets.isEmpty else { lastResult = "还没有选择会话"; return }
        guard pickCandidateMessage() != nil else { lastResult = "先填要发的内容"; return }
        if await DYSessionWatch.shared.currentIsRevoked() {
            lastResult = "当前登录已失效，请先重新登录"
            return
        }
        guard resolvedSelfUID > 0, await hasSendCredential() else {
            lastResult = "需要先登录"
            return
        }
        if DYChatWebSession.shared.messagesAreVisible {
            lastResult = "请先退回首页（关闭消息页）再执行"
            return
        }
        circuitBrokenScope = nil
        await executeBatch(manual: true, reason: "manual")
    }

    private func executeBatch(manual: Bool, reason: String) async {
        guard !running else { return }
        let uid = resolvedSelfUID
        guard uid > 0, uid == owner else { return }
        guard pickCandidateMessage() != nil else { lastResult = "先填要发的内容"; return }

        let pendingTargets = targets.filter { !hasSucceeded($0.id) && (manual || !hasSkippedToday($0.id)) }
        guard !pendingTargets.isEmpty else {
            let doneCount = targets.filter { hasSucceeded($0.id) }.count
            if doneCount == targets.count {
                lastResult = "今日全部 \(doneCount) 个会话均已续完"
            }
            return
        }

        running = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.running = false
                self.activeRunTask = nil
            }
            let todayStartMS = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000
            var sentThisRun = 0
            var alreadyCount = 0

            for (idx, t) in pendingTargets.enumerated() {
                guard !Task.isCancelled,
                      self.owner == uid,
                      self.resolvedSelfUID == uid,
                      self.isSelected(t.id),
                      (manual || self.enabled) else { break }
                if !manual && !self.isInAutoTimeWindow() { break }
                if UIApplication.shared.applicationState != .active {
                    DYLiveModel.log("DDSTREAK reason=pause-background")
                    break
                }
                if DYChatWebSession.shared.messagesAreVisible {
                    self.lastResult = "你打开了消息页，已礼让暂停（已发 \(sentThisRun) 人）"
                    DYLiveModel.log("DDSTREAK reason=pause-messages-visible")
                    break
                }
                if await DYSessionWatch.shared.currentIsRevoked() {
                    self.abortForSessionLoss(reason: "revoked-mid-batch")
                    break
                }
                if self.hasSucceeded(t.id) { continue }

                guard let chosenText = self.pickCandidateMessage() else { break }
                let conv = t.id.suffix(6)
                self.lastResult = "正在核对并处理：\(t.name)（\(idx + 1)/\(pendingTargets.count)）"
                DYLiveModel.log("DDSTREAK reason=begin conv=\(conv) why=\(reason) len=\(chosenText.count)")

                let res = await DYChatWebSender.sendNaturalRenewal(
                    text: chosenText,
                    conversationID: t.id,
                    targetName: t.name,
                    selfUID: uid,
                    todayStartMS: todayStartMS
                )
                guard !Task.isCancelled, self.owner == uid, self.resolvedSelfUID == uid else { break }

                var waitSeconds = 0
                var shouldAbort = false

                switch res {
                case .alreadyChattedToday:
                    self.markSucceeded(t.id)
                    alreadyCount += 1
                    DYLiveModel.log("DDSTREAK reason=skip-already-chatted conv=\(conv) via=dom \(self.idKey(t.id))")
                    waitSeconds = 1

                case .delivered:
                    self.markSucceeded(t.id)
                    sentThisRun += 1
                    let doneTotal = self.targets.filter { self.hasSucceeded($0.id) }.count
                    self.lastResult = "已送达：\(t.name)（今日已完成 \(doneTotal)/\(self.targets.count)）"
                    DYLiveModel.log("DDSTREAK reason=delivered conv=\(conv) via=natural-web \(self.idKey(t.id))")
                    if idx + 1 < pendingTargets.count {
                        waitSeconds = Int.random(in: Self.interSendDelayRange)
                    }

                case .yielded(let why):
                    self.lastResult = "后台私信页暂忙，稍后继续（\(why)）"
                    DYLiveModel.log("DDSTREAK reason=yield conv=\(conv) why=\(why)")
                    shouldAbort = true

                case .skippedConversation(let why):
                    self.markSkippedToday(t.id)
                    self.lastResult = "已跳过「\(t.name)」（列表未定位到会话），继续下一位"
                    DYLiveModel.log("DDSTREAK reason=skip-conv conv=\(conv) why=\(why)")
                    waitSeconds = 2

                case .unconfirmed(let why):
                    // 宁可当天跳过绝不补发，防止重复发两条或死磕触发风控
                    self.markSkippedToday(t.id)
                    self.lastResult = "「\(t.name)」发送回执未确认，今日不再重发该会话"
                    DYLiveModel.log("DDSTREAK reason=unconfirmed-skip conv=\(conv) why=\(why)")
                    if idx + 1 < pendingTargets.count {
                        waitSeconds = Int.random(in: Self.interSendDelayRange)
                    }

                case .sessionInvalid(let why):
                    self.abortForSessionLoss(reason: "web-\(why)")
                    shouldAbort = true
                }

                if shouldAbort { break }

                if waitSeconds > 0 && idx + 1 < pendingTargets.count {
                    for left in stride(from: waitSeconds, through: 1, by: -1) {
                        if Task.isCancelled || UIApplication.shared.applicationState != .active || DYChatWebSession.shared.messagesAreVisible {
                            break
                        }
                        if waitSeconds >= 10 {
                            let doneTotal = self.targets.filter { self.hasSucceeded($0.id) }.count
                            self.lastResult = "今日已完成 \(doneTotal)/\(self.targets.count)，随机等待 \(left) 秒后处理下一位…"
                        }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }

            if !Task.isCancelled && self.circuitBrokenScope == nil {
                let doneTotal = self.targets.filter { self.hasSucceeded($0.id) }.count
                if doneTotal == self.targets.count {
                    self.lastResult = "今日全部 \(doneTotal) 个会话已完成（本轮发送 \(sentThisRun)，原本已聊 \(alreadyCount)）"
                } else if sentThisRun > 0 || alreadyCount > 0 {
                    self.lastResult = "本轮已发 \(sentThisRun) 人、已聊跳过 \(alreadyCount) 人（总进度 \(doneTotal)/\(self.targets.count)）"
                }
            }
        }
        activeRunTask = task
        await task.value
    }

    // MARK: - 幂等与当日跳过记录（不重试）

    private func idKey(_ conversationID: String) -> String {
        "uid:\(resolvedSelfUID)|\(conversationID)|\(dayString())"
    }

    private func dayString(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f.string(from: date)
    }

    private func doneMap() -> [String: Any] {
        defaults.dictionary(forKey: Keys.done) ?? [:]
    }

    private func skippedMap() -> [String: Any] {
        defaults.dictionary(forKey: Keys.skipped) ?? [:]
    }

    private func hasSucceeded(_ conversationID: String) -> Bool {
        guard resolvedSelfUID > 0 else { return false }
        return doneMap()[idKey(conversationID)] != nil
    }

    private func hasSkippedToday(_ conversationID: String) -> Bool {
        guard resolvedSelfUID > 0 else { return false }
        return skippedMap()[idKey(conversationID)] != nil
    }

    private func markSucceeded(_ conversationID: String) {
        guard resolvedSelfUID > 0 else { return }
        saveDayStampedKey(idKey(conversationID), storageKey: Keys.done, keepDays: 8)
    }

    private func markSkippedToday(_ conversationID: String) {
        guard resolvedSelfUID > 0 else { return }
        saveDayStampedKey(idKey(conversationID), storageKey: Keys.skipped, keepDays: 2)
    }

    private func saveDayStampedKey(_ key: String, storageKey: String, keepDays: Int) {
        var map = defaults.dictionary(forKey: storageKey) ?? [:]
        map[key] = Date().timeIntervalSince1970
        let cutoff = dayString(Date().addingTimeInterval(-Double(keepDays) * 24 * 3600))
        var kept: [String: Any] = [:]
        for (k, v) in map {
            let parts = k.split(separator: "|")
            if parts.count < 3 || String(parts[2]) >= cutoff { kept[k] = v }
        }
        defaults.set(kept, forKey: storageKey)
    }
}
