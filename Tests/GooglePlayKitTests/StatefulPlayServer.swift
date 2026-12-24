import Foundation
import GooglePlayKit
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A small stand-in for Play's edit model that keeps state, unlike a canned response.
///
/// An edit starts as a copy of the live tracks. A `PUT` replaces a track inside its edit, so a later
/// `GET` in that edit returns what was written, and only a commit makes it live. A request naming
/// an edit that was deleted or committed answers `404`.
final class StatefulPlayServer: Sendable {
    /// What a commit does, and what it answers.
    enum Commit: Sendable {
        case applies
        case refused(status: Int)
        /// The changes go live, but the caller sees a server error.
        case appliesThenFails(status: Int)
        /// The changes go live, but the caller's connection times out.
        case appliesThenTimesOut
    }

    private struct State {
        var live: [String: GooglePlayTrack]
        var edits: [String: [String: GooglePlayTrack]] = [:]
        var editCount = 0
    }

    /// The version code Play gives any bundle uploaded here.
    static let uploadedVersionCode = 42

    private let state: Mutex<State>
    private let commit: Commit

    init(_ tracks: [String: [GooglePlayRelease]], commit: Commit = .applies) {
        let live = tracks.map { ($0.key, GooglePlayTrack(track: $0.key, releases: $0.value)) }
        state = Mutex(State(live: Dictionary(uniqueKeysWithValues: live)))
        self.commit = commit
    }

    /// The releases users can get from `track`: what the last commit left there.
    func liveReleases(on track: String) -> [GooglePlayRelease] {
        state.withLock { $0.live[track]?.releases ?? [] }
    }

    /// The edits that were neither committed nor deleted.
    var openEdits: [String] { state.withLock { $0.edits.keys.sorted() } }

    func client() -> (client: GooglePlayClient, sessionID: String) {
        let (session, sessionID) = session()
        return (GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate), sessionID)
    }

    func session() -> (session: URLSession, sessionID: String) {
        makeMockSession { [self] request in answer(request) }
    }

    private func answer(_ request: URLRequest) -> MockHTTPResponse {
        let method = request.httpMethod ?? "GET"
        let body = sentBody(request)
        // …/applications/{package}/edits[/{edit}[:commit][/{collection}[/{name}]]]
        let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
        guard let editsIndex = parts.firstIndex(of: "edits") else { return .error(statusCode: 404, body: "no edits") }
        let rest = Array(parts[(editsIndex + 1)...])

        return state.withLock { state in
            guard let first = rest.first else {
                state.editCount += 1
                let id = "edit-\(state.editCount)"
                state.edits[id] = state.live
                return .json(#"{"id":"\#(id)"}"#)
            }
            let edit = first.replacingOccurrences(of: ":commit", with: "")
            guard let tracks = state.edits[edit] else { return .error(statusCode: 404, body: "no edit \(edit)") }

            if first.hasSuffix(":commit") {
                if case .refused(let status) = commit { return .error(statusCode: status, body: "refused") }
                state.live = tracks
                state.edits[edit] = nil
                switch commit {
                case .appliesThenFails(let status): return .error(statusCode: status, body: "unavailable")
                case .appliesThenTimesOut: return .failure()
                case .applies, .refused: return .json(#"{"id":"\#(edit)"}"#)
                }
            }
            switch (method, rest.count > 1 ? rest[1] : "") {
            case ("DELETE", ""):
                state.edits[edit] = nil
                return .empty()
            case ("GET", "tracks") where rest.count == 3:
                guard let track = tracks[rest[2]], let data = try? JSONEncoder().encode(track) else {
                    return .error(statusCode: 404, body: "no track \(rest[2])")
                }
                return MockHTTPResponse(statusCode: 200, body: data)
            case ("PUT", "tracks") where rest.count == 3:
                guard let body, let track = try? JSONDecoder().decode(GooglePlayTrack.self, from: body) else {
                    return .error(statusCode: 400, body: "not a track")
                }
                state.edits[edit]?[rest[2]] = track
                return MockHTTPResponse(statusCode: 200, body: body)
            case ("POST", "bundles"):
                return .json(#"{"versionCode":\#(Self.uploadedVersionCode)}"#)
            case ("POST", "apks") where rest.last == "externallyHosted":
                return body.map { MockHTTPResponse(statusCode: 200, body: $0) } ?? .error(statusCode: 400)
            default:
                return .error(statusCode: 404, body: "unexpected \(method) \(rest.joined(separator: "/"))")
            }
        }
    }
}

/// The request body, read from the stream URLSession turns it into before a protocol sees it.
func sentBody(_ request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return data
}
