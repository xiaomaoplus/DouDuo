import Foundation

/// The official IM badge supplies both the image and its text, including inactive streaks.
struct DYConversationStreak: Codable, Equatable {
    let text: String
    let icon: String?
    var statusLabel: String? = nil

    /// 排除明确熄灭/恢复/灰火字样；只要带有火花天数文字或火花图标即视为有火花。
    var explicitlyActive: Bool {
        let value = text + " " + (statusLabel ?? "")
        if ["已熄灭", "已断", "失效", "恢复", "重燃", "未点亮", "未激活"].contains(where: { value.contains($0) }) { return false }
        if value.contains("熄灭") && !value.contains("火花即将熄灭") { return false }
        if let iconLower = icon?.lowercased(),
           ["gray", "grey", "inactive", "extinguish", "disabled"].contains(where: { iconLower.contains($0) }) {
            return false
        }
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasIcon = !(icon?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasText || hasIcon
    }
}
