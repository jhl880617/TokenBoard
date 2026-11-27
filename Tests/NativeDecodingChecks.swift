import Foundation

@main
struct NativeDecodingChecks {
    static func main() throws {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(DashboardSnapshot.self, from: data)
        precondition(!snapshot.isDemo && snapshot.usage.count == 3)
        for summary in snapshot.usage {
            precondition(summary.tokenCount == summary.bucketTotals.reduce(0, +))
            precondition(summary.models.allSatisfy { $0.inputTokens != nil && $0.outputTokens != nil })
        }
        if let window = snapshot.accounts.flatMap(\.windows).first(where: { $0.resetAt != nil }) {
            precondition(!window.resetText(at: .now).isEmpty)
        }
        print("真实快照的 Swift 解码、趋势与总量一致性通过。")
    }
}
