import Crypto
import Foundation
import GoogleAuthKit
import Logging
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

private let downloadLogger = Logger(label: "GooglePlayKit.Download")

/// Media downloads (`alt=media`) written straight to a local file.
///
/// A download never returns the file's content: it streams the body into a temporary file beside
/// the destination, hashing as it goes, and moves it into place only when the whole body arrived
/// within the size limit. The caller gets the path, the byte count, and the SHA-256.
///
/// ## Redirects
/// The request carries the publishing token. It is sent through a private `URLSession` built from
/// the client's session configuration, whose delegate decides every redirect: only an `https`
/// redirect to a Google host (`*.googleapis.com`, `*.googleusercontent.com`) is followed, the
/// `Authorization` header is removed whenever the host changes, and any other redirect is refused
/// and reported. After the transfer the final URL is checked again, so nothing is written from a
/// host outside that list.
extension GooglePlayClient {

    /// The largest file a download writes, in bytes (4 GiB). Google documents no size for
    /// generated or system APKs; the bound keeps a runaway response from filling the disk.
    public static let mediaDownloadByteLimit = 4_294_967_296

    /// How much of a failed download's response body is kept for the error message.
    static let downloadErrorBodyLimit = 65_536

    /// The host suffixes a download may be redirected to.
    static let downloadRedirectHostSuffixes = ["googleapis.com", "googleusercontent.com"]

    /// Whether `url` is an `https` URL on a Google host a download may be served from.
    static func isAllowedDownloadHost(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return downloadRedirectHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The request to follow for a redirect, or `nil` to refuse it.
    ///
    /// Refused unless the target is ``isAllowedDownloadHost(_:)``. The `Authorization` header is
    /// kept only when the host is unchanged: a signed storage URL does not need the token, and no
    /// other host should see it.
    static func redirectedDownloadRequest(_ proposed: URLRequest, from original: URL) -> URLRequest? {
        guard isAllowedDownloadHost(proposed.url) else { return nil }
        var request = proposed
        if proposed.url?.host?.lowercased() != original.host?.lowercased() {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Checks where a download may be written, before any request is sent.
    ///
    /// - Parameters:
    ///   - path: An absolute path. Its directory must already exist.
    ///   - overwrite: Whether an existing file at `path` may be replaced. A directory never may.
    ///   - requiredExtension: When set, the file name must end in this extension (case-insensitive).
    /// - Returns: The standardized file URL.
    public static func checkedDownloadDestination(
        _ path: String, overwrite: Bool, requiredExtension: String? = nil
    ) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.hasSuffix("/") else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: download path '\(path)' must be an absolute path to a file, such as /tmp/app.apk.")
        }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        if let requiredExtension, url.pathExtension.lowercased() != requiredExtension.lowercased() {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: download path '\(url.path)' must end in .\(requiredExtension).")
        }
        let directory = url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: the directory '\(directory.path)' does not exist; create it first.")
        }
        guard FileManager.default.isWritableFile(atPath: directory.path) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the directory '\(directory.path)' is not writable.")
        }
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw GoogleAPIError.invalidConfiguration(reason: "Google Play: download path '\(url.path)' is a directory.")
            }
            guard overwrite else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Google Play: '\(url.path)' already exists. Choose another path, or allow overwriting it.")
            }
        }
        return url
    }

    /// Downloads the media at `path` (a request path under the API's version prefix) into
    /// `destination`, checked with ``checkedDownloadDestination(_:overwrite:requiredExtension:)``.
    ///
    /// A `GET`, but never retried: a repeated transfer of a large file is better reported than
    /// silently restarted.
    func downloadMedia(
        _ path: String, to destination: URL, overwrite: Bool, maxBytes: Int = mediaDownloadByteLimit
    ) async throws -> GooglePlayDownloadedFile {
        guard let url = URL(string: "\(Self.baseURL)\(path)?alt=media") else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: invalid download URL for path '\(Self.loggablePath(path))'")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 10 minutes, like uploads: generated APKs can be large.
        request.timeoutInterval = 600
        request = try await authorized(request)

        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: could not create a file in '\(destination.deletingLastPathComponent().path)'.")
        }
        let loggable = Self.loggablePath(path)
        downloadLogger.info("Downloading \(loggable) to \(destination.lastPathComponent)")
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            let delegate = MediaDownloadDelegate(original: url, handle: handle, maxBytes: maxBytes, path: loggable)
            let downloadSession = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
            defer { downloadSession.finishTasksAndInvalidate() }
            let task = downloadSession.dataTask(with: request)
            let transferred = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.start(continuation)
                    task.resume()
                }
            } onCancel: {
                // Never `task.cancel()` here: on swift-corelibs-foundation it waits on the
                // session's work queue while the runtime holds this task's status lock.
                CancellationSafeRequest.cancel(task)
            }
            try Self.moveDownload(from: temporary, to: destination, overwrite: overwrite)
            downloadLogger.info("Downloaded \(transferred.byteCount) bytes from \(loggable) to \(destination.lastPathComponent)")
            return GooglePlayDownloadedFile(path: destination.path, byteCount: transferred.byteCount, sha256: transferred.sha256)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            downloadLogger.error("Download of \(loggable) failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// Moves a finished download into place, refusing to replace a file unless `overwrite`.
    private static func moveDownload(from temporary: URL, to destination: URL, overwrite: Bool) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                guard overwrite else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: "Google Play: '\(destination.path)' appeared during the download; it was left unchanged.")
                }
                // rename(2) replaces the file in one step; the temporary file sits in the same
                // directory, so both are on one file system. FileManager.replaceItemAt fails on
                // Linux when the replacement is a plain file.
                guard rename(temporary.path, destination.path) == 0 else {
                    let reason = String(cString: strerror(errno))
                    throw GoogleAPIError.invalidConfiguration(
                        reason: "Google Play: could not replace '\(destination.path)': \(reason)")
                }
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch let error as GoogleAPIError {
            throw error
        } catch {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: could not write '\(destination.path)': \(error.localizedDescription)")
        }
    }
}

/// What a finished transfer reports.
struct MediaTransfer: Sendable {
    let byteCount: Int
    let sha256: String
}

/// Streams one download into a file handle, enforcing the size limit and the redirect policy.
///
/// The session calls it on one serial queue; the state is still behind a lock so the type is
/// `Sendable` without exceptions.
final class MediaDownloadDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var handle: FileHandle?
        var hasher = SHA256()
        var byteCount = 0
        var errorBody = Data()
        var failure: GoogleAPIError?
        var refusedRedirect: String?
        var continuation: CheckedContinuation<MediaTransfer, any Error>?
        /// The result of a transfer that completed before ``start(_:)`` stored a continuation,
        /// as one cancelled before it began can.
        var outcome: Result<MediaTransfer, GoogleAPIError>?
    }

    private let state: Mutex<State>
    private let original: URL
    private let maxBytes: Int
    private let path: String

    init(original: URL, handle: FileHandle, maxBytes: Int, path: String) {
        self.state = Mutex(State(handle: handle))
        self.original = original
        self.maxBytes = maxBytes
        self.path = path
    }

    /// Hands over the continuation the transfer's result resumes, resuming it at once when the
    /// transfer has already completed.
    func start(_ continuation: CheckedContinuation<MediaTransfer, any Error>) {
        let finished: Result<MediaTransfer, GoogleAPIError>? = state.withLock { state in
            guard let outcome = state.outcome else {
                state.continuation = continuation
                return nil
            }
            return outcome
        }
        if let finished {
            continuation.resume(with: finished.mapError { $0 as any Error })
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @Sendable @escaping (URLRequest?) -> Void
    ) {
        let next = GooglePlayClient.redirectedDownloadRequest(request, from: original)
        if next == nil {
            let host = request.url?.host ?? "an unknown host"
            state.withLock { $0.refusedRedirect = "\(request.url?.scheme ?? "?")://\(host)" }
        }
        completionHandler(next)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @Sendable @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        let isSuccess = http.map { (200...299).contains($0.statusCode) } ?? false
        if isSuccess, response.expectedContentLength > Int64(maxBytes) {
            fail(.invalidConfiguration(reason: tooLarge("announced \(response.expectedContentLength) bytes")))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let status = (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let isSuccess = (200...299).contains(status)
        let cancel: Bool = state.withLock { state in
            guard state.failure == nil else { return true }
            guard isSuccess else {
                let room = GooglePlayClient.downloadErrorBodyLimit - state.errorBody.count
                if room > 0 { state.errorBody.append(data.prefix(room)) }
                return false
            }
            guard GooglePlayClient.isAllowedDownloadHost(dataTask.currentRequest?.url ?? original) else {
                state.failure = .apiError(statusCode: 0, body: "Download of \(path) was served from a host that is not Google's.")
                return true
            }
            state.byteCount += data.count
            guard state.byteCount <= maxBytes else {
                state.failure = .invalidConfiguration(reason: tooLarge("sent more than \(maxBytes) bytes"))
                return true
            }
            state.hasher.update(data: data)
            do {
                try state.handle?.write(contentsOf: data)
            } catch {
                state.failure = .invalidConfiguration(
                    reason: "Google Play: could not write the download: \(error.localizedDescription)")
                return true
            }
            return false
        }
        if cancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let http = task.response as? HTTPURLResponse
        let finalURL = http?.url ?? task.currentRequest?.url
        let resumable: (CheckedContinuation<MediaTransfer, any Error>, Result<MediaTransfer, GoogleAPIError>)? =
            state.withLock { state in
                try? state.handle?.close()
                state.handle = nil
                let settled = outcome(of: &state, error: error, http: http, finalURL: finalURL)
                // Settled under the same lock `start(_:)` takes, so the result is either handed
                // to a stored continuation or kept for the one `start(_:)` is about to store.
                guard let continuation = state.continuation else {
                    state.outcome = settled
                    return nil
                }
                state.continuation = nil
                return (continuation, settled)
            }
        if let (continuation, outcome) = resumable {
            continuation.resume(with: outcome.mapError { $0 as any Error })
        }
    }

    /// What the finished transfer amounts to, given the state the callbacks left behind.
    private func outcome(
        of state: inout State, error: (any Error)?, http: HTTPURLResponse?, finalURL: URL?
    ) -> Result<MediaTransfer, GoogleAPIError> {
        if let failure = state.failure { return .failure(failure) }
        if let refused = state.refusedRedirect {
            return .failure(
                .apiError(
                    statusCode: http?.statusCode ?? 0,
                    body: "Google redirected the download of \(path) to \(refused), which is not a Google host; "
                        + "the redirect was refused and nothing was written."))
        }
        if let error {
            let reason = "Download of \(path) failed: \(error.localizedDescription)"
            return .failure(.apiError(statusCode: 0, body: reason))
        }
        guard let http else {
            return .failure(.apiError(statusCode: 0, body: "No HTTP response received for '\(path)'"))
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: state.errorBody, encoding: .utf8) ?? "(empty)"
            return .failure(.apiError(statusCode: http.statusCode, body: body))
        }
        guard GooglePlayClient.isAllowedDownloadHost(finalURL ?? original) else {
            return .failure(.apiError(statusCode: 0, body: "Download of \(path) was served from a host that is not Google's."))
        }
        let digest = state.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .success(MediaTransfer(byteCount: state.byteCount, sha256: digest))
    }

    private func fail(_ error: GoogleAPIError) {
        state.withLock { state in
            if state.failure == nil { state.failure = error }
        }
    }

    private func tooLarge(_ detail: String) -> String {
        "Google Play: the download of \(path) \(detail); the limit is \(maxBytes) bytes. Nothing was written."
    }
}
