// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

/// `simless act`: renders a fixture, works it the way a finger and a keyboard
/// would, and prints the screen afterwards. The input is SimlessRuntime's UI
/// automation, the same that runs XCUITest code in UI tests (taps as
/// accessibility activations or real touches, focus and typing, swipes, long
/// presses, waiting for the app to settle), in the render host's own canvas.
enum Act {
    enum Step {
        case tap(String), type(String, String), swipe(String, on: String?), longPress(String), wait(Double), waitFor(String, role: String?)

        var text: String {
            switch self {
            case .tap(let t): "tap \"\(t)\""
            case .type(let t, let s): "type \"\(s)\" into \"\(t)\""
            case .swipe(let d, let on): "swipe \(d)" + (on.map { " on \"\($0)\"" } ?? "")
            case .longPress(let t): "longpress \"\(t)\""
            case .wait(let ms): "wait \(Int(ms)) ms"
            case .waitFor(let query, let role): "wait for \(role.map { "\($0) " } ?? "")\"\(query)\""
            }
        }
    }

    static let usage = """
        simless act <fixture> <step>...   steps run in order, then the screen is printed
          tap "<label or #id>"            type "<#id or label>" "<text>"       longpress "<label or #id>"
          swipe up|down|left|right [on "<label or #id>"]                      wait <ms>
          wait-for "<label or #id>" [as <role>]   wait up to 10 seconds for that exact label or id
        """

    static func parse(_ words: [String]) throws -> [Step] {
        var steps: [Step] = [], i = 0
        func next(_ what: String) throws -> String {
            guard i < words.count else { throw SimlessError("\(what) is missing\n\(usage)") }
            defer { i += 1 }
            return words[i]
        }
        while i < words.count {
            let verb = words[i].lowercased(); i += 1
            switch verb {
            case "tap": steps.append(.tap(try next("tap: the element")))
            case "type": steps.append(.type(try next("type: the field"), try next("type: the text")))
            case "longpress", "long-press": steps.append(.longPress(try next("longpress: the element")))
            case "swipe":
                let dir = try next("swipe: the direction").lowercased()
                guard ["up", "down", "left", "right"].contains(dir) else { throw SimlessError("swipe goes up, down, left or right, not '\(dir)'") }
                var on: String?
                if i < words.count, words[i].lowercased() == "on" { i += 1; on = try next("swipe on: the element") }
                steps.append(.swipe(dir, on: on))
            case "wait-for":
                let query = try next("wait-for: the element")
                var role: String?
                if i < words.count, words[i].lowercased() == "as" { i += 1; role = try next("wait-for as: the role") }
                steps.append(.waitFor(query, role: role))
            case "wait":
                guard let ms = Double(try next("wait: milliseconds")) else { throw SimlessError("wait takes milliseconds") }
                steps.append(.wait(ms))
            default:
                throw SimlessError("unknown step '\(verb)'\n\(usage)")
            }
        }
        return steps
    }

    static func run(_ args: Args) throws {
        guard args.positional.count >= 2 else { throw SimlessError(usage) }
        let fixture = args.positional[0]
        let steps = try parse(Array(args.positional.dropFirst()))
        let ws = try Workspace.load()
        let slot = try runningSlot(ws)
        if (slot.stats()?["kit"] as? Int ?? 1) < actKit {
            throw SimlessError("`simless act` needs a newer \(ws.config.kitFile); run `simless init`, then `simless up`")
        }
        var options = Render.Options(dark: args.flags.contains("--dark"), device: args.values["--device"] ?? ws.config.device,
                                     json: args.flags.contains("--json"))
        options.textSize = args.values["--text-size"]
        options.settle = args.values["--settle"].flatMap(Double.init) ?? ws.config.settle
        options.idiom = ws.phoneIdiom(args.values["--idiom"])
        options.checks = ws.config.checks ?? .init()
        options.hide = ws.config.hide ?? []
        if let png = args.values["--png"] {
            if png.hasSuffix("/") { try mkdirp(png) }
            options.pngPath = png.hasSuffix("/") ? "\(png)\(fixture)-act.png" : png
        }
        let c = try Render.canvas(options.device)
        let client = try slot.client(timeout: 120)
        try Render.avoidStepperCrash(slot: slot, fixture: fixture, options: &options, canvas: c, client: client)
        var render = Render.request(fixture: fixture, dark: options.dark, canvas: c, image: false,
                                    textSize: options.textSize, idiom: options.idiom, settle: options.settle)
        let mounted = try client.call(render)
        guard mounted["ok"] as? Bool == true else { throw Render.failure(mounted) }
        render["cmd"] = "tree"
        // What the steps changed, on screen (see Render.held). `wait-for` reads the same tree `act` prints.
        func readTree(image: Bool = false) throws -> [String: Any] {
            render["image"] = image
            _ = try? client.call(["cmd": "ui.update"])
            let tree = try client.call(render)
            guard tree["ok"] as? Bool != false else { throw SimlessError(tree["error"] as? String ?? "couldn't read the screen") }
            return tree
        }
        var failed: String?
        var lines = ["\(fixture) · act"]
        // The render gave the fresh screen a frame, so the first step acts on sight; after a step that
        // didn't settle, a target must hold still first (see Readiness).
        var settled = true
        for step in steps {
            do {
                let how = try perform(step, client: client, canvas: c, settled: &settled) { try readTree() }
                lines.append("  ✓ \(step.text)" + (how.map { " (\($0))" } ?? ""))
            } catch {
                lines.append("  ✗ \(step.text): \(error)")
                failed = "\(step.text): \(error)"
                break
            }
        }
        var tree = try readTree(image: options.pngPath != nil)
        let inside = nested((try? client.call(["cmd": "ui.snapshot"])) ?? [:])
        if options.json { tree["nested"] = inside.map { ["inside": $0.outer, "elements": $0.parts] } }
        var (text, _) = try Render.format(tree, fixture: fixture, options: options, canvas: c)
        if !options.json {
            print(lines.joined(separator: "\n"))
            let insideLines = inside.map { group in
                "\n  inside \(Render.quoted(group.outer)): " + group.parts.map { "\($0["role"]!) \($0["label"].map(Render.quoted) ?? "#\($0["id"]!)")" }.joined(separator: ", ")
            }.joined()
            let at = text.range(of: "\n  issues")?.lowerBound ?? text.endIndex
            text.insert(contentsOf: insideLines, at: at)
        }
        print(text)
        if let failed { throw SimlessError("step failed: \(failed)") }
    }

    /// How long a step waits for its target.
    static let stepTimeout: Duration = .seconds(10)

    /// Names for an error that lists what's on screen, each once, at most twelve.
    static func listed(_ names: [String]) -> String {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }.prefix(12).joined(separator: ", ")
    }

    /// Does one step; returns how, when it's worth saying. `settled` carries whether the screen was last
    /// seen idle from one step to the next.
    private static func perform(_ step: Step, client: LineClient, canvas c: Render.Canvas, settled: inout Bool,
                                readTree: () throws -> [String: Any]) throws -> String? {
        func call(_ req: [String: Any]) throws -> [String: Any] {
            let r = try client.call(req)
            guard r["ok"] as? Bool != false else { throw SimlessError(r["error"] as? String ?? "failed") }
            return r
        }
        func settle() {
            let r = try? client.call(["cmd": "ui.idle", "timeout": 2.0])
            settled = r?["settled"] as? Bool == true
            if let r, !settled { Log.info("  note: still busy after 2 s (\(r["busy"] as? String ?? "")); going on") }
        }
        func target(_ query: String) throws -> (node: [String: Any], generation: Int) {
            var readiness = Readiness(idleSettled: settled)
            var pause = 0.016  // first recheck is quick, later ones back off
            let deadline = ContinuousClock.now + stepTimeout
            var snap: [String: Any], node: [String: Any]?, ready: Bool
            repeat {
                snap = try call(["cmd": "ui.snapshot"])
                node = find(query, in: snap["nodes"] as? [[String: Any]] ?? [])
                ready = readiness.observe(node)
                if ready || ContinuousClock.now >= deadline { break }
                Thread.sleep(forTimeInterval: pause)
                pause = 0.05
            } while true
            guard let node else {
                let nodes = snap["nodes"] as? [[String: Any]] ?? []
                let some = listed(nodes.compactMap { n in
                    guard n["hittable"] as? Bool == true else { return nil }
                    return (n["label"] as? String).map(Render.quoted) ?? (n["id"] as? String).map { "#\($0)" }
                })
                throw SimlessError("nothing on screen matches \"\(query)\"" + (some.isEmpty ? "" : "; on screen: \(some)"))
            }
            if !ready { Log.info("  note: \"\(query)\" was still moving after \(stepTimeout); acting anyway") }
            return (node, snap["generation"] as? Int ?? 0)
        }
        func waitFor(_ query: String, role: String?) throws {
            var sightings = Sightings(query: query, role: role, needed: settled ? 1 : 2)
            let deadline = ContinuousClock.now + stepTimeout
            var pause = 0.016
            var nodes: [[String: Any]]
            repeat {
                nodes = try readTree()["nodes"] as? [[String: Any]] ?? []
                if sightings.observe(nodes) {
                    settled = sightings.leavesScreenSettled
                    return
                }
                if ContinuousClock.now >= deadline { break }
                Thread.sleep(forTimeInterval: pause)
                pause = 0.05
            } while true
            let some = listed(nodes.compactMap { n in (n["label"] as? String).map { "\(n["role"] as? String ?? "element") \(Render.quoted($0))" } })
            throw SimlessError("no \(role ?? "element") \"\(query)\" after \(stepTimeout); on screen: \(some)")
        }
        func center(_ n: [String: Any]) -> (Double, Double) {
            let f = n["frame"] as? [Double] ?? [0, 0, 0, 0]
            return (f[0] + f[2] / 2, f[1] + f[3] / 2)
        }
        switch step {
        case .tap(let q), .longPress(let q):
            let (n, g) = try target(q)
            let (x, y) = center(n)
            var req: [String: Any] = ["cmd": "ui.tap", "x": x, "y": y, "ref": n["ref"] ?? -1, "generation": g]
            if case .longPress = step { req["duration"] = 1.0 }
            let r = try call(req)
            settle()
            return r["how"] as? String
        case .type(let q, let text):
            let (n, g) = try target(q)
            if n["focused"] as? Bool != true {
                let (x, y) = center(n)
                _ = try call(["cmd": "ui.tap", "x": x, "y": y, "ref": n["ref"] ?? -1, "generation": g])
                settle()
            }
            _ = try call(["cmd": "ui.type", "text": text])
            settle()
            return nil
        case .swipe(let dir, let on):
            var x = c.width / 2, y = c.height / 2, w = c.width, h = c.height
            if let on {
                let (n, _) = try target(on)
                let f = n["frame"] as? [Double] ?? [0, 0, w, h]
                (x, y, w, h) = (f[0] + f[2] / 2, f[1] + f[3] / 2, f[2], f[3])
            }
            let (dx, dy): (Double, Double) = ["up": (0, -1), "down": (0, 1), "left": (-1, 0), "right": (1, 0)][dir]!
            _ = try call(["cmd": "ui.swipe", "x": x, "y": y, "dx": dx, "dy": dy, "width": w, "height": h, "velocity": 1000.0])
            settle()
            return nil
        case .waitFor(let query, let role):
            try waitFor(query, role: role)
            return nil
        case .wait(let ms):
            Thread.sleep(forTimeInterval: ms / 1000)
            settle()
            return nil
        }
    }

    /// When a step's target is ready to act on, judged from successive snapshots. A target found on a
    /// screen the last step left idle is ready at once, since SwiftUI controls take a tap by accessibility
    /// activation wherever they're drawn. Otherwise it must sit in the same place in two snapshots in a
    /// row, so a touch doesn't land where a UIKit control was. Idle detection can't see motion SwiftUI
    /// draws frame by frame, so a UIKit control under such motion can still be touched mid-move; that gap
    /// belongs in `Idle`, not here.
    struct Readiness {
        let idleSettled: Bool
        private var first = true
        private var previous: [Double]?

        init(idleSettled: Bool) { self.idleSettled = idleSettled }

        /// Takes the target as one snapshot found it (nil when it wasn't there) and says whether it's ready.
        mutating func observe(_ node: [String: Any]?) -> Bool {
            let frame = node?["frame"] as? [Double]
            defer { (first, previous) = (false, frame) }
            guard node != nil else { return false }
            return (first && idleSettled) || (frame != nil && frame == previous)
        }
    }

    /// Whether `wait-for` has seen its target: the exact label or `#id`, with the role when given. Unlike
    /// `tap`, it doesn't take part of a label or ignore case, because callers check the printed tree for
    /// the exact text. After a step that didn't settle, it needs two trees in a row, so a screen passing
    /// through doesn't count.
    struct Sightings {
        let query: String
        let role: String?
        let needed: Int
        private var count = 0
        private var looks = 0

        init(query: String, role: String?, needed: Int) { (self.query, self.role, self.needed) = (query, role, needed) }

        func matches(_ n: [String: Any]) -> Bool {
            if let role, n["role"] as? String != role { return false }
            if query.hasPrefix("#") { return n["id"] as? String == String(query.dropFirst()) }
            return n["label"] as? String == query || n["id"] as? String == query
        }

        mutating func observe(_ nodes: [[String: Any]]) -> Bool {
            looks += 1
            count = nodes.contains(where: matches) ? count + 1 : 0
            return count >= needed
        }

        /// A target found on the first look means nothing changed since the
        /// screen last settled; any later find means it changed after that.
        var leavesScreenSettled: Bool { needed == 1 && looks == 1 }
    }

    /// Controls inside an element that reads as one (a button in a card that is
    /// itself a button): the tree shows only the outer element, and `tap`
    /// reaches these by their own label or `#id`.
    static func nested(_ snapshot: [String: Any]) -> [(outer: String, parts: [[String: String]])] {
        let nodes = snapshot["nodes"] as? [[String: Any]] ?? []
        let roles = [9: "button", 40: "switch", 42: "link", 49: "field"]
        var groups: [(outer: String, parts: [[String: String]])] = []
        for n in nodes where n["automationOnly"] as? Bool == true {
            guard let role = roles[n["type"] as? Int ?? 0], n["label"] != nil || n["id"] != nil else { continue }
            var p = n["parent"] as? Int ?? -1
            while nodes.indices.contains(p), nodes[p]["automationOnly"] as? Bool == true { p = nodes[p]["parent"] as? Int ?? -1 }
            guard nodes.indices.contains(p), let outer = nodes[p]["label"] as? String ?? (nodes[p]["id"] as? String).map({ "#\($0)" }) else { continue }
            var part = ["role": role]
            part["label"] = n["label"] as? String
            part["id"] = n["id"] as? String
            if let i = groups.firstIndex(where: { $0.outer == outer }) { groups[i].parts.append(part) } else { groups.append((outer, [part])) }
        }
        return groups
    }

    /// `#id` by identifier; otherwise the label, exactly, then ignoring case, then
    /// as a part of it (then the identifier or placeholder). On-screen elements
    /// first. Elements inside another one (a button in a card that reads as one
    /// button) only when nothing else matches, as XCUITest's descendants.
    static func find(_ query: String, in nodes: [[String: Any]]) -> [String: Any]? {
        let outer = nodes.filter { $0["automationOnly"] as? Bool != true }
        return find(query, among: outer) ?? find(query, among: nodes.filter { $0["automationOnly"] as? Bool == true })
    }

    private static func find(_ query: String, among candidates: [[String: Any]]) -> [String: Any]? {
        let ranked = candidates.filter { $0["hittable"] as? Bool == true } + candidates.filter { $0["hittable"] as? Bool != true }
        if query.hasPrefix("#") {
            let id = String(query.dropFirst())
            return ranked.first { $0["id"] as? String == id }
        }
        let tests: [([String: Any]) -> Bool] = [
            { $0["label"] as? String == query },
            { ($0["label"] as? String)?.caseInsensitiveCompare(query) == .orderedSame },
            { $0["id"] as? String == query || $0["placeholder"] as? String == query },
            { ($0["label"] as? String)?.localizedCaseInsensitiveContains(query) == true },
        ]
        for test in tests { if let n = ranked.first(where: test) { return n } }
        return nil
    }
}
