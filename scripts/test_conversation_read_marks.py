#!/usr/bin/env python3
"""Compile the real DYConversationReadMarks: a read conversation stays read until a newer message arrives."""
from pathlib import Path
import os, subprocess
root = Path(__file__).resolve().parents[1]
s = (root/'DouDuo/DouyinMessages.swift').read_text()
a = s.index('struct DYConversationReadMarks {'); b = s.index('\nstruct DYConversationRow:', a)
code = 'import Foundation\n' + s[a:b] + r'''
var m = DYConversationReadMarks()
precondition(!m.covers("c1", lastMessageID: "100"))
m.mark("c1", lastMessageID: "100")
precondition(m.covers("c1", lastMessageID: "100"))
precondition(m.covers("c1", lastMessageID: "99"))
precondition(!m.covers("c1", lastMessageID: "101"))
precondition(!m.covers("c2", lastMessageID: "100"))
m.mark("c1", lastMessageID: "90")
precondition(!m.covers("c1", lastMessageID: "101") && m.covers("c1", lastMessageID: "100"))
m.mark("c1", lastMessageID: "101")
precondition(m.covers("c1", lastMessageID: "101"))
m.mark("c3", lastMessageID: nil)
precondition(m.covers("c3", lastMessageID: nil) && !m.covers("c3", lastMessageID: "5"))
print("PASS conversation read marks: cover older/equal, newer message reopens unread, per-conversation, no rollback")
'''
code += '''
struct DYNotice {
    let id: String
    let type: Int
    let time: Double
    let hasRead: Bool
}
final class TestCache {
    struct Snapshot {
        var mutedAt: [Int: Double]? = [700:100, 2:100]
        var noticeReadBaseline: [Int:Int]?
    }
    var snapshot = Snapshot()
    var noticeBaseline = [700:10, 2:10]
    var lastServerNoticeCounts = [Int:Int]()
    func saveReadState() {}
    func save() {}
''' + s[s.index('    private func reconcileUnread'):s.index('    func store(_ page: DYCachedNoticePage')] + s[s.index('    private var justRead:'):s.index('    /// 上一次成功拉到的通知未读数')] + '''
    func run() {
        precondition(applyReadMask([700:12])[700] == 2)
        let raw = [700:8, 2:8]
        precondition(applyReadMask(raw)[700] == 0)
        let rows = ["a","b","c","a"].map { DYNotice(id:$0,type:31,time:101,hasRead:false) }
        reconcileUnread(rows + [DYNotice(id:"old",type:31,time:99,hasRead:false),
                                DYNotice(id:"seen",type:31,time:110,hasRead:true)], raw)
        precondition(applyReadMask(raw) == [700:3, 2:3])
        reconcileUnread(rows, raw)
        precondition(applyReadMask(raw)[700] == 3)
        precondition(applyReadMask([700:9])[700] == 4)
        precondition(applyReadMask([700:0])[700] == 0)
        precondition(applyReadMask([700:1])[700] == 1)
        print("PASS cross-device notice counts, duplicates, cutoff, repeat refresh, zero reset")
    }
}
TestCache().run()
'''
subprocess.run(['swift', '-'], input=code, text=True, check=True)
