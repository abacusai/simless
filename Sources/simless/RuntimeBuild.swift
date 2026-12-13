// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

/// SimlessRuntime.dylib, injected into every host (see Runtime/Runtime.swift).
/// Built from the simless source folder for this Xcode, signed with the team's
/// identity, and cached until simless, Xcode or the Swift compiler changes.
enum RuntimeBuild {
    /// The iOS version the runtime and its module are built for.
    static let iosTarget = "17.0"

    static func dylib(team: String) throws -> String {
        let unsigned = try compiled()
        let dir = (unsigned as NSString).deletingLastPathComponent
        let out = "\(dir)/signed-\(shortHash(team))/SimlessRuntime.dylib"
        if exists(out) { markUsed(dir); return out }
        return try withLock("runtime-build") {
            if exists(out) { markUsed(dir); return out }
            try mkdirp((out as NSString).deletingLastPathComponent)
            try? FileManager.default.removeItem(atPath: out + ".tmp")
            try FileManager.default.copyItem(atPath: unsigned, toPath: out + ".tmp")
            try Signing.sign(out + ".tmp", identity: try Signing.identity(team: team).0)
            try FileManager.default.moveItem(atPath: out + ".tmp", toPath: out)
            return out
        }
    }

    /// The runtime for native slots: retagged for Mac Catalyst and signed ad hoc.
    static func nativeDylib() throws -> String {
        let unsigned = try compiled()
        let dir = (unsigned as NSString).deletingLastPathComponent
        let out = "\(dir)/native/SimlessRuntime.dylib"
        if exists(out) { markUsed(dir); return out }
        return try withLock("runtime-build") {
            if exists(out) { markUsed(dir); return out }
            try mkdirp((out as NSString).deletingLastPathComponent)
            try? FileManager.default.removeItem(atPath: out + ".tmp")
            try FileManager.default.copyItem(atPath: unsigned, toPath: out + ".tmp")
            try MachO.retagForCatalyst(out + ".tmp")
            try Native.signAdHoc([out + ".tmp"])
            try FileManager.default.moveItem(atPath: out + ".tmp", toPath: out)
            return out
        }
    }

    /// Compiles the runtime ahead of time (`simless up` does it next to the
    /// app's build, since it needs nothing from it).
    static func prebuild() { _ = try? compiled() }

    /// Where this build's `SimlessRuntime.swiftmodule` is: the build folder.
    /// Slots get a copy (`RuntimeHost.installRuntime`).
    static func moduleDir() throws -> String { (try compiled() as NSString).deletingLastPathComponent }

    /// The cache key of a runtime build. The Swift compiler's version is part of
    /// it: a binary .swiftmodule loads only in the compiler that wrote it.
    static func stamp(version: String, xcode: String, swiftc: String, sources: [(path: String, mtime: String)]) -> String {
        shortHash(([version, xcode, swiftc] + sources.map { "\($0.path) \($0.mtime)" }).joined(separator: "|"))
    }

    /// A build folder holds a usable runtime only with both the library and its module.
    static func isBuilt(_ dir: String) -> Bool {
        exists("\(dir)/SimlessRuntime.dylib") && exists("\(dir)/SimlessRuntime.swiftmodule")
    }

    /// `xcodebuild -version` and `swiftc --version` (0.1 s and 0.2 s), read once
    /// per process, and kept on disk for the Xcode they came from: every launch
    /// asks for the runtime build's folder.
    private static let versions = Locked<(xcode: String, swiftc: String)?>(nil)
    static var toolVersions: (xcode: String, swiftc: String) {
        if let v = versions.value { return v }
        // A chosen toolchain has a compiler of its own, which the key can't tell apart: read it every time.
        let cache = ProcessInfo.processInfo.environment["TOOLCHAINS"] != nil ? nil : toolsCache
        var read: (xcode: String, swiftc: String)
        if let cache, let data = FileManager.default.contents(atPath: cache),
           let pair = try? JSONDecoder().decode([String].self, from: data), pair.count == 2 {
            read = (pair[0], pair[1])
        } else {
            read = ((try? Shell.run(["xcodebuild", "-version"]).out) ?? "", (try? Shell.run(["xcrun", "swiftc", "--version"]).out) ?? "")
            if let cache, !read.xcode.isEmpty, !read.swiftc.isEmpty, (try? mkdirp("\(Paths.cache)/runtime")) != nil {
                try? JSONEncoder().encode([read.xcode, read.swiftc]).write(to: URL(fileURLWithPath: cache), options: .atomic)
            }
        }
        versions.mutate { $0 = read }
        return read
    }

    /// Where the tool versions of the Xcode in use are kept.
    static var toolsCache: String { "\(Paths.cache)/runtime/tools-\(toolsKey(developerDir: developerDir, toolchains: nil)).json" }

    /// Forgets the tool versions, here and on disk: a module that a compile
    /// couldn't load says they were wrong.
    static func forgetToolVersions() {
        try? FileManager.default.removeItem(atPath: toolsCache)
        versions.mutate { $0 = nil }
    }

    /// What the tools' versions follow: the Xcode in use and when it was
    /// installed or updated, its Swift compiler's, and a chosen toolchain.
    static func toolsKey(developerDir dev: String, toolchains: String?) -> String {
        let xcodeInfo = "\((dev as NSString).deletingLastPathComponent)/Info.plist"
        let swiftc = "\(dev)/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
        return shortHash([dev, toolchains ?? "", "\(mtime(xcodeInfo))", "\(mtime(swiftc))"].joined(separator: "|"))
    }

    /// The runtime's source files, and SimlessKit's: the runtime serves renders
    /// with the kit's code for an app that doesn't carry the kit.
    static func sources() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "\(Paths.toolRoot)/Runtime")) ?? [])
            .filter { $0.hasSuffix(".swift") || $0.hasSuffix(".c") || $0.hasSuffix(".m") }.sorted().map { "\(Paths.toolRoot)/Runtime/\($0)" }
            + [kitSource]
    }

    static var kitSource: String { "\(Paths.toolRoot)/Templates/SimlessKit.swift" }

    /// The folder of the runtime build for this simless, Xcode, Swift compiler
    /// and runtime sources, built or not.
    static func currentDir() -> String {
        let (xcode, swiftc) = toolVersions
        return "\(Paths.cache)/runtime/\(stamp(version: version, xcode: xcode, swiftc: swiftc, sources: sources().map { ($0, "\(mtime($0))") }))"
    }

    /// The runtime compiled for this simless, Xcode and Swift compiler, not yet signed.
    static func compiled() throws -> String {
        let sources = Self.sources()
        let dir = currentDir()
        let stamp = (dir as NSString).lastPathComponent
        let out = "\(dir)/SimlessRuntime.dylib"
        if isBuilt(dir) { markUsed(dir); return out }
        try withLock("runtime-build") {
            if isBuilt(dir) { markUsed(dir); return }
            // A part-built folder (a library with no module) starts over empty,
            // without the signed copies made from it.
            try? FileManager.default.removeItem(atPath: dir)
            let t = now()
            try mkdirp(dir)
            let sdk = try Shell.check(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
            var objects: [String] = []
            for c in sources where c.hasSuffix(".c") || c.hasSuffix(".m") {
                let o = "\(dir)/\(((c as NSString).lastPathComponent as NSString).deletingPathExtension).o"
                try Shell.check(["xcrun", "clang", "-c", "-O2", "-fobjc-arc", "-target", "arm64-apple-ios\(iosTarget)", "-isysroot", sdk, c, "-o", o],
                                what: "compile \((c as NSString).lastPathComponent)")
                objects.append(o)
            }
            // The module lets the dylibs simless compiles for an app without
            // SimlessKit `import SimlessRuntime`. They bind to the injected runtime at load time.
            try Shell.check(["xcrun", "swiftc", "-emit-library", "-O", "-module-name", "SimlessRuntime",
                             "-emit-module", "-emit-module-path", "\(dir)/SimlessRuntime.swiftmodule",
                             "-target", "arm64-apple-ios\(iosTarget)", "-sdk", sdk, "-swift-version", "5",
                             // The kit's `#if DEBUG && os(iOS)` holds, and its `#if SIMLESS_RUNTIME` parts are the runtime's.
                             "-D", "DEBUG", "-D", "SIMLESS_RUNTIME",
                             "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup", "-framework", "IOKit", "-framework", "Security",
                             "-o", out + ".tmp"]
                            + sources.filter { $0.hasSuffix(".swift") } + objects, what: "build SimlessRuntime")
            // The library last: with it, the folder counts as built.
            try FileManager.default.moveItem(atPath: out + ".tmp", toPath: out)
            Log.step("built SimlessRuntime in \(secs(t))")
            // Builds no simless has used for a day go: another worktree, or another simless or Xcode, may still be
            // using an older one (deleting it took the runtime away from a host starting there).
            let root = "\(Paths.cache)/runtime"
            for old in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where old != stamp {
                let path = "\(root)/\(old)"
                let used = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
                if Date().timeIntervalSince(used) > 24 * 3600 { try? FileManager.default.removeItem(atPath: path) }
            }
        }
        return out
    }

    /// Marks a runtime build as in use, so the cleanup after another build keeps it.
    private static func markUsed(_ dir: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir)
    }

    /// Xcode's test frameworks for an iOS app on the Mac (what xcodebuild puts
    /// on DYLD_FRAMEWORK_PATH for "Designed for iPad" test runs).
    static var developerDir: String {
        Shell.developerDir ?? (try? Shell.run(["/usr/bin/xcode-select", "-p"], useXcode: false).out
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? "/Applications/Xcode.app/Contents/Developer"
    }

    static var testFrameworkEnv: [String: String] {
        let p = "\(developerDir)/Platforms/MacOSX.platform/Developer"
        return ["DYLD_FRAMEWORK_PATH": "\(p)/Library/Frameworks:\(p)/Library/PrivateFrameworks",
                "DYLD_LIBRARY_PATH": "\(p)/usr/lib"]
    }
}
