import Foundation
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

    static func check(_ params: CallTool.Parameters, context: Server.HandlerContext, defaultPackage: String?) -> CallTool.Result? {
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
        var fields = params.arguments ?? [:]
        if fields["packageName"] == nil, fields["developerId"] == nil, let defaultPackage {
            fields["packageName"] = .string(defaultPackage)
        }
        let details = ["packageName", "developerId", "action", "track", "status", "productId", "versionCode", "userFraction"].compactMap {
            key -> String? in
            guard let value = fields[key], let data = try? JSONEncoder().encode(value), data.count <= 180 else { return nil }
            return "\(key) = \(String(decoding: data, as: UTF8.self))"
        }
        let message = (["Approve \(params.name)? Review the full tool arguments in your client before approving."] + details).joined(
            separator: "\n")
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
}
