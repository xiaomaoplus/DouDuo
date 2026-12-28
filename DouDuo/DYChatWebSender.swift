import SwiftUI
import WebKit

/// 后台私信网页代发文字。
///
/// - `sendNaturalRenewal`（专供自动续火花 V4）：严格对齐桌面稳跑脚本思路——**绝不另建第二张 1×1 透明 /chat 网页**，
///   只借用 `DYChatWebSession` 常驻后台的那张正常尺寸 `/chat` 网页；滚动列表真实点击会话、DOM 气泡核对今日是否已发、
///   聚焦输入框自然写入并发送、看网页气泡确认送达，全程 **0 次 `imapi` 请求**。用户一旦打开消息页立即礼让退出。
/// - `send`：仅保留给前台聊天页主网页断联时的极端兜底（`DouyinMessages.detachedChatSend`）。
@MainActor
enum DYChatWebSender {
    enum Outcome: Equatable {
        /// 官方输入框已清空（网页已提交发送）
        case submitted
        /// 网页没准备好 / 会话不在网页列表里 / 输入框不可用：确定没发出去
        case notSent(String)
        /// 点了发送但没等到输入框清空：可能发了也可能没发，不许重发
        case unconfirmed(String)
    }

    enum NaturalRenewalResult: Equatable {
        /// 已从当前会话网页气泡中确认今天我方已发过消息（跳过不重发，0 次 imapi）
        case alreadyChattedToday
        /// 已通过网页输入框提交并观察到网页消息列表出现新消息气泡
        case delivered
        /// 用户打开了消息页、网页未就绪等临时繁忙（不记失败、不熔断，留待下次空闲）
        case yielded(String)
        /// 当前列表里没找到该会话或无法打开（记入当日跳过，不死磕重试）
        case skippedConversation(String)
        /// 点了发送但未确认气泡（记入当日跳过，绝不补发避免发两条）
        case unconfirmed(String)
        /// 网页检测到未登录 / 登录失效（触发全局硬熔断）
        case sessionInvalid(String)
    }

    private static let holder: UIView = {
        let v = UIView(frame: CGRect(x: -4, y: -4, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.alpha = 0.01
        return v
    }()
    private static var busy = false

    // MARK: - V4 单实例自然续火花发送（0 次 imapi）

    static func sendNaturalRenewal(text: String, conversationID: String, targetName: String,
                                   selfUID: UInt64, todayStartMS: Double) async -> NaturalRenewalResult {
        guard !busy else { return .yielded("sender-busy") }
        guard !DYChatWebSession.shared.messagesAreVisible else { return .yielded("messages-visible") }
        guard let web = await DYChatWebSession.shared.borrowBackgroundWebForSend() else {
            return .yielded("web-unavailable")
        }
        busy = true
        defer {
            busy = false
            DYChatWebSession.shared.releaseBackgroundWebAfterSend()
        }
        let t0 = Date()

        // 等待常驻 /chat 页面会话列表就绪（若刚冷启动首次挂起，最多等 15 秒）
        var ready = false
        for _ in 0..<30 {
            if Task.isCancelled || DYChatWebSession.shared.messagesAreVisible {
                return .yielded("interrupted")
            }
            let state = (try? await web.evaluateJavaScript(probePageReadyJS)) as? String ?? "loading"
            if state == "ready" { ready = true; break }
            if state == "login" { return .sessionInvalid("web-login-prompt") }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard ready else {
            let finalState = (try? await web.evaluateJavaScript(probePageReadyJS)) as? String ?? "timeout"
            if finalState == "login" { return .sessionInvalid("web-login-prompt") }
            return .yielded("chat-not-ready")
        }

        // 第 1 步：回主列表并滚动点击目标会话行
        let selfUIDStr = selfUID > 0 ? String(selfUID) : ""
        let openRaw = (try? await web.callAsyncJavaScript(
            naturalOpenAndCheckJS,
            arguments: [
                "cid": conversationID,
                "targetName": targetName,
                "selfUID": selfUIDStr,
                "todayStartMS": todayStartMS
            ],
            contentWorld: .page
        )) as? String ?? "{\"status\":\"js-error\"}"

        if Task.isCancelled || DYChatWebSession.shared.messagesAreVisible {
            return .yielded("interrupted-after-open")
        }
        guard let openData = openRaw.data(using: .utf8),
              let openObj = try? JSONSerialization.jsonObject(with: openData) as? [String: Any],
              let openStatus = openObj["status"] as? String else {
            return .skippedConversation("bad-open-json")
        }

        switch openStatus {
        case "login":
            return .sessionInvalid("open-detected-login")
        case "already-chatted":
            return .alreadyChattedToday
        case "not-found":
            return .skippedConversation("not-in-dom-list")
        case "no-editor":
            return .skippedConversation("no-editor")
        case "ok":
            break
        default:
            return .skippedConversation(openStatus)
        }

        let beforeCount = (openObj["bubbleCount"] as? NSNumber)?.intValue ?? 0
        // 人类停顿：打开聊天窗后停 0.6 ~ 1.2 秒再聚焦输入
        try? await Task.sleep(for: .milliseconds(Int.random(in: 600...1200)))
        if Task.isCancelled || DYChatWebSession.shared.messagesAreVisible {
            return .yielded("interrupted-before-type")
        }

        // 第 2 步：聚焦输入框、自然输入文字、停顿后发送，并观察网页消息气泡确认送达
        let sendStartMS = Date().timeIntervalSince1970 * 1000
        let sendDelayMS = Int.random(in: 480...920)
        let sendRaw = (try? await web.callAsyncJavaScript(
            naturalTypeAndSendJS,
            arguments: [
                "cid": conversationID,
                "text": text,
                "beforeCount": beforeCount,
                "sendStartMS": sendStartMS,
                "sendDelayMS": sendDelayMS,
                "selfUID": selfUIDStr
            ],
            contentWorld: .page
        )) as? String ?? "unconfirmed:js-error"

        let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
        DYLiveModel.log("DDCHATWEB natural result=\(sendRaw) ms=\(elapsed)")

        if sendRaw == "delivered" || sendRaw == "submitted-bubble" {
            return .delivered
        }
        if sendRaw.hasPrefix("login") {
            return .sessionInvalid(sendRaw)
        }
        if sendRaw.hasPrefix("not-sent:") {
            let why = String(sendRaw.dropFirst("not-sent:".count))
            return .skippedConversation(why)
        }
        let why = sendRaw.hasPrefix("unconfirmed:") ? String(sendRaw.dropFirst("unconfirmed:".count)) : sendRaw
        return .unconfirmed(why)
    }

    private static let probePageReadyJS = #"""
    (() => {
      const txt = (document.body && document.body.innerText) || '';
      if (location.pathname.startsWith('/login') || /验证码登录|扫码登录/.test(txt)) return 'login';
      const items = document.querySelectorAll('[data-e2e="conversation-item"]').length;
      if (items > 0) return 'ready';
      return 'loading';
    })()
    """#

    /// 模拟真人：收起陌生人面板 → 从会话列表顶部逐屏滚动 → 真实点击会话 DOM → 等输入框与气泡稳定 → 检查今日是否已发过
    private static let naturalOpenAndCheckJS = #"""
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const txt = (document.body && document.body.innerText) || '';
    if (location.pathname.startsWith('/login') || /验证码登录|扫码登录/.test(txt)) {
      return JSON.stringify({ status: 'login' });
    }
    const inStranger = e => !!e.closest('[class*="StrangerConversationList"]');
    // 如果停在陌生人面板，先点返回收起
    const hasNormal = [...document.querySelectorAll('[data-e2e="conversation-item"]')].some(e => !inStranger(e));
    if (!hasNormal) {
      const h = document.querySelector('[class*="StrangerConversationListhead"]');
      if (h) h.click();
      await sleep(350);
    }
    const convOf = e => {
      const k = Object.keys(e).find(k => k.startsWith('__reactFiber'));
      let f = k ? e[k] : null;
      for (let i = 0; f && i < 8; i++, f = f.return) {
        if (f.memoizedProps && f.memoizedProps.conversation) return f.memoizedProps.conversation;
      }
      return null;
    };
    const titleOf = e => (e.querySelector('[class*="conversationConversationItemtitle"]')?.textContent || '').trim();
    const findTarget = () => {
      const items = [...document.querySelectorAll('[data-e2e="conversation-item"]')].filter(e => !inStranger(e));
      if (cid) {
        const byId = items.find(e => String(convOf(e)?.id || '') === String(cid));
        if (byId) return byId;
      }
      if (targetName) {
        const exact = items.filter(e => titleOf(e) === targetName);
        if (exact.length === 1) return exact[0];
      }
      return null;
    };

    const wrap = document.querySelector('[class*="ConversationListwrapper"]');
    const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5 && !inStranger(e));
    if (sc) {
      sc.scrollTop = 0;
      sc.dispatchEvent(new Event('scroll', { bubbles: true }));
      await sleep(300);
    }

    let targetEl = findTarget();
    for (let step = 0; step < 45 && !targetEl; step++) {
      if (!sc) break;
      const before = sc.scrollTop;
      sc.scrollTop += Math.max(260, Math.round(sc.clientHeight * 0.78));
      sc.dispatchEvent(new Event('scroll', { bubbles: true }));
      await sleep(320);
      targetEl = findTarget();
      if (targetEl || Math.abs(sc.scrollTop - before) < 2) break;
    }
    if (!targetEl) {
      return JSON.stringify({ status: 'not-found' });
    }

    try { targetEl.scrollIntoView({ block: 'nearest' }); } catch (_) {}
    await sleep(120);
    const rect = targetEl.getBoundingClientRect();
    const cx = Math.round(rect.left + Math.min(48, Math.max(12, rect.width * 0.3)));
    const cy = Math.round(rect.top + Math.max(8, rect.height * 0.5));
    for (const type of ['mousedown', 'mouseup', 'click']) {
      targetEl.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0 }));
    }

    const editorSel = '[class*="messageMsgInputinputRow"] [contenteditable]';
    let editorEl = null;
    for (let i = 0; i < 30; i++) {
      await sleep(100);
      editorEl = document.querySelector(editorSel);
      if (editorEl) break;
    }
    if (!editorEl) {
      return JSON.stringify({ status: 'no-editor' });
    }
    window.__ddNativeChatID = 'conversation:' + cid;
    // 等消息气泡列表渲染稳定（同 auto_renew_spark.py 点开后等 ~1.5s）
    await sleep(1200);

    const messageOf = el => {
      const seen = new Set();
      for (let n = el, d = 0; n && d < 8; n = n.parentElement, d++) {
        for (const k of Object.keys(n)) {
          if (k.startsWith('__reactProps') && n[k]?.message && typeof n[k].message === 'object') return n[k].message;
          if (!k.startsWith('__reactFiber')) continue;
          for (let f = n[k], depth = 0; f && depth < 24 && !seen.has(f); f = f.return, depth++) {
            seen.add(f);
            const m = f.memoizedProps?.message;
            if (m && typeof m === 'object') return m;
          }
        }
      }
      return null;
    };

    const bubbles = [...document.querySelectorAll('[data-e2e="msg-item-content"]')];
    for (const b of bubbles.slice(-30)) {
      const m = messageOf(b);
      if (!m) continue;
      const fromMe = m.isFromMe === true || m.fromMe === true || (selfUID && String(m.sender || m.senderUid || '') === selfUID);
      if (!fromMe) continue;
      const rawTime = Number(m.createdAt || m.createTime || (m.createdAt instanceof Date ? m.createdAt.getTime() : 0));
      const tsMS = Number.isFinite(rawTime) && rawTime > 0 ? (rawTime < 1e11 ? rawTime * 1000 : rawTime) : 0;
      const failed = m.isFail === true || m.status === 3 || m.sendStatus === 3;
      const isSys = m.type === 1 || m.type === 1006;
      if (!failed && !isSys && tsMS >= todayStartMS) {
        return JSON.stringify({ status: 'already-chatted', bubbleCount: bubbles.length });
      }
    }
    return JSON.stringify({ status: 'ok', bubbleCount: bubbles.length });
    """#

    /// 解除原生输入框的失焦守卫 → 聚焦写入文字 → 停顿 → 发送 → 观察网页气泡与 serverId 确认送达（0 次 imapi）
    private static let naturalTypeAndSendJS = #"""
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const row = document.querySelector('[class*="messageMsgInputinputRow"]');
    const element = row?.querySelector('[contenteditable]');
    if (!row || !element || !element.isConnected) return 'not-sent:no-editor';

    // 临时解除之前原生聊天挂上的 blur 守卫，让网页输入框能自然获得焦点
    const hadNativeFlag = document.documentElement.dataset.ddNativeComposer;
    delete document.documentElement.dataset.ddNativeComposer;
    element.removeAttribute('inputmode');
    row.removeAttribute('aria-hidden');

    let fiber = element[Object.keys(element).find(k => k.startsWith('__reactFiber'))], editor = null;
    for (let i = 0; fiber && i < 10; i++, fiber = fiber.return) {
      if (fiber.memoizedProps?.editor) { editor = fiber.memoizedProps.editor; break; }
    }
    const readText = () => (editor && typeof editor.getText === 'function'
      ? editor.getText().replace(/\n$/, '')
      : (element.textContent || '').replace(/\n$/, '')).trim();

    try {
      element.focus();
      if (readText() !== '') {
        document.execCommand('selectAll', false, null);
        document.execCommand('delete', false, null);
      }
      document.execCommand('insertText', false, text);
    } catch (_) {}
    await sleep(120);

    // 若后台 WebView 未响应 execCommand，则使用编辑器自身的 replaceText 写入（不挂 blur）
    if (readText() !== text.trim()) {
      if (!editor || typeof editor.getContentState !== 'function') {
        if (hadNativeFlag) document.documentElement.dataset.ddNativeComposer = hadNativeFlag;
        return 'not-sent:write-failed';
      }
      try {
        const state = editor.getContentState(), zone = state.getZoneState('0');
        const cur = editor.getText().replace(/\n$/, '');
        const Range = editor.modulesContainer.get('Range');
        const range = new Range({
          editor,
          start: { ...zone.offsetToPoint(0), zoneId: '0' },
          end: { ...zone.offsetToPoint(Math.max(0, cur.length)), zoneId: '0' }
        });
        state.replaceText(range, text);
      } catch (_) {
        if (hadNativeFlag) document.documentElement.dataset.ddNativeComposer = hadNativeFlag;
        return 'not-sent:editor-write-failed';
      }
      await sleep(120);
    }
    if (readText() !== text.trim()) {
      if (hadNativeFlag) document.documentElement.dataset.ddNativeComposer = hadNativeFlag;
      return 'not-sent:text-mismatch';
    }

    await sleep(sendDelayMS);

    const btn = row.querySelector('[class*="messageMsgInputinputAction"] .e2e-send-msg-btn');
    // 先试标准 Enter 回车键，如果输入框未清空再点发送按钮
    element.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
    element.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
    await sleep(220);

    if (readText() !== '' && btn) {
      const r = btn.getBoundingClientRect();
      const bx = Math.round(r.left + r.width * 0.5), by = Math.round(r.top + r.height * 0.5);
      for (const t of ['mousedown', 'mouseup', 'click']) {
        btn.dispatchEvent(new MouseEvent(t, { bubbles: true, cancelable: true, view: window, clientX: bx, clientY: by, button: 0 }));
      }
      await sleep(200);
      if (readText() !== '') {
        const pk = Object.keys(btn).find(k => k.startsWith('__reactProps'));
        const fn = pk ? btn[pk]?.onClick : null;
        if (typeof fn === 'function') {
          fn({ target: btn, currentTarget: btn, button: 0, preventDefault(){}, stopPropagation(){}, nativeEvent: { stopImmediatePropagation(){} } });
        }
      }
    }

    let cleared = false;
    for (let i = 0; i < 12; i++) {
      if (readText() === '') { cleared = true; break; }
      await sleep(100);
    }
    if (hadNativeFlag) document.documentElement.dataset.ddNativeComposer = hadNativeFlag;
    if (!cleared) return 'not-sent:draft-left';

    // 输入框已清空，只读观察网页自身气泡列表 2~3.5 秒确认新消息上屏且未报错（0 次网络请求）
    const messageOf = el => {
      const seen = new Set();
      for (let n = el, d = 0; n && d < 8; n = n.parentElement, d++) {
        for (const k of Object.keys(n)) {
          if (k.startsWith('__reactProps') && n[k]?.message && typeof n[k].message === 'object') return n[k].message;
          if (!k.startsWith('__reactFiber')) continue;
          for (let f = n[k], depth = 0; f && depth < 24 && !seen.has(f); f = f.return, depth++) {
            seen.add(f);
            const m = f.memoizedProps?.message;
            if (m && typeof m === 'object') return m;
          }
        }
      }
      return null;
    };

    for (let round = 0; round < 9; round++) {
      await sleep(380);
      const txtNow = (document.body && document.body.innerText) || '';
      if (location.pathname.startsWith('/login') || /验证码登录|扫码登录/.test(txtNow)) return 'login:after-send';
      const bubbles = [...document.querySelectorAll('[data-e2e="msg-item-content"]')];
      for (const b of bubbles.slice(-6)) {
        const m = messageOf(b);
        if (!m) continue;
        const fromMe = m.isFromMe === true || m.fromMe === true || (selfUID && String(m.sender || m.senderUid || '') === selfUID);
        if (!fromMe) continue;
        const rawTime = Number(m.createdAt || m.createTime || 0);
        const tsMS = Number.isFinite(rawTime) && rawTime > 0 ? (rawTime < 1e11 ? rawTime * 1000 : rawTime) : 0;
        if (tsMS >= sendStartMS - 5000) {
          if (m.isFail === true || m.status === 3 || m.sendStatus === 3) return 'unconfirmed:msg-failed';
          const sid = String(m.serverId || '');
          if (sid && sid !== '0' && sid.length > 4) return 'delivered';
          if (round >= 4) return 'submitted-bubble';
        }
      }
      if (round >= 5 && bubbles.length > beforeCount) return 'submitted-bubble';
    }
    return 'unconfirmed:no-bubble';
    """#

    // MARK: - 极端兜底（仅给 DouyinMessages.detachedChatSend 保留）

    static func send(_ text: String, conversationID: String,
                     confirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
        guard !busy else { return (.notSent("busy"), false) }
        guard let window = keyWindow() else { return (.notSent("no-window"), false) }
        busy = true
        defer { busy = false }
        let t0 = Date()
        let previous = DouyinWeb.chatWeb
        let model = DouyinWebModel()
        let web = DouyinWebContainer.instantiate(model: model, zoom: 1, start: URL(string: "https://www.douyin.com/chat")!)
        DouyinWeb.chatWeb = previous
        if holder.superview !== window { window.addSubview(holder) }
        web.frame = CGRect(origin: .zero, size: window.bounds.size)
        holder.addSubview(web)
        defer {
            web.stopLoading()
            web.removeFromSuperview()
            _ = model
        }
        let id = "conversation:" + conversationID
        let outcome = await run(web, id: id, text: text)
        DYLiveModel.log("DDCHATWEB send \(label(outcome)) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        if case .notSent = outcome { return (outcome, false) }
        guard let confirm else { return (outcome, false) }
        let ok = await confirm()
        DYLiveModel.log("DDCHATWEB confirm ok=\(ok) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        return (outcome, ok)
    }

    private static func run(_ web: WKWebView, id: String, text: String) async -> Outcome {
        guard await DYChatOpener.waitForIM(web, timeoutMS: 20000) else { return .notSent("im-not-ready") }
        let opened = (try? await web.callAsyncJavaScript(openJS, arguments: ["id": id], contentWorld: .page)) as? String ?? "js-error"
        guard opened == "ok" else { return .notSent("open-\(opened)") }
        let current: String
        do {
            current = try await DYChatComposerBridge.read(web, id: id, height: 56, bottom: 0).text
        } catch {
            return .notSent("editor-unavailable")
        }
        do {
            _ = try await DYChatComposerBridge.edit(web, id: id, previous: current, text: text)
        } catch {
            return .notSent("draft-\((error as? DYChatComposerBridge.EditFailure)?.rawValue ?? "bridge")")
        }
        do {
            let r = try await DYChatComposerBridge.act(web, id: id, action: .send, expected: text,
                                                      selection: NSRange(location: (text as NSString).length, length: 0))
            return r.text.isEmpty ? .submitted : .unconfirmed("draft-left")
        } catch DYChatComposerBridge.EditFailure.sendUnavailable {
            return .notSent("send-unavailable")
        } catch {
            return .unconfirmed("\((error as? DYChatComposerBridge.EditFailure)?.rawValue ?? "bridge")")
        }
    }

    static let openJS = #"""
    const store = window.conversationStore;
    const cid = id.startsWith('conversation:') ? id.slice('conversation:'.length) : id;
    let conv = null;
    for (let i = 0; i < 30 && !conv; i++) {
      conv = store && (store.conversationMap?.get?.(cid) || null);
      if (!conv) await new Promise(r => setTimeout(r, 200));
    }
    if (!store || typeof store.setCurConversation !== 'function') return 'no-store';
    if (!conv) return 'not-in-list';
    store.setCurConversation(conv, 'click_conversation');
    const sel = '[class*="messageMsgInputinputRow"] [contenteditable]';
    for (let i = 0; i < 60 && !document.querySelector(sel); i++) await new Promise(r => setTimeout(r, 100));
    if (!document.querySelector(sel)) return 'no-editor';
    window.__ddNativeChatID = id;
    return 'ok';
    """#

    private static func label(_ o: Outcome) -> String {
        switch o {
        case .submitted: "submitted"
        case .notSent(let why): "not-sent why=\(why)"
        case .unconfirmed(let why): "unconfirmed why=\(why)"
        }
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }
}
