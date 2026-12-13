// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

final class CurrentBuildTests: XCTestCase {
    func testCurrentAnswerNamesChangedFiles() {
        let none = currentAnswer(changed: [])
        XCTAssertEqual(none["current"] as? Bool, true)
        XCTAssertEqual(none["count"] as? Int, 0)
        let some = currentAnswer(changed: (1...25).map { "F\($0).swift" })
        XCTAssertEqual(some["current"] as? Bool, false)
        XCTAssertEqual(some["count"] as? Int, 25)
        XCTAssertEqual((some["changed"] as? [String])?.count, 20)
    }

    func testStaleBuildMessageNamesFilesAndMissingBuild() {
        let stale = TestEngine.staleBuildMessage(count: 5, shown: ["A.swift", "B.swift", "C.swift"])
        XCTAssertTrue(stale.contains("5 changed: A.swift, B.swift, C.swift, ..."))
        XCTAssertTrue(stale.contains("--no-build"))
        XCTAssertFalse(TestEngine.staleBuildMessage(count: 1, shown: ["A.swift"]).contains("..."))
        XCTAssertTrue(TestEngine.staleBuildMessage(count: 1, shown: [BuildState.noRecord]).contains("no build to test"))
    }
}
