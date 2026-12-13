// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

// What `simless init` does about SimlessKit, and what `--remove-kit` changes in an app. Outside main.swift: a
// global there is set by its top-level code, which the tests never run.

/// What `simless init` does about the kit.
enum InitKitAction: Equatable {
    case configOnly // only .simless.json: SimlessRuntime serves renders
    case write      // write (or update) the kit, the fixtures file and the App hook, as before 0.8
    case remove     // remove the kit and the hook, and put the fixtures file under #if SIMLESS
}

/// A new app gets no kit; an app that has one keeps it, updated, unless
/// `--remove-kit`; `--kit` asks for it.
func initKitAction(kitInApp: Bool, kit: Bool, removeKit: Bool) throws -> InitKitAction {
    if kit && removeKit { throw SimlessError("--kit and --remove-kit don't go together") }
    if removeKit { return .remove }
    return kit || kitInApp ? .write : .configOnly
}

/// A line in the first comment of every SimlessKit.swift that `simless init` wrote.
let kitMarker = "// SimlessKit: headless render host for the `simless` CLI."

/// Whether `text` is a kit that `simless init` wrote: its first comment has the kit's line.
func isSimlessKit(_ text: String) -> Bool {
    text.split(separator: "\n", omittingEmptySubsequences: false).prefix { $0.hasPrefix("//") || $0.isEmpty }.contains { $0 == kitMarker }
}

/// The App hook that `simless init` wrote into the `@main` App's init(), under
/// `#if DEBUG && os(iOS)` or `#if SIMLESS`, each line with the indent of the first.
let hookPattern = #"(?m)^([ \t]*)#if (?:SIMLESS|DEBUG && os\(iOS\))\n\1SimlessHost\.startIfRequested\(\)\n\1#endif\n"#
/// The `@main` App declaration, up to its opening brace.
let appDeclPattern = #"@main\s+struct\s+\w+\s*:\s*([\w.]+\s*,\s*)*App\b[^{]*\{"#
/// The init() that `simless init` added to an App that had none, once the hook
/// is out of it: right after the declaration's brace, and empty.
let addedInit = "\n    init() {\n    }\n"

/// A line of the app's sources that names SimlessHost, which only the kit defines.
typealias SimlessUse = (file: String, line: Int, text: Substring)

/// Each line that names SimlessHost in the .swift files of `config.sourceDirs`,
/// outside the kit file. It skips hidden folders and the folder of another app:
/// one with its own `.simless.json`, or with an Xcode project other than `config.project`.
func simlessUses(root: String, config: Config, kitFile: String? = nil, names: [String] = ["SimlessHost"], skipping: Set<String> = []) -> [SimlessUse] {
    let kit = "\(root)/\(kitFile ?? config.kitFile)"
    let ownProject = "\(root)/\(config.project)"
    var uses: [SimlessUse] = []
    for dir in config.sourceDirs {
        let base = dir == "." ? root : "\(root)/\(dir)"
        guard let e = FileManager.default.enumerator(atPath: base) else { continue }
        while let rel = e.nextObject() as? String {
            let path = "\(base)/\(rel)"
            let name = (rel as NSString).lastPathComponent
            if e.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
                let otherApp = entries.contains(Workspace.configName)
                    || entries.contains { $0.hasSuffix(".xcodeproj") && "\(path)/\($0)" != ownProject }
                if name.hasPrefix(".") || otherApp { e.skipDescendants() }
                continue
            }
            guard rel.hasSuffix(".swift"), path != kit, !skipping.contains(path),
                  let text = try? String(contentsOfFile: path, encoding: .utf8), names.contains(where: text.contains) else { continue }
            let shown = dir == "." ? rel : "\(dir)/\(rel)"
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where names.contains(where: line.contains) {
                uses.append((shown, i + 1, line))
            }
        }
    }
    return uses
}

/// What the user does with a use of SimlessHost that init does not remove.
func fixFor(_ use: SimlessUse) -> String {
    use.text.contains("SimlessHost.startIfRequested()") ? "remove this call and the #if block around it"
        : use.text.contains("SimlessHost.isActive") ? "use ProcessInfo.processInfo.arguments.contains(\"--simless-port\") instead"
        : "remove it: SimlessHost is only in SimlessKit.swift"
}

/// Removes SimlessKit.swift and the App hook, all of it or nothing: the kit
/// when its first comment has the kit's line (`isSimlessKit`), the hook when its
/// text is exactly what init wrote. When another use of SimlessHost would stay,
/// it changes nothing and returns each use in `blocked`. Puts the fixtures file under `#if SIMLESS`.
/// `listedInTarget`: the kit is in no folder Xcode syncs, so the project lists
/// it by reference, and deleting the file would break the build.
/// `kitFile` is where the kit is, from the root, when not at the configured path.
func removeKit(root: String, config: Config, kitFile: String? = nil, listedInTarget: Bool = false) throws -> (removed: [String], blocked: [String]) {
    let kitFile = kitFile ?? config.kitFile
    let kit = "\(root)/\(kitFile)"
    let kitText = try? String(contentsOfFile: kit, encoding: .utf8)
    let uses = simlessUses(root: root, config: config, kitFile: kitFile)
    // Code outside the fixtures file that registers fixtures stops compiling in the app too.
    let registryUses = simlessUses(root: root, config: config, kitFile: kitFile, names: ["SimlessRegistry", "simlessFixtures"],
                                   skipping: ["\(root)/\(config.fixturesFile)"])
    guard kitText != nil || !uses.isEmpty || !registryUses.isEmpty else { return ([], []) }

    // Each file whose only use is a hook that `removeHook` takes out.
    var edits: [(file: String, text: String)] = []
    var blocked: [String] = []
    if let kitText, !isSimlessKit(kitText) {
        blocked.append("\(kitFile): simless did not write it; delete it by hand if it is an older SimlessKit")
    }
    blocked += registryUses.map { "\($0.file):\($0.line): move it into \(config.fixturesFile), the one file only simless compiles (SimlessRegistry is only in SimlessKit.swift and SimlessRuntime)" }
    if kitText != nil, listedInTarget {
        blocked.append("\(kitFile): the app target lists it by reference, so deleting the file would break the build. Remove it from the target in Xcode (or delete it there), then run `simless init --remove-kit` again for the App hook and the fixtures file")
    }
    for file in Set(uses.map(\.file)).sorted() {
        let inFile = uses.filter { $0.file == file }
        let path = "\(root)/\(file)"
        if inFile.count == 1, let text = try? String(contentsOfFile: path, encoding: .utf8), let without = removeHook(from: text) {
            edits.append((file, without))
        } else {
            blocked += inFile.map { "\($0.file):\($0.line): \(fixFor($0))" }
        }
    }
    // The fixtures file goes under #if SIMLESS: the app's builds no longer have SimlessRegistry.
    let fixtures = "\(root)/\(config.fixturesFile)"
    var guarded: String?
    if let text = try? String(contentsOfFile: fixtures, encoding: .utf8) {
        do { guarded = try guardFixtures(text) } catch { blocked.append("\(config.fixturesFile): \(error)") }
    }
    if !blocked.isEmpty { return ([], blocked) }

    // The edits first and the kit last: a failed write leaves the kit, and the app builds as before.
    var removed: [String] = []
    for edit in edits {
        try edit.text.write(toFile: "\(root)/\(edit.file)", atomically: true, encoding: .utf8)
        removed.append("removed the App hook from \(edit.file)")
    }
    if let guarded {
        try guarded.write(toFile: fixtures, atomically: true, encoding: .utf8)
        removed.append("put \(config.fixturesFile) under #if SIMLESS: only the dylibs simless compiles use it now, so its other declarations (mocks, helpers) are no longer visible to the app's own builds")
    }
    if kitText != nil {
        try FileManager.default.removeItem(atPath: kit)
        removed.insert("removed \(kitFile): SimlessRuntime serves renders", at: 0)
    }
    return (removed, [])
}

/// `text` without the App hook (and the init() that held only the hook, when
/// simless added that init), or nil when the file has no `@main` App or no
/// hook in the exact form `simless init` wrote.
func removeHook(from text: String) -> String? {
    guard text.range(of: appDeclPattern, options: .regularExpression) != nil else { return nil }
    let hook = try! Regex(hookPattern)
    guard text.matches(of: hook).count == 1 else { return nil }
    var out = text.replacing(hook, with: "")
    if let decl = out.range(of: appDeclPattern, options: .regularExpression), out[decl.upperBound...].hasPrefix(addedInit) {
        out.removeSubrange(decl.upperBound..<out.index(decl.upperBound, offsetBy: addedInit.count))
    }
    return out
}

/// The fixtures file's text under `#if SIMLESS`, or nil when it already is, or
/// holds no code. Without the kit, the app's own builds must not compile it (it
/// uses SimlessRegistry, which only SimlessRuntime has), and the builds simless
/// runs leave it out by name. The `#if DEBUG && os(iOS)` that init wrote
/// around the whole file becomes `#if SIMLESS`; any other file gets one more.
/// A file with an `#else` stops it: the app's own builds may need that branch.
func guardFixtures(_ text: String) throws -> String? {
    var lines = text.components(separatedBy: "\n")
    func isCode(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && !t.hasPrefix("//")
    }
    guard let first = lines.firstIndex(where: isCode) else { return nil }
    if lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#else") || $0.trimmingCharacters(in: .whitespaces).hasPrefix("#elseif") }),
       lines[first].trimmingCharacters(in: .whitespaces).range(of: #"^#if\s+SIMLESS\b"#, options: .regularExpression) == nil {
        throw SimlessError("it has an #else or #elseif, whose code the app's own builds may use: put the code that registers fixtures under `#if SIMLESS` by hand, and move the rest out of the file")
    }
    let directive = lines[first].trimmingCharacters(in: .whitespaces)
    if directive.range(of: #"^#if\s+SIMLESS\b"#, options: .regularExpression) != nil { return nil }
    let conditionals = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#if") }.count
    if directive == "#if DEBUG && os(iOS)", conditionals == 1,
       lines.last(where: isCode)?.trimmingCharacters(in: .whitespaces) == "#endif" {
        lines[first] = "#if SIMLESS"
        return lines.joined(separator: "\n")
    }
    lines.insert("#if SIMLESS", at: first)
    while lines.last == "" { lines.removeLast() }
    return (lines + ["#endif", ""]).joined(separator: "\n")
}
