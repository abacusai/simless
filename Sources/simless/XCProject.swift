// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

/// Just enough of Apple's JSON project format (`project.xcproj`, Xcode 27) to
/// answer what `PBX` answers for a `project.pbxproj`: the targets, their SDK,
/// the synchronized folders they compile and the local packages. Xcode builds
/// the project as it is, simless never converts it.
/// Format: https://github.com/apple/xcode-project-format
struct XCProject {
    struct Target {
        let name: String
        let productType: String
        let sdkroot: String?
        /// The SDKROOT couldn't be resolved (a conditional key, an xcconfig), so iOS is assumed.
        var sdkAssumed = false
        /// Synchronized folders, relative to the project's directory.
        var folders: [String] = []
        /// Paths (relative to the project's directory) taken out of, or added to,
        /// the target's folders by membership exceptions, and Swift files it lists itself.
        var exclusions: [String] = []
        var inclusions: [String] = []
        var files: [String] = []
        /// Names of the Swift package products the target links, in the file's order.
        var packageProducts: [String] = []
        var isUITests: Bool { productType.hasSuffix("bundle.ui-testing") }
    }

    var targets: [String: Target] = [:]
    /// Local package paths, relative to the project's directory.
    var packages: [String] = []
    /// What the file uses that simless doesn't follow, said once when it loads.
    var notes: [String] = []

    private static let cache = Locked<[String: (modified: Date?, project: XCProject)]>([:])

    /// The project's JSON file, or nil when there is none (a project.pbxproj
    /// project). A file that is there but can't be read throws: falling back to
    /// the pbxproj would leave targets out without a word. Parsed once per
    /// process, again if the file changes.
    static func load(_ bundle: String) throws -> XCProject? {
        let path = "\(bundle)/project.xcproj"
        guard exists(path) else { return nil }
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        if let hit = cache.value[path], hit.modified == modified { return hit.project }
        let project: XCProject
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            guard let json = try JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any] else {
                throw SimlessError("not a JSON object")
            }
            project = XCProject(json: json)
        } catch {
            throw SimlessError("cannot read \(path): \(error is SimlessError ? String(describing: error) : error.localizedDescription)")
        }
        for note in project.notes { Log.info("note: \(path): \(note)") }
        cache.mutate { $0[path] = (modified, project) }
        return project
    }

    init(json: [String: Any]) {
        // Build settings can be a string or a list, and per configuration (`KEY[config=Debug]`).
        // `uncertain` is set when another conditional key (`[sdk=…]`, `[config=Debug*]`) could
        // override the value, which simless can't evaluate.
        func setting(_ key: String, _ object: [String: Any]) -> (value: String?, uncertain: Bool) {
            let settings = object["build-settings"] as? [String: Any] ?? [:]
            let uncertain = settings.keys.contains { k in
                guard k.hasPrefix(key + "["), k != "\(key)[config=Debug]" else { return false }
                if let m = k.firstMatch(of: #/^[^\[]+\[config=([^\]*?]+)\]$/#), m.1 != "Debug" { return false }   // another configuration
                return true
            }
            let value = settings["\(key)[config=Debug]"] ?? settings[key]
            return (value as? String ?? (value as? [String])?.joined(separator: " "), uncertain)
        }
        // A Debug xcconfig can set what the project file doesn't.
        func hasConfigurationFile(_ object: [String: Any]) -> Bool {
            ["configurations", "specialized-configurations"].contains { key in
                (object[key] as? [[String: Any]] ?? []).contains { $0["file"] != nil && ($0["name"] as? String ?? "Debug") == "Debug" }
            }
        }
        func sdk(_ target: [String: Any]) -> (value: String?, assumed: Bool) {
            let own = setting("SDKROOT", target)
            if own.uncertain { return (nil, true) }
            if let v = own.value { return (v, false) }
            if hasConfigurationFile(target) { return (nil, true) }
            let inherited = setting("SDKROOT", json)
            if inherited.uncertain { return (nil, true) }
            if let v = inherited.value { return (v, false) }
            return (nil, hasConfigurationFile(json))
        }
        for t in json["targets"] as? [[String: Any]] ?? [] where (t["kind"] as? String ?? "native") == "native" {
            guard let name = t["name"] as? String else { continue }
            let resolved = sdk(t)
            if resolved.assumed { notes.append("can't tell the SDKROOT of \(name) (conditional setting or xcconfig); assuming iOS") }
            targets[name] = Target(name: name, productType: t["product-type"] as? String ?? "",
                                   sdkroot: resolved.value, sdkAssumed: resolved.assumed,
                                   packageProducts: (t["package-product-members"] as? [[String: Any]] ?? []).compactMap { $0["product-name"] as? String })
        }
        for p in json["packages"] as? [[String: Any]] ?? [] where p["kind"] as? String == "local" {
            if let path = p["path"] as? String { packages.append(path) }
        }
        // A file's `path` is relative to its group's, or to the project's
        // directory with `<PROJECT>/`. Other bases (`<PRODUCTS>`, `<SDKROOT>`)
        // and absolute paths are never source folders of the project.
        func resolve(_ path: String?, in parent: String) -> String? {
            guard let path, !path.isEmpty else { return parent }
            if path.hasPrefix("<PROJECT>/") { return String(path.dropFirst("<PROJECT>/".count)) }
            if path.hasPrefix("<") || path.hasPrefix("/") { return nil }
            return parent.isEmpty ? path : "\(parent)/\(path)"
        }
        // Membership exceptions: a target's exclusions out of the folder, and
        // inclusions into it (for a target that isn't a member of the folder).
        func folderExceptions(_ folder: [String: Any], members: [String], path: String) {
            let exceptions = folder["membership-exceptions"] as? [[String: Any]] ?? []
            let affected = Set(members).union(exceptions.compactMap { $0["target"] as? String }).filter { targets[$0]?.isUITests == true }
            if affected.isEmpty { return }
            if folder["file-types"] != nil || folder["opaque-folders"] != nil {
                notes.append("\(path) uses file-types or opaque-folders, which simless doesn't follow; counting the whole folder for \(affected.sorted().joined(separator: ", "))")
                return
            }
            for e in exceptions {
                guard let name = e["target"] as? String, targets[name] != nil else { continue }
                guard Set(e.keys).isSubset(of: ["target", "exclusions", "inclusions"]),
                      e["exclusions"] is [String]? , e["inclusions"] is [String]? else {
                    notes.append("\(path) has a membership exception for \(name) that simless doesn't follow (\(e.keys.filter { !["target", "exclusions", "inclusions"].contains($0) }.sorted().joined(separator: ", "))); counting the whole folder")
                    continue
                }
                targets[name]?.exclusions += (e["exclusions"] as? [String] ?? []).map { "\(path)/\($0)" }
                targets[name]?.inclusions += (e["inclusions"] as? [String] ?? []).map { "\(path)/\($0)" }
            }
        }
        func walk(_ files: [[String: Any]], _ parent: String) {
            for f in files {
                guard let path = resolve(f["path"] as? String, in: parent) else { continue }
                switch f["kind"] as? String {
                case "group": walk(f["children"] as? [[String: Any]] ?? [], path)
                case "folder":
                    let members = f["target-membership"] as? [String] ?? []
                    for name in members { targets[name]?.folders.append(path) }
                    folderExceptions(f, members: members, path: path)
                case "file":
                    // `Target/compile-sources` entries; other build phases and `id:` forms aren't sources.
                    for ref in f["target-membership"] as? [String] ?? [] {
                        let parts = ref.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                        if parts.count == 2, parts[1] == "compile-sources", path.hasSuffix(".swift") { targets[parts[0]]?.files.append(path) }
                    }
                default: break
                }
            }
        }
        walk(json["files"] as? [[String: Any]] ?? [], "")
    }

    /// The Swift files a target compiles from its folders, less the exceptions'
    /// exclusions, plus its inclusions and the files it lists itself (absolute,
    /// with `projectDir` the directory the project's paths are relative to).
    func swiftSources(of name: String, projectDir: String) -> [String] {
        guard let t = targets[name] else { return [] }
        func swiftFiles(_ relative: String) -> [String] {
            let path = "\(projectDir)/\(relative)"
            if relative.hasSuffix(".swift") { return exists(path) ? [relative] : [] }
            guard let e = FileManager.default.enumerator(atPath: path) else { return [] }
            return e.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.map { "\(relative)/\($0)" }
        }
        func excluded(_ file: String) -> Bool { t.exclusions.contains { file == $0 || file.hasPrefix($0 + "/") } }
        let all = t.folders.flatMap(swiftFiles).filter { !excluded($0) } + t.inclusions.flatMap(swiftFiles) + t.files.flatMap(swiftFiles)
        return Set(all).sorted().map { "\(projectDir)/\($0)" }
    }
}
