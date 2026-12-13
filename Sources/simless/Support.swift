// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

struct SimlessError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

// MARK: - Output

enum Log {
    static var verbose = false
    static func info(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
    static func step(_ s: String) { info("▸ " + s) }
    static func debug(_ s: String) { if verbose { info("  " + s) } }
}

func now() -> Double { CFAbsoluteTimeGetCurrent() }
func secs(_ since: Double) -> String { String(format: "%.1fs", now() - since) }

// MARK: - Paths

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    /// Everything simless builds or caches. The agent only accepts patches from here.
    static let cache = "\(home)/Library/Caches/simless"
    static let support = "\(home)/Library/Application Support/Simless"
    static let slots = "\(cache)/slots"
    static let locks = "\(cache)/locks"
    static let statePath = "\(cache)/state.json"
    static let agentApp = "\(support)/SimlessAgent.app"
    static let agentSocket = "\(support)/agent.sock"

    /// The simless checkout (templates, runtime and agent sources): $SIMLESS_ROOT,
    /// else the checkout the running binary sits in (so a checkout moved or
    /// restored from a CI cache still works), else where it was compiled.
    static let toolRoot: String = {
        func isRoot(_ dir: String) -> Bool { exists("\(dir)/Templates/SimlessKit.swift") && exists("\(dir)/Runtime") }
        if let env = ProcessInfo.processInfo.environment["SIMLESS_ROOT"], isRoot(env) { return env }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            var dir = exe.deletingLastPathComponent()
            for _ in 0..<6 {
                if isRoot(dir.path) { return dir.path }
                dir.deleteLastPathComponent()
            }
        }
        var url = URL(fileURLWithPath: #filePath)   // <root>/Sources/simless/Support.swift
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.path
    }()

    static func workDir(forWorktree worktree: String) -> String {
        "\(cache)/work/\(shortHash(worktree))-\((worktree as NSString).lastPathComponent)"
    }
}

func shortHash(_ s: String) -> String {
    // FNV-1a, enough to key cache directories.
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    return String(h, radix: 16).prefix(10).description
}

func mkdirp(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
}

func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

/// An APFS clone of `src` at `dst`, writable by its owner. Build products from
/// a read-only SwiftPM checkout (a binary xcframework) keep its mode, and
/// retagging and signing write into the clone. The original is never written.
func cloneWritable(_ src: String, to dst: String, what: String) throws {
    try Shell.check(["/bin/cp", "-c", "-R", src, dst], what: what)
    try Shell.check(["/bin/chmod", "-R", "u+w", dst], what: "make the \((dst as NSString).lastPathComponent) clone writable")
}

func mtime(_ path: String) -> Double {
    ((try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date)?
        .timeIntervalSinceReferenceDate ?? 0
}

// MARK: - Processes

struct Shell {
    /// DEVELOPER_DIR pointing at full Xcode when xcode-select points at CommandLineTools.
    static let developerDir: String? = {
        if let d = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { return d }
        let selected = (try? run(["/usr/bin/xcode-select", "-p"], useXcode: false).out)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if selected.contains("CommandLineTools"), exists("/Applications/Xcode.app") {
            return "/Applications/Xcode.app/Contents/Developer"
        }
        return nil
    }()

    struct Result { let code: Int32; let out: String }

    /// An xcodebuild that reads a project skips the check for newer package versions: the packages' versions are the
    /// checkout's Package.resolved, and without the flag each invocation first asks every package's remote (seconds to
    /// tens of seconds a call on a slow network or a busy machine). Calls without a build action (`-version`) and ones
    /// that already pass the flag stay as they are.
    static func skippingPackageUpdates(_ args: [String]) -> [String] {
        guard args.first == "xcodebuild", !args.contains("-skipPackageUpdates") else { return args }
        let actions: Set<String> = ["build", "build-for-testing", "test", "test-without-building", "analyze", "archive", "clean", "install"]
        guard args.contains(where: { actions.contains($0) || $0 == "-list" || $0 == "-showBuildSettings" }) else { return args }
        var out = args
        out.insert("-skipPackageUpdates", at: 1)
        return out
    }

    /// Runs a command, capturing stdout+stderr (into `logPath` too, if given).
    @discardableResult
    /// `stdoutOnly`: discard stderr (for commands whose stdout is JSON).
    static func run(_ args: [String], cwd: String? = nil, env: [String: String] = [:],
                    logPath: String? = nil, useXcode: Bool = true, stdoutOnly: Bool = false) throws -> Result {
        let args = skippingPackageUpdates(args)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0].hasPrefix("/") ? args[0] : "/usr/bin/env")
        p.arguments = args[0].hasPrefix("/") ? Array(args.dropFirst()) : args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var environment = ProcessInfo.processInfo.environment
        if useXcode, let dev = developerDir { environment["DEVELOPER_DIR"] = dev }
        for (k, v) in env { environment[k] = v }
        p.environment = environment
        // Through a file, not a pipe: xcodebuild output can exceed pipe buffers.
        let out = logPath ?? NSTemporaryDirectory() + "simless-\(UUID().uuidString).log"
        try mkdirp((out as NSString).deletingLastPathComponent)
        FileManager.default.createFile(atPath: out, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
        p.standardOutput = handle
        p.standardError = stdoutOnly ? FileHandle.nullDevice : handle
        try p.run()
        p.waitUntilExit()
        try handle.close()
        let text = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        if logPath == nil { try? FileManager.default.removeItem(atPath: out) }
        Log.debug("$ \(args.joined(separator: " ")) -> \(p.terminationStatus)")
        return Result(code: p.terminationStatus, out: text)
    }

    /// Like `run` with a log file, but hands each output line to `onLine` as it
    /// arrives. `tick` runs about four times a second; returning false
    /// terminates the command (its result then has exit code 15).
    static func stream(_ args: [String], cwd: String? = nil, logPath: String, env: [String: String]? = nil,
                       onLine: (String) -> Void, tick: () -> Bool) throws -> Result {
        let p = Process()
        // A path runs directly, as in `run`: /usr/bin/env is protected, so
        // macOS drops DYLD_* variables when it starts.
        p.executableURL = URL(fileURLWithPath: args[0].hasPrefix("/") ? args[0] : "/usr/bin/env")
        p.arguments = args[0].hasPrefix("/") ? Array(args.dropFirst()) : args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var environment = env ?? ProcessInfo.processInfo.environment
        if let dev = developerDir { environment["DEVELOPER_DIR"] = dev }
        p.environment = environment
        try mkdirp((logPath as NSString).deletingLastPathComponent)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
        p.standardOutput = handle
        p.standardError = handle
        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: logPath))
        var pending = Data()
        func drain() {
            pending.append(reader.availableData)
            while let nl = pending.firstIndex(of: 0x0A) {
                onLine(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...nl)
            }
        }
        try p.run()
        var stopped = false
        while p.isRunning {
            drain()
            if !stopped, !tick() {
                stopped = true
                p.terminate()
                let deadline = now() + 5
                while p.isRunning && now() < deadline { Thread.sleep(forTimeInterval: 0.1) }
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        p.waitUntilExit()
        try handle.close()
        drain()
        if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
        Log.debug("$ \(args.joined(separator: " ")) -> \(p.terminationStatus)")
        let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        return Result(code: stopped ? 15 : p.terminationStatus, out: text)
    }

    @discardableResult
    static func check(_ args: [String], cwd: String? = nil, logPath: String? = nil,
                      what: String? = nil, stdoutOnly: Bool = false) throws -> String {
        let r = try run(args, cwd: cwd, logPath: logPath, stdoutOnly: stdoutOnly)
        guard r.code == 0 else {
            let tail = r.out.split(separator: "\n").suffix(15).joined(separator: "\n")
            throw SimlessError("\(what ?? args.first ?? "command") failed (exit \(r.code))"
                          + (logPath.map { "; log: \($0)" } ?? "") + "\n" + tail)
        }
        return r.out
    }
}

// MARK: - Sandbox extensions

/// The slot app runs in the Mac's app sandbox, which can't read the repository.
/// simless isn't sandboxed, so it can issue a sandbox extension: a token that
/// grants read-only access to one directory tree, which SimlessKit consumes at
/// launch. (The slot's profile can't carry a temporary-exception entitlement;
/// installd rejects the app.)
enum Sandbox {
    static func readToken(_ path: String) -> String? {
        guard let h = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_NOW),
              let sym = dlsym(h, "sandbox_extension_issue_file") else { return nil }
        typealias Issue = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UInt32) -> UnsafeMutablePointer<CChar>?
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let t = unsafeBitCast(sym, to: Issue.self)("com.apple.app-sandbox.read", resolved, 0) else { return nil }
        defer { free(t) }
        return String(cString: t)
    }
}

// MARK: - Default DerivedData

/// Runs an xcodebuild call that can't take -derivedDataPath and removes any
/// folder it newly created in ~/Library/Developer/Xcode/DerivedData for these
/// projects. Folders that existed before (e.g. Xcode's own) are left alone.
func withDefaultDerivedDataGuard<T>(projectNames: [String], _ body: () throws -> T) rethrows -> T {
    let dd = "\(Paths.home)/Library/Developer/Xcode/DerivedData"
    let before = Set((try? FileManager.default.contentsOfDirectory(atPath: dd)) ?? [])
    defer {
        for dir in (try? FileManager.default.contentsOfDirectory(atPath: dd)) ?? [] where !before.contains(dir) {
            if projectNames.contains(where: { dir.hasPrefix("\($0)-") }) {
                try? FileManager.default.removeItem(atPath: "\(dd)/\(dir)")
            }
        }
    }
    return try body()
}

// MARK: - Locks

/// flock-based mutual exclusion across every simless process (all agents, all projects).
func withLock<T>(_ name: String, _ body: () throws -> T) throws -> T {
    try mkdirp(Paths.locks)
    let fd = open("\(Paths.locks)/\(name).lock", O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { throw SimlessError("cannot open lock \(name)") }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        Log.debug("waiting for lock \(name)")
        flock(fd, LOCK_EX)
    }
    defer { flock(fd, LOCK_UN) }
    return try body()
}

/// A flock on one file, shared or exclusive, that can be held across calls. Not inherited by child processes
/// (so a lingering build service never keeps it), released on `unlock` or when the object goes away.
final class FileLock {
    private var fd: Int32

    init?(path: String) {
        try? mkdirp((path as NSString).deletingLastPathComponent)
        fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        if fd < 0 { return nil }
    }
    deinit { close(fd) }

    /// Waits for a shared lock (any number of holders, none exclusive).
    func lockShared() { flock(fd, LOCK_SH) }
    /// Takes the exclusive lock if nobody holds the file in any way, else leaves the file unlocked. Our own shared
    /// hold counts against us, so it is released first.
    func tryExclusive() -> Bool {
        flock(fd, LOCK_UN)
        return flock(fd, LOCK_EX | LOCK_NB) == 0
    }
    func unlock() { flock(fd, LOCK_UN) }
}

/// Takes one of `count` build tokens so concurrent agents don't all compile at once.
func withBuildToken<T>(count: Int, _ body: () throws -> T) throws -> T {
    try withToken("build", count: count, body)
}

/// Takes one of `count` tokens named `name`, so at most `count` of those run at once.
func withToken<T>(_ name: String, count: Int, _ body: () throws -> T) throws -> T {
    try mkdirp(Paths.locks)
    while true {
        for i in 0..<count {
            let fd = open("\(Paths.locks)/\(name)-\(i).lock", O_CREAT | O_RDWR, 0o644)
            if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
                defer { flock(fd, LOCK_UN); close(fd) }
                return try body()
            }
            if fd >= 0 { close(fd) }
        }
        Log.debug("all \(count) \(name) tokens busy; waiting")
        Thread.sleep(forTimeInterval: 0.5)
    }
}

// MARK: - Global state (slot assignments), guarded by the "state" lock

struct SlotRecord: Codable {
    var bundleBase: String      // e.g. com.example.app
    var n: Int                  // slot number -> <bundleBase>.simless<n>
    var worktree: String
    var port: Int
    var builtAt: Double = 0     // reference-date seconds of the last full build
    var build: String?          // the id of the sources that build was made from (Workspace.sourcesID)
    var sources: String?        // the id of the sources the host's code reflects: the build's, or the newest patch's
    var patch: Int = 0          // patches applied since that build
    var lastPatch: String?      // newest patch dylib; re-applied whenever the host relaunches
    var covered: [String]?      // fixtures the newest patch renders with the edits
    var stale: [String]?        // fixtures that reach an edit the newest patch doesn't cover
    var kind: String?           // nil: the render host. "test": unit tests. "ui1"...: UI test app hosts
    var builtWithKit: Bool?     // whether the installed build has SimlessKit; nil: a record from before it was kept
    /// Whether the installed build serves renders with the app's SimlessKit, or
    /// SimlessRuntime does. The slot's folder keeps the answer too
    /// (`kitlessMarker`): an older simless rewrites the shared state without
    /// fields it doesn't know. With neither, the record is from a simless that
    /// needed the kit in every app.
    /// The folder counts only for a record that has a build: a new record for an
    /// old slot folder starts without the marker (`GlobalState.slot`).
    var kitInBuild: Bool { builtWithKit ?? !(builtAt > 0 && exists(kitlessMarker)) }
    var kitlessMarker: String { "\(dir)/kitless-build" }
    /// Where the installed build's kit is, from the worktree root, when it has one.
    var kitPath: String? { try? String(contentsOfFile: "\(dir)/kit-path.txt", encoding: .utf8) }

    /// Records the mode of the build the slot gets, in the record and in its
    /// folder, with where its kit is (`kitPath`), if it has one.
    mutating func recordBuild(withKit: Bool, kitPath: String? = nil) throws {
        builtWithKit = withKit
        try? FileManager.default.removeItem(atPath: "\(dir)/kit-path.txt")
        if withKit {
            try? FileManager.default.removeItem(atPath: kitlessMarker)
            if let kitPath { try mkdirp(dir); try kitPath.write(toFile: "\(dir)/kit-path.txt", atomically: true, encoding: .utf8) }
        } else {
            try mkdirp(dir)
            FileManager.default.createFile(atPath: kitlessMarker, contents: nil)
        }
    }
    var slotID: String { "\(bundleBase).simless\(n)\(kind.map { "-" + $0 } ?? "")" }
    var dir: String { "\(Paths.slots)/\(slotID)" }
}

struct GlobalState: Codable {
    var slots: [SlotRecord] = []

    static func load() -> GlobalState {
        guard let d = FileManager.default.contents(atPath: Paths.statePath),
              let s = try? JSONDecoder().decode(GlobalState.self, from: d) else { return GlobalState() }
        return s
    }

    func save() throws {
        try mkdirp(Paths.cache)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: URL(fileURLWithPath: Paths.statePath), options: .atomic)
    }

    /// Returns this worktree's slot, assigning the lowest free slot number and an OS-picked port.
    /// A `kind` slot shares its render slot's number (app.simless1, app.simless1-test).
    static func slot(bundleBase: String, worktree: String, kind: String? = nil) throws -> SlotRecord {
        try withLock("state") {
            var s = load()
            if let r = s.slots.first(where: { $0.bundleBase == bundleBase && $0.worktree == worktree && $0.kind == kind }) { return r }
            let usedN = Set(s.slots.filter { $0.bundleBase == bundleBase && $0.kind == kind }.map(\.n))
            let sibling = s.slots.first { $0.bundleBase == bundleBase && $0.worktree == worktree && $0.kind == nil }?.n
            let n = sibling.flatMap { usedN.contains($0) ? nil : $0 } ?? (1...).first { !usedN.contains($0) }!
            let port = try freePort(avoiding: Set(s.slots.map(\.port)))
            var r = SlotRecord(bundleBase: bundleBase, n: n, worktree: worktree, port: port)
            r.kind = kind
            // The folder may be left from a slot of this number before: not its build's mode.
            try? FileManager.default.removeItem(atPath: r.kitlessMarker)
            try? FileManager.default.removeItem(atPath: "\(r.dir)/kit-path.txt")
            s.slots.append(r)
            try s.save()
            return r
        }
    }

    /// Whether a slot keeps its port: a stopped host's port may since have gone
    /// to another program.
    static func keepsPort(_ r: SlotRecord) -> Bool { portIsFree(r.port) || RuntimeHost.hasProcess(r) }

    /// `record` with a new port if another program took its port while its host
    /// was stopped. The new port is saved too.
    static func withFreePort(_ record: SlotRecord) throws -> SlotRecord {
        try withLock("state") {
            var s = load()
            guard let i = s.slots.firstIndex(where: { $0.slotID == record.slotID }), !keepsPort(s.slots[i]) else { return record }
            s.slots[i].port = try freePort(avoiding: Set(s.slots.map(\.port)))
            try s.save()
            var r = record
            r.port = s.slots[i].port
            return r
        }
    }

    static func update(_ record: SlotRecord) throws {
        try withLock("state") {
            var s = load()
            s.slots.removeAll { $0.slotID == record.slotID }
            s.slots.append(record)
            try s.save()
        }
    }

    static func release(_ record: SlotRecord) throws {
        try withLock("state") {
            var s = load()
            s.slots.removeAll { $0.slotID == record.slotID }
            try s.save()
        }
    }
}

/// A port on 127.0.0.1 that the OS reports free, and not in `avoiding` (the
/// ports of stopped hosts, which listen again when they start). The OS picks it
/// with a bind to port 0. Another program can take it before the host binds it,
/// so a stopped host gets a new one before it launches again (`GlobalState.withFreePort`).
/// `pick` stands in for the OS in tests.
func freePort(avoiding: Set<Int> = [], pick: () throws -> Int = osFreePort) throws -> Int {
    for _ in 0..<20 {
        let port = try pick()
        if !avoiding.contains(port) { return port }
    }
    throw SimlessError("the OS kept giving ports that simless hosts hold")
}

/// The port the OS gives a bind to 127.0.0.1:0.
func osFreePort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SimlessError("cannot open a socket to find a free port") }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
    }
    guard bound else { throw SimlessError("the OS gave no free port on 127.0.0.1") }
    return Int(UInt16(bigEndian: addr.sin_port))
}

/// Whether nothing listens on 127.0.0.1:`port`.
func portIsFree(_ port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return true }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    } == 0
}

/// A value shared between threads, behind a lock.
final class Locked<T>: @unchecked Sendable {
    private var stored: T
    private let lock = NSLock()
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); defer { lock.unlock() }; body(&stored) }
}
