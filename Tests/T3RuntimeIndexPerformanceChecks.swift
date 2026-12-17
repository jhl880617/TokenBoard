import Foundation

@main
struct T3RuntimeIndexPerformanceChecks {
    static func main() {
        for pending in [1, 24] { run(pending: pending, linked: pending) }
        run(pending: 64, linked: 4_200)
    }

    static func run(pending: Int, linked: Int) {
        let rowCount = 8_000
        let updates = 240
        let requests = Set((0..<pending).map { "request-\($0)" })
        var items: [String: CodeJSONValue] = [:]
        items.reserveCapacity(rowCount)
        for index in 0..<rowCount {
            var fields: [String: CodeJSONValue] = [
                "id": .string("item-\(index)"), "type": .string("assistant_message"),
                "text": .string("A completed Code turn"), "ordinal": .int(index)
            ]
            if index >= rowCount - linked {
                fields["requestId"] = .string("request-\(rowCount - index - 1)")
                fields["type"] = .string("approval_request")
            }
            items["item-\(index)"] = .object(fields)
        }

        func seconds(_ value: Duration) -> Double {
            Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
        }
        var before: [Double] = [], after: [Double] = []
        for round in 0..<3 {
            var index = T3RuntimeItemIndex()
            for (id, item) in items { index.replace(id: id, previous: nil, current: item) }
            var fullTime = Duration.zero, indexTime = Duration.zero
            for operation in 0..<updates {
                let key = "item-\(rowCount - pending + operation % pending)"
                let previous = items[key]!
                var fields = previous.objectValue!
                fields["text"] = .string("Current request preview \(operation)")
                let current = CodeJSONValue.object(fields)
                items[key] = current
                func full() -> [String: CodeJSONValue] {
                    let start = ContinuousClock.now
                    var candidates: [String: CodeJSONValue] = [:]
                    for item in items.values {
                        if let request = item.t3String("requestId") { candidates[request] = item }
                    }
                    var result: [String: CodeJSONValue] = [:]
                    for id in requests { result[id] = candidates[id] }
                    fullTime += start.duration(to: .now)
                    return result
                }
                func indexed() -> [String: CodeJSONValue] {
                    let start = ContinuousClock.now
                    index.replace(id: key, previous: previous, current: current)
                    let result = index.items(for: requests, in: items)
                    indexTime += start.duration(to: .now)
                    return result
                }
                let old: [String: CodeJSONValue], new: [String: CodeJSONValue]
                if (round + operation).isMultiple(of: 2) {
                    old = full(); new = indexed()
                } else {
                    new = indexed(); old = full()
                }
                precondition(old == new && new.count == pending)
            }
            before.append(seconds(fullTime) * 1_000)
            after.append(seconds(indexTime) * 1_000)
        }
        let full = before.sorted()[1], cached = after.sorted()[1]
        print(String(format: "runtime items: %d rows, %d linked, %d pending, %d updates; identical; median %.3f → %.3f ms (%.1f×)",
                     rowCount, linked, pending, updates, full, cached, full / cached))
    }
}
