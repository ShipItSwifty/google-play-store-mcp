import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// `play_api_get`: one raw `GET` against either Google API, for reads no typed tool covers.
extension PlayTools {

    /// The most bytes of a response body `play_api_get` hands back to the model.
    static let maxRawResponseBytes = 100_000

    /// The placeholder `play_api_get` replaces with a throwaway edit's id.
    static let editPlaceholder = "{editId}"

    /// The placeholder `play_api_get` replaces with the call's package name.
    static let packagePlaceholder = "{packageName}"

    static let apiNames = GooglePlayClient.API.allCases.map(\.rawValue)

    static let rawSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_api_get",
            description: """
                Escape hatch: one authenticated GET against the Google Play Developer API \
                (api=publisher, the default; paths start with /androidpublisher/v3/) or the Play \
                Developer Reporting API (api=reporting; paths start with /v1beta1/), returning \
                Google's JSON verbatim. Use it only when no typed play_ tool covers the read. \
                Examples: /androidpublisher/v3/applications/{packageName}/edits/{editId}/listings, \
                /androidpublisher/v3/applications/{packageName}/inappproducts?maxResults=10, \
                /v1beta1/apps/{packageName}:fetchReleaseFilterOptions (api=reporting). \
                {packageName} is replaced with the packageName argument. A path containing {editId} \
                runs inside a throwaway edit that is created, substituted, and always deleted, never \
                committed. Only GET; no absolute URLs, no '..', no media downloads (alt=media, \
                :download). Responses over \(maxRawResponseBytes) bytes are cut with a notice; page \
                with the API's own pageToken/maxResults. Some reads (orders, purchases, voided \
                purchases) return customer purchase data: fetch them only when the user asks.
                """,
            arguments: [
                packageArgument,
                .string(
                    "path",
                    "API path including the version prefix, optionally with a query string, e.g. "
                        + "/androidpublisher/v3/applications/{packageName}/edits/{editId}/details.",
                    required: true),
                .string("api", "Which API to call. Defaults to publisher.", allowedValues: apiNames),
            ],
            title: "Raw API GET"
        ) { arguments, client in
            let api =
                try arguments.choice("api", from: apiNames).flatMap(GooglePlayClient.API.init(rawValue:))
                ?? .publisher
            let raw = try arguments.require("path")
            let needsPackage = raw.contains(packagePlaceholder)
            let request = try RawGetRequest(path: raw, api: api, packageName: needsPackage ? arguments.packageName() : nil)
            let play = try client()
            let data: Data
            if let editPackage = request.editPackageName {
                data = try await play.withReadOnlyEdit(packageName: editPackage) { editId in
                    try await play.getRaw(request.relativePath(editId: editId), api: api)
                }
            } else {
                data = try await play.getRaw(request.relativePath(editId: nil), api: api)
            }
            return .init(content: [.plainText(try cappedBody(data))], isError: false)
        }
    ]

    /// The body as text, cut at ``maxRawResponseBytes`` with a notice saying how much was left out.
    static func cappedBody(_ data: Data) throws -> String {
        guard String(data: data, encoding: .utf8) != nil else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "play_api_get: the response is not text (\(data.count) bytes); binary downloads are not supported.")
        }
        guard data.count > maxRawResponseBytes else { return String(decoding: data, as: UTF8.self) }
        return String(decoding: data.prefix(maxRawResponseBytes), as: UTF8.self)
            + """


            [truncated: the response was \(data.count) bytes and only the first \(maxRawResponseBytes) are \
            shown. Ask for less: a smaller maxResults or pageSize, a filter, or a narrower resource.]
            """
    }
}

/// A `play_api_get` path, checked against the guardrails and split into what the client needs.
struct RawGetRequest: Equatable {
    /// The path after the API's version prefix, still holding any `{editId}` placeholder.
    let path: String
    /// The percent-encoded query string, without `?`, or empty.
    let query: String
    /// The package whose edit the path names, when the path uses `{editId}`.
    let editPackageName: String?

    init(path raw: String, api: GooglePlayClient.API, packageName: String?) throws {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw Self.refusal("path must not be empty.") }

        let lowered = value.lowercased()
        if lowered.contains("://") || value.hasPrefix("//") || lowered.hasPrefix("http:") || lowered.hasPrefix("https:") {
            throw Self.refusal(
                "absolute URLs are not accepted. Pass only the path, e.g. \(api.versionPrefix)/…; the host is fixed.")
        }
        guard value.hasPrefix("/") else {
            throw Self.refusal("path must start with \(api.versionPrefix)/.")
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "#\\"))
        guard value.unicodeScalars.allSatisfy({ !forbidden.contains($0) }) else {
            throw Self.refusal("path must not contain whitespace, control characters, '#', or '\\'.")
        }

        if let packageName {
            guard ToolArguments.isValidPackageName(packageName) else {
                throw Self.refusal("packageName '\(packageName)' is not a valid Android package name.")
            }
            value = value.replacingOccurrences(of: PlayTools.packagePlaceholder, with: packageName)
        }

        let parts = value.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let pathPart = String(parts[0])
        let queryPart = parts.count > 1 ? String(parts[1]) : ""

        guard let decoded = pathPart.removingPercentEncoding else {
            throw Self.refusal("path has malformed percent-encoding.")
        }
        let segments = decoded.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.contains(".."), !segments.contains(".") else {
            throw Self.refusal("'.' and '..' segments are not allowed.")
        }

        guard pathPart.hasPrefix(api.versionPrefix + "/") else {
            let other = GooglePlayClient.API.allCases.first { $0 != api && pathPart.hasPrefix($0.versionPrefix + "/") }
            let hint = other.map { " That is a \($0.rawValue) path; pass api=\($0.rawValue)." } ?? ""
            throw Self.refusal("\(api.rawValue) paths must start with \(api.versionPrefix)/.\(hint)")
        }

        if segments.last?.hasSuffix(":download") == true {
            throw Self.refusal("media downloads (':download') are not supported; this tool returns JSON only.")
        }
        for pair in queryPart.split(separator: "&") {
            let field = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = String(field[0]).removingPercentEncoding?.lowercased() ?? String(field[0]).lowercased()
            // Google accepts system parameters with a `$` prefix too, so `$alt=media` is the same request.
            let name = rawName.hasPrefix("$") ? String(rawName.dropFirst()) : rawName
            let fieldValue = field.count > 1 ? (String(field[1]).removingPercentEncoding ?? String(field[1])) : ""
            if name == "alt", fieldValue.lowercased() != "json" {
                throw Self.refusal("alt=\(fieldValue) is not supported; this tool returns JSON only.")
            }
        }

        let editIndices = segments.indices.filter { segments[$0] == PlayTools.editPlaceholder }
        var remaining = decoded
        if !editIndices.isEmpty {
            guard api == .publisher else {
                throw Self.refusal("{editId} only applies to publisher paths.")
            }
            guard editIndices.count == 1, let index = editIndices.first, index >= 6,
                segments[3] == "applications", segments[5] == "edits", index == 6
            else {
                throw Self.refusal(
                    "{editId} must appear as \(api.versionPrefix)/applications/<package>/edits/{editId}/….")
            }
            guard ToolArguments.isValidPackageName(segments[4]) else {
                throw Self.refusal("'\(segments[4])' is not a valid Android package name.")
            }
            editPackageName = segments[4]
            remaining = remaining.replacingOccurrences(of: PlayTools.editPlaceholder, with: "")
        } else {
            editPackageName = nil
        }
        if remaining.contains("{") || remaining.contains("}") || queryPart.contains("{") || queryPart.contains("}") {
            throw Self.refusal(
                "path has an unfilled placeholder. Only {packageName} and {editId} are substituted; fill in the rest.")
        }

        let pathAllowed = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: "%{}"))
        let queryAllowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%"))
        let encodedPath = pathPart.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? pathPart
        path = String(encodedPath.dropFirst(api.versionPrefix.count))
        query = queryPart.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? queryPart
    }

    /// The path and query to request, with `{editId}` replaced when an edit is open.
    func relativePath(editId: String?) -> String {
        var result = path
        if let editId {
            let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
            let encoded = editId.addingPercentEncoding(withAllowedCharacters: allowed) ?? editId
            result = result.replacingOccurrences(of: PlayTools.editPlaceholder, with: encoded)
        }
        return query.isEmpty ? result : "\(result)?\(query)"
    }

    private static func refusal(_ reason: String) -> GoogleAPIError {
        .invalidConfiguration(reason: "play_api_get: \(reason)")
    }
}
