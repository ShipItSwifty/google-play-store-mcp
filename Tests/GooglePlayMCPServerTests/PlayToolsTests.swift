import Foundation
import GoogleAuthKit
import GooglePlayKit
import MCP
import Testing

@testable import GooglePlayMCPServer

/// A client provider that fails if a tool ever actually reaches for the network — used by the
/// tests that only exercise dispatch and gating.
private let unusedClient: PlayTools.ClientProvider = {
    throw GoogleAPIError.invalidConfiguration(reason: "client should not be constructed in this test")
}

@Suite("MCP tool catalog")
struct PlayToolCatalogTests {

    @Test("read tools are advertised as read-only, write tools are not")
    func annotationsMatchIntent() {
        for spec in PlayTools.readSpecs {
            #expect(spec.isReadOnly, "\(spec.name) should be read-only")
        }
        for spec in PlayTools.writeSpecs {
            #expect(!spec.isReadOnly, "\(spec.name) should not be read-only")
        }
    }

    @Test("with writes off, exactly the read-only tools are advertised")
    func writeToolsHiddenByDefault() {
        let advertised = PlayTools.specs(writesEnabled: false)

        #expect(advertised.allSatisfy { $0.isReadOnly })
        #expect(advertised.map(\.name) == PlayTools.allSpecs.filter { $0.isReadOnly }.map(\.name))
        #expect(advertised.count == PlayTools.readSpecs.count)
        let names = Set(advertised.map(\.name))
        #expect(names.contains("play_list_tracks"))
        for tool in ["play_upload_and_release", "play_halt_rollout", "play_manage_order", "play_manage_user"] {
            #expect(!names.contains(tool), "\(tool) is a write")
        }
    }

    @Test("with writes on, every tool is advertised, including the purchase and account writes")
    func writeToolsAppearWhenEnabled() {
        let advertised = PlayTools.specs(writesEnabled: true).map(\.name)

        #expect(advertised == PlayTools.allSpecs.map(\.name))
        for spec in PlayTools.purchaseWriteSpecs + PlayTools.accountWriteSpecs {
            #expect(advertised.contains(spec.name), "\(spec.name) should be advertised with writes on")
        }
    }

    @Test(
        "GOOGLE_PLAY_ENABLE_WRITES accepts the usual truthy spellings",
        arguments: [
            ("1", true), ("true", true), ("TRUE", true), ("yes", true), ("Yes", true),
            ("0", false), ("false", false), ("", false), ("no", false), ("on", false), ("2", false),
        ])
    func writeGateParsing(value: String, expected: Bool) {
        #expect(PlayTools.writesEnabled(["GOOGLE_PLAY_ENABLE_WRITES": value]) == expected)
    }

    @Test("an unset gate is off")
    func writeGateDefaultsOff() {
        #expect(PlayTools.writesEnabled([:]) == false)
    }

    @Test(
        "GOOGLE_PLAY_REQUIRE_APPROVAL accepts the spellings the write gate does",
        arguments: [
            ("1", true), ("true", true), ("TRUE", true), ("yes", true), (" Yes ", true),
            ("0", false), ("false", false), ("No", false), ("", false), ("  ", false),
        ])
    func approvalGateParsing(value: String, expected: Bool) throws {
        #expect(try PlayTools.approvalRequired(["GOOGLE_PLAY_REQUIRE_APPROVAL": value]) == expected)
    }

    @Test("an unset approval gate is off")
    func approvalGateDefaultsOff() throws {
        #expect(try PlayTools.approvalRequired([:]) == false)
    }

    @Test("an unrecognised approval value fails startup instead of reading as off", arguments: ["on", "2", "enabled", "tru"])
    func approvalGateRejectsUnknown(value: String) {
        #expect(throws: GoogleAPIError.self) {
            try PlayTools.approvalRequired(["GOOGLE_PLAY_REQUIRE_APPROVAL": value])
        }
    }

    @Test("tool names are unique")
    func toolNamesAreUnique() {
        let names = PlayTools.allSpecs.map(\.name)
        #expect(Set(names).count == names.count)
    }

    @Test(
        "every app tool accepts packageName, optional in the schema so GOOGLE_PLAY_PACKAGE_NAME can default it; account tools take none"
    )
    func schemaDeclaresPackageName() throws {
        let accountScoped: Set<String> = ["play_list_users", "play_manage_user"]
        for spec in PlayTools.allSpecs {
            guard case .object(let root) = spec.tool.inputSchema, case .object(let properties)? = root["properties"]
            else {
                Issue.record("\(spec.name) has no properties")
                continue
            }
            if accountScoped.contains(spec.name) {
                #expect(properties["packageName"] == nil, "\(spec.name) acts on a developer account, not an app")
                #expect(properties["developerId"] != nil, "\(spec.name) should take developerId")
                continue
            }
            #expect(properties["packageName"] != nil, "\(spec.name) should accept packageName")
            if case .array(let required)? = root["required"] {
                #expect(!required.contains(.string("packageName")), "\(spec.name) should not require packageName")
            }
        }
    }

    @Test(
        "GOOGLE_PLAY_PACKAGE_NAME is read, trimmed, and ignored when blank",
        arguments: [
            (["GOOGLE_PLAY_PACKAGE_NAME": "com.example.app"], "com.example.app" as String?),
            (["GOOGLE_PLAY_PACKAGE_NAME": "  com.example.app "], "com.example.app"),
            (["GOOGLE_PLAY_PACKAGE_NAME": "   "], nil),
            ([:], nil),
        ])
    func defaultPackageNameParsing(environment: [String: String], expected: String?) {
        #expect(PlayTools.defaultPackageName(environment) == expected)
    }
}

@Suite("Tool argument schema")
struct ToolArgumentSchemaTests {

    /// The JSON Schema property a tool advertises for one argument.
    private func property(_ argument: String, of tool: String) throws -> [String: Value] {
        let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
        guard case .object(let root) = spec.tool.inputSchema,
            case .object(let properties)? = root["properties"],
            case .object(let property)? = properties[argument]
        else {
            throw GoogleAPIError.invalidConfiguration(reason: "\(tool) has no \(argument) property")
        }
        return property
    }

    @Test("status advertises exactly the release statuses the handler accepts")
    func statusIsAnEnum() throws {
        let status = try property("status", of: "play_upload_and_release")
        #expect(status["enum"] == .array(PlayTools.releaseStatuses.map { Value.string($0) }))
        // Every advertised value must decode, or the schema would invite a call that fails.
        for raw in PlayTools.releaseStatuses {
            #expect(GooglePlayReleaseStatus(rawValue: raw) != nil, "\(raw) is not a release status")
        }
    }

    @Test(
        "userFraction advertises Play's exclusive (0, 1) range",
        arguments: ["play_upload_and_release", "play_update_rollout", "play_resume_rollout", "play_promote_release"])
    func userFractionIsExclusive(tool: String) throws {
        let fraction = try property("userFraction", of: tool)
        #expect(fraction["exclusiveMinimum"] == .double(0))
        #expect(fraction["exclusiveMaximum"] == .double(1))
        #expect(fraction["minimum"] == nil)
    }

    @Test("maxResults advertises integer bounds matching the clamp")
    func maxResultsIsBounded() throws {
        let maxResults = try property("maxResults", of: "play_list_reviews")
        #expect(maxResults["type"] == .string("integer"))
        #expect(maxResults["minimum"] == .int(1))
        #expect(maxResults["maximum"] == .int(PlayTools.maxReviews))
    }

    @Test("an unconstrained argument carries no constraint keys")
    func plainArgumentHasNoConstraints() throws {
        let track = try property("track", of: "play_get_track")
        #expect(Set(track.keys) == ["type", "description"])
    }
}

@Suite("MCP dispatch")
struct PlayToolDispatchTests {

    @Test("calling a write tool while gated off explains the gate rather than reporting it missing")
    func gatedWriteToolExplainsItself() async throws {
        do {
            _ = try await PlayTools.call(
                name: "play_halt_rollout",
                arguments: ["packageName": .string("com.example.app"), "track": .string("production")],
                writesEnabled: false,
                clientProvider: unusedClient
            )
            Issue.record("Expected the gated tool to throw")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("GOOGLE_PLAY_ENABLE_WRITES"))
        }
    }

    @Test("with writes off, every write tool is refused by name, naming the variable, before any client is built")
    func everyWriteToolRefusedWhenOff() async throws {
        for spec in PlayTools.writeSpecs {
            do {
                _ = try await PlayTools.call(
                    name: spec.name, arguments: [:], writesEnabled: false, clientProvider: unusedClient)
                Issue.record("\(spec.name) ran with writes off")
            } catch let error as GoogleAPIError {
                let message = error.localizedDescription
                #expect(message.contains("Tool '\(spec.name)'"), "\(spec.name): \(message)")
                #expect(message.contains("is disabled"), "\(spec.name): \(message)")
                #expect(message.contains("GOOGLE_PLAY_ENABLE_WRITES=1"), "\(spec.name): \(message)")
            }
        }
    }

    @Test("with writes on, every write tool reaches its handler, including the purchase and account writes")
    func everyWriteToolAcceptedWhenOn() async throws {
        for spec in PlayTools.writeSpecs {
            do {
                _ = try await PlayTools.call(
                    name: spec.name, arguments: [:], writesEnabled: true, clientProvider: unusedClient)
            } catch {
                // The empty call fails in the handler (a missing argument, or the unused client),
                // never at the gate.
                let message = error.localizedDescription
                #expect(!message.contains("is disabled"), "\(spec.name): \(message)")
                #expect(!message.contains("GOOGLE_PLAY_ENABLE_WRITES"), "\(spec.name): \(message)")
            }
        }
    }

    @Test("an unknown tool name is reported as unknown, not as gated")
    func unknownToolIsDistinctFromGated() async throws {
        do {
            _ = try await PlayTools.call(
                name: "play_does_not_exist",
                arguments: [:],
                writesEnabled: true,
                clientProvider: unusedClient
            )
            Issue.record("Expected an unknown-tool error")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("Unknown tool"))
            #expect(!error.localizedDescription.contains("GOOGLE_PLAY_ENABLE_WRITES"))
        }
    }

    @Test("a missing required argument is reported before any client is built")
    func missingArgumentFailsFast() async throws {
        do {
            _ = try await PlayTools.call(
                name: "play_list_tracks",
                arguments: [:],
                writesEnabled: false,
                clientProvider: unusedClient
            )
            Issue.record("Expected a missing-argument error")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("packageName"))
        }
    }
}

@Suite("Default package name")
struct DefaultPackageNameTests {

    @Test("the configured default fills in an omitted packageName")
    func defaultFillsIn() throws {
        let arguments = ToolArguments([:], defaultPackageName: "com.example.default")
        #expect(try arguments.packageName() == "com.example.default")
    }

    @Test("an explicit packageName wins over the default")
    func explicitWins() throws {
        let arguments = ToolArguments(["packageName": .string("com.example.other")], defaultPackageName: "com.example.default")
        #expect(try arguments.packageName() == "com.example.other")
    }

    @Test("with neither, the error names the environment variable that would fix it")
    func missingBothExplains() {
        do {
            _ = try ToolArguments([:]).packageName()
            Issue.record("Expected a missing packageName error")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("GOOGLE_PLAY_PACKAGE_NAME"))
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("dispatch passes the default through to the handler")
    func dispatchUsesDefault() async throws {
        // The handler reaches for the client only after resolving the package name, so a
        // client-construction error proves the default satisfied the argument check.
        do {
            _ = try await PlayTools.call(
                name: "play_list_tracks",
                arguments: [:],
                writesEnabled: false,
                defaultPackageName: "com.example.default",
                clientProvider: unusedClient
            )
            Issue.record("Expected the stub client provider to throw")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("should not be constructed"))
        }
    }
}

@Suite("Tool argument decoding")
struct ToolArgumentDecodingTests {

    /// Decodes arguments from real JSON rather than hand-building `Value` cases — the encoding a
    /// host actually sends is exactly what the hand-built version failed to represent.
    private func arguments(_ json: String) throws -> ToolArguments {
        ToolArguments(try JSONDecoder().decode([String: Value].self, from: Data(json.utf8)))
    }

    @Test("an integral fraction sent as JSON 1.0 is read as a number, not reported missing")
    func integralDoubleIsRead() throws {
        // JSON 1.0 decodes to Value.int, so a doubleValue-only read reported "missing argument"
        // for a value that was supplied — hiding the real range error behind a wrong one.
        let args = try arguments(#"{"userFraction": 1.0}"#)

        #expect(try args.requireDouble("userFraction") == 1.0)
    }

    @Test("a plain integer is read as a number")
    func integerIsRead() throws {
        #expect(try arguments(#"{"userFraction": 0}"#).requireDouble("userFraction") == 0.0)
    }

    @Test("a fractional double is read as a number")
    func fractionalDoubleIsRead() throws {
        #expect(try arguments(#"{"userFraction": 0.25}"#).requireDouble("userFraction") == 0.25)
    }

    @Test("a stringified number is accepted, since some hosts send them that way")
    func stringifiedNumberIsRead() throws {
        #expect(try arguments(#"{"userFraction": "0.5"}"#).requireDouble("userFraction") == 0.5)
    }

    @Test("a genuinely absent argument is still reported missing")
    func absentArgumentThrows() throws {
        #expect(throws: GoogleAPIError.self) {
            _ = try arguments(#"{}"#).requireDouble("userFraction")
        }
    }

    @Test("a non-numeric value is rejected rather than silently coerced")
    func nonNumericThrows() throws {
        #expect(throws: GoogleAPIError.self) {
            _ = try arguments(#"{"userFraction": "not-a-number"}"#).requireDouble("userFraction")
        }
    }

    @Test("maxResults sent as a JSON double is still honoured")
    func integerArgumentAcceptsDouble() throws {
        #expect(try arguments(#"{"maxResults": 5.0}"#).int("maxResults", default: 50) == 5)
    }

    @Test("an optional number that is present but unparseable throws instead of reading as absent")
    func optionalDoubleIsStrict() throws {
        #expect(throws: GoogleAPIError.self) {
            _ = try arguments(#"{"userFraction": "10%"}"#).double("userFraction")
        }
        #expect(try arguments(#"{}"#).double("userFraction") == nil)
        #expect(try arguments(#"{"userFraction": null}"#).double("userFraction") == nil)
        #expect(try arguments(#"{"userFraction": ""}"#).double("userFraction") == nil)
        #expect(try arguments(#"{"userFraction": "0.1"}"#).double("userFraction") == 0.1)
    }

    @Test("optionalInt accepts whole numbers only")
    func optionalIntIsStrict() throws {
        #expect(try arguments(#"{"limit": 3}"#).optionalInt("limit") == 3)
        #expect(try arguments(#"{"limit": "4"}"#).optionalInt("limit") == 4)
        #expect(throws: GoogleAPIError.self) { _ = try arguments(#"{"limit": 2.5}"#).optionalInt("limit") }
    }

    @Test("booleans accept JSON booleans and their common string spellings")
    func booleanArguments() throws {
        #expect(try arguments(#"{"flag": true}"#).bool("flag") == true)
        #expect(try arguments(#"{"flag": "false"}"#).bool("flag") == false)
        #expect(try arguments(#"{}"#).bool("flag") == nil)
        #expect(throws: GoogleAPIError.self) { _ = try arguments(#"{"flag": "maybe"}"#).bool("flag") }
    }

    @Test("string lists accept arrays of strings or numbers, and comma-separated text")
    func stringListArguments() throws {
        #expect(try arguments(#"{"codes": ["412", 413]}"#).stringList("codes") == ["412", "413"])
        #expect(try arguments(#"{"codes": "412, 413"}"#).stringList("codes") == ["412", "413"])
        #expect(try arguments(#"{"codes": []}"#).stringList("codes") == nil)
        #expect(throws: GoogleAPIError.self) { _ = try arguments(#"{"codes": [true]}"#).stringList("codes") }
    }

    @Test("commit options default to errorIfInReview and parse the advertised values")
    func commitOptionArguments() throws {
        #expect(try arguments(#"{}"#).commitOptions() == GooglePlayCommitOptions(changesInReviewBehavior: .errorIfInReview))
        for raw in PlayTools.changesInReviewBehaviors {
            #expect(try arguments(#"{"changesInReviewBehavior": "\#(raw)"}"#).commitOptions().changesInReviewBehavior != nil)
        }
        #expect(
            try arguments(#"{"changesInReviewBehavior": "cancelInReviewAndSubmit"}"#).commitOptions()
                .changesInReviewBehavior == .cancelInReviewAndSubmit)
    }

    @Test("maxResults is clamped into range")
    func integerArgumentClamps() throws {
        #expect(try arguments(#"{"maxResults": 0}"#).int("maxResults", default: 50) == 1)
        #expect(try arguments(#"{"maxResults": 9999}"#).int("maxResults", default: 50) == 100)
    }
}

@Suite("Wrong-typed arguments")
struct WrongTypedArgumentTests {

    private func arguments(_ json: String) throws -> ToolArguments {
        ToolArguments(try JSONDecoder().decode([String: Value].self, from: Data(json.utf8)))
    }

    /// The message a read throws.
    private func refusal(_ read: () throws -> Any?) throws -> String {
        let error = try #require(throws: GoogleAPIError.self) { _ = try read() }
        return error.localizedDescription
    }

    @Test("a string argument reads text, and a whole number as its digits")
    func stringConversions() throws {
        let parsed = try arguments(#"{"track": "beta", "id": 1234567890123456789, "negative": -7}"#)
        #expect(try parsed.string("track") == "beta")
        #expect(try arguments(#"{"track":"data:,beta"}"#).string("track") == "data:,beta")
        #expect(try parsed.string("id") == "1234567890123456789")
        #expect(try parsed.string("negative") == "-7")

        let doubles = ToolArguments([
            "whole": .double(412), "limit": .double(9_007_199_254_740_992), "negativeZero": .double(-0.0),
        ])
        #expect(try doubles.string("whole") == "412")
        #expect(try doubles.string("limit") == "9007199254740992")
        #expect(try doubles.string("negativeZero") == "0")
    }

    @Test("null, an empty string, and a missing key read as absent, and are not supplied")
    func absentStrings() throws {
        let parsed = try arguments(#"{"empty": "", "null": null, "track": true, "codes": 412}"#)
        #expect(try parsed.string("empty") == nil)
        #expect(try parsed.string("null") == nil)
        #expect(try parsed.string("missing") == nil)
        #expect(try parsed.stringList("empty") == nil)
        #expect(try parsed.stringList("null") == nil)
        #expect(parsed.suppliedKeys == ["track", "codes"])
    }

    @Test(
        "a string argument refuses any other type, naming the argument and what it got",
        arguments: [
            (#"true"#, "the boolean true."),
            (#"0.5"#, "the number 0.5. Send it in quotes."),
            (#"1e300"#, "the number 1e+300. Send it in quotes."),
            (#"18446744073709551616"#, "the number 1.8446744073709552e+19. Send it in quotes."),
            (#"["beta"]"#, "an array of 1 item."),
            (#"[]"#, "an array of 0 items."),
            (#"{"name": "beta", "kind": "x"}"#, "an object with 2 keys."),
        ])
    func stringRefusals(raw: String, received: String) throws {
        let parsed = try arguments(#"{"track": \#(raw)}"#)
        let expected = "Invalid configuration: Argument 'track' must be a string, got \(received)"
        #expect(try refusal { try parsed.string("track") } == expected)
        #expect(try refusal { try parsed.require("track") } == expected)
        #expect(try refusal { try parsed.choice("track", from: ["beta"]) } == expected)
    }

    @Test("a whole number past 2^53 sent as a double is refused, since its digits may not be the ones sent")
    func impreciseWholeNumberRefused() throws {
        let parsed = ToolArguments(["id": .double(9_007_199_254_740_994)])
        #expect(try refusal { try parsed.string("id") }.contains("Argument 'id' must be a string, got the number"))
    }

    @Test("an advertised choice keeps its own message for a value outside the list")
    func choiceOutsideTheList() throws {
        #expect(
            try refusal { try arguments(#"{"kind": "other"}"#).choice("kind", from: ["universal", "split"]) }
                == "Invalid configuration: Invalid kind 'other'. Expected one of: universal, split.")
        #expect(
            try refusal { try arguments(#"{"kind": 3}"#).choice("kind", from: ["universal", "split"]) }
                == "Invalid configuration: Invalid kind '3'. Expected one of: universal, split.")
    }

    @Test("a wrong-typed package name is refused rather than replaced by the configured default")
    func wrongTypedPackageName() throws {
        let parsed = ToolArguments(["packageName": .bool(true)], defaultPackageName: "com.example.app")
        #expect(
            try refusal { try parsed.packageName() }
                == "Invalid configuration: Argument 'packageName' must be a string, got the boolean true.")
    }

    @Test("a wrong-typed changesInReviewBehavior is refused rather than read as the default")
    func wrongTypedCommitOption() throws {
        #expect(
            try refusal { try arguments(#"{"changesInReviewBehavior": ["cancelInReviewAndSubmit"]}"#).commitOptions() }
                == "Invalid configuration: Argument 'changesInReviewBehavior' must be a string, got an array of 1 item.")
    }

    @Test("a string list takes one string or whole number as a one-item list, and whole-number items as digits")
    func stringListConversions() throws {
        #expect(try arguments(#"{"codes": "412"}"#).stringList("codes") == ["412"])
        #expect(try arguments(#"{"codes": 412}"#).stringList("codes") == ["412"])
        #expect(try ToolArguments(["codes": .double(412)]).stringList("codes") == ["412"])
        #expect(
            try ToolArguments(["codes": .array([.string("412"), .int(413), .double(414)])]).stringList("codes")
                == ["412", "413", "414"])
    }

    @Test(
        "a string list refuses another type, or an item that is not a string or whole number, by index",
        arguments: [
            (#"true"#, "the boolean true."),
            (#"0.5"#, "the number 0.5."),
            (#"{"code": "412"}"#, "an object with 1 key."),
            (#"["412", 0.5]"#, "the number 0.5 at index 1."),
            (#"["412", null]"#, "null at index 1."),
            (#"[false]"#, "the boolean false at index 0."),
            (#"[["412"]]"#, "an array of 1 item at index 0."),
            (#"["412", {"code": "413"}]"#, "an object with 1 key at index 1."),
        ])
    func stringListRefusals(raw: String, received: String) throws {
        #expect(
            try refusal { try arguments(#"{"codes": \#(raw)}"#).stringList("codes") }
                == "Invalid configuration: Argument 'codes' must be an array of strings, got \(received)")
    }

    @Test("number and boolean refusals name the type and cut a long string short")
    func numberAndBooleanRefusals() throws {
        let long = String(repeating: "x", count: 60)
        let parsed = try arguments(#"{"userFraction": "\#(long)", "flag": [true], "limit": true}"#)
        let shown = String(repeating: "x", count: 40) + "…"
        #expect(
            try refusal { try parsed.double("userFraction") }
                == "Invalid configuration: Argument 'userFraction' must be a number, got the string \"\(shown)\". "
                + "Pass a decimal such as 0.25.")
        #expect(
            try refusal { try parsed.bool("flag") }
                == "Invalid configuration: Argument 'flag' must be true or false, got an array of 1 item.")
        #expect(
            try refusal { try parsed.optionalInt("limit") }
                == "Invalid configuration: Argument 'limit' must be a number, got the boolean true. Pass a decimal such as 0.25.")
    }
}

@Suite("Review filters")
struct ReviewFilterTests {

    private func review(stars: Int?, code: Int? = nil, replied: Bool = false) -> GooglePlayReview {
        var comments = [
            GooglePlayReviewComment(userComment: .init(text: "t", starRating: stars, appVersionCode: code))
        ]
        if replied { comments.append(GooglePlayReviewComment(developerComment: .init(text: "thanks"))) }
        return GooglePlayReview(reviewId: "r", comments: comments)
    }

    @Test("star, version, and reply filters each narrow the match")
    func filtersMatch() throws {
        let lowStars = try ReviewFilter(maxStars: 2)
        #expect(lowStars.matches(review(stars: 1)))
        #expect(!lowStars.matches(review(stars: 4)))
        #expect(!lowStars.matches(review(stars: nil)))

        let highStars = try ReviewFilter(minStars: 4)
        #expect(highStars.matches(review(stars: 5)))
        #expect(!highStars.matches(review(stars: nil)))

        let version = try ReviewFilter(appVersionCode: 412)
        #expect(version.matches(review(stars: 3, code: 412)))
        #expect(!version.matches(review(stars: 3, code: 411)))

        let unreplied = try ReviewFilter(unrepliedOnly: true)
        #expect(unreplied.matches(review(stars: 1)))
        #expect(!unreplied.matches(review(stars: 1, replied: true)))

        #expect(try ReviewFilter().isEmpty)
        #expect(!unreplied.isEmpty)
    }

    @Test("an impossible star range is rejected")
    func impossibleRange() {
        #expect(throws: GoogleAPIError.self) { _ = try ReviewFilter(minStars: 4, maxStars: 2) }
    }

    @Test("newest keeps the highest version codes in ascending order")
    func newestArtifacts() {
        #expect(PlayTools.newest([5, 1, 9, 3], limit: 2) { $0 } == [5, 9])
        #expect(PlayTools.newest([5, 1], limit: 5) { $0 } == [5, 1])
        #expect(PlayTools.newest([5, 1], limit: nil) { $0 } == [5, 1])
    }
}

@Suite("MCP rendering")
struct PlayToolRenderingTests {

    @Test("track rendering shows status, version codes, and rollout percentage")
    func rendersRolloutPercentage() {
        let tracks = [
            GooglePlayTrack(
                track: "production",
                releases: [
                    GooglePlayRelease(
                        name: "4.2.0",
                        versionCodes: ["412"],
                        status: .inProgress,
                        userFraction: 0.25,
                        releaseNotes: [GooglePlayReleaseNote(language: "en-US", text: "Faster sync")]
                    )
                ])
        ]

        let output = PlayTools.render(tracks: tracks, packageName: "com.example.app")

        #expect(output.contains("production: inProgress"))
        #expect(output.contains("versionCodes=[412]"))
        #expect(output.contains("rollout=25%"))
        #expect(output.contains("[en-US] Faster sync"))
    }

    @Test("a track with no releases still appears")
    func rendersEmptyTrack() {
        let output = PlayTools.render(
            tracks: [GooglePlayTrack(track: "beta", releases: [])], packageName: "com.example.app")

        #expect(output.contains("beta: no releases"))
    }

    @Test("no tracks renders an explanatory line, not an empty string")
    func rendersNoTracks() {
        #expect(PlayTools.render(tracks: [], packageName: "com.example.app").contains("No tracks"))
    }

    @Test("review rendering shows stars, version, and any developer reply")
    func rendersReviews() {
        let reviews = [
            GooglePlayReview(
                reviewId: "r1",
                authorName: "Sam",
                comments: [
                    GooglePlayReviewComment(
                        userComment: .init(
                            text: "Crashes on launch", starRating: 1, device: "Pixel 8",
                            appVersionCode: 412, appVersionName: "4.2.0")),
                    GooglePlayReviewComment(developerComment: .init(text: "Fixed in 4.2.1")),
                ])
        ]

        let output = PlayTools.render(reviews: reviews, packageName: "com.example.app")

        #expect(output.contains("★"))
        #expect(output.contains("Sam"))
        #expect(output.contains("app 4.2.0"))
        #expect(output.contains("Crashes on launch"))
        #expect(output.contains("Fixed in 4.2.1"))
    }

    @Test("no reviews explains Google's one-week window rather than looking like a failure")
    func rendersNoReviews() {
        let output = PlayTools.render(reviews: [], packageName: "com.example.app")

        #expect(output.contains("last week"))
    }
}
