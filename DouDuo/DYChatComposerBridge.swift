import Foundation
import WebKit

/// The native input edits the official editor's model. It never replaces its
/// innerHTML, reconstructs a message payload, or bypasses the page's controls.
@MainActor
enum DYChatComposerBridge {
    struct Snapshot: Decodable {
        let id: String
        let text: String
        let canSend: Bool
    }
    enum Action: String { case attachment, emoji, send }
    enum EditFailure: String, Error {
        case conversationChanged, editorUnavailable, draftChanged, mappingUnavailable, writeRejected, writeNotConfirmed, bridgeUnavailable
        case sendUnavailable, sendUnconfirmed
    }

    static func read(_ web: WKWebView, id: String, height: CGFloat, bottom: CGFloat) async throws -> Snapshot {
        try await evaluate(web, id: id, script: "return snapshot();", values: ["height": height, "bottom": bottom])
    }

    static func edit(_ web: WKWebView, id: String, previous: String, text: String) async throws -> Snapshot {
        try await evaluate(web, id: id, script: editJS, values: ["previous": previous, "text": text, "isDraftWrite": true])
    }

    static func act(_ web: WKWebView, id: String, action: Action, expected: String, selection: NSRange) async throws -> Snapshot {
        try await evaluate(web, id: id, script: actionJS, values: [
            "action": action.rawValue, "expected": expected, "start": selection.location, "length": selection.length
        ])
    }

    enum ImageSendResult: String { case sent, sendUnconfirmed, uploadUnavailable, modalUnavailable, conversationChanged }

    static func sendImage(_ web: WKWebView, id: String, data: Data, fileName: String, mime: String) async -> ImageSendResult {
        let raw = try? await web.callAsyncJavaScript(activeConversationJS + sendImageJS, arguments: [
            "id": id, "b64": data.base64EncodedString(), "name": fileName, "mime": mime
        ], contentWorld: .page)
        return (raw as? String).flatMap(ImageSendResult.init(rawValue:)) ?? .uploadUnavailable
    }

    /// 读取并核对抖音网页当前真实打开的会话（绝不单信 window.__ddNativeChatID）。
    /// - `uniqueIDs` 非空时：所有可读来源（conversationStore / 右侧面板与输入框 React fiber / 气泡 conversationId / 选中行）
    ///   必须全部等于目标会话 ID，出现任意冲突或不一致立刻拦截。
    /// - `uniqueIDs` 为空时：若已知标题则要求右侧头部标题匹配；若既读不到 ID 也读不到标题（且不允许未校验）则拦截。
    static let activeConversationJS = #"""
    const __ddNormCID = v => {
      if (v == null || typeof v === 'boolean') return '';
      const s = (typeof v === 'string' || typeof v === 'number') ? String(v).trim() : '';
      if (!s || s === '0' || s === 'null' || s === 'undefined' || /\s/.test(s)) return '';
      return s.startsWith('conversation:') ? s.slice('conversation:'.length) : s;
    };
    const __ddObjCID = v => {
      if (v == null) return '';
      if (typeof v === 'string' || typeof v === 'number') return __ddNormCID(v);
      if (typeof v !== 'object' || Array.isArray(v) || v instanceof Map || v instanceof Set) return '';
      return __ddNormCID(v.id ?? v.conversationId ?? v.conversation_id);
    };
    const __ddNormTitle = s => String(s || '').replace(/[（(]\d+[)）]\s*$/, '').replace(/\s+/g, ' ').trim();
    const __ddInspectActiveChat = (expectedCID = '') => {
      const ids = [];
      const add = (source, raw) => {
        const val = __ddNormCID(raw);
        if (!val) return;
        if (source.startsWith('bubble:') && expectedCID && val.includes(':') !== expectedCID.includes(':')) {
          try {
            const store = window.conversationStore;
            const conv = store && (store.conversationMap?.get?.(expectedCID) || store.strangerConversationMap?.get?.(expectedCID));
            const sid = __ddNormCID(conv?.shortId ?? conv?.conversationShortId);
            if (!sid) return;
            ids.push({ source, id: val === sid ? expectedCID : val });
            return;
          } catch (_) { return; }
        }
        if (!ids.some(x => x.source === source && x.id === val)) ids.push({ source, id: val });
      };
      const storeKeys = [];
      try {
        const store = window.conversationStore;
        if (store && typeof store === 'object') {
          const named = ['curConversation', 'currentConversation', 'activeConversation', 'selectedConversation', 'curConv',
            'curConversationId', 'currentConversationId', 'activeConversationId', 'selectedConversationId',
            'curConvId', 'curConversationID', 'currentConversationID'];
          for (const k of named) {
            try {
              const v = store[k];
              if (v != null) {
                const isIdKey = /id$/i.test(k);
                const extracted = isIdKey ? __ddNormCID(v) : (typeof v === 'object' ? __ddObjCID(v) : __ddNormCID(v));
                if (extracted) add('store:' + k, extracted);
              }
            } catch (_) {}
          }
          for (const k of Object.keys(store)) {
            if (storeKeys.length < 25) storeKeys.push(k);
            if (named.includes(k)) continue;
            if (!/^(cur|current|active|selected)(conv|chat)/i.test(k)) continue;
            if (/map|list|set|history|scroll|cache|draft|unread|pending|prev|last/i.test(k)) continue;
            try {
              const v = store[k];
              const extracted = /id$/i.test(k) ? __ddNormCID(v) : (typeof v === 'object' ? __ddObjCID(v) : __ddNormCID(v));
              if (extracted) add('store:' + k, extracted);
            } catch (_) {}
          }
        }
      } catch (_) {}
      const anchors = [
        ['header', document.querySelector('[class*="RightPanelHeaderconvHeader"]')],
        ['editor', document.querySelector('[class*="messageMsgInputinputRow"] [contenteditable]')],
        ['inputRow', document.querySelector('[class*="messageMsgInputinputRow"]')],
        ['msgList', document.querySelector('[class*="messageMessageListwrapper"]')],
        ['rightPanel', document.querySelector('[class*="componentsRightPanelwrapper"]')]
      ];
      const fiberSeen = new Set();
      for (const [label, el] of anchors) {
        if (!el) continue;
        const fk = Object.keys(el).find(k => k.startsWith('__reactFiber'));
        let f = fk ? el[fk] : null;
        for (let depth = 0; f && depth < 20 && !fiberSeen.has(f); depth++, f = f.return) {
          fiberSeen.add(f);
          if (f.stateNode && f.stateNode.nodeType === 1 && (f.stateNode === document.body || f.stateNode === document.documentElement)) break;
          const p = f.memoizedProps;
          if (p && typeof p === 'object') {
            if (p.conversation) add('fiber:' + label + '.conversation', __ddObjCID(p.conversation));
            if (p.curConversation) add('fiber:' + label + '.curConversation', __ddObjCID(p.curConversation));
            if (p.currentConversation) add('fiber:' + label + '.currentConversation', __ddObjCID(p.currentConversation));
            if (p.activeConversation) add('fiber:' + label + '.activeConversation', __ddObjCID(p.activeConversation));
            if (p.selectedConversation) add('fiber:' + label + '.selectedConversation', __ddObjCID(p.selectedConversation));
            for (const pk of ['conversationId', 'conversationID', 'convId']) {
              if (p[pk] != null) add('fiber:' + label + '.' + pk, p[pk]);
            }
          }
        }
      }
      const listRoot = document.querySelector('[class*="messageMessageListwrapper"]') || document.querySelector('[class*="componentsRightPanelwrapper"]');
      if (listRoot) {
        const bubbles = [...listRoot.querySelectorAll('[data-e2e="msg-item-content"]')].slice(-3);
        for (const b of bubbles) {
          const bSeen = new Set();
          for (let n = b, nd = 0; n && nd < 4; n = n.parentElement, nd++) {
            for (const k of Object.keys(n)) {
              if (k.startsWith('__reactProps') && n[k]?.message && typeof n[k].message === 'object') {
                add('bubble:conversationId', n[k].message.conversationId ?? n[k].message.conversation_id);
              }
              if (!k.startsWith('__reactFiber')) continue;
              for (let f = n[k], d = 0; f && d < 16 && !bSeen.has(f); f = f.return, d++) {
                bSeen.add(f);
                const m = f.memoizedProps?.message;
                if (m && typeof m === 'object') add('bubble:conversationId', m.conversationId ?? m.conversation_id);
              }
            }
          }
        }
      }
      try {
        const selRows = [...document.querySelectorAll('[data-e2e="conversation-item"]')].filter(e => {
          if (e.getAttribute('aria-selected') === 'true') return true;
          const cls = String(e.className || '');
          return /(isActive|isSelected|selected|itemactive|activeitem|curitem|currentitem|__active|--active)/i.test(cls)
            && !/online|hover|stick|unread|inactive|reactive|lastactive/i.test(cls);
        });
        if (selRows.length === 1) {
          const fk = Object.keys(selRows[0]).find(k => k.startsWith('__reactFiber'));
          let f = fk ? selRows[0][fk] : null;
          for (let i = 0; f && i < 8; i++, f = f.return) {
            if (f.memoizedProps?.conversation) {
              add('row:selected', __ddObjCID(f.memoizedProps.conversation));
              break;
            }
          }
        }
      } catch (_) {}
      const uniqueIDs = [...new Set(ids.map(x => x.id))];
      const headerEl = document.querySelector('[class*="RightPanelHeadertitle"]')
        || document.querySelector('#ei-conversation-header-info [class*="title"]');
      const headerTitle = (headerEl?.textContent || '').trim();
      const hasEditor = !!document.querySelector('[class*="messageMsgInputinputRow"] [contenteditable]');
      return { ids, uniqueIDs, storeKeys, headerTitle, hasEditor };
    };
    const __ddVerifyActiveChat = (expectedFullID, expectedName = '', allowTitleFallback = true) => {
      const cid = expectedFullID && expectedFullID.startsWith('conversation:')
        ? expectedFullID.slice('conversation:'.length) : '';
      const info = __ddInspectActiveChat(cid);
      if (info.uniqueIDs.length > 0) {
        if (!cid) return { ok: false, reason: 'unexpected-id-for-non-cid', info };
        const allMatch = info.uniqueIDs.every(x => x === cid);
        return { ok: allMatch, reason: allMatch ? 'id-match' : 'id-mismatch', info };
      }
      if (!allowTitleFallback) {
        return { ok: false, reason: 'no-id-source', info };
      }
      const wantTitle = __ddNormTitle(expectedName);
      const gotTitle = __ddNormTitle(info.headerTitle);
      if (wantTitle && gotTitle) {
        const match = gotTitle === wantTitle;
        return { ok: match, reason: match ? 'title-match' : 'title-mismatch', info };
      }
      if (wantTitle && !gotTitle) {
        return { ok: false, reason: 'no-header-title', info };
      }
      return { ok: false, reason: 'unverified', info };
    };
    """#

    static let sendImageJS = #"""
    const sleep=ms=>new Promise(r=>setTimeout(r,ms));
    if(window.__ddNativeChatID!==id || !__ddVerifyActiveChat(id, window.__ddNativeChatTitle || '', true).ok) return 'conversationChanged';
    const row=document.querySelector('[class*="messageMsgInputinputRow"]');
    const input=row?.querySelector('[class*="messageMsgInputinputAction"] input.semi-upload-hidden-input');
    if(!input) return 'uploadUnavailable';
    const modalBox=()=>document.querySelector('.semi-modal [class*="MsgInputSendFileModalbox"]');
    document.querySelectorAll('.semi-modal [class*="MsgInputSendFileModalbtnCancle"]').forEach(b=>b.click());
    for(let i=0;i<20 && modalBox();i++) await sleep(50);
    const bin=atob(b64), bytes=new Uint8Array(bin.length);
    for(let i=0;i<bin.length;i++) bytes[i]=bin.charCodeAt(i);
    const transfer=new DataTransfer();
    transfer.items.add(new File([bytes],name,{type:mime}));
    input.files=transfer.files;
    input.dispatchEvent(new Event('change',{bubbles:true}));
    let sure=null;
    for(let i=0;i<80 && !sure;i++) {
      sure=document.querySelector('.semi-modal [class*="MsgInputSendFileModalbtnSure"]');
      if(!sure) await sleep(50);
    }
    if(!sure) return 'modalUnavailable';
    if(window.__ddNativeChatID!==id || !__ddVerifyActiveChat(id, window.__ddNativeChatTitle || '', true).ok) {
      document.querySelector('.semi-modal [class*="MsgInputSendFileModalbtnCancle"]')?.click();
      return 'conversationChanged';
    }
    sure.click();
    for(let i=0;i<100;i++) {
      if(!sure.isConnected || !modalBox()) return 'sent';
      await sleep(50);
    }
    return 'sendUnconfirmed';
    """#

    private static func evaluate(_ web: WKWebView, id: String, script: String, values: [String: Any]) async throws -> Snapshot {
        let raw = try await web.callAsyncJavaScript(DYChatWebBridge.helpersJS + activeConversationJS + helpersJS + script,
            arguments: values.merging(["id": id]) { _, new in new }, contentWorld: .page)
        if let code = raw as? String, let failure = EditFailure(rawValue: code) { throw failure }
        guard let raw = raw as? String, let data = raw.data(using: .utf8),
              let result = try? JSONDecoder().decode(Snapshot.self, from: data), result.id == id else {
            throw DYChatWebBridge.BridgeError.unavailable
        }
        return result
    }

    static let helpersJS = #"""
    const failure=code=>typeof isDraftWrite!=='undefined'?code:(typeof action!=='undefined'&&action==='send'?'sendUnavailable':null);
    const activeMatch=()=>window.__ddNativeChatID === id && __ddVerifyActiveChat(id, window.__ddNativeChatTitle || '', true).ok;
    if (!activeMatch()) return failure('conversationChanged');
    const row = document.querySelector('[class*="messageMsgInputinputRow"]');
    const element = row?.querySelector('[contenteditable]');
    let fiber = element?.[Object.keys(element).find(k=>k.startsWith('__reactFiber'))], editor;
    for (let i=0;fiber && i<8;i++,fiber=fiber.return) {
      if (fiber.memoizedProps?.editor) {editor=fiber.memoizedProps.editor;break;}
    }
    if (!editor || typeof editor.getContentState !== 'function' || typeof editor.getText !== 'function') return failure('editorUnavailable');
    const state=editor.getContentState(), zone=state.getZoneState('0');
    if (!zone || typeof state.replaceText !== 'function' || typeof zone.offsetToPoint !== 'function') return failure('editorUnavailable');
    const rawText=()=>editor.getText().replace(/\n$/, '');
    const actions=()=>row.querySelector('[class*="messageMsgInputinputAction"]');
    const sendButton=()=>actions()?.querySelector('.e2e-send-msg-btn');
    const snapshot=()=>{
      if(!activeMatch() || !element.isConnected) return null;
      const latestZone=editor.getContentState().getZoneState('0');
      if(!latestZone) return null;
      const map=textMap(latestZone),point=modelPoint(latestZone,map,0);
      if(map.display.replace(/\n$/,'')!==rawText() || !Number.isInteger(point.line) || !Number.isInteger(point.offset)
        || typeof editor.modulesContainer.get('Range')!=='function') return null;
      document.documentElement.dataset.ddNativeComposer='true';
      if(typeof height !== 'undefined') document.documentElement.style.setProperty('--dd-native-composer-height',height+'px');
      if(typeof bottom !== 'undefined') document.documentElement.style.setProperty('--dd-native-composer-bottom',bottom+'px');
      element.setAttribute('inputmode','none');
      row.setAttribute('aria-hidden','true');
      if(!element.__ddNativeFocusGuard) {
        element.addEventListener('focus',()=>{if(document.documentElement.dataset.ddNativeComposer)element.blur();});
        element.__ddNativeFocusGuard=true;
      }
      const send=sendButton();
      return JSON.stringify({id,text:rawText(),canSend:!!send && !send.disabled && send.getAttribute('aria-disabled')!=='true'
        && Number(getComputedStyle(send).opacity)>0.5});
    };
    // Map the displayed text to model offsets. An emoji/mention may occupy one
    // model token but several displayed characters; retain untouched attributes.
    const textMap=(zone)=>{
      let display='',offset=0;const segments=[];
      for(let line=0;line<zone.length();line++) {
        const item=zone.getLine(line),ops=item.getOps();
        for(let i=0;i<ops.length;i++) {
          const op=ops[i];
          const size=typeof op.insert==='string'?op.insert.length:1;
          if(i===0 && item.hasLineMarker()) {offset+=size;continue;}
          const token={text:op.insert,attributes:{...op.attributes}};
          editor.pluginManager?.call('editorCollectText',token);
          const shown=typeof token.text==='string'?token.text:'';
          segments.push({start:display.length,end:display.length+shown.length,offset,size,atomic:shown!==op.insert});
          display+=shown;offset+=size;
        }
      }
      const point=(index,end=false)=>{
        for(const part of segments) if(index>=part.start && (index<part.end || end && index===part.end)) {
          return part.offset+(part.atomic?(end?part.size:0):Math.min(part.size,index-part.start));
        }
        return Math.max(0,offset-1);
      };
      return {display,segments,point};
    };
    const modelPoint=(zone,map,index,end=false)=>({...zone.offsetToPoint(map.point(index,end)),zoneId:'0'});
    const select=(start,length)=>{
      const map=textMap(zone),Range=editor.modulesContainer.get('Range');
      const range=new Range({editor,start:modelPoint(zone,map,start),end:modelPoint(zone,map,start+length,length>0)});
      editor.selection.setSelection(range,false);
    };
    """#

    static let editJS = #"""
    const current=rawText();
    if(current!==text && current!==previous) return 'draftChanged';
    if(current!==text) {
      let prefix=0,suffix=0;
      while(prefix<current.length && prefix<text.length && current[prefix]===text[prefix]) prefix++;
      while(suffix<current.length-prefix && suffix<text.length-prefix
        && current[current.length-1-suffix]===text[text.length-1-suffix]) suffix++;
      const map=textMap(zone);
      if(map.display.replace(/\n$/,'')!==current) return 'mappingUnavailable';
      let end=current.length-suffix;
      for(const part of map.segments) {
        if(part.atomic && prefix>part.start && prefix<part.end) prefix=part.start;
        if(part.atomic && end>part.start && end<part.end) {suffix=current.length-part.end;end=part.end;}
      }
      const Range=editor.modulesContainer.get('Range');
      const range=new Range({editor,start:modelPoint(zone,map,prefix),end:modelPoint(zone,map,end,end>prefix)});
      try {
        editor.setPreventUpdateDomSelection?.(true);
        try {state.replaceText(range,text.slice(prefix,text.length-suffix));}
        finally {editor.setPreventUpdateDomSelection?.(false);}
      } catch {return 'writeRejected';}
    }
    // The webpage may commit a new editor state on its next update.
    for(let attempt=0;attempt<=8;attempt++) {
      if(!activeMatch() || !element.isConnected) return 'conversationChanged';
      if(rawText()===text) {
        const updated=snapshot();
        if(updated) return updated;
      }
      if(attempt<8) await sleep(25);
    }
    return 'writeNotConfirmed';
    """#

    static let actionJS = #"""
    if(rawText()!==expected) return action==='send'?'sendUnavailable':null;
    let target;
    if(action==='attachment') target=actions()?.querySelector('.semi-upload-add');
    if(action==='emoji') target=actions()?.querySelector('[class*="messageMsgInputiconAction"]');
    if(action==='send') {
      for(let attempt=0;attempt<=8;attempt++) {
        if(!activeMatch() || !element.isConnected || rawText()!==expected) return 'sendUnavailable';
        target=sendButton();
        if(target && !target.disabled && target.getAttribute('aria-disabled')!=='true' && Number(getComputedStyle(target).opacity)>0.5) {
          if(!activeMatch()) return 'sendUnavailable';
          invoke(target);
          for(let confirmation=0;confirmation<=20;confirmation++) {
            if(!activeMatch() || !element.isConnected) return 'sendUnconfirmed';
            if(rawText()==='') {
              const updated=snapshot();
              if(updated) return updated;
            }
            if(confirmation<20) await sleep(25);
          }
          return 'sendUnconfirmed';
        }
        if(attempt<8) await sleep(25);
      }
      return 'sendUnavailable';
    }
    if(!target) return null;
    if(action==='emoji') {
      const caret=Math.max(0,Math.min(start,expected.length));
      select(caret,Math.max(0,Math.min(length,expected.length-caret)));
    }
    invoke(target);
    return snapshot();
    """#
}
