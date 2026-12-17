import Foundation

/// Same-batch projection-only timing. String construction and the correctness
/// oracle stay out of both timed sections. Neither path skips any replacements.
@main
struct T3LegacyTextPerformanceChecks {
    static func main() {
        print("T3 legacy text updates: exact UTF-8 delta extraction; parse/render not included")
        report(base: String(repeating: "plain English code 0123456789\n", count: 3_000), label: "ASCII")
        report(base: String(repeating: "量子用量，关联会话 👩‍💻 / e\u{301}\n", count: 3_000), label: "Unicode")
    }

    private static func report(base: String, label: String) {
        var previous = base
        let frames = (0..<240).map { index in
            let suffix = "新增 \(index) 🧪\n"
            let current = previous + suffix
            let pair = (previous, current, suffix)
            previous = current
            return pair
        }
        let original: (String, String) -> String? = { previous, current in
            guard !previous.isEmpty, current.count > previous.count, current.hasPrefix(previous) else { return nil }
            return String(current.dropFirst(previous.count))
        }
        var old: [Double] = [], new: [Double] = []
        for round in 0..<5 {
            var prior = Duration.zero, next = Duration.zero
            for (index, input) in frames.enumerated() {
                let existing: String?
                let revised: String?
                if (round + index).isMultiple(of: 2) {
                    (existing, prior) = measure {
                        original(input.0, input.1)
                    }.adding(to: prior)
                    (revised, next) = measure {
                        T3ThreadDelta.appendedSuffix(from: input.0, to: input.1)
                    }.adding(to: next)
                } else {
                    (revised, next) = measure {
                        T3ThreadDelta.appendedSuffix(from: input.0, to: input.1)
                    }.adding(to: next)
                    (existing, prior) = measure {
                        original(input.0, input.1)
                    }.adding(to: prior)
                }
                precondition(existing == input.2 && revised == input.2)
            }
            old.append(milliseconds(prior))
            new.append(milliseconds(next))
        }
        let a = old.sorted()[2], b = new.sorted()[2]
        print(String(format: "%@ base %d bytes, %d full updates: %.3f → %.3f ms, %.1f×, identical outputs",
                     label, base.utf8.count, frames.count, a, b, a / b))
    }

    private struct Measurement {
        let output: String?
        let time: Duration
        func adding(to total: Duration) -> (String?, Duration) { (output, total + time) }
    }

    private static func measure(_ body: () -> String?) -> Measurement {
        let start = ContinuousClock.now
        let output = body()
        return Measurement(output: output, time: start.duration(to: .now))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    }
}
