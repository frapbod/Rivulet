// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import XCTest
@testable import Rivulet

/// A direct play whose server restarts waits for it and resumes once, instead of failing.
@MainActor
final class ServerReturnWaitTests: XCTestCase {
    private struct Broken: Error {}

    func test_noAnswerAndGatewayErrorsMeanAway() {
        XCTAssertTrue(ServerReturnWait.isAway(status: nil))
        for status in [502, 503, 504] { XCTAssertTrue(ServerReturnWait.isAway(status: status), "\(status)") }
    }

    func test_theServersOwnAnswersAreNotAway() {
        for status in [200, 206, 401, 403, 404, 429, 500] {
            XCTAssertFalse(ServerReturnWait.isAway(status: status), "\(status)")
        }
    }

    func test_cancelledQuestionIsNotAnAbsentServer() async {
        let away = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ServerReturnWait.isAway(url: URL(string: "http://127.0.0.1:9/file.mkv")!, headers: [:])
        }.value
        XCTAssertFalse(away)
    }

    func test_resumesOnceAfterTheServerReturns() async throws {
        var answers = [true, true, true, false]
        var resumes = 0
        try await ServerReturnWait.run(interval: .milliseconds(1)) {
            answers.removeFirst()
        } resume: {
            resumes += 1
        }
        XCTAssertEqual(resumes, 1)
        XCTAssertTrue(answers.isEmpty, "resumed before the server answered")
    }

    func test_serverLeavingDuringTheResume_goesBackToWaiting() async throws {
        var answers = [false, true, true, false]
        var resumes = 0
        try await ServerReturnWait.run(interval: .milliseconds(1)) {
            answers.removeFirst()
        } resume: {
            resumes += 1
            if resumes == 1 { throw Broken() }
        }
        XCTAssertEqual(resumes, 2)
    }

    func test_resumeFailingWhileTheServerAnswers_isTheFailure() async {
        do {
            try await ServerReturnWait.run(interval: .milliseconds(1)) { false } resume: { throw Broken() }
            XCTFail("expected the resume's own error")
        } catch {
            XCTAssertTrue(error is Broken, "\(error)")
        }
    }

    func test_serverThatNeverReturns_givesUpAtTheLimit() async {
        do {
            try await ServerReturnWait.run(limit: .milliseconds(50), interval: .milliseconds(5)) { true } resume: {
                XCTFail("resumed with no server")
            }
            XCTFail("expected to give up")
        } catch {
            XCTAssertTrue(error is ServerReturnWait.GaveUp, "\(error)")
        }
    }

    func test_leavingThePlayerEndsTheWait() async {
        let wait = Task { @MainActor in
            try await ServerReturnWait.run(interval: .milliseconds(5)) { true } resume: { XCTFail("resumed") }
        }
        wait.cancel()
        let result = await wait.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }
}
