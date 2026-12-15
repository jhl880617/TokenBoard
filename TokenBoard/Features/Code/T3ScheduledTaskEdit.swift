import Foundation

enum T3ScheduledTaskEdit {
    /// Normalize T3's 9:00 spelling to the 09:00 used by the existing editor.
    static func schedule(_ raw: CodeJSONValue) -> CodeJSONValue? {
        switch raw.t3String("type") {
        case "fixed_time":
            guard let time = raw.t3String("timeOfDay") else { return nil }
            let parts = time.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, (1...2).contains(parts[0].utf8.count), parts[1].utf8.count == 2,
                  time.utf8.allSatisfy({ (48...57).contains($0) || $0 == 58 }),
                  let hour = Int(parts[0]), let minute = Int(parts[1]),
                  (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            var result: [String: CodeJSONValue] = [
                "type": .string("fixed_time"),
                "timeOfDay": .string(String(format: "%02d:%02d", hour, minute))
            ]
            if let weekdays = raw.objectValue?["weekdays"] {
                guard let values = weekdays.arrayValue,
                      values.allSatisfy({ $0.intValue.map { (0...6).contains($0) } == true }) else { return nil }
                let days = Set(values.compactMap(\.intValue)).sorted()
                if !days.isEmpty { result["weekdays"] = .array(days.map(CodeJSONValue.int)) }
            }
            return .object(result)
        case "interval":
            guard let ms = raw.t3Int("everyMs"), ms >= 60_000 else { return nil }
            return .object(["type": .string("interval"), "everyMs": .int(ms)])
        case "once":
            guard let instant = raw.t3String("runAt"), !instant.isEmpty else { return nil }
            // The service owns validation, offset conversion and future times.
            return .object(["type": .string("once"), "runAt": .string(instant)])
        default:
            return nil     // This editor must not convert or alter webhook tasks.
        }
    }

    static func unchangedFields(original: CodeScheduledTask, latest: CodeJSONValue) -> Bool {
        guard latest.t3String("id") == original.id,
              latest.t3String("title") == original.title, latest.t3String("prompt") == original.prompt,
              latest.t3String("projectId") == original.definition?.t3String("projectId"),
              let old = original.definition?.field("schedule").flatMap(schedule),
              let new = latest.field("schedule").flatMap(schedule) else { return false }
        return old == new
    }

    static func editPayload(
        original: CodeScheduledTask, latest: CodeJSONValue, title: String, prompt: String,
        projectID: String, requested: CodeJSONValue, commandID: String
    ) -> CodeJSONValue? {
        guard unchangedFields(original: original, latest: latest),
              latest.t3String("projectId") == projectID, let schedule = schedule(requested),
              let enabled = latest.field("enabled")?.boolValue,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var fields: [String: CodeJSONValue] = [
            "id": .string(original.id), "requireExisting": .bool(true),
            "commandId": .string(commandID), "title": .string(title), "prompt": .string(prompt),
            "schedule": schedule, "enabled": .bool(enabled), "projectId": .string(projectID),
        ]
        if let source = latest.field("creationSource") { fields["creationSource"] = source }
        for field in ["workspaceStrategy", "modelSelection", "runtimeMode", "interactionMode"] {
            guard let value = latest.field(field) else { return nil }
            fields[field] = value
        }
        // The service keeps the latest bindings and advanced settings when absent.
        return .object(fields)  // no threadId, unbindThread, threadMode, sendMode or gateScript
    }
}
