// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import Foundation

/// A direct play that stopped because its server went away (a restart, a move to another host)
/// waits for that server and plays on from the same place. Kicking or changing route in the
/// meantime only loses the place: there is nobody to answer the new request either.
nonisolated enum ServerReturnWait {
    /// Twice the longest host loss measured on a Plex server that moves by itself (4 min 50 s).
    static let limit: Duration = .seconds(600)
    static let interval: Duration = .seconds(2)

    struct GaveUp: Error {}

    /// No answer, or a proxy answering for a server that is not there. Any other status is the
    /// server's own answer, which waiting does not change.
    static func isAway(status: Int?) -> Bool {
        guard let status else { return true }
        return (502...504).contains(status)
    }

    /// Asks for the first bytes of the very file that stopped. A question cut short (a pause, the app
    /// leaving the front) has no answer, which is not an absent server.
    static func isAway(url: URL, headers: [String: String]) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(StreamBodyClassifier.probeRangeHeader, forHTTPHeaderField: "Range")
        let answer = try? await StreamBodyProbe.sample(request)
        return !Task.isCancelled && isAway(status: answer?.1.statusCode)
    }

    /// Returns once `resume` succeeds. A resume that fails because the server left again goes back
    /// to waiting; one that fails while the server answers is a real failure and is thrown.
    @MainActor
    static func run(limit: Duration = limit, interval: Duration = interval,
                    isAway: @MainActor () async -> Bool, resume: @MainActor () async throws -> Void) async throws {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: interval)
            guard await !isAway() else { continue }
            try Task.checkCancellation()
            do {
                return try await resume()
            } catch {
                guard !(error is CancellationError), await isAway() else { throw error }
            }
        }
        throw GaveUp()
    }
}
