// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

/// What the app's last full build was built from. Tests run against that build
/// (the app and its hosted test targets live in the installed slot), so a run
/// must never use it once a file it was built from has changed: the run builds
/// again first, or doesn't run.
enum BuildState {
    struct Entry: Codable {
        var size: Int
        var mtime: Double
        var digest: String
        var ctime: Double?   // status change time, which tar and rsync can't set
        var inode: Int?
    }

    static func path(_ ws: Workspace) -> String { "\(ws.work)/build-inputs.json" }

    /// Folders under the project and the local packages that aren't build inputs.
    private static let skipped: Set<String> = [".git", ".build", ".swiftpm", "DerivedData", "build", "Pods", "node_modules", "xcuserdata"]

    /// Every file the app's build can read: everything under the project's
    /// folder and the local packages, minus build output and the UI test
    /// sources that no other target compiles (simless builds those itself,
    /// from current sources, every run).
    static func inputs(_ ws: Workspace) -> [String] {
        let uiSources = UITestEngine.uiOnlySources(ws)
        let roots = [ws.projectDir] + ws.packages.map { URL(fileURLWithPath: "\(ws.root)/\($0)").standardizedFileURL.path }
        var out = Set<String>()
        let fm = FileManager.default
        for root in Set(roots) {
            guard let e = fm.enumerator(atPath: root) else { continue }
            while let rel = e.nextObject() as? String {
                let name = (rel as NSString).lastPathComponent
                if skipped.contains(name) || name.hasSuffix(".simless.xcodeproj") || name.hasSuffix(".simless.xctestplan") || name.hasPrefix(".") {
                    if e.fileAttributes?[.type] as? FileAttributeType == .typeDirectory { e.skipDescendants() }
                    continue
                }
                guard e.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
                let path = "\(root)/\(rel)"
                // UI test sources are standardized paths; the project's folder may not be.
                if !uiSources.contains(URL(fileURLWithPath: path).standardizedFileURL.path) { out.insert(path) }
            }
        }
        return out.sorted()
    }

    /// The record's name for the settings a build was made with. Not a path: no file can have it.
    static let settingsKey = "(the build's settings)"

    /// The settings the caller gives every build, beyond the project's own: the xcconfig Xcode is told to apply to every
    /// target (XCODE_XCCONFIG_FILE, by its content). nil when there are none.
    /// A build is the files it was built from and these: the same files built with other flags are another build (an
    /// app built without coverage instrumentation writes no coverage, whatever its sources say).
    static func settings(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Entry? {
        var parts: [String] = []
        if let file = environment["XCODE_XCCONFIG_FILE"], !file.isEmpty {
            parts.append("xcconfig:" + (Workspace.digest(file) ?? "unreadable:\(file)"))
        }
        if parts.isEmpty { return nil }
        return Entry(size: 0, mtime: 0, digest: parts.joined(separator: ";"), ctime: nil, inode: nil)
    }

    /// The inputs as they are now: every file the build can read, and the settings it is given.
    static func current(_ ws: Workspace, previous: [String: Entry] = [:]) -> [String: Entry] {
        var out = entries(inputs(ws), previous: previous)
        if let settings = settings() { out[settingsKey] = settings }
        return out
    }

    /// Each file's size, times and content digest. The digest decides whether a
    /// file changed. A previous digest is reused only for a file nothing has
    /// touched since: same size, modification time, status change time and
    /// inode. A build machine that replaces the sources on every sync (rm -rf,
    /// then untar) keeps modification times, so they alone can't say a file is
    /// the same; the new files' status change times say it may not be.
    static func entries(_ files: [String], previous: [String: Entry] = [:]) -> [String: Entry] {
        var out: [String: Entry] = [:]
        for file in files {
            var st = stat()
            guard stat(file, &st) == 0 else { continue }
            let size = Int(st.st_size)
            let time = Double(st.st_mtimespec.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate + Double(st.st_mtimespec.tv_nsec) / 1e9
            let changed = Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9
            let inode = Int(st.st_ino)
            if let p = previous[file], p.size == size, p.mtime == time, p.ctime == changed, p.inode == inode { out[file] = p; continue }
            out[file] = Entry(size: size, mtime: time, digest: Workspace.digest(file) ?? "", ctime: changed, inode: inode)
        }
        return out
    }

    /// Files whose content differs between two records (added and removed ones too).
    static func changed(from built: [String: Entry], to now: [String: Entry]) -> [String] {
        Set(built.keys).union(now.keys).filter { built[$0]?.digest != now[$0]?.digest }.sorted()
    }

    static func load(_ ws: Workspace) -> [String: Entry]? {
        FileManager.default.contents(atPath: path(ws)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
    }

    static func save(_ ws: Workspace, _ state: [String: Entry]) {
        try? JSONEncoder().encode(state).write(to: URL(fileURLWithPath: path(ws)))
    }

    static let noRecord = "(no record of what the last build was built from)"

    /// Files added, removed or changed since the last full build (all of
    /// them when there's no record of it).
    static func changed(_ ws: Workspace) -> [String] {
        guard let built = load(ws) else { return [noRecord] }
        return changed(from: built, to: current(ws, previous: built))
    }

    /// Changed files a hot-reload patch can't carry: everything but Swift
    /// sources (asset catalogs, string catalogs, plists, a package manifest).
    /// Only a full build puts them in the app, where `Bundle.module` and
    /// `Bundle.main` look first. Empty when there's no record of the last build.
    static func changedResources(_ ws: Workspace) -> [String] {
        guard let built = load(ws) else { return [] }
        // Only what the app's source folders and its packages hold reaches a build.
        let dirs = (ws.config.sourceDirs + ws.packages).map { URL(fileURLWithPath: "\(ws.root)/\($0)").standardizedFileURL.path + "/" }
        return resources(changed(from: built, to: current(ws, previous: built))).filter { f in f.hasPrefix("(") || dirs.contains { f.hasPrefix($0) } }
    }

    /// Kinds of file an app or package build bundles (outside an asset catalog,
    /// which counts whole). A log or a text file a tool left in the project isn't
    /// one, so it doesn't cost a full build.
    static let resourceExtensions: Set<String> = [
        "xcstrings", "strings", "stringsdict", "plist", "json", "storyboard", "xib", "intentdefinition",
        "xcdatamodel", "xcdatamodeld", "xcmappingmodel", "mlmodel", "mlpackage", "rcproject", "reality", "usdz", "scn", "scnassets",
        "ttf", "otf", "png", "jpg", "jpeg", "heic", "pdf", "svg", "gif", "webp", "mp3", "m4a", "wav", "caf", "mp4", "mov", "metal",
    ]

    /// The changes a hot-reload patch can't carry: resources the build bundles,
    /// the package manifest (it can add or drop resources), and the build's
    /// settings. Swift code and files no build reads aren't among them.
    static func resources(_ changed: [String]) -> [String] {
        changed.filter { f in
            let name = (f as NSString).lastPathComponent
            if name == "Package.swift" || f.hasPrefix("(") { return true }
            if f.hasSuffix(".swift") { return false }
            if f.contains(".xcassets/") || f.contains(".xcdatamodeld/") || f.contains(".lproj/") { return true }
            return resourceExtensions.contains((name as NSString).pathExtension.lowercased())
        }
    }

    /// Whether a package test run can skip the app's build: every changed file
    /// is Swift code in a local package, which the package's test build
    /// compiles from current sources. A changed resource can't be skipped: the
    /// tests run in the app, and a package's `Bundle.module` finds the app's
    /// copy of its resource bundle (from the last full build) before the one
    /// next to the test bundle.
    static func onlyPackageCode(_ changed: [String], packageDirs: [String]) -> Bool {
        let dirs = packageDirs.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        return resources(changed).isEmpty && changed.allSatisfy { f in dirs.contains { f.hasPrefix($0) } }
    }
}
