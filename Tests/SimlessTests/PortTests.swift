// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Darwin
import XCTest
@testable import simless

/// The OS picks a host's port, so a worktree needs no list of other worktrees' ports.
final class PortTests: XCTestCase {
    func testTheOSGivesAFreePort() throws {
        let port = try freePort()
        XCTAssertTrue(portIsFree(port))
    }

    func testAPortAnotherSlotHoldsIsNotGiven() throws {
        var given = [47800, 47800, 51234].makeIterator()
        XCTAssertEqual(try freePort(avoiding: [47800]) { given.next()! }, 51234)
    }

    func testAnOSThatGivesOnlyHeldPortsIsRefused() {
        XCTAssertThrowsError(try freePort(avoiding: [47800]) { 47800 })
    }

    func testABusyPortIsNotFree() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) == 0 && Darwin.listen(fd, 1) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        XCTAssertTrue(ok)
        XCTAssertFalse(portIsFree(Int(UInt16(bigEndian: addr.sin_port))))
    }
}
