import Foundation

/// 详情页「文件大小」的展示格式。纯函数，方便单测。
/// 规则：B/KB/MB/GB；1024 进制；KB 及以上保留一位小数，B 取整；
/// nil 或 0 → 「—」（空文件不显示 0 B，避免看着像正常读数）。
enum BookFileSizeFormatter {
    static func string(bytes: Int?) -> String {
        guard let bytes, bytes > 0 else { return "—" }

        let value = Double(bytes)
        if value < 1024 {
            return "\(bytes) B"
        }
        let kilobytes = value / 1024
        if kilobytes < 1024 {
            return decimal(kilobytes, unit: "KB")
        }
        let megabytes = kilobytes / 1024
        if megabytes < 1024 {
            return decimal(megabytes, unit: "MB")
        }
        return decimal(megabytes / 1024, unit: "GB")
    }

    /// 固定用 POSIX locale：小数点始终是「.」，不受用户区域设置影响，
    /// 也保证单测与界面文案稳定。
    private static func decimal(_ value: Double, unit: String) -> String {
        String(format: "%.1f %@", locale: Locale(identifier: "en_US_POSIX"), value, unit)
    }
}
