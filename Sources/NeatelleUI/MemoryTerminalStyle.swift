import SwiftUI

enum MemoryTerminalStyle {
    static let font = Font.system(size: 12.5, weight: .regular, design: .monospaced)
    static let fontBold = Font.system(size: 12.5, weight: .semibold, design: .monospaced)
    static let ink = Color(red: 0.90, green: 0.91, blue: 0.88)
    static let dim = Color(red: 0.52, green: 0.54, blue: 0.50)
    static let prompt = Color(red: 0.55, green: 0.86, blue: 0.58)
    static let warn = Color(red: 0.95, green: 0.74, blue: 0.32)
    static let alert = Color(red: 0.95, green: 0.42, blue: 0.38)
    static let background = Color(red: 0.07, green: 0.07, blue: 0.07)
    static let rule = Color(red: 0.22, green: 0.22, blue: 0.22)

    static func cpuColor(_ tone: Int32) -> Color {
        if tone >= 2 { return alert }
        if tone == 1 { return warn }
        return ink
    }
}
