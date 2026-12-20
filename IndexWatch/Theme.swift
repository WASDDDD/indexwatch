import SwiftUI

enum Theme {
    static let bg = Color(red: 0.035, green: 0.045, blue: 0.065)
    static let card = Color(red: 0.085, green: 0.10, blue: 0.13)
    static let card2 = Color(red: 0.12, green: 0.14, blue: 0.18)
    static let cardStroke = Color.white.opacity(0.07)
    static let accent = Color(red: 0.30, green: 0.78, blue: 0.96)
    static let green = Color(red: 0.30, green: 0.85, blue: 0.55)
    static let amber = Color(red: 1.0, green: 0.72, blue: 0.28)
    static let red = Color(red: 1.0, green: 0.38, blue: 0.38)
    static let purple = Color(red: 0.68, green: 0.55, blue: 1.0)
    static let pink = Color(red: 1.0, green: 0.45, blue: 0.68)
    static let textDim = Color.white.opacity(0.55)
    static let textFaint = Color.white.opacity(0.35)
}

struct Card<Content: View>: View {
    private let content: Content
    init(@ViewBuilder _ content: () -> Content) { self.content = content() }
    var body: some View {
        self.content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline).foregroundStyle(.white)
            if let s = subtitle {
                Text(s).font(.caption).foregroundStyle(Theme.textFaint)
            }
            Spacer()
        }
        .padding(.top, 6)
    }
}

enum Fmt {
    private static let decimalFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        return f
    }()

    static func grouped(_ n: Double, digits: Int = 0) -> String {
        let neg = n < 0
        let v = abs(n)
        decimalFormatter.maximumFractionDigits = digits
        decimalFormatter.minimumFractionDigits = digits
        let s = decimalFormatter.string(from: NSNumber(value: v)) ?? String(format: "%.\(digits)f", v)
        return neg ? "-" + s : s
    }

    static func compact(_ n: Double) -> String {
        let a = abs(n)
        if a >= 100_000_000 { return String(format: "%.2f 亿", n / 100_000_000) }
        if a >= 10_000 { return String(format: "%.1f 万", n / 10_000) }
        if a >= 1_000 { return String(format: "%.1fk", n / 1_000) }
        return String(format: "%.0f", n)
    }

    static func delta(_ n: Double) -> String {
        if abs(n) < 0.05 { return "±0" }
        let sign = n > 0 ? "+" : "-"
        let a = abs(n)
        if a >= 10_000 { return sign + compact(a) }
        if a >= 100 { return String(format: "%@%.0f", sign, a) }
        if a >= 10 { return String(format: "%@%.1f", sign, a) }
        return String(format: "%@%.2f", sign, a)
    }

    static func bytes(_ n: Double) -> String {
        let a = abs(n)
        if a >= 1_073_741_824 { return String(format: "%.2f GB", n / 1_073_741_824) }
        if a >= 1_048_576 { return String(format: "%.1f MB", n / 1_048_576) }
        if a >= 1024 { return String(format: "%.1f KB", n / 1024) }
        return String(format: "%.0f B", n)
    }

    static func duration(_ s: Double) -> String {
        let v = max(0, s)
        if v < 60 { return String(format: "%.0f 秒", v) }
        if v < 3600 {
            let m = floor(v / 60)
            let sec = v.truncatingRemainder(dividingBy: 60)
            return sec < 1 ? String(format: "%.0f 分钟", m) : String(format: "%.0f 分 %.0f 秒", m, sec)
        }
        if v < 86400 {
            return String(format: "%.1f 小时", v / 3600)
        }
        let d = floor(v / 86400)
        let h = (v - d * 86400) / 3600
        return String(format: "%.0f 天 %.0f 小时", d, h)
    }

    static func shortDuration(_ s: Double) -> String {
        let v = max(0, s)
        if v < 60 { return String(format: "%.0f 秒", v) }
        if v < 3600 { return String(format: "%.0f 分", v / 60) }
        if v < 86400 { return String(format: "%.1f 时", v / 3600) }
        return String(format: "%.1f 天", v / 86400)
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    static func clock(_ d: Date) -> String { clockFormatter.string(from: d) }
    static func dateTime(_ d: Date) -> String { dateTimeFormatter.string(from: d) }

    static func rate(_ perSec: Double) -> String {
        if perSec <= 0 { return "0/秒" }
        if perSec >= 1000 { return String(format: "%.1fk/秒", perSec / 1000) }
        if perSec >= 10 { return String(format: "%.0f/秒", perSec) }
        if perSec >= 1 { return String(format: "%.1f/秒", perSec) }
        if perSec * 60 >= 1 { return String(format: "%.1f/分", perSec * 60) }
        return String(format: "%.1f/时", perSec * 3600)
    }

    static func intervalLabel(_ s: Double) -> String {
        s < 1 ? String(format: "%.2f 秒", s) : String(format: "%g 秒", s)
    }

    static func staleLabel(_ hours: Double) -> String {
        String(format: "%g 小时", hours)
    }
}
