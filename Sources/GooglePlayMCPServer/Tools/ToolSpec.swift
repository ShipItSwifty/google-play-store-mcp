import Foundation
import GoogleAuthKit
import GooglePlayKit
import MCP

/// One argument of a ``ToolSpec``, from which the JSON Schema is generated.
struct ToolArgument: Sendable {
    /// The JSON Schema primitive type this argument accepts.
    enum Kind: String, Sendable {
        case string
        case integer
        case number
        case boolean
        /// An array of strings.
        case stringArray
    }

    let name: String
    let kind: Kind
    let description: String
    let isRequired: Bool
    /// The only values the argument accepts, advertised as the schema's `enum`.
    var allowedValues: [String]? = nil
    /// Inclusive numeric bounds (`minimum` / `maximum`).
    var minimum: Double? = nil
    var maximum: Double? = nil
    /// Exclusive numeric bounds (`exclusiveMinimum` / `exclusiveMaximum`), for ranges like Play's
    /// `0 < userFraction < 1` that inclusive bounds cannot express.
    var exclusiveMinimum: Double? = nil
    var exclusiveMaximum: Double? = nil

    static func string(
        _ name: String,
        _ description: String,
        required: Bool = false,
        allowedValues: [String]? = nil
    ) -> ToolArgument {
        ToolArgument(
            name: name, kind: .string, description: description, isRequired: required, allowedValues: allowedValues)
    }

    static func integer(
        _ name: String,
        _ description: String,
        required: Bool = false,
        minimum: Int? = nil,
        maximum: Int? = nil
    ) -> ToolArgument {
        ToolArgument(
            name: name, kind: .integer, description: description, isRequired: required,
            minimum: minimum.map { Double($0) }, maximum: maximum.map { Double($0) })
    }

    /// - Parameter allowedValues: The only values each item may take, advertised as the items'
    ///   `enum`.
    static func stringArray(
        _ name: String, _ description: String, required: Bool = false, allowedValues: [String]? = nil
    ) -> ToolArgument {
        ToolArgument(
            name: name, kind: .stringArray, description: description, isRequired: required, allowedValues: allowedValues)
    }

    static func number(
        _ name: String,
        _ description: String,
        required: Bool = false,
        exclusiveMinimum: Double? = nil,
        exclusiveMaximum: Double? = nil
    ) -> ToolArgument {
        ToolArgument(
            name: name, kind: .number, description: description, isRequired: required,
            exclusiveMinimum: exclusiveMinimum, exclusiveMaximum: exclusiveMaximum)
    }

    /// This argument's JSON Schema property.
    var schema: Value {
        var property: [String: Value] = ["description": .string(description)]
        if kind == .stringArray {
            property["type"] = .string("array")
            var items: [String: Value] = ["type": .string("string")]
            if let allowedValues {
                items["enum"] = .array(allowedValues.map { Value.string($0) })
            }
            property["items"] = .object(items)
        } else {
            property["type"] = .string(kind.rawValue)
            if let allowedValues {
                property["enum"] = .array(allowedValues.map { Value.string($0) })
            }
        }
        let bounds: [(String, Double?)] = [
            ("minimum", minimum), ("maximum", maximum),
            ("exclusiveMinimum", exclusiveMinimum), ("exclusiveMaximum", exclusiveMaximum),
        ]
        for case (let key, let bound?) in bounds {
            // Integer bounds stay integers so the schema reads `"maximum": 100`, not `100.0`.
            property[key] = kind == .integer ? .int(Int(bound)) : .double(bound)
        }
        return .object(property)
    }

    static func boolean(_ name: String, _ description: String) -> ToolArgument {
        ToolArgument(name: name, kind: .boolean, description: description, isRequired: false)
    }
}

/// Typed access to the arguments of one tool call.
struct ToolArguments: Sendable {
    private let values: [String: Value]
    private let defaultPackageName: String?

    init(_ values: [String: Value], defaultPackageName: String? = nil) {
        self.values = values
        self.defaultPackageName = defaultPackageName
    }

    /// The `packageName` argument, or the server's configured default when the call omits it.
    ///
    /// An explicit argument always wins, so an agent can still reach a second app in a session
    /// configured for the first.
    ///
    /// The configured default goes through the same check as an explicit argument; one that fails
    /// it fails the call, naming the variable.
    func packageName() throws -> String {
        if let explicit = try string("packageName") { return try Self.validatedPackageName(explicit) }
        if let defaultPackageName {
            guard Self.isValidPackageName(defaultPackageName) else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: """
                        GOOGLE_PLAY_PACKAGE_NAME is '\(defaultPackageName)', which is not a valid Android package \
                        name. Pass packageName, or fix the variable (something like com.example.app).
                        """
                )
            }
            return defaultPackageName
        }
        throw GoogleAPIError.invalidConfiguration(
            reason: """
                Missing required argument 'packageName'. Pass it, or set GOOGLE_PLAY_PACKAGE_NAME in the \
                server's environment to default it.
                """
        )
    }

    /// Whether `value` has the shape of an Android application ID: at least two segments joined
    /// by single dots, each starting with an ASCII letter and continuing with ASCII letters,
    /// digits, or underscores. `com.example.app` passes; `.`, `..`, `com.`, `.com`, `com..app`,
    /// `1com.example`, and a single segment such as `com` do not.
    static func isValidPackageName(_ value: String) -> Bool {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count >= 2
            && segments.allSatisfy { segment in
                guard let first = segment.unicodeScalars.first, isASCIILetter(first) else { return false }
                return segment.unicodeScalars.allSatisfy { isASCIILetter($0) || ("0"..."9").contains($0) || $0 == "_" }
            }
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    /// `value`, or a failure when it is not a package name.
    ///
    /// Package names are interpolated into request paths, so one carrying `/`, `?`, or `..` would
    /// address a different resource than the tool names.
    static func validatedPackageName(_ value: String) throws -> String {
        guard isValidPackageName(value) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "'\(value)' is not a valid Android package name. Expected something like com.example.app.")
        }
        return value
    }

    /// A required string argument, read as ``string(_:)`` reads it.
    ///
    /// - Throws: ``GoogleAPIError/invalidConfiguration(reason:)`` when absent or empty, so a
    ///   caller that forgot an argument gets a usable message instead of a decode error, and when
    ///   present with a type ``string(_:)`` refuses.
    func require(_ key: String) throws -> String {
        guard let value = try string(key) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument '\(key)'.")
        }
        return value
    }

    /// The names of the arguments the call gave a value: not `null`, and not an empty string,
    /// which ``string(_:)`` reads as absent too.
    var suppliedKeys: Set<String> {
        Set(
            values.compactMap { key, value in
                if value.isNull { return nil }
                if let text = value.stringValue, text.isEmpty { return nil }
                return key
            })
    }

    /// An optional string argument.
    ///
    /// `null` and an empty string read as absent. A whole number reads as its digits, since ids
    /// and version codes are often sent as numbers.
    ///
    /// - Throws: When the argument is present with any other JSON type: a boolean, a fraction, an
    ///   array, or an object. Reading such a value as absent would drop a filter and still answer.
    func string(_ key: String) throws -> String? {
        guard let value = values[key], !value.isNull else { return nil }
        if let text = value.stringValue { return text.isEmpty ? nil : text }
        if let digits = Self.wholeNumberDigits(value) { return digits }
        let hint = value.doubleValue == nil ? "" : " Send it in quotes."
        throw GoogleAPIError.invalidConfiguration(
            reason: "Argument '\(key)' must be a string, got \(Self.received(value)).\(hint)")
    }

    /// An optional integer argument, falling back to `defaultValue`.
    ///
    /// The value is clamped to `1...max`: a host that sends `maxResults: 0` would otherwise get
    /// an empty list back with no explanation, and one that sends `1e300` gets `max`. A fraction
    /// is truncated toward zero first.
    ///
    /// - Throws: When the argument is present but is not a finite number, as ``double(_:)`` does.
    func int(_ key: String, default defaultValue: Int, max maxValue: Int = 100) throws -> Int {
        guard let value = try double(key) else { return defaultValue }
        // Compared as a Double before any conversion: Int(_:) traps on a value outside Int's range.
        if value <= 1 { return 1 }
        if value >= Double(maxValue) { return maxValue }
        return Int(value)
    }

    /// A required floating-point argument.
    func requireDouble(_ key: String) throws -> Double {
        guard let value = try double(key) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Missing required numeric argument '\(key)'.")
        }
        return value
    }

    /// An optional floating-point argument.
    ///
    /// - Throws: When the argument is present but is not a finite number. Reading an unparseable
    ///   value as absent is how a malformed `userFraction` once turned a staged rollout into a full
    ///   release, so a value that was sent must either parse or fail the call. A string such as
    ///   `"nan"` or `"inf"` parses as a `Double` but is no JSON number, and is refused too.
    func double(_ key: String) throws -> Double? {
        guard let value = values[key], !value.isNull else { return nil }
        if let text = value.stringValue, text.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        guard let parsed = number(key), parsed.isFinite else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Argument '\(key)' must be a number, got \(Self.received(value)). Pass a decimal such as 0.25.")
        }
        return parsed
    }

    /// An optional integer argument, read strictly: present but non-integral or non-numeric throws.
    func optionalInt(_ key: String) throws -> Int? {
        guard let value = try double(key) else { return nil }
        guard value.rounded() == value, let integer = Int(exactly: value) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Argument '\(key)' must be a whole number, got \(value).")
        }
        return integer
    }

    /// An optional whole-number argument that must fall in `range`, or `defaultValue` when absent.
    ///
    /// Unlike ``int(_:default:max:)``, an out-of-range value fails the call instead of being
    /// clamped, so the agent learns the bound rather than silently getting a different window.
    func boundedInt(_ key: String, default defaultValue: Int, in range: ClosedRange<Int>) throws -> Int {
        guard let value = try optionalInt(key) else { return defaultValue }
        guard range.contains(value) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Argument '\(key)' must be between \(range.lowerBound) and \(range.upperBound), got \(value).")
        }
        return value
    }

    /// An optional string argument restricted to `allowed`, the same list the schema advertises.
    func choice(_ key: String, from allowed: [String]) throws -> String? {
        guard let value = try string(key) else { return nil }
        guard allowed.contains(value) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Invalid \(key) '\(value)'. Expected one of: \(allowed.joined(separator: ", ")).")
        }
        return value
    }

    /// An optional boolean argument. Hosts that stringify values may send `"true"` / `"false"`.
    func bool(_ key: String) throws -> Bool? {
        guard let value = values[key], !value.isNull else { return nil }
        if let flag = value.boolValue { return flag }
        switch value.stringValue?.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        case "": return nil
        default:
            throw GoogleAPIError.invalidConfiguration(
                reason: "Argument '\(key)' must be true or false, got \(Self.received(value)).")
        }
    }

    /// An optional list of strings. A single string is accepted too, split at commas since some
    /// hosts flatten arrays; whole numbers, alone or as items, read as their digits, so version
    /// codes can be sent either way.
    ///
    /// - Throws: When the argument is present with any other JSON type, or an item is anything
    ///   but a string or a whole number, naming the item's index.
    func stringList(_ key: String) throws -> [String]? {
        guard let value = values[key], !value.isNull else { return nil }
        let items: [String]
        if let array = value.arrayValue {
            items = try array.enumerated().map { index, element in
                if let text = element.stringValue { return text }
                if let digits = Self.wholeNumberDigits(element) { return digits }
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Argument '\(key)' must be an array of strings, got \(Self.received(element)) at index \(index).")
            }
        } else if let text = value.stringValue {
            items = text.split(separator: ",").map(String.init)
        } else if let digits = Self.wholeNumberDigits(value) {
            items = [digits]
        } else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Argument '\(key)' must be an array of strings, got \(Self.received(value)).")
        }
        let cleaned = items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The decimal digits of a JSON number with no fractional part, or `nil` for anything else.
    ///
    /// A `.double` counts only up to 2^53: past that it no longer holds every whole number
    /// exactly, so its digits could name a different id than the one the caller wrote.
    private static func wholeNumberDigits(_ value: Value) -> String? {
        if let int = value.intValue { return String(int) }
        guard let double = value.doubleValue, double.rounded() == double, abs(double) <= 9_007_199_254_740_992,
            let int = Int(exactly: double)
        else { return nil }
        return String(int)
    }

    /// The most characters of a received string an error message repeats.
    private static let maxReceivedLength = 40

    /// What a caller sent, for an error message: its JSON type and, for a scalar, the value, with a
    /// long string cut short.
    ///
    /// An array or object is described by its size only, since it can carry an identifier that
    /// must stay out of errors, such as a purchase token.
    private static func received(_ value: Value) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return "the boolean \(flag)"
        case .int(let int):
            return "the number \(int)"
        case .double(let double):
            return "the number \(double)"
        case .string(let text):
            let shown = text.count > maxReceivedLength ? "\(text.prefix(maxReceivedLength))…" : text
            return "the string \"\(shown)\""
        case .array(let items):
            return items.count == 1 ? "an array of 1 item" : "an array of \(items.count) items"
        case .object(let members):
            return members.count == 1 ? "an object with 1 key" : "an object with \(members.count) keys"
        }
    }

    /// Reads a numeric argument regardless of how the host encoded it.
    ///
    /// `Value.doubleValue` only matches the `.double` case, but JSON `1.0` decodes as `.int` —
    /// so reading a fraction of exactly `1.0` through `doubleValue` alone yields nil and reports
    /// a *missing* argument for one that was supplied. Some hosts also stringify numbers.
    private func number(_ key: String) -> Double? {
        guard let value = values[key] else { return nil }
        if let double = value.doubleValue { return double }
        if let int = value.intValue { return Double(int) }
        if let text = value.stringValue, let parsed = Double(text) { return parsed }
        return nil
    }
}

/// A tool's schema and its implementation, declared together.
///
/// Keeping the two in one value means the catalog the server advertises and the dispatcher that
/// serves it cannot drift apart — there is no separate `switch` to forget a case in, and the JSON
/// Schema is derived from the same argument list the handler reads.
struct ToolSpec: Sendable {
    typealias Handler = @Sendable (ToolArguments, PlayTools.ClientProvider) async throws -> CallTool.Result

    let name: String
    /// The human-readable name hosts show in place of ``name``.
    let title: String
    let description: String
    let arguments: [ToolArgument]
    /// Whether the tool only reads. Advertised to the host as `readOnlyHint`, which is what lets
    /// a client auto-approve a lookup instead of prompting for every call.
    let isReadOnly: Bool
    let handler: Handler

    /// - Parameters:
    ///   - name: The tool name, such as `play_list_apks`.
    ///   - description: What the tool does, for the model.
    ///   - arguments: The arguments, from which the JSON Schema is generated.
    ///   - title: The host-facing name; derived from `name` when `nil`.
    ///   - isReadOnly: Whether the tool only reads. A tool that is not read-only is advertised and
    ///     served only when `GOOGLE_PLAY_ENABLE_WRITES` is on. There is no default, so every tool
    ///     states it: a write tool that left it out would otherwise be advertised without that switch.
    ///   - handler: Serves a call.
    init(
        name: String,
        description: String,
        arguments: [ToolArgument] = [],
        title: String? = nil,
        isReadOnly: Bool,
        handler: @escaping Handler
    ) {
        self.name = name
        self.title = title ?? Self.derivedTitle(from: name)
        self.description = description
        self.arguments = arguments
        self.isReadOnly = isReadOnly
        self.handler = handler
    }

    /// A title built from the tool name: `play_list_apks` reads as "List APKs".
    static func derivedTitle(from name: String) -> String {
        let labels = ["apks": "APKs", "and": "and", "to": "to"]
        let words = name.split(separator: "_").drop { $0 == "play" }
        return words.map { labels[String($0)] ?? $0.capitalized }.joined(separator: " ")
    }

    /// The MCP tool advertised to the host, with its schema generated from ``arguments``.
    private var supportsTasks: Bool {
        switch name {
        case "play_upload_and_release", "play_upload_images", "play_download_apk",
            "play_upload_internal_sharing_artifact", "play_upload_deobfuscation_file",
            "play_release_overview", "play_vitals_overview":
            true
        default: false
        }
    }

    var tool: Tool {
        var properties: [String: Value] = [:]
        for argument in arguments {
            properties[argument.name] = argument.schema
        }

        var schema: [String: Value] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        let required = arguments.filter(\.isRequired).map { Value.string($0.name) }
        if !required.isEmpty {
            schema["required"] = .array(required)
        }

        var tool = Tool(
            name: name,
            description: description,
            inputSchema: .object(schema),
            title: title,
            annotations: .init(
                title: title,
                readOnlyHint: isReadOnly,
                destructiveHint: !isReadOnly,
                idempotentHint: isReadOnly,
                // Every tool talks to Google's servers, whose state this server does not own.
                openWorldHint: true
            ),
            outputSchema: ToolOutputSchema.output(for: name), execution: supportsTasks ? .taskOptional : nil
        )
        if name == "play_release_overview" || name == "play_vitals_overview" {
            tool.ui = UIToolMetadata(resourceURI: PlayDashboard.uri)
        }
        return tool
    }
}
