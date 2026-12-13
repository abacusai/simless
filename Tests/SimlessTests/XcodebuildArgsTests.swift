// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

final class XcodebuildArgsTests: XCTestCase {
    func testBuildActionsAndListingsSkipThePackageUpdateCheck() {
        for args in [["xcodebuild", "build-for-testing", "-scheme", "App"],
                     ["xcodebuild", "-showBuildSettings", "-json", "-project", "A.xcodeproj"],
                     ["xcodebuild", "-list", "-json"],
                     ["xcodebuild", "test-without-building", "-xctestrun", "x"]] {
            let out = Shell.skippingPackageUpdates(args)
            XCTAssertEqual(out.first, "xcodebuild")
            XCTAssertEqual(out[1], "-skipPackageUpdates")
            XCTAssertEqual(out.count, args.count + 1)
        }
    }

    func testVersionOtherToolsAndRepeatsStayAsTheyAre() {
        XCTAssertEqual(Shell.skippingPackageUpdates(["xcodebuild", "-version"]), ["xcodebuild", "-version"])
        XCTAssertEqual(Shell.skippingPackageUpdates(["xcrun", "simctl", "list"]), ["xcrun", "simctl", "list"])
        let already = ["xcodebuild", "build", "-skipPackageUpdates"]
        XCTAssertEqual(Shell.skippingPackageUpdates(already), already)
    }
}
