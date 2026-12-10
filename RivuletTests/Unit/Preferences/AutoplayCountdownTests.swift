// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2026 Bain Gurley

import XCTest
@testable import Rivulet

final class AutoplayCountdownTests: XCTestCase {
    func testDefaultMigrationAndSubsequentSelection() throws {
        let suite = "AutoplayCountdownTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AutoplayCountdown.current(defaults: defaults), .immediate)
        defaults.set(20, forKey: AutoplayCountdown.storageKey)
        AutoplayCountdown.migrateImmediate(defaults: defaults)
        XCTAssertEqual(AutoplayCountdown.current(defaults: defaults), .immediate)
        XCTAssertEqual(defaults.integer(forKey: AutoplayCountdown.storageKey), 5)
        XCTAssertEqual(defaults.string(forKey: AutoplayCountdown.modeKey), "immediate")
        AutoplayCountdown.set(.off, defaults: defaults)
        AutoplayCountdown.migrateImmediate(defaults: defaults)
        XCTAssertEqual(AutoplayCountdown.current(defaults: defaults), .off)
    }

    func testEveryChoiceRoundTripsAndLegacyKeyIsAlwaysSeconds() throws {
        let suite = "AutoplayCountdownTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for choice in AutoplayCountdown.allCases {
            AutoplayCountdown.set(choice, defaults: defaults)
            XCTAssertEqual(AutoplayCountdown.current(defaults: defaults), choice)
            XCTAssertTrue([0, 5, 10, 20].contains(defaults.integer(forKey: AutoplayCountdown.storageKey)))
        }
        defaults.removeObject(forKey: AutoplayCountdown.modeKey)
        defaults.set(999, forKey: AutoplayCountdown.storageKey)
        XCTAssertEqual(AutoplayCountdown.current(defaults: defaults), .fiveSeconds)
    }
}
