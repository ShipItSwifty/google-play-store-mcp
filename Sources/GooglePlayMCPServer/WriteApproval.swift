import Foundation
import GooglePlayKit
import MCP

actor WriteApproval {
    private var consumed: [String: Date] = [:]

    func consume(_ id: String, expiry: Date) -> Bool {
        let now = Date()
        consumed = consumed.filter { $0.value > now }
        guard consumed[id] == nil, expiry > now else { return false }
        consumed[id] = expiry
        return true
    }

    /// Holds a call to `spec` until a person approves it. Returns `nil` once they have.
    static func check(
        _ params: CallTool.Parameters, spec: ToolSpec, context: Server.HandlerContext, defaultPackage: String?
    ) -> CallTool.Result? {
        guard context.clientCapabilities?.elicitation?.form != nil else {
            return .error("Writes require a client that supports form elicitation.")
        }
        if params.requestState != nil || params.inputResponses != nil {
            guard params.requestState == "approve-write",
                let answer = params.inputResponses?["approval"]?.elicitation,
                answer.action == .accept, answer.content?["approve"] == .bool(true)
            else { return .error("Write was not approved.") }
            return nil
        }
        let message = message(for: spec, arguments: params.arguments ?? [:], defaultPackage: defaultPackage)
        return .inputRequired(
            .requests(
                [
                    "approval": .elicitation(
                        message: message,
                        requestedSchema: .init(
                            properties: ["approve": ["type": "boolean", "title": "Approve this write"]],
                            requiredProperties: ["approve"]))
                ], requestState: "approve-write"))
    }

    // MARK: - The prompt

    /// The most characters of one argument the prompt shows.
    static let shownValueLimit = 1_500

    /// What the person approving reads: every argument of the call, in the tool's own order, and what
    /// leaving out a deciding one means.
    ///
    /// Nothing is left out silently. A long value is cut with a notice, a purchase identifier is
    /// abbreviated, and a value that cannot be shown safely is named.
    static func message(for spec: ToolSpec, arguments: [String: Value], defaultPackage: String?) -> String {
        let given = arguments.filter { !$0.value.isNull }
        var lines = ["Approve \(spec.name)? Review the full tool arguments in your client before approving."]
        for name in spec.arguments.map(\.name) {
            if let value = given[name] {
                lines.append(line(name, value, isPurchase: PlayTools.purchaseWriteSpecs.contains { $0.name == spec.name }))
            } else if name == "packageName", let defaultPackage {
                lines.append("packageName = \(shown(.string(defaultPackage))) (server default)")
            } else if let meaning = omissionMeaning(name, tool: spec.name, given: given) {
                lines.append("\(name) is not set: \(meaning)")
            }
        }
        for name in Set(given.keys).subtracting(spec.arguments.map(\.name)).sorted() {
            lines.append("\(shown(.string(name))) is not an argument of this tool")
        }
        return lines.joined(separator: "\n")
    }

    /// What the tool does when a deciding argument is left out, or `nil` when that needs no saying.
    private static func omissionMeaning(_ name: String, tool: String, given: [String: Value]) -> String? {
        switch (tool, name) {
        case ("play_add_externally_hosted_apk", "status") where given["track"] == nil:
            nil
        case (_, "status"):
            "completed, which releases to every user"
        case ("play_promote_release", "versionCodes"):
            "the newest completed release on fromTrack, or the one in progress when none is completed"
        case ("play_resume_rollout", "userFraction"):
            "the fraction the rollout was halted at"
        default:
            nil
        }
    }

    /// Arguments that identify one customer's purchase, shown only in part.
    private static let purchaseIdentifiers: Set<String> = ["token", "orderId", "externalTransactionId", "refundId"]

    private static func line(_ name: String, _ value: Value, isPurchase: Bool) -> String {
        guard isPurchase else { return "\(name) = \(shown(value))" }
        if purchaseIdentifiers.contains(name) {
            guard let identifier = value.stringValue else { return "\(name) is set but is not text" }
            return "\(name) = \(shown(.string(GooglePlayClient.abbreviatedIdentifier(identifier))))"
        }
        if name == "developerPayload" { return "developerPayload is set and not shown" }
        if name == "body" {
            guard let text = value.stringValue, let body = try? JSONDecoder().decode(Value.self, from: Data(text.utf8)),
                body.objectValue != nil
            else { return "body is set but is not a JSON object, so it is not shown" }
            return "body = \(shown(abbreviatingIdentifiers(in: body)))"
        }
        return "\(name) = \(shown(value))"
    }

    /// `value` with every token and id in it abbreviated, at any depth.
    private static func abbreviatingIdentifiers(in value: Value) -> Value {
        switch value {
        case .array(let items):
            return .array(items.map(abbreviatingIdentifiers))
        case .object(let members):
            return .object(
                Dictionary(
                    uniqueKeysWithValues: members.map { key, member in
                        let name = key.lowercased()
                        guard name.contains("token") || name.hasSuffix("id") else {
                            return (key, abbreviatingIdentifiers(in: member))
                        }
                        return (key, .string(member.stringValue.map(GooglePlayClient.abbreviatedIdentifier) ?? "…"))
                    }))
        default:
            return value
        }
    }

    /// `value` as one line of JSON, cut to ``shownValueLimit``.
    ///
    /// The model wrote the value, so characters that could start a new line or reorder the text around
    /// them are escaped: a value cannot pass itself off as another argument.
    private static func shown(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "(a value that cannot be shown)" }
        let text = String(decoding: data, as: UTF8.self).unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: "\\u{\(String(scalar.value, radix: 16))}"
            default: String(scalar)
            }
        }.joined()
        guard text.count > shownValueLimit else { return text }
        return "\(text.prefix(shownValueLimit))… (cut: \(text.count) characters in all)"
    }
}
