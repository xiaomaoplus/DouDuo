import Foundation

/// The official IM badge supplies both the image and its text, including inactive streaks.
struct DYConversationStreak: Codable, Equatable {
    let text: String
    let icon: String?
    // 数字也可能是已熄灭的天数，只有明确的状态说明才参与批选。
    var statusLabel: String? = nil
    var explicitlyActive: Bool {
        let value = text + " " + (statusLabel ?? "")
        if ["已熄灭", "已断", "失效", "恢复", "重燃", "未点亮", "未激活"].contains(where: { value.contains($0) }) { return false }
        if value.contains("熄灭") && !value.contains("火花即将熄灭") { return false }
        return ["火花已点亮", "火花已激活", "火花进行中", "火花即将熄灭", "火花有效"].contains { value.contains($0) }
    }
}
