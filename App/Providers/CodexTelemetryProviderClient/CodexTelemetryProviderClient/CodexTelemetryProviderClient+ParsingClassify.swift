import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.


// MARK: - CodexTelemetryProviderClient (extension)

extension CodexTelemetryProviderClient {
    func extractEventName(from json: Any?, target: String, body: String) -> String {
        if let json,
           let eventName = firstString(in: json, keys: ["event", "name", "type", "kind", "metric"]) {
            return eventName
        }

        if !target.isEmpty {
            return target
        }

        if let delimiterIndex = body.firstIndex(of: ":") {
            let prefix = body[body.startIndex..<delimiterIndex]
            return prefix.trimmingCharacters(in: .whitespaces)
        }

        return "codex.log"
    }
    func classifyPrompt(target: String, body: String) -> Bool {
        classifyPrompt(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyResponse(target: String, body: String) -> Bool {
        classifyResponse(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyToolEvent(target: String, body: String) -> Bool {
        classifyToolEvent(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyApprovalEvent(target: String, body: String) -> Bool {
        classifyApprovalEvent(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyPrompt(lowercasedText text: String) -> Bool {
        text.contains("submission_dispatch")
            || text.contains("user_input")
            || text.contains("prompt")
            || text.contains("run_sampling_request")
    }
    func classifyResponse(lowercasedText text: String) -> Bool {
        text.contains("response.completed")
            || text.contains("response.created")
            || text.contains("response.in_progress")
            || text.contains("responses_websocket")
    }
    func classifyToolEvent(lowercasedText text: String) -> Bool {
        text.contains("tool")
            || text.contains("exec_command")
            || text.contains("list_tools")
            || text.contains("function")
    }
    func classifyApprovalEvent(lowercasedText text: String) -> Bool {
        text.contains("approval")
            || text.contains("exec_policy")
            || text.contains("policy")
            || text.contains("permission")
    }
    func stringValue(forColumn index: Int32, statement: OpaquePointer?) -> String? {
        guard let statement, let textPointer = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: textPointer)
    }
}
