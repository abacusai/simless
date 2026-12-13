// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import Foundation

/// Where Xcode's compilation cache (a content-addressed store) lives for a worktree's builds.
enum CompilationCacheMode: String {
    /// One cache for every worktree: a new worktree's first build reuses what the others compiled. Builds hold a shared
    /// lock on it, and nothing deletes it while one does.
    case shared
    /// The worktree's own cache, in its build folder.
    case worktree
    /// No compilation cache.
    case off

    /// `SIMLESS_COMPILATION_CACHE`, then the project's `compilationCache`, then shared. An unknown value counts as unset.
    static func resolve(env: String?, config: String?) -> CompilationCacheMode {
        env.flatMap(Self.init) ?? config.flatMap(Self.init) ?? .shared
    }
}

enum CompilationCache {
    /// The cache every worktree shares in `shared` mode, and the lock builds and deletions take on it.
    static let shared = "\(Paths.cache)/CompilationCache"
    static let sharedLock = "\(Paths.cache)/CompilationCache.lock"

    /// Xcode's build service died in the cache's memory-mapped store (SIGBUS, "FS pagein error"), as it did with several
    /// worktrees building side by side.
    static func isBuildServiceCrash(_ out: String) -> Bool {
        out.contains("The Xcode build system has crashed") || out.contains("SIGBUS")
    }

    static func isPoisoned(_ out: String) -> Bool {
        out.contains("cache poisoned") || out.contains("caching backend error")
    }
}

extension Workspace {
    /// This worktree's own compilation cache, used in `worktree` mode and as the fallback of `shared`.
    var worktreeCompilationCache: String { "\(work)/CompilationCache" }
    /// Written when a shared-cache build crashed Xcode's build service: this worktree builds with its own cache from then
    /// on. `simless clean` removes it with the rest of the worktree's build folder.
    var cacheFallbackMarker: String { "\(work)/compilation-cache-worktree" }

    var configuredCacheMode: CompilationCacheMode {
        .resolve(env: ProcessInfo.processInfo.environment["SIMLESS_COMPILATION_CACHE"], config: config.compilationCache)
    }
    /// The configured mode, except that a worktree whose shared-cache build crashed keeps to its own cache.
    var cacheMode: CompilationCacheMode {
        configuredCacheMode == .shared && exists(cacheFallbackMarker) ? .worktree : configuredCacheMode
    }

    /// The cache path builds use now (`off` has none).
    var compilationCache: String { cacheMode == .shared ? CompilationCache.shared : worktreeCompilationCache }

    /// Every build of this worktree: the shared settings and the compilation cache's.
    var buildSettings: [String] { buildSettings(for: cacheMode) }

    func buildSettings(for mode: CompilationCacheMode) -> [String] {
        switch mode {
        case .shared: return Self.sharedSettings + ["COMPILATION_CACHE_ENABLE_CACHING=YES", "COMPILATION_CACHE_CAS_PATH=\(CompilationCache.shared)"]
        case .worktree: return Self.sharedSettings + ["COMPILATION_CACHE_ENABLE_CACHING=YES", "COMPILATION_CACHE_CAS_PATH=\(worktreeCompilationCache)"]
        case .off: return Self.sharedSettings + ["COMPILATION_CACHE_ENABLE_CACHING=NO"]
        }
    }

    /// Runs an xcodebuild with the compilation cache's settings. In `shared` mode it holds a shared lock on the cache for
    /// the build, so no worktree deletes the cache under it. A damaged cache is cleared and the build repeated, or, when
    /// other builds use it, repeated with this worktree's own cache. A build that crashed Xcode's build service in the
    /// shared cache is repeated with the worktree's cache, and this worktree keeps to it from then on.
    func buildWithCompilationCache(_ run: (_ settings: [String]) throws -> Shell.Result) throws -> Shell.Result {
        switch cacheMode {
        case .off:
            return try run(buildSettings(for: .off))
        case .worktree:
            // Only this worktree builds with it, and its build folder is locked.
            return try Cleanup.retryingPoisonedCache(worktreeCompilationCache) { try run(buildSettings(for: .worktree)) }
        case .shared:
            return try buildShared(run)
        }
    }

    private func buildShared(_ run: (_ settings: [String]) throws -> Shell.Result) throws -> Shell.Result {
        let lock = FileLock(path: CompilationCache.sharedLock)
        lock?.lockShared()
        defer { lock?.unlock() }
        var r = try run(buildSettings(for: .shared))
        if r.code != 0, CompilationCache.isPoisoned(r.out) {
            Log.step("the shared compilation cache is damaged; clearing it and building again")
            // Our own shared hold would block the exclusive lock: give it up, and take it again to build.
            if let lock, lock.tryExclusive() {
                Cleanup.trashAndRemove(CompilationCache.shared)
                lock.lockShared()
                r = try run(buildSettings(for: .shared))
            } else {
                lock?.unlock()
                Log.step("another build is using the shared compilation cache; building with this worktree's own")
                return try run(buildSettings(for: .worktree))
            }
        }
        if r.code != 0, CompilationCache.isBuildServiceCrash(r.out) {
            lock?.unlock()
            try? mkdirp(work)
            FileManager.default.createFile(atPath: cacheFallbackMarker, contents: nil)
            Log.step("Xcode's build system crashed with the shared compilation cache; building with this worktree's own from now on")
            return try run(buildSettings(for: .worktree))
        }
        return r
    }
}
