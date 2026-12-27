import Foundation
import SwiftUI
import UIKit
import WebKit

/// 一个「每天要续火花」的会话。只存会话 id（imapi 里的原值，不带 `conversation:` 前缀）和当时的名字，
/// 名字只用于设置页显示，改了名也不影响发送——发送永远按 id 找会话。
struct DYStreakTarget: Codable, Identifiable, Equatable {
    let id: String
    var name: String
}

/// 每日自动续火花（v16）。
///
/// 规则只有一条：对设置页里选中的那一个单聊，每天发一条，且必须是「服务端有这条 + 对方看得到」才算成功。
///
/// 与 2.2.0 的差别，都是为了「真能发出去」：
/// - 幂等键 = 账号 uid + 会话 id + 本地日期，**只在确认送达后落盘**；2.2.0 是内存里的 `lastRunDay`，
///   而且在真正发送**之前**就置位，第一次尝试撞上「网页票据还没就绪」就当天再也不试。
/// - 失败按 30s / 2min / 10min 退避重试，只有把「今天已经聊过（对方可见）」或「已送达」当成功。
/// - 冷启动也补做：SwiftUI 的 scenePhase 初值就是 .active 时不会触发 onChange，
///   只挂 onChange 等于没有启动补发（2.2.0 真机现象）。
/// - 对方 uid 解析不出来时不再「兜底放过」报成功，而是判未送达、等下一轮。
/// - 目标只选一个会话，界面只留「开关 / 选会话 / 立即续一次」。
///
/// 发送走 `DYChatWebSender`（后台私信网页的官方输入框代发；imapi 直发会被风控 KICK 并作废登录），再用 `deliveryState` 以
/// `s:visible` 名单核对对方可见。日志统一带 `reason=`，方便真机导出诊断后直接筛。
@MainActor
final class DYStreakKeeper: ObservableObject {
    static let shared = DYStreakKeeper()

    private enum Keys {
        static let enabled = "douduo_streak_auto_v2"
        static let text = "douduo_streak_text_v2"
        static let targets = "douduo_streak_targets_v2"
        static let target = "douduo_streak_target_v2"
        static let done = "douduo_streak_done_v2"
        // 2.2.0 的键：只读一次做迁移，之后不再写
        static let legacyTargets = "douduo_streak_targets_v1"
        static let legacyText = "douduo_streak_text_v1"
    }

    static let defaultText = "打个卡"
    /// 失败退避：30s / 2min / 10min。三步走完当天不再自动重试，回前台/重启仍会补一次。
    static let retryBackoff: [TimeInterval] = [30, 120, 600]

    @Published private(set) var enabled: Bool
    @Published var text: String { didSet { defaults.set(text, forKey: Keys.text) } }
    /// 多选：设置页里选中的会话（可多个），逐个 tick 发送
    @Published private(set) var targets: [DYStreakTarget] = []
    /// 设置页里可选的会话（读接口现拉，缓存只用来兜名字）
    @Published private(set) var choices: [DYStreakTarget] = []
    @Published private(set) var running = false
    /// 最近一次执行的结果，给设置页看（不落盘）
    @Published private(set) var lastResult: String?

    private let defaults = UserDefaults.standard
    /// 零点定时器。App 进后台就取消，回前台按「下一次设定时刻」重排。
    private var scheduled: Task<Void, Never>?
    /// 失败退避的定时器；成功或换天即取消。
    private var retryTask: Task<Void, Never>?
    private var retryAt: Date?
    private var failures = 0
    private var day = ""
    /// 冷启动只补做一次，避免每个视图重建都触发
    private var bootstrapped = false

    private init() {
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false
        text = defaults.string(forKey: Keys.text)
            ?? defaults.string(forKey: Keys.legacyText)
            ?? Self.defaultText
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Keys.enabled)
        if value { scheduleNextRun() } else { cancelNextRun() }
    }

    // MARK: - 选中的会话（只一个）

    @Published private(set) var badges: [String: DYConversationStreak] = [:]
    @Published private(set) var checkedToday: [String: String] = [:]
    @Published private(set) var selectionNote = ""
    private var owner: UInt64 = 0
    private var targetsKey: String { Keys.targets + "." + String(owner) }
    func syncOwner() {
        let uid = DYNativeIM.shared.selfUID
        guard uid != owner else { return }
        owner = uid
        choices = []; badges = [:]; checkedToday = [:]; selectionNote = ""
        retryTask?.cancel(); retryAt = nil; failures = 0; lastResult = nil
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
            // 旧版名单没有账号键。只迁移明确带本账号 UID 的单聊，原始数据保留。
            targets = old.filter {
                let parts = $0.id.split(separator: ":")
                return parts.count == 4 && parts[1] == "1" && (UInt64(parts[2]) == uid || UInt64(parts[3]) == uid)
            }
            if let encoded = try? JSONEncoder().encode(targets) { defaults.set(encoded, forKey: targetsKey) }
        }
    }

    /// 只读扫描后台私信网页 DOM 中的火花容器，补齐原生私信模式下缓存里缺失的火花数据（不发额外网络请求）。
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
        let cache = DYMessageCache.shared
        let generation = cache.scopeGeneration
        let uid = owner
        guard uid > 0, uid == DYNativeIM.shared.selfUID else { selectionNote = "请登录后刷新会话"; return }
        let dayStart = Calendar.current.startOfDay(for: Date())
        func current() -> Bool {
            !Task.isCancelled && owner == uid && DYNativeIM.shared.selfUID == uid &&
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
        guard let list = try? await DYNativeIM.shared.loadConversations(maxPages: 3), current() else {
            selectionNote = "无法核实会话，名单未改动"; return
        }
        let live = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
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
                    try? await Task.sleep(for: .milliseconds(300))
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

    /// 点同一个＝取消，点别的＝加入。多选：对选中的多个会话都自动续火花。
    func select(_ choice: DYStreakTarget) {
        guard owner != 0, owner == DYNativeIM.shared.selfUID else { syncOwner(); return }
        selectionNote = ""
        if let idx = targets.firstIndex(where: { $0.id == choice.id }) {
            targets.remove(at: idx)
        } else {
            targets.append(choice)
        }
        persistSelection()
    }

    private func persistSelection() {
        guard owner > 0, owner == DYNativeIM.shared.selfUID else { return }
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: targetsKey) }
        scheduleNextRun()
    }

    /// 会话候选：优先现拉私信列表（不依赖「信息页打开过」），失败再退本地缓存。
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
        do {
            let list = try await DYNativeIM.shared.loadConversations(maxPages: 3)
            guard generation == DYMessageCache.shared.scopeGeneration else { return }
            syncOwner()
            var seen = Set<String>()
            let live = list.filter { ($0.type == 1 || $0.type == 2) && seen.insert($0.id).inserted }.map { c in
                DYStreakTarget(id: c.id, name: c.name.isEmpty ? (names[c.id] ?? "会话 \(c.id.suffix(6))") : c.name)
            }
            choices = live.isEmpty ? cached : live
            DYLiveModel.log("DDSTREAK reason=choices live=\(live.count) cached=\(cached.count)")
        } catch {
            guard generation == DYMessageCache.shared.scopeGeneration else { return }
            choices = cached
            DYLiveModel.log("DDSTREAK reason=fail stage=choices cached=\(cached.count) err=\(error.localizedDescription)")
        }
        let scraped = await syncWebStreaks()
        for (k, v) in scraped { freshBadges[k] = v }
        badges = freshBadges
        // 名字刷新回来以后，把已选目标的古字也跟一遍
        for i in targets.indices {
            if let hit = choices.first(where: { $0.id == targets[i].id }), hit.name != targets[i].name {
                targets[i] = hit
            }
        }
        if owner > 0, owner == DYNativeIM.shared.selfUID, let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: targetsKey) }
    }

    /// 缓存里的行 id 带 `conversation:` 前缀，imapi 的会话 id 不带
    static func rawID(_ id: String) -> String {
        id.hasPrefix("conversation:") ? String(id.dropFirst("conversation:".count)) : id
    }

    // MARK: - 定时与补发

    /// 排下一次零点（00:00:03）。App 串后台时 Task 会被冻结，所以进后台取消、回前台重排。
    func scheduleNextRun() {
        guard enabled else { return }
        scheduled?.cancel()
        scheduled = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let now = Date()
                let when = DateComponents(hour: 0, minute: 0, second: 3)
                guard let next = Calendar.current.nextDate(after: now, matching: when,
                                                           matchingPolicy: .nextTime) else { return }
                try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSince(now))))
                guard !Task.isCancelled else { return }
                await self.tick(reason: "midnight")
            }
        }
    }

    func cancelNextRun() {
        scheduled?.cancel()
        scheduled = nil
    }

    /// 冷启动补做。SwiftUI 的 scenePhase 一开始就是 .active 时不会走 onChange，
    /// 2.2.0 只挂 onChange，于是「启动补发」永远不会执行。
    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        scheduleNextRun()
        // 等隐藏网页把票据/as_bogus 环境挂起来；等不到就由退避重试兜
        try? await Task.sleep(for: .seconds(2))
        await tick(reason: "launch")
    }

    /// 能发消息的凭证：原生票据（App 自己绑定密钥的账号）或有网页登录会话（sessionid）。
    /// 网页登录没有原生票据，但 sendViaPage 会现取身份令牌，不该被挡在门外。
    private func hasSendCredential() async -> Bool {
        if DYNativeTicket.hasTicket { return true }
        // 网页登录的 sessionid 在 WKWebView 的共享 cookie 里，不在 DYCookieJar（那是原生请求的 jar）。
        // 以前查错地方，明明登录了也判「需要先登录」。
        return await DYLoginState.hasSession()
    }

    /// 启动 / 回前台 / 零点 / 退避到点 都走这里。
    /// 顺序：开关 → 有目标 → 前台 → 原生私信开 → 今天没成功过 → 不在退避中 → 真发。
    func tick(reason: String = "auto") async {
        syncOwner()
        // 三个静默 return 是 2.2.0 最难查的地方：开关关着/没选会话/不在前台时什么日志都不留，
        // 真机上看起来就像「功能根本没跑」。这里各留一条 reason=，导日志就能直接分辨。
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
        // 发送能力检查：客户端本身发送信息的能力（原生私信 / 网页票据）
        guard DYNative.enabled else {
            lastResult = "需要打开原生私信"
            DYLiveModel.log("DDSTREAK reason=skip-native-off why=\(reason)")
            return
        }
        // 发送能力检查[2]：没有登录态（selfUID=0）时，回查不出「对方可见」，发了也确认不了。
        guard DYNativeIM.shared.selfUID > 0 else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-uid-0 why=\(reason)")
            return
        }
        // 发送能力检查[3]：网页登录的账号没有「原生票据」，但私信本来就走
        // sendViaPage（隐藏签名页现取 identity token，日志 DDNATIVEIM identity via=page）。
        // 以前这里硬卡 DYNativeTicket.hasTicket，网页登录用户永远「网页票据未就绪」，一条也发不出去。
        // 只要求有登录会话；票据由发送时现取，取不到再按失败退避。
        guard await hasSendCredential() else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-no-session why=\(reason)")
            return
        }
        rollover()
        // 多选：逐个会话发送，每个独立幂等
        for t in targets {
            if hasSucceeded(t.id) {
                DYLiveModel.log("DDSTREAK reason=skip-done conv=\(t.id.suffix(6)) \(idKey(t.id))")
                continue
            }
            if let at = retryAt, Date() < at {
                DYLiveModel.log("DDSTREAK reason=skip-backoff conv=\(t.id.suffix(6)) wait=\(Int(at.timeIntervalSinceNow))")
                continue
            }
            await attempt(t, reason: reason)
        }
    }

    /// 设置页「立即续一次」。跳过零点时刻判断，但仍遵守「今天已确认送达就跳过」。
    func runNow() async {
        syncOwner()
        guard !running else { return }
        guard !targets.isEmpty else { lastResult = "还没有选择会话"; return }
        guard DYNative.enabled else { lastResult = "需要打开原生私信"; return }
        guard DYNativeIM.shared.selfUID > 0 else { lastResult = "需要先登录"; return }
        guard await hasSendCredential() else { lastResult = "需要先登录"; return }
        rollover()
        retryAt = nil
        // 多选：逐个发送
        for t in targets where !hasSucceeded(t.id) {
            await attempt(t, reason: "manual")
        }
    }

    private func attempt(_ t: DYStreakTarget, reason: String) async {
        let account = owner
        guard account > 0, account == DYNativeIM.shared.selfUID, isSelected(t.id) else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { lastResult = "先填要发的内容"; return }

        running = true
        defer { running = false }
        let conv = t.id.suffix(6)
        DYLiveModel.log("DDSTREAK reason=begin conv=\(conv) why=\(reason) len=\(body.count)")

        let list: [DYIMConversation]
        do {
            list = try await DYNativeIM.shared.loadConversations(maxPages: 4)
        } catch {
            backoff(t, why: "list \(error.localizedDescription)")
            return
        }
        let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let c = byID[t.id], c.type == 1 || c.type == 2 else {
            // 会话列表里没有（被删/被折叠到后面的页）：不是成功，等下一轮
            backoff(t, why: "not-in-list")
            return
        }
        // 陌生人「待回复」会话：对方回复或关注前只允许一条，再发会落进消息请求箱，主列表收不到。
        if c.type == 1, c.mode != 0, c.onlySystem {
            DYLiveModel.log("DDSTREAK reason=skip-pending-stranger conv=\(conv) mode=\(c.mode)")
            lastResult = "对方还没回过消息，今天先不发（避免落进消息请求箱）"
            retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
            return
        }

        let me = DYNativeIM.shared.selfUID
        guard me > 0 else {
            backoff(t, why: "self-uid-0")
            return
        }
        // 群聊没有「对方 uid」，送达按「服务端 status=0」算；单聊必须解析出对方，否则无从判定可见。
        let peer = c.type == 2 ? 0 : (c.peerUID > 0 ? c.peerUID : DYNativeIM.shared.peer(of: c.id))
        if c.type == 1, peer == 0 {
            backoff(t, why: "peer-unknown")
            return
        }

        let recent: [DYIMMessage]
        do {
            recent = try await DYNativeIM.shared.recentMessages(c, limit: 30)
        } catch {
            backoff(t, why: "recent \(error.localizedDescription)")
            return
        }
        guard owner == account, account == DYNativeIM.shared.selfUID else { return }
        let todayStart = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000
        let mineToday = recent.filter { $0.sender == me && Double($0.createdMS) >= todayStart && !$0.isSystem }
        // 今天我方发过、而且**对方看得到** → 这条会话今天已经续上了。
        // status=1 / s:visible 只列自己 的幽灵消息不算，必须继续补发。
        if mineToday.contains(where: { $0.status == 0 && $0.visible(to: peer) }) {
            markSucceeded(t.id)
            failures = 0
            retryAt = nil
            lastResult = "今天已经发过，对方可见（不重复发）"
            DYLiveModel.log("DDSTREAK reason=skip-already-chatted conv=\(conv) visible=peer n=\(mineToday.count) \(idKey(t.id))")
            return
        }
        if !mineToday.isEmpty {
            DYLiveModel.log("DDSTREAK reason=phantom conv=\(conv) n=\(mineToday.count) status=\(mineToday.map { String($0.status) }.joined(separator: ","))")
        }

        let baseline = DYIMMessageBaseline(serverIDs: Set(recent.map(\.serverID)),
                                           clientIDs: Set(recent.map(\.clientID).filter { !$0.isEmpty }))
        // 发送交给后台私信网页的官方输入框（imapi 直发会被风控 KICK 并作废登录）；
        // 只发一次，结果用只读接口回查；没确认就按失败退避，绝不在同一轮补发（免得发两条）
        guard account == DYNativeIM.shared.selfUID, owner == account, isSelected(t.id) else { return }
        let sentAt = UInt64(Date().timeIntervalSince1970 * 1000)
        // 回查放进 send 里、在后台网页还活着时做：网页一拆，正在路上的发送请求就被掐掉了
        var state: DYIMDelivery = .missing
        let (outcome, _) = await DYChatWebSender.send(body, conversationID: c.id) {
            state = await DYNativeIM.shared.deliveryState(c, clientID: "", text: body,
                                                          since: sentAt, baseline: baseline, attempts: 12)
            return state == .delivered
        }
        guard owner == account, account == DYNativeIM.shared.selfUID else { return }
        switch outcome {
        case .notSent(let why):
            backoff(t, why: "web \(why)")
            return
        case .unconfirmed(let why):
            DYLiveModel.log("DDSTREAK reason=web-unconfirmed conv=\(conv) why=\(why)")
        case .submitted:
            DYLiveModel.log("DDSTREAK reason=submitted conv=\(conv) via=web")
        }

        if state == .delivered {
            markSucceeded(t.id)
            failures = 0
            retryAt = nil
            lastResult = "已送达（对方可见）"
            DYLiveModel.log("DDSTREAK reason=delivered conv=\(conv) via=web \(idKey(t.id))")
        } else if case .unconfirmed = outcome, state == .missing {
            // 点了发送但查不到：可能还在路上。今天不再自动补发，免得重复
            lastResult = "发送结果未确认（今天不再自动重发，请到聊天里看一下）"
            retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
            DYLiveModel.log("DDSTREAK reason=unconfirmed-stop conv=\(conv)")
        } else {
            let why = state.rawValue
            lastResult = state == .held ? "对方暂时看不到这条（审核/仅自己可见）" : "发送结果未确认"
            backoff(t, why: why)
        }
    }

    // MARK: - 幂等与退避

    /// 幂等键：账号 uid + 会话 id + 本地日期。只有确认送达（或确认对方已可见）才写。
    private func idKey(_ conversationID: String) -> String {
        "uid:\(DYNativeIM.shared.selfUID)|\(conversationID)|\(dayString())"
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

    private func hasSucceeded(_ conversationID: String) -> Bool {
        doneMap()[idKey(conversationID)] != nil
    }

    private func markSucceeded(_ conversationID: String) {
        var map = doneMap()
        map[idKey(conversationID)] = Date().timeIntervalSince1970
        // 只保留最近 8 天，别让默认字典无限长
        let cutoff = dayString(Date().addingTimeInterval(-8 * 24 * 3600))
        var kept: [String: Any] = [:]
        for (key, value) in map {
            let parts = key.split(separator: "|")
            if parts.count < 3 || String(parts[2]) >= cutoff { kept[key] = value }
        }
        defaults.set(kept, forKey: Keys.done)
    }

    /// 换天：失败计数/退避清零
    private func rollover() {
        let now = dayString()
        if now != day {
            day = now
            failures = 0
            retryAt = nil
            retryTask?.cancel()
            retryTask = nil
        }
    }

    private func backoff(_ t: DYStreakTarget, why: String) {
        failures += 1
        let conv = t.id.suffix(6)
        guard failures <= Self.retryBackoff.count else {
            lastResult = "没发出去：今天不再自动重试（\(why)）"
            retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
            retryTask?.cancel()
            retryTask = nil
            DYLiveModel.log("DDSTREAK reason=fail conv=\(conv) stop=1 why=\(why) attempts=\(failures)")
            return
        }
        let delay = Self.retryBackoff[failures - 1]
        retryAt = Date().addingTimeInterval(delay)
        lastResult = "未确认送达，\(Int(delay)) 秒后重试（\(why)）"
        DYLiveModel.log("DDSTREAK reason=fail conv=\(conv) why=\(why) attempt=\(failures) next=\(Int(delay))s")
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.retryAt = nil
            await self.tick(reason: "retry-\(self.failures)")
        }
    }
}