import SwiftUI

// 独立编译 Chat 模型检查时省去 iOS 的配色和视图依赖。
enum ClaudeProjectColor: String {
    case sample
    var color: Color { .gray }
    static func fallback(for id: String) -> Self { .sample }
}
