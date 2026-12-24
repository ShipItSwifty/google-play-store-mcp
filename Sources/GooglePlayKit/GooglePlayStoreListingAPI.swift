import Foundation
import GoogleAuthKit
import Logging

private let storeLogger = Logger(label: "GooglePlayKit.StoreListing")

/// Store presence: localized listings, listing images, app details, track testers, track country
/// availability, and the Data safety declaration.
///
/// Two layers, like the rest of the client. The edit-scoped methods (they take an `editId`) map
/// one-to-one onto Play's `edits.listings`, `edits.images`, `edits.details`, `edits.testers`, and
/// `edits.countryavailability` methods, for callers managing their own edit. The others open
/// their own edit: reads inside ``withReadOnlyEdit(packageName:_:)`` (never committed), writes
/// inside ``withCommittedEdit(packageName:options:_:)`` (deleted again if the change fails).
extension GooglePlayClient {

    /// The largest image `edits.images.upload` accepts, in bytes: the `maxSize` (15 MiB) Google's
    /// discovery document gives for the method.
    public static let imageUploadByteLimit = 15_728_640

    /// The largest Data safety CSV ``uploadDataSafetyLabels(packageName:csvFileURL:)`` reads, in
    /// bytes. Google documents no limit; Play's template is far smaller than this.
    public static let dataSafetyCSVByteLimit = 1_048_576

    /// How many image listings a store presence read keeps in flight at once.
    static let maxConcurrentImageReads = 8

    // MARK: - Paths

    func listingsPath(_ packageName: String, _ editId: String) throws -> String {
        try editPath(packageName, editId, "/listings")
    }

    func listingPath(_ packageName: String, _ editId: String, _ language: String) throws -> String {
        try listingsPath(packageName, editId) + "/" + Self.pathSegment(language, name: "language")
    }

    func imagesPath(
        _ packageName: String, _ editId: String, _ language: String, _ imageType: GooglePlayImageType
    ) throws -> String {
        try listingPath(packageName, editId, language) + "/" + imageType.rawValue
    }

    // MARK: - Listings (edit-scoped)

    /// Every localized listing in an edit (`edits.listings.list`).
    public func listListings(packageName: String, editId: String) async throws -> [GooglePlayListing] {
        let response: GooglePlayListingsResponse = try await get(try listingsPath(packageName, editId))
        return response.listings ?? []
    }

    /// One language's listing (`edits.listings.get`).
    public func getListing(packageName: String, editId: String, language: String) async throws -> GooglePlayListing {
        try await get(try listingPath(packageName, editId, language))
    }

    /// Changes only the fields set on `listing` (`edits.listings.patch`). Never retried.
    public func patchListing(
        packageName: String, editId: String, language: String, listing: GooglePlayListing
    ) async throws -> GooglePlayListing {
        try await patch(try listingPath(packageName, editId, language), body: listing)
    }

    /// Creates or replaces a language's listing (`edits.listings.update`). Retried, since a `PUT`
    /// is safe to repeat.
    public func updateListing(
        packageName: String, editId: String, language: String, listing: GooglePlayListing
    ) async throws -> GooglePlayListing {
        try await put(try listingPath(packageName, editId, language), body: listing)
    }

    /// Deletes one language's listing (`edits.listings.delete`).
    public func deleteListing(packageName: String, editId: String, language: String) async throws {
        try await delete(try listingPath(packageName, editId, language))
    }

    /// Deletes every localized listing in the edit (`edits.listings.deleteall`).
    public func deleteAllListings(packageName: String, editId: String) async throws {
        try await delete(try listingsPath(packageName, editId))
    }

    // MARK: - Images (edit-scoped)

    /// The images of one type in one language (`edits.images.list`).
    public func listImages(
        packageName: String, editId: String, language: String, imageType: GooglePlayImageType
    ) async throws -> [GooglePlayImage] {
        let response: GooglePlayImagesResponse = try await get(try imagesPath(packageName, editId, language, imageType))
        return response.images ?? []
    }

    /// Uploads one image (`edits.images.upload`), streaming the file. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - editId: The open edit to upload into.
    ///   - language: The listing's BCP 47 language tag, such as `en-US`.
    ///   - imageType: Which kind of image, such as phone screenshots or the feature graphic.
    ///   - file: A file checked by ``checkedImageFile(at:)``, which sets the content type.
    ///   - aiGeneratedState: The developer's attestation of whether the image is AI-generated.
    ///     `nil` sends nothing, leaving Play's default.
    @discardableResult
    public func uploadImage(
        packageName: String,
        editId: String,
        language: String,
        imageType: GooglePlayImageType,
        file: GooglePlayImageFile,
        aiGeneratedState: GooglePlayAIGeneratedState? = nil
    ) async throws -> GooglePlayImage? {
        let path = try imagesPath(packageName, editId, language, imageType)
        let data = try await uploadFile(
            path: path, fileURL: file.url, contentType: file.format.contentType,
            query: aiGeneratedState.map { "aiGeneratedState=\($0.rawValue)" } ?? "")
        do {
            return try JSONDecoder().decode(GooglePlayImageUploadResponse.self, from: data).image
        } catch {
            throw GoogleAPIError.decodingFailed(path: path, type: "GooglePlayImageUploadResponse", underlying: error)
        }
    }

    /// Deletes one image (`edits.images.delete`).
    public func deleteImage(
        packageName: String, editId: String, language: String, imageType: GooglePlayImageType, imageId: String
    ) async throws {
        let path = try imagesPath(packageName, editId, language, imageType)
        try await delete(path + "/" + Self.pathSegment(imageId, name: "imageId"))
    }

    /// Deletes every image of one type in one language (`edits.images.deleteall`), returning
    /// what Play removed.
    @discardableResult
    public func deleteAllImages(
        packageName: String, editId: String, language: String, imageType: GooglePlayImageType
    ) async throws -> [GooglePlayImage] {
        let response: GooglePlayImagesDeleteAllResponse? = try await deleteReturning(
            try imagesPath(packageName, editId, language, imageType))
        return response?.deleted ?? []
    }

    // MARK: - App details (edit-scoped)

    /// The app's details (`edits.details.get`).
    public func getAppDetails(packageName: String, editId: String) async throws -> GooglePlayAppDetails {
        try await get(try editPath(packageName, editId, "/details"))
    }

    /// Changes only the fields set on `details` (`edits.details.patch`). Never retried.
    public func patchAppDetails(
        packageName: String, editId: String, details: GooglePlayAppDetails
    ) async throws -> GooglePlayAppDetails {
        try await patch(try editPath(packageName, editId, "/details"), body: details)
    }

    /// Replaces the app's details (`edits.details.update`). Fields left `nil` are not sent, so
    /// Play may clear them.
    public func updateAppDetails(
        packageName: String, editId: String, details: GooglePlayAppDetails
    ) async throws -> GooglePlayAppDetails {
        try await put(try editPath(packageName, editId, "/details"), body: details)
    }

    // MARK: - Testers and country availability (edit-scoped)

    func testersPath(_ packageName: String, _ editId: String, _ track: String) throws -> String {
        try editPath(packageName, editId, "/testers/" + Self.pathSegment(track, name: "track"))
    }

    /// A track's tester Google Groups (`edits.testers.get`).
    public func getTesters(packageName: String, editId: String, track: String) async throws -> GooglePlayTesters {
        try await get(try testersPath(packageName, editId, track))
    }

    /// Changes a track's testers (`edits.testers.patch`). Never retried.
    public func patchTesters(
        packageName: String, editId: String, track: String, testers: GooglePlayTesters
    ) async throws -> GooglePlayTesters {
        try await patch(try testersPath(packageName, editId, track), body: testers)
    }

    /// Replaces a track's testers (`edits.testers.update`).
    public func updateTesters(
        packageName: String, editId: String, track: String, testers: GooglePlayTesters
    ) async throws -> GooglePlayTesters {
        try await put(try testersPath(packageName, editId, track), body: testers)
    }

    /// Where a track's artifacts are available (`edits.countryavailability.get`).
    public func getCountryAvailability(
        packageName: String, editId: String, track: String
    ) async throws -> GooglePlayTrackCountryAvailability {
        try await get(try editPath(packageName, editId, "/countryAvailability/" + Self.pathSegment(track, name: "track")))
    }

    // MARK: - Reads in their own edit

    /// App details, localized listings, and (optionally) every listing image, from one
    /// throwaway edit.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - language: Read only this language's listing (and images). `nil` reads every language.
    ///   - includeImages: Also list the images of every type for each language read. That is one
    ///     request per language and image type, at most `maxConcurrentImageReads` at a time.
    public func storePresence(
        packageName: String,
        language: String? = nil,
        includeImages: Bool = true
    ) async throws -> GooglePlayStorePresence {
        if let language { _ = try Self.pathSegment(language, name: "language") }
        storeLogger.info("Reading store presence for \(packageName)")
        let presence = try await withReadOnlyEdit(packageName: packageName) { editId in
            async let details = getAppDetails(packageName: packageName, editId: editId)
            let listings: [GooglePlayListing]
            if let language {
                listings = [try await getListing(packageName: packageName, editId: editId, language: language)]
            } else {
                listings = try await listListings(packageName: packageName, editId: editId)
            }
            var images: [String: [GooglePlayImageType: [GooglePlayImage]]]?
            if includeImages {
                let languages = listings.compactMap { $0.language ?? language }
                images = try await fetchImages(
                    packageName: packageName, editId: editId,
                    pairs: languages.flatMap { language in GooglePlayImageType.allCases.map { (language, $0) } })
            }
            return GooglePlayStorePresence(details: try await details, listings: listings, images: images)
        }
        storeLogger.info("Read store presence for \(packageName): \(presence.listings.count) listings")
        return presence
    }

    /// The images of one language, for one type or (with `imageType` `nil`) every type, from one
    /// throwaway edit.
    public func images(
        packageName: String,
        language: String,
        imageType: GooglePlayImageType? = nil
    ) async throws -> [GooglePlayImageType: [GooglePlayImage]] {
        _ = try Self.pathSegment(language, name: "language")
        let types = imageType.map { [$0] } ?? GooglePlayImageType.allCases
        return try await withReadOnlyEdit(packageName: packageName) { editId in
            let found = try await fetchImages(
                packageName: packageName, editId: editId, pairs: types.map { (language, $0) })
            return found[language] ?? [:]
        }
    }

    /// A track's tester Google Groups and country availability, from one throwaway edit.
    ///
    /// Play refuses some of these per track (a track that takes no testers, for example). A
    /// `400` or `404` for one part is reported in ``GooglePlayTrackAudience/unavailable`` while
    /// the other part is still returned; the call fails only when both are refused, or on any
    /// other error.
    public func trackAudience(packageName: String, track: String) async throws -> GooglePlayTrackAudience {
        _ = try Self.pathSegment(track, name: "track")
        return try await withReadOnlyEdit(packageName: packageName) { editId in
            async let testers = Self.refusable { try await getTesters(packageName: packageName, editId: editId, track: track) }
            async let availability = Self.refusable {
                try await getCountryAvailability(packageName: packageName, editId: editId, track: track)
            }
            let testersResult = try await testers
            let availabilityResult = try await availability
            var unavailable: [String: String] = [:]
            if case .failure(let error) = testersResult { unavailable["testers"] = Self.refusalReason(error) }
            if case .failure(let error) = availabilityResult {
                unavailable["countryAvailability"] = Self.refusalReason(error)
            }
            if case .failure(let error) = testersResult, case .failure = availabilityResult {
                throw error
            }
            return GooglePlayTrackAudience(
                track: track,
                testers: try? testersResult.get(),
                countryAvailability: try? availabilityResult.get(),
                unavailable: unavailable)
        }
    }

    /// Runs `body`, turning a `400` or `404` from Play into a value rather than an error.
    private static func refusable<T: Sendable>(
        _ body: () async throws -> T
    ) async throws -> Result<T, GoogleAPIError> {
        do {
            return .success(try await body())
        } catch let error as GoogleAPIError {
            if case .apiError(let status, _) = error, status == 400 || status == 404 {
                return .failure(error)
            }
            throw error
        }
    }

    private static func refusalReason(_ error: GoogleAPIError) -> String {
        guard case .apiError(let status, let body) = error else { return error.localizedDescription }
        return "HTTP \(status): \(googleMessage(from: body))"
    }

    /// Lists the images of each (language, type) pair, at most ``maxConcurrentImageReads`` at once.
    private func fetchImages(
        packageName: String,
        editId: String,
        pairs: [(String, GooglePlayImageType)]
    ) async throws -> [String: [GooglePlayImageType: [GooglePlayImage]]] {
        var result: [String: [GooglePlayImageType: [GooglePlayImage]]] = [:]
        try await withThrowingTaskGroup(of: (String, GooglePlayImageType, [GooglePlayImage]).self) { group in
            var inFlight = 0
            for (language, type) in pairs {
                if inFlight >= Self.maxConcurrentImageReads, let done = try await group.next() {
                    result[done.0, default: [:]][done.1] = done.2
                    inFlight -= 1
                }
                group.addTask {
                    let images = try await listImages(
                        packageName: packageName, editId: editId, language: language, imageType: type)
                    return (language, type, images)
                }
                inFlight += 1
            }
            for try await done in group {
                result[done.0, default: [:]][done.1] = done.2
            }
        }
        return result
    }

    // MARK: - Writes in their own edit

    /// Creates or changes the listings of one or more languages in one edit, and commits.
    ///
    /// The edit's current listings are read first. A language that already has a listing is
    /// patched, so only the fields set on its ``GooglePlayListing`` change; a language with none
    /// is created with `edits.listings.update`. Languages match case-insensitively, and an
    /// existing listing keeps the spelling Play uses for its language.
    ///
    /// - Throws: Before any request, when `listings` is empty, a listing has no language or no
    ///   field to change, or a language appears twice.
    public func saveListings(
        packageName: String,
        _ listings: [GooglePlayListing],
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<[GooglePlayListingChange]> {
        let languages = try Self.validatedListingLanguages(listings)
        storeLogger.info("Saving \(listings.count) store listings for \(packageName)")
        let result = try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            let existing = try await listListings(packageName: packageName, editId: editId).compactMap(\.language)
            var changes: [GooglePlayListingChange] = []
            for (listing, language) in zip(listings, languages) {
                if let current = existing.first(where: { $0.caseInsensitiveCompare(language) == .orderedSame }) {
                    var body = listing
                    body.language = current
                    let saved = try await patchListing(
                        packageName: packageName, editId: editId, language: current, listing: body)
                    changes.append(GooglePlayListingChange(language: current, action: .patched, listing: saved))
                } else {
                    let saved = try await updateListing(
                        packageName: packageName, editId: editId, language: language, listing: listing)
                    changes.append(GooglePlayListingChange(language: language, action: .created, listing: saved))
                }
            }
            return GooglePlayCommittedEdit(editId: editId, value: changes)
        }
        storeLogger.info("Committed edit \(result.editId) with \(result.value.count) store listings for \(packageName)")
        return result
    }

    /// The trimmed language of each listing, failing on an empty batch, a listing with no
    /// language or nothing to change, or a repeated language.
    static func validatedListingLanguages(_ listings: [GooglePlayListing]) throws -> [String] {
        guard !listings.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: no listings to save")
        }
        var seen: Set<String> = []
        return try listings.map { listing in
            let language = (listing.language ?? "").trimmingCharacters(in: .whitespaces)
            guard !language.isEmpty else {
                throw GoogleAPIError.invalidConfiguration(reason: "Google Play: every listing needs a language")
            }
            _ = try pathSegment(language, name: "language")
            guard listing.hasContent else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Google Play: the \(language) listing sets no field (title, shortDescription, fullDescription, video)")
            }
            guard seen.insert(language.lowercased()).inserted else {
                throw GoogleAPIError.invalidConfiguration(reason: "Google Play: language \(language) appears more than once")
            }
            return language
        }
    }

    /// Deletes the listings of the given languages in one edit, and commits.
    @discardableResult
    public func removeListings(
        packageName: String,
        languages: [String],
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<[String]> {
        try Self.validateIdentifiers(languages, name: "language")
        storeLogger.info("Deleting \(languages.count) store listings for \(packageName)")
        return try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            for language in languages {
                try await deleteListing(packageName: packageName, editId: editId, language: language)
            }
            return GooglePlayCommittedEdit(editId: editId, value: languages)
        }
    }

    /// Deletes every localized listing in one edit, and commits. The result names the languages
    /// that had a listing when the edit was opened.
    @discardableResult
    public func removeAllListings(
        packageName: String,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<[String]> {
        storeLogger.info("Deleting every store listing for \(packageName)")
        return try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            let languages = try await listListings(packageName: packageName, editId: editId).compactMap(\.language)
            try await deleteAllListings(packageName: packageName, editId: editId)
            return GooglePlayCommittedEdit(editId: editId, value: languages)
        }
    }

    /// Uploads images of one type for one language in one edit, and commits.
    ///
    /// Every file is checked with ``checkedImageFile(at:)`` before the edit is opened.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - language: The listing's BCP 47 language tag, such as `en-US`.
    ///   - imageType: Which kind of image, such as phone screenshots or the feature graphic.
    ///   - files: The image files, at least one, uploaded in this order.
    ///   - aiGeneratedState: The developer's attestation of whether the images are AI-generated,
    ///     applied to every file. `nil` sends nothing, leaving Play's default.
    ///   - replaceExisting: Delete the language's current images of this type first, in the same
    ///     edit, so the listing never commits without them.
    ///   - commitOptions: How the commit treats changes already in review.
    public func uploadImages(
        packageName: String,
        language: String,
        imageType: GooglePlayImageType,
        files: [URL],
        aiGeneratedState: GooglePlayAIGeneratedState? = nil,
        replaceExisting: Bool = false,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayImagesChange> {
        _ = try Self.pathSegment(language, name: "language")
        guard !files.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: no image files to upload")
        }
        let checked = try files.map { try Self.checkedImageFile(at: $0) }
        storeLogger.info("Uploading \(checked.count) \(imageType.rawValue) images for \(packageName)")
        let result = try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            var deleted: [GooglePlayImage] = []
            if replaceExisting {
                deleted = try await deleteAllImages(
                    packageName: packageName, editId: editId, language: language, imageType: imageType)
            }
            var uploaded: [GooglePlayUploadedImage] = []
            for (index, file) in checked.enumerated() {
                await OperationProgress.report?(
                    10 + 80 * Double(index) / Double(checked.count), "Uploading image \(index + 1) of \(checked.count)")
                let image = try await uploadImage(
                    packageName: packageName, editId: editId, language: language, imageType: imageType, file: file,
                    aiGeneratedState: aiGeneratedState)
                uploaded.append(GooglePlayUploadedImage(fileName: file.url.lastPathComponent, image: image))
            }
            return GooglePlayCommittedEdit(
                editId: editId, value: GooglePlayImagesChange(deleted: deleted, uploaded: uploaded))
        }
        storeLogger.info("Committed edit \(result.editId) with \(result.value.uploaded.count) uploaded images")
        return result
    }

    /// Deletes images by id in one edit, and commits.
    @discardableResult
    public func removeImages(
        packageName: String,
        language: String,
        imageType: GooglePlayImageType,
        imageIds: [String],
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<[String]> {
        _ = try Self.pathSegment(language, name: "language")
        try Self.validateIdentifiers(imageIds, name: "imageId")
        storeLogger.info("Deleting \(imageIds.count) \(imageType.rawValue) images for \(packageName)")
        return try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            for imageId in imageIds {
                try await deleteImage(
                    packageName: packageName, editId: editId, language: language, imageType: imageType, imageId: imageId)
            }
            return GooglePlayCommittedEdit(editId: editId, value: imageIds)
        }
    }

    /// Deletes every image of one type in one language in one edit, and commits, returning what
    /// Play removed.
    @discardableResult
    public func removeAllImages(
        packageName: String,
        language: String,
        imageType: GooglePlayImageType,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<[GooglePlayImage]> {
        _ = try Self.pathSegment(language, name: "language")
        storeLogger.info("Deleting every \(imageType.rawValue) image for \(packageName)")
        return try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            let deleted = try await deleteAllImages(
                packageName: packageName, editId: editId, language: language, imageType: imageType)
            return GooglePlayCommittedEdit(editId: editId, value: deleted)
        }
    }

    /// Changes only the app detail fields that are set, in one edit, and commits.
    public func saveAppDetails(
        packageName: String,
        details: GooglePlayAppDetails,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayAppDetails> {
        guard details.hasContent else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: set at least one of defaultLanguage, contactEmail, contactPhone, contactWebsite")
        }
        storeLogger.info("Saving app details for \(packageName)")
        return try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            let saved = try await patchAppDetails(packageName: packageName, editId: editId, details: details)
            return GooglePlayCommittedEdit(editId: editId, value: saved)
        }
    }

    /// Replaces a track's tester Google Groups in one edit, and commits. An empty list removes
    /// every group.
    public func replaceTesters(
        packageName: String,
        track: String,
        googleGroups: [String],
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayTesters> {
        _ = try Self.pathSegment(track, name: "track")
        storeLogger.info("Replacing testers of a track for \(packageName) with \(googleGroups.count) groups")
        return try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
            let saved = try await updateTesters(
                packageName: packageName, editId: editId, track: track,
                testers: GooglePlayTesters(googleGroups: googleGroups))
            return GooglePlayCommittedEdit(editId: editId, value: saved)
        }
    }

    /// Fails unless `values` is non-empty, free of repeats, and each value can be a path segment.
    private static func validateIdentifiers(_ values: [String], name: String) throws {
        guard !values.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: no \(name) values given")
        }
        guard Set(values).count == values.count else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: a \(name) appears more than once")
        }
        for value in values { _ = try pathSegment(value, name: name) }
    }

    // MARK: - Data safety from a file

    /// Uploads a Safety Labels declaration read from a Play-format CSV file.
    ///
    /// The file must be UTF-8 text no larger than ``dataSafetyCSVByteLimit``. See
    /// ``uploadDataSafetyLabels(packageName:safetyLabelsCSV:)``: the upload replaces the
    /// declaration, and the API cannot read it back.
    public func uploadDataSafetyLabels(packageName: String, csvFileURL: URL) async throws {
        let csv = try Self.dataSafetyCSV(at: csvFileURL)
        storeLogger.info("Uploading a Data safety declaration (\(csv.utf8.count) bytes) for \(packageName)")
        try await uploadDataSafetyLabels(packageName: packageName, safetyLabelsCSV: csv)
        storeLogger.info("Uploaded the Data safety declaration for \(packageName)")
    }

    /// The text of a Data safety CSV file, checked for size and encoding.
    public static func dataSafetyCSV(at url: URL) throws -> String {
        let size = try checkedFileSize(at: url, what: "Data safety CSV")
        guard size <= dataSafetyCSVByteLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: the Data safety CSV is \(size) bytes; the limit is \(dataSafetyCSVByteLimit).")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: could not read the Data safety CSV at '\(url.path)': \(error.localizedDescription)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the Data safety CSV is not UTF-8 text")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the Data safety CSV is empty")
        }
        return text
    }

    // MARK: - Local files

    /// The PNG signature: `\x89PNG\r\n\x1a\n`.
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Every JPEG starts with a start-of-image marker followed by another marker.
    static let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]

    /// Checks that `url` names a readable PNG or JPEG image Play can accept.
    ///
    /// The extension (`.png`, `.jpg`, `.jpeg`) and the file's leading bytes must agree on the
    /// format, and the file must be non-empty and at most ``imageUploadByteLimit`` bytes. Play
    /// applies its own dimension and per-type rules on upload.
    public static func checkedImageFile(at url: URL) throws -> GooglePlayImageFile {
        let expected: GooglePlayImageFile.Format
        switch url.pathExtension.lowercased() {
        case "png": expected = .png
        case "jpg", "jpeg": expected = .jpeg
        default:
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: '\(url.lastPathComponent)' is not a .png, .jpg, or .jpeg file.")
        }
        let size = try checkedFileSize(at: url, what: "image")
        guard size > 0 else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: image '\(url.lastPathComponent)' is empty.")
        }
        guard size <= imageUploadByteLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: image '\(url.lastPathComponent)' is \(size) bytes; Play accepts at most \(imageUploadByteLimit).")
        }
        let head = try leadingBytes(of: url, count: pngSignature.count)
        let actual: GooglePlayImageFile.Format? =
            head.starts(with: pngSignature) ? .png : head.starts(with: jpegSignature) ? .jpeg : nil
        guard actual == expected else {
            let found = actual.map { "\($0.rawValue) data" } ?? "neither PNG nor JPEG data"
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: '\(url.lastPathComponent)' is named as \(expected.rawValue) but holds \(found).")
        }
        return GooglePlayImageFile(url: url, format: expected, byteCount: size)
    }

    /// The size of a readable regular file, failing clearly when it is missing, a directory, or
    /// unreadable.
    static func checkedFileSize(at url: URL, what: String) throws -> Int {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: \(what) not found at '\(url.path)'")
        }
        guard !isDirectory.boolValue else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: \(what) path '\(url.path)' is a directory")
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: \(what) at '\(url.path)' is not readable")
        }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = (attributes[.size] as? NSNumber)?.intValue else {
                throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the size of \(what) '\(url.path)' is unknown")
            }
            return size
        } catch let error as GoogleAPIError {
            throw error
        } catch {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: could not inspect \(what) '\(url.path)': \(error.localizedDescription)")
        }
    }

    static func leadingBytes(of url: URL, count: Int) throws -> [UInt8] {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return [UInt8](try handle.read(upToCount: count) ?? Data())
        } catch {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: could not read '\(url.lastPathComponent)': \(error.localizedDescription)")
        }
    }
}
