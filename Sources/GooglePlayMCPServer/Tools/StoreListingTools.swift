import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Store presence tools: localized listings, listing images, app details, track testers, and
/// track country availability.
extension PlayTools {

    /// How much of each long listing text the overview shows when it covers several languages.
    /// The structured payload always carries the full text.
    static let maxListingTextPreview = 500

    /// The most languages one `play_update_listings` call writes.
    static let maxListingsPerCall = 100

    /// The most files one `play_upload_images` call uploads.
    static let maxImagesPerUpload = 20

    /// The tool-facing image type names, Google's enum values.
    static let imageTypeNames = GooglePlayImageType.allCases.map(\.rawValue)

    /// The tool-facing AI-generated attestation values, Google's enum values.
    static let aiGeneratedStates = GooglePlayAIGeneratedState.allCases.map(\.rawValue)

    /// The fields a listing object in `play_update_listings`' body may carry.
    static let listingFields: Set<String> = ["language", "title", "shortDescription", "fullDescription", "video"]

    private static let imageTypeArgument = ToolArgument.string(
        "imageType", "Image type, as Google names it.", required: true, allowedValues: imageTypeNames)

    private static func languageArgument(required: Bool, _ description: String) -> ToolArgument {
        .string("language", description, required: required)
    }

    // MARK: - Read tools

    static let storeReadSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_store_listing_overview",
            description: """
                One-call store presence snapshot: app details (default language, contact email, phone, \
                website), every localized listing (title, short and full description, promo video), and \
                how many images of each type each language has. Reads everything from a single throwaway \
                edit. Pass language to read one listing (its full description is then shown uncut); with \
                several languages each description is cut at \(maxListingTextPreview) characters in the text, \
                but structuredContent carries it in full. Set includeImages false to skip the image counts, \
                which cost one request per language and image type.
                """,
            arguments: [
                packageArgument,
                languageArgument(required: false, "Only this language's listing, e.g. en-US. Omit for every language."),
                .boolean("includeImages", "Count each language's images by type (default true)."),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let language = try arguments.string("language")
            let includeImages = try arguments.bool("includeImages") ?? true
            let presence = try await client().storePresence(
                packageName: packageName, language: language, includeImages: includeImages)
            let counts = presence.images.map { images in
                images.mapValues { byType in
                    Dictionary(uniqueKeysWithValues: byType.map { ($0.key.rawValue, $0.value.count) })
                }
            }
            let output = ToolOutput.StoreListing(
                packageName: packageName, language: language, details: presence.details,
                listings: presence.listings, imageCounts: counts)
            return try .rendered(render(storeListing: output), structured: output)
        },

        ToolSpec(
            name: "play_list_images",
            description: """
                List the store listing images of one language, for one image type or every type: each \
                image's id (needed to delete it), preview URL, and sha256. Reads from one throwaway edit. \
                For a count of every language's images, use play_store_listing_overview instead.
                """,
            arguments: [
                packageArgument,
                languageArgument(required: true, "Language of the listing, e.g. en-US. It must have a listing."),
                .string("imageType", "Only this image type. Omit for every type.", allowedValues: imageTypeNames),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let language = try arguments.require("language")
            let imageType = try arguments.choice("imageType", from: imageTypeNames).flatMap(GooglePlayImageType.init(rawValue:))
            let found = try await client().images(packageName: packageName, language: language, imageType: imageType)
            let types = imageType.map { [$0] } ?? GooglePlayImageType.allCases
            let output = ToolOutput.Images(
                packageName: packageName, language: language,
                imageSets: types.map { ToolOutput.ImageSet(imageType: $0.rawValue, images: found[$0] ?? []) })
            return try .rendered(render(images: output), structured: output)
        },

        ToolSpec(
            name: "play_get_track_audience",
            description: """
                Who can get a track: its tester Google Groups and its country availability (countries, \
                rest of world, or synced with production), read together from one throwaway edit. Play \
                refuses some parts on some tracks; a refused part is reported with Play's reason while the \
                other is still returned. Email-list testers set up in the Play Console are not visible \
                through the API.
                """,
            arguments: [
                packageArgument,
                .string("track", "Track name, e.g. internal, alpha, beta, or production.", required: true),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let track = try arguments.require("track")
            let audience = try await client().trackAudience(packageName: packageName, track: track)
            let output = ToolOutput.TrackAudience(
                packageName: packageName, track: audience.track, testers: audience.testers,
                countryAvailability: audience.countryAvailability,
                unavailable: audience.unavailable.isEmpty ? nil : audience.unavailable)
            return try .rendered(render(trackAudience: output), structured: output)
        },
    ]

    // MARK: - Write tools

    static let storeWriteSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_update_listings",
            description: """
                Create or change localized store listings in one edit and one commit. For one language, \
                pass language plus any of title, shortDescription, fullDescription, video. For several, \
                pass body instead. Only the fields given change: a language that already has a listing is \
                patched, one without is created. Play's limits: title 30, short description 80, full \
                description 4000 characters. Store listing changes go to Play review. Show the user the \
                exact text before calling.
                """,
            arguments: [
                packageArgument,
                languageArgument(required: false, "Language of a single listing, e.g. en-US. Use body for several."),
                .string("title", "Localized app title."),
                .string("shortDescription", "Localized short description."),
                .string("fullDescription", "Localized full description."),
                .string("video", "URL of a promotional YouTube video."),
                .string(
                    "body",
                    """
                    Several listings as a JSON object in Google's ListingsListResponse shape, e.g. \
                    {"listings":[{"language":"de-DE","title":"Beispiel"},{"language":"fr-FR","shortDescription":"Exemple"}]}. \
                    Each listing needs language and at least one of title, shortDescription, fullDescription, video; \
                    an empty string clears that field. Not combined with the single-listing arguments.
                    """),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let listings = try listingsArgument(arguments)
            let committed = try await client().saveListings(
                packageName: packageName, listings, commitOptions: arguments.commitOptions())
            let output = ToolOutput.ListingsUpdate(
                packageName: packageName, editId: committed.editId, changes: committed.value)
            return try .rendered(render(listingsUpdate: output, requested: listings), structured: output)
        },

        ToolSpec(
            name: "play_delete_listings",
            description: """
                Delete localized store listings in one edit and one commit: the languages given, or with \
                allLanguages and confirmDeleteAll both true, every listing the app has. Play keeps no copy; \
                read play_store_listing_overview first if the text may be needed again.
                """,
            arguments: [
                packageArgument,
                .stringArray("languages", "Languages whose listing to delete, e.g. [\"fr-FR\"]."),
                .boolean("allLanguages", "Delete every localized listing instead. Requires confirmDeleteAll."),
                .boolean("confirmDeleteAll", "Must be true, with allLanguages, to delete every listing."),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let languages = try arguments.stringList("languages")
            let all = try arguments.bool("allLanguages") ?? false
            let commitOptions = try arguments.commitOptions()
            let committed: GooglePlayCommittedEdit<[String]>
            let notFoundOnRetry: [String]
            switch (languages, all) {
            case (nil, true):
                try requireConfirmation(
                    arguments,
                    "This deletes every localized store listing of \(packageName), in every language. Pass "
                        + "confirmDeleteAll: true once the user has agreed.")
                let recorded = try await GooglePlayClient.recordingDeleteOutcomes {
                    try await client().removeAllListings(packageName: packageName, commitOptions: commitOptions)
                }
                committed = recorded.value
                notFoundOnRetry = recorded.outcomes.contains(.notFoundOnRetry) ? committed.value : []
            case (let languages?, false):
                let recorded = try await GooglePlayClient.recordingDeleteOutcomes {
                    try await client().removeListings(
                        packageName: packageName, languages: languages, commitOptions: commitOptions)
                }
                committed = recorded.value
                // The listings are deleted one at a time, in order, so the outcomes line up with them.
                notFoundOnRetry = zip(languages, recorded.outcomes).filter { $0.1 == .notFoundOnRetry }.map(\.0)
            case (.some, true):
                throw GoogleAPIError.invalidConfiguration(reason: "Pass languages or allLanguages, not both.")
            case (nil, false):
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Pass languages to delete, or allLanguages and confirmDeleteAll to delete every listing.")
            }
            let output = ToolOutput.ListingsDeletion(
                packageName: packageName, editId: committed.editId, allLanguages: all, deletedLanguages: committed.value,
                notFoundOnRetry: notFoundOnRetry.isEmpty ? nil : notFoundOnRetry)
            let names = committed.value.isEmpty ? "no listings existed" : committed.value.joined(separator: ", ")
            var text = "Committed edit \(committed.editId) for \(packageName): deleted the store listings of \(names)."
            if !notFoundOnRetry.isEmpty {
                let subject =
                    all
                    ? "The store listings of \(packageName)"
                    : "The store listing of \(notFoundOnRetry.joined(separator: ", "))"
                text += " " + notFoundOnRetryText(subject)
            }
            return try .rendered(text, structured: output)
        },

        ToolSpec(
            name: "play_update_app_details",
            description: """
                Change the app's details in one edit and one commit: default language, and the public \
                support email, phone, and website. Only the fields given change. The default language must \
                already have a listing.
                """,
            arguments: [
                packageArgument,
                .string("defaultLanguage", "Default language, e.g. en-US."),
                .string("contactEmail", "User-visible support email."),
                .string("contactPhone", "User-visible support phone number."),
                .string("contactWebsite", "User-visible website URL."),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let details = try GooglePlayAppDetails(
                defaultLanguage: arguments.string("defaultLanguage"),
                contactEmail: arguments.string("contactEmail"),
                contactPhone: arguments.string("contactPhone"),
                contactWebsite: arguments.string("contactWebsite"))
            let committed = try await client().saveAppDetails(
                packageName: packageName, details: details, commitOptions: arguments.commitOptions())
            let output = ToolOutput.AppDetailsUpdate(
                packageName: packageName, editId: committed.editId, details: committed.value)
            let changed = [
                ("defaultLanguage", details.defaultLanguage), ("contactEmail", details.contactEmail),
                ("contactPhone", details.contactPhone), ("contactWebsite", details.contactWebsite),
            ].compactMap { $0.1 == nil ? nil : $0.0 }
            return try .rendered(
                "Committed edit \(committed.editId) for \(packageName): changed \(changed.joined(separator: ", ")).\n"
                    + render(details: committed.value),
                structured: output)
        },

        ToolSpec(
            name: "play_upload_images",
            description: """
                Upload store listing images of one type for one language from local files, in one edit \
                and one commit. Files must be .png or .jpg/.jpeg (checked by content too) and at most \
                \(GooglePlayClient.imageUploadByteLimit) bytes; Play enforces its own dimension and count \
                rules per type. Set replaceExisting to delete that language's current images of the type in \
                the same edit, so the listing is never committed without them.
                """,
            arguments: [
                packageArgument,
                languageArgument(required: true, "Language of the listing, e.g. en-US."),
                imageTypeArgument,
                .stringArray(
                    "filePaths", "Absolute paths of the image files, uploaded in this order (1-\(maxImagesPerUpload)).",
                    required: true),
                .string(
                    "aiGeneratedState", "Attest whether the images were generated by AI. Omit to send nothing.",
                    allowedValues: aiGeneratedStates),
                .boolean("replaceExisting", "Delete the current images of this type and language first, in the same edit."),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let language = try arguments.require("language")
            let imageType = try requiredImageType(arguments)
            guard let paths = try arguments.stringList("filePaths") else {
                throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'filePaths'.")
            }
            guard paths.count <= maxImagesPerUpload else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "filePaths has \(paths.count) files; upload at most \(maxImagesPerUpload) per call.")
            }
            let aiState = try arguments.choice("aiGeneratedState", from: aiGeneratedStates)
                .flatMap(GooglePlayAIGeneratedState.init(rawValue:))
            let committed = try await client().uploadImages(
                packageName: packageName, language: language, imageType: imageType,
                files: paths.map { URL(fileURLWithPath: $0) }, aiGeneratedState: aiState,
                replaceExisting: try arguments.bool("replaceExisting") ?? false,
                commitOptions: arguments.commitOptions())
            let output = ToolOutput.ImagesUpload(
                packageName: packageName, editId: committed.editId, language: language, imageType: imageType.rawValue,
                deleted: committed.value.deleted, uploaded: committed.value.uploaded)
            return try .rendered(render(imagesUpload: output), structured: output)
        },

        ToolSpec(
            name: "play_delete_images",
            description: """
                Delete store listing images of one type for one language in one edit and one commit: the \
                imageIds given (from play_list_images), or with allImages and confirmDeleteAll both true, \
                every image of that type and language.
                """,
            arguments: [
                packageArgument,
                languageArgument(required: true, "Language of the listing, e.g. en-US."),
                imageTypeArgument,
                .stringArray("imageIds", "Ids of the images to delete, from play_list_images."),
                .boolean("allImages", "Delete every image of this type and language instead. Requires confirmDeleteAll."),
                .boolean("confirmDeleteAll", "Must be true, with allImages, to delete every image of the type."),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let language = try arguments.require("language")
            let imageType = try requiredImageType(arguments)
            let imageIds = try arguments.stringList("imageIds")
            let all = try arguments.bool("allImages") ?? false
            let commitOptions = try arguments.commitOptions()
            let output: ToolOutput.ImagesDeletion
            switch (imageIds, all) {
            case (nil, true):
                try requireConfirmation(
                    arguments,
                    "This deletes every \(imageType.rawValue) image of the \(language) listing of \(packageName). "
                        + "Pass confirmDeleteAll: true once the user has agreed.")
                let committed = try await client().removeAllImages(
                    packageName: packageName, language: language, imageType: imageType, commitOptions: commitOptions)
                output = ToolOutput.ImagesDeletion(
                    packageName: packageName, editId: committed.editId, language: language,
                    imageType: imageType.rawValue, allImages: true,
                    deletedImageIds: committed.value.compactMap(\.id), deleted: committed.value)
            case (let imageIds?, false):
                let recorded = try await GooglePlayClient.recordingDeleteOutcomes {
                    try await client().removeImages(
                        packageName: packageName, language: language, imageType: imageType, imageIds: imageIds,
                        commitOptions: commitOptions)
                }
                let committed = recorded.value
                // The images are deleted one at a time, in order, so the outcomes line up with them.
                let notFound = zip(imageIds, recorded.outcomes).filter { $0.1 == .notFoundOnRetry }.map(\.0)
                output = ToolOutput.ImagesDeletion(
                    packageName: packageName, editId: committed.editId, language: language,
                    imageType: imageType.rawValue, allImages: false, deletedImageIds: committed.value, deleted: nil,
                    notFoundOnRetry: notFound.isEmpty ? nil : notFound)
            case (.some, true):
                throw GoogleAPIError.invalidConfiguration(reason: "Pass imageIds or allImages, not both.")
            case (nil, false):
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Pass imageIds to delete, or allImages and confirmDeleteAll to delete every image of the type.")
            }
            let ids = output.deletedImageIds.isEmpty ? "none" : output.deletedImageIds.joined(separator: ", ")
            var text = """
                Committed edit \(output.editId) for \(packageName): deleted \(output.deletedImageIds.count) \
                \(output.imageType) image(s) of the \(language) listing (ids: \(ids)).
                """
            if let notFound = output.notFoundOnRetry {
                text += " " + notFoundOnRetryText("Image \(notFound.joined(separator: ", "))")
            }
            return try .rendered(text, structured: output)
        },

        ToolSpec(
            name: "play_set_track_testers",
            description: """
                Replace the tester Google Groups of a testing track in one edit and one commit. The list \
                given becomes the whole list, so include the groups to keep; read play_get_track_audience \
                first. Removing every group needs confirmRemoveAll true and no googleGroups. Email-list \
                testers are managed only in the Play Console.
                """,
            arguments: [
                packageArgument,
                .string("track", "Testing track name, e.g. alpha, beta, or a closed testing track.", required: true),
                .stringArray("googleGroups", "Every Google Group the track should have, as email addresses."),
                .boolean("confirmRemoveAll", "Must be true, with no googleGroups, to remove every group."),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let track = try arguments.require("track")
            let groups = try arguments.stringList("googleGroups") ?? []
            if groups.isEmpty {
                guard try arguments.bool("confirmRemoveAll") == true else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: """
                            No googleGroups given: this would remove every tester Google Group from track \
                            '\(track)' of \(packageName). Pass the groups to keep, or confirmRemoveAll: true \
                            once the user has agreed.
                            """
                    )
                }
            }
            for group in groups where !isGroupAddress(group) {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "'\(group)' is not a Google Group email address, such as testers@googlegroups.com.")
            }
            let committed = try await client().replaceTesters(
                packageName: packageName, track: track, googleGroups: groups, commitOptions: arguments.commitOptions())
            let saved = committed.value.googleGroups ?? []
            let output = ToolOutput.TestersUpdate(
                packageName: packageName, editId: committed.editId, track: track, testers: committed.value)
            return try .rendered(
                "Committed edit \(committed.editId) for \(packageName): track '\(track)' now has \(saved.count) tester "
                    + "Google Group(s)\(saved.isEmpty ? "" : ": " + saved.joined(separator: ", ")).",
                structured: output)
        },
    ]

    // MARK: - Arguments

    /// The listings a `play_update_listings` call asks for, from the flat arguments or `body`.
    static func listingsArgument(_ arguments: ToolArguments) throws -> [GooglePlayListing] {
        let flat = try GooglePlayListing(
            language: arguments.string("language"),
            title: arguments.string("title"),
            shortDescription: arguments.string("shortDescription"),
            fullDescription: arguments.string("fullDescription"),
            video: arguments.string("video"))
        guard let body = try arguments.string("body") else {
            guard flat.language != nil else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Missing required argument 'language' (or pass several listings in body).")
            }
            guard flat.hasContent else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Give at least one of title, shortDescription, fullDescription, video.")
            }
            return [flat]
        }
        guard flat.language == nil, !flat.hasContent else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Pass either body or the single-listing arguments (language, title, …), not both.")
        }
        let listings = try parseListingsBody(body)
        guard listings.count <= maxListingsPerCall else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body has \(listings.count) listings; write at most \(maxListingsPerCall) per call.")
        }
        return listings
    }

    /// Parses `{"listings":[{…Listing…}]}`, refusing unknown fields so a misspelt one is not
    /// silently dropped.
    static func parseListingsBody(_ raw: String) throws -> [GooglePlayListing] {
        let root = try jsonObject(raw, argument: "body")
        let unknownKeys = Set(root.keys).subtracting(["listings", "kind"])
        guard unknownKeys.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body has unknown field(s) \(unknownKeys.sorted().joined(separator: ", ")); expected {\"listings\":[…]}.")
        }
        guard let entries = root["listings"] as? [Any], !entries.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body must hold a non-empty \"listings\" array, e.g. {\"listings\":[{\"language\":\"de-DE\",\"title\":\"…\"}]}.")
        }
        return try entries.enumerated().map { index, entry in
            guard let object = entry as? [String: Any] else {
                throw GoogleAPIError.invalidConfiguration(reason: "body listings[\(index)] is not a JSON object.")
            }
            let unknown = Set(object.keys).subtracting(listingFields)
            guard unknown.isEmpty else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: """
                        body listings[\(index)] has unknown field(s) \(unknown.sorted().joined(separator: ", ")). \
                        Allowed: \(listingFields.sorted().joined(separator: ", ")).
                        """
                )
            }
            func field(_ key: String) throws -> String? {
                switch object[key] {
                case nil, is NSNull: return nil
                case let text as String: return text
                default:
                    throw GoogleAPIError.invalidConfiguration(reason: "body listings[\(index)].\(key) must be a string.")
                }
            }
            return GooglePlayListing(
                language: try field("language"), title: try field("title"),
                shortDescription: try field("shortDescription"), fullDescription: try field("fullDescription"),
                video: try field("video"))
        }
    }

    /// `raw` parsed as a JSON object, or a failure naming the argument.
    static func jsonObject(_ raw: String, argument: String) throws -> [String: Any] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        } catch {
            throw GoogleAPIError.invalidConfiguration(reason: "\(argument) is not valid JSON: \(error.localizedDescription)")
        }
        guard let object = parsed as? [String: Any] else {
            throw GoogleAPIError.invalidConfiguration(reason: "\(argument) must be a JSON object.")
        }
        return object
    }

    private static func requiredImageType(_ arguments: ToolArguments) throws -> GooglePlayImageType {
        guard let raw = try arguments.choice("imageType", from: imageTypeNames), let type = GooglePlayImageType(rawValue: raw)
        else {
            throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'imageType'.")
        }
        return type
    }

    /// Fails with `message` unless `confirmDeleteAll` is true.
    private static func requireConfirmation(_ arguments: ToolArguments, _ message: String) throws {
        guard try arguments.bool("confirmDeleteAll") == true else {
            throw GoogleAPIError.invalidConfiguration(reason: "Refused: \(message)")
        }
    }

    /// Whether `value` looks like an email address: one `@` with text on both sides, no spaces.
    static func isGroupAddress(_ value: String) -> Bool {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
            && !value.contains(where: { $0.isWhitespace })
    }

    // MARK: - Rendering

    /// `text`, or its first `limit` characters and a marker saying how much was cut.
    static func preview(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit))
            + "… [truncated: \(text.count - limit) more characters; structuredContent has the full text]"
    }

    static func render(details: GooglePlayAppDetails) -> String {
        """
        App details: default language \(details.defaultLanguage ?? "—"), contact email \(details.contactEmail ?? "—"), \
        phone \(details.contactPhone ?? "—"), website \(details.contactWebsite ?? "—")
        """
    }

    static func render(storeListing output: ToolOutput.StoreListing) -> String {
        var lines = ["Store listing for \(output.packageName):", render(details: output.details)]
        guard !output.listings.isEmpty else {
            lines.append("No localized listings.")
            return lines.joined(separator: "\n")
        }
        let cut = output.listings.count > 1
        lines.append("Listings (\(output.listings.count) language\(output.listings.count == 1 ? "" : "s")):")
        for listing in output.listings {
            let language = listing.language ?? output.language ?? "?"
            let isDefault = language.caseInsensitiveCompare(output.details.defaultLanguage ?? "") == .orderedSame
            lines.append("- \(language)\(isDefault ? " (default)" : "")")
            lines.append("    title: \(listing.title ?? "—")")
            lines.append("    short description: \(listing.shortDescription ?? "—")")
            if let full = listing.fullDescription, !full.isEmpty {
                let shown = cut ? preview(full, limit: maxListingTextPreview) : full
                lines.append("    full description (\(full.count) characters):")
                for line in shown.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines.append("      \(line)")
                }
            } else {
                lines.append("    full description: —")
            }
            if let video = listing.video, !video.isEmpty { lines.append("    video: \(video)") }
            if let counts = output.imageCounts?[language] {
                let present = GooglePlayImageType.allCases.compactMap { type in
                    counts[type.rawValue].flatMap { $0 > 0 ? "\(type.rawValue) \($0)" : nil }
                }
                lines.append("    images: \(present.isEmpty ? "none" : present.joined(separator: ", "))")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func render(images output: ToolOutput.Images) -> String {
        var lines = ["Images of the \(output.language) listing of \(output.packageName):"]
        for set in output.imageSets {
            lines.append("- \(set.imageType): \(set.images.isEmpty ? "none" : "\(set.images.count)")")
            for image in set.images {
                lines.append("    id \(image.id ?? "?")  sha256=\(image.sha256 ?? "—")  \(image.url ?? "")")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func render(trackAudience output: ToolOutput.TrackAudience) -> String {
        var lines = ["Track '\(output.track)' of \(output.packageName):"]
        if let testers = output.testers {
            let groups = testers.googleGroups ?? []
            lines.append(
                "Tester Google Groups (\(groups.count))\(groups.isEmpty ? "" : ": " + groups.joined(separator: ", "))")
        } else if let reason = output.unavailable?["testers"] {
            lines.append("Tester Google Groups: unavailable (\(reason))")
        }
        if let availability = output.countryAvailability {
            if availability.syncWithProduction == true {
                lines.append("Country availability: synced with production")
            } else {
                let codes = (availability.countries ?? []).compactMap(\.countryCode)
                lines.append(
                    "Country availability: \(codes.count) countr\(codes.count == 1 ? "y" : "ies")"
                        + "\(codes.isEmpty ? "" : ": " + codes.joined(separator: ", ")); rest of world: "
                        + (availability.restOfWorld == true ? "yes" : "no"))
            }
        } else if let reason = output.unavailable?["countryAvailability"] {
            lines.append("Country availability: unavailable (\(reason))")
        }
        return lines.joined(separator: "\n")
    }

    static func render(listingsUpdate output: ToolOutput.ListingsUpdate, requested: [GooglePlayListing]) -> String {
        var lines = ["Committed edit \(output.editId) for \(output.packageName):"]
        for (change, listing) in zip(output.changes, requested) {
            let fields = [
                ("title", listing.title), ("shortDescription", listing.shortDescription),
                ("fullDescription", listing.fullDescription), ("video", listing.video),
            ].compactMap { $0.1 == nil ? nil : $0.0 }
            lines.append("- \(change.language): \(change.action.rawValue) (\(fields.joined(separator: ", ")))")
        }
        return lines.joined(separator: "\n")
    }

    static func render(imagesUpload output: ToolOutput.ImagesUpload) -> String {
        var lines = [
            "Committed edit \(output.editId) for \(output.packageName): \(output.uploaded.count) \(output.imageType) "
                + "image(s) uploaded to the \(output.language) listing."
        ]
        if !output.deleted.isEmpty {
            lines.append("Replaced \(output.deleted.count) existing image(s): \(output.deleted.compactMap(\.id).joined(separator: ", "))")
        }
        for upload in output.uploaded {
            lines.append("- \(upload.fileName): id \(upload.image?.id ?? "?")  sha256=\(upload.image?.sha256 ?? "—")")
        }
        return lines.joined(separator: "\n")
    }
}
