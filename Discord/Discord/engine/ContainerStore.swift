import Foundation
import Darwin

struct ContainerMetadata {
    let bundleID: String
    let displayName: String
}

enum ContainerStore {
    static let appDataRoot = "/var/mobile/Containers/Data/Application"
    static let appBundleRoot = "/var/containers/Bundle/Application"

    /// Last MCM refusal together with the identity this build is signed with.
    /// An install route that rewrites the bundle identifier (personal/free
    /// signing) makes the MCM lookup impossible, and the detail is the only
    /// place that shows it, so it is carried up to the patch error.
    private(set) static var lastMCMFailure: String?

    static var diagnosticSuffix: String {
        guard let failure = lastMCMFailure else { return "" }
        return "\nContainer check: \(failure)"
    }

    static func resolveAppContainerPath(bundleID: String) -> String? {
        guard (try? PatchPath.safeRelative(bundleID)) == bundleID else {
            return nil
        }

        var lookupError: NSString?
        if let path = MCMActivateContainerPath(2, bundleID, false, &lookupError),
           isApplicationContainerPath(path) {
            lastMCMFailure = nil
            log("patch: MCM resolved \(bundleID)")
            return PatchPath.canonicalContainerPath(path)
        }

        let detail = lookupError.map(String.init) ?? "unavailable"
        lastMCMFailure = "\(detail) [app id \(AppInfo.bundleID)]"
        log(
            "patch: MCM could not resolve \(bundleID), detail=\(detail), app id=\(AppInfo.bundleID)",
            level: .warning
        )

        // A non-activating class-2 lookup is not gated on the
        // MobileHouseArrest identity. It returns the container path without a
        // sandbox token, which is still enough: the callers grant access to
        // that path through worse_query / bad_query before reading it.
        if let raw = MCMContainerPathForIdentifier(2, bundleID, false, nil),
           isApplicationContainerPath(raw) {
            let path = PatchPath.canonicalContainerPath(raw)
            noteContainerPath(path, bundleID: bundleID)
            lastMCMFailure = nil
            log("patch: MCM path lookup resolved \(bundleID)")
            return path
        }

        if let scanned = resolveByMetadataScan(bundleID: bundleID) {
            lastMCMFailure = nil
            log("patch: metadata scan resolved \(bundleID)")
            return scanned
        }

        if let escaped = resolveByAppGroupEscape(bundleID: bundleID) {
            lastMCMFailure = nil
            log("patch: worse_query resolved \(bundleID)")
            return escaped
        }

        if MCMAppGroupIdentifier() == nil {
            lastMCMFailure = (lastMCMFailure ?? "unavailable")
                + " — this signature has no com.apple.security.application-groups"
                + " entitlement, so the free worse_query route cannot run"
        }
        return nil
    }

    static let bundleCachePrefix = "container.bundle."

    /// `<bundle container>/<Name>.app`. Free Fire's shipped asset tree
    /// (`Data/Raw/ios/...`) lives here, so asset packages need this root in
    /// addition to the data container's `Documents`.
    ///
    /// A re-signed build gets `lookup denied` for MCM class 1, so the bundle
    /// root is enumerated through the same worse_query grant the data
    /// containers use. Only a `.app` whose `CFBundleIdentifier` matches is
    /// accepted, so a neighbouring app is never patched by mistake.
    static func resolveApplicationBundlePath(bundleID: String) -> String? {
        // The cached path is validated with a fresh grant, never trusted
        // blindly: an app update moves the bundle container.
        if let cached = UserDefaults.standard.string(forKey: bundleCachePrefix + bundleID),
           cached.hasPrefix(appBundleRoot + "/"),
           activateSandboxAccess(to: cached),
           bundleIdentifier(atBundlePath: cached) == bundleID {
            return cached
        }

        var lookupError: NSString?
        if let raw = MCMContainerPathForIdentifier(1, bundleID, false, &lookupError) {
            let container = PatchPath.canonicalContainerPath(raw)
            if container.hasPrefix(appBundleRoot + "/") {
                var readable = false
                if let app = appBundle(
                    in: container,
                    bundleID: bundleID,
                    activating: false,
                    anyReadable: &readable
                ) {
                    rememberBundle(app, bundleID: bundleID)
                    return app
                }
            }
        } else {
            log(
                "patch: MCM could not resolve the bundle container for \(bundleID), detail="
                    + (lookupError.map(String.init) ?? "unavailable"),
                level: .trace
            )
        }

        guard activateSandboxAccess(to: appBundleRoot) else {
            log(
                "patch: no sandbox access to \(appBundleRoot) — asset targets stay unresolved",
                level: .warning
            )
            return nil
        }

        let containers = enumerateDirectories(path: appBundleRoot)
            .map { PatchPath.canonicalContainerPath($0) }
            .filter {
                $0.hasPrefix(appBundleRoot + "/")
                    && UUID(uuidString: ($0 as NSString).lastPathComponent) != nil
            }

        // Pass 1 reads each Info.plist through the root grant only; a grant on
        // every bundle in turn would cost seconds. Pass 2 is the fallback for
        // devices where that read is denied.
        var plistsReadable = false
        for container in containers {
            if let app = appBundle(
                in: container,
                bundleID: bundleID,
                activating: false,
                anyReadable: &plistsReadable
            ) {
                rememberBundle(app, bundleID: bundleID)
                return app
            }
        }
        if !plistsReadable {
            for container in containers {
                var readable = false
                if let app = appBundle(
                    in: container,
                    bundleID: bundleID,
                    activating: true,
                    anyReadable: &readable
                ) {
                    rememberBundle(app, bundleID: bundleID)
                    return app
                }
            }
        }

        log("patch: no .app for \(bundleID) inside \(appBundleRoot)", level: .warning)
        return nil
    }

    /// The bundle volume is closed on 27.x (class 7 and class 13 both answer
    /// `-3` from containermanagerd), so the data container is the only tree a
    /// package can live in. It never ships `Data/Raw` itself, and the game
    /// decides where it reads hot-update assets, so its layout has to be in
    /// the log: that listing is what says whether an asset target exists at
    /// all or the package is pointed at a path this build never reads.
    private static var didDescribeDataContainer = false

    static func logDataContainerLayout(_ root: String) {
        guard !didDescribeDataContainer else { return }
        didDescribeDataContainer = true
        let fileManager = FileManager.default
        func listing(_ relative: String) -> String? {
            let path = relative.isEmpty
                ? root
                : (root as NSString).appendingPathComponent(relative)
            guard fileManager.fileExists(atPath: path),
                  let names = try? fileManager.contentsOfDirectory(atPath: path) else {
                return nil
            }
            if names.isEmpty { return "<empty>" }
            let limit = 14
            let shown = names.sorted().prefix(limit).joined(separator: ", ")
            return names.count > limit ? shown + " …(\(names.count))" : shown
        }
        var notes: [String] = []
        for relative in [
            "",
            "Documents",
            "Documents/Data",
            "Documents/Data/Raw",
            "Documents/Data/Raw/ios",
            "Documents/Data/Raw/ios/gameassetbundles",
            "Library",
            "Library/Caches",
            "Library/Application Support"
        ] {
            guard let note = listing(relative) else { continue }
            notes.append("\(relative.isEmpty ? "root" : relative): \(note)")
        }
        log(
            "patch: data container layout — "
                + (notes.isEmpty ? "nothing is readable" : notes.joined(separator: " | ")),
            level: .info
        )
    }

    /// Free Fire keeps no `Documents/Data`, but it does write the hot-update
    /// tree it loads at runtime inside its own container (`Library/Caches`,
    /// `Documents/contentcache`). Only a bounded walk can name the file the
    /// package has to land on, so the walk reports it with its size.
    private static var didSearchAssetTree = false

    static func logAssetTreeSearch(_ root: String) {
        guard !didSearchAssetTree else { return }
        didSearchAssetTree = true
        let fileManager = FileManager.default
        // The shipped package leaf is `assetindexer.tdn~2F53YNFWXQZyPdFl8HWBBwtXk~3D`,
        // but the hot-update copy carries its own token, so both the logical
        // name and the shipped token are searched for.
        let needles = ["assetindexer", "53ynfw", "raw.tmp"]
        let maxDepth = 8
        let maxDirectories = 4_000

        var queue: [(path: String, depth: Int)] = [(root, 0)]
        var visited = 0
        var files: [String] = []
        var directories: [String] = []

        while !queue.isEmpty, visited < maxDirectories {
            let (path, depth) = queue.removeFirst()
            visited += 1
            guard let children = try? fileManager.contentsOfDirectory(atPath: path) else {
                continue
            }
            for child in children {
                let full = (path as NSString).appendingPathComponent(child)
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: full, isDirectory: &isDirectory) else {
                    continue
                }
                let relative = full.count > root.count + 1
                    ? String(full.dropFirst(root.count + 1))
                    : child
                let lowered = child.lowercased()
                if needles.contains(where: { lowered.contains($0) }) {
                    if isDirectory.boolValue {
                        if directories.count < 16 { directories.append(relative) }
                    } else if files.count < 20 {
                        var size: Int64 = 0
                        if let attributes = try? fileManager.attributesOfItem(atPath: full),
                           let number = attributes[.size] as? NSNumber {
                            size = number.int64Value
                        }
                        files.append("\(relative) (\(size) B)")
                    }
                }
                if isDirectory.boolValue, depth < maxDepth {
                    queue.append((full, depth + 1))
                }
            }
        }

        log(
            "patch: asset tree search — \(visited) dirs, files: "
                + (files.isEmpty ? "none" : files.joined(separator: ", "))
                + ", dirs: "
                + (directories.isEmpty ? "none" : directories.joined(separator: ", ")),
            level: .info
        )
        logHotUpdateLayout(root)
    }

    /// The hot-update trees the game loads, one level deeper than the asset
    /// search so a package target can be matched exactly: whether
    /// `ios/gameassetbundles` mirrors the bundle (`avatar/assetindexer...`) or
    /// flattens it (`gameassetbundles.<token>`).
    static func logHotUpdateLayout(_ root: String) {
        let fileManager = FileManager.default
        func names(_ path: String, limit: Int = 24) -> [String] {
            guard let contents = try? fileManager.contentsOfDirectory(atPath: path) else {
                return []
            }
            return contents.sorted().prefix(limit).map { $0 }
        }
        func describeSizes(_ relative: String, limit: Int = 16) -> String? {
            let path = URL(fileURLWithPath: root).appendingPathComponent(relative).path
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  let contents = try? fileManager.contentsOfDirectory(atPath: path) else {
                return nil
            }
            let shown = contents.sorted().prefix(limit).map { name -> String in
                var size: Int64 = 0
                if let attributes = try? fileManager.attributesOfItem(
                    atPath: (path as NSString).appendingPathComponent(name)
                ), let number = attributes[.size] as? NSNumber {
                    size = number.int64Value
                }
                return "\(name) (\(size) B)"
            }
            return "\(relative): " + (shown.isEmpty ? "<empty>" : shown.joined(separator: ", "))
        }

        func describe(_ relative: String) -> String? {
            let path = URL(fileURLWithPath: root).appendingPathComponent(relative).path
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return nil
            }
            let listing = names(path)
            return "\(relative): " + (listing.isEmpty ? "<empty>" : listing.joined(separator: ", "))
        }

        let contentCache = "Documents/contentcache"
        var notes: [String] = []
        for category in names(URL(fileURLWithPath: root).appendingPathComponent(contentCache).path) {
            let base = "\(contentCache)/\(category)"
            for relative in [
                base,
                "\(base)/ios",
                "\(base)/ios/gameassetbundles",
                "\(base)/ios/gameassetbundles/avatar",
                "\(base)/ios/gameassetbundles/avatarassets",
                "\(base)/ios/optionalavatarres",
                "\(base)/ios/optionalavatarres/gameassetbundles"
            ] {
                if let note = describe(relative) { notes.append(note) }
            }
        }
        for relative in [
            "\(contentCache)/Temp/ios/MultiThread/OptionalAvatarRes",
            "Documents/ScreenShotAvatar"
        ] {
            if let note = describeSizes(relative) { notes.append(note) }
        }

        // The avatar directory decides whether the patched asset is the one the
        // game reads. Sizes, headers and a gzip member's declared length are
        // enough to tell a stored asset from a compressed copy of it.
        func describeAvatarFiles(_ relative: String) -> String? {
            let path = URL(fileURLWithPath: root).appendingPathComponent(relative).path
            guard let contents = try? fileManager.contentsOfDirectory(atPath: path),
                  !contents.isEmpty else { return nil }
            let shown = contents.sorted().map { name -> String in
                let full = (path as NSString).appendingPathComponent(name)
                var size: Int64 = 0
                if let attributes = try? fileManager.attributesOfItem(atPath: full),
                   let number = attributes[.size] as? NSNumber {
                    size = number.int64Value
                }
                var note = "\(name) (\(size) B)"
                if let handle = FileHandle(forReadingAtPath: full) {
                    let head = handle.readData(ofLength: 4)
                    let whole = size <= 8_000_000 ? handle.readDataToEndOfFile() : Data()
                    try? handle.close()
                    if head.count == 4 {
                        note += " [\(head.map { String(format: "%02x", $0) }.joined())]"
                        if head[0] == 0x1f, head[1] == 0x8b, whole.count >= 18 {
                            let tail = whole.suffix(4)
                            let inflated = tail.reversed().reduce(0) { $0 << 8 | Int($1) }
                            note += " gzip, inflated \(inflated) B"
                        }
                    }
                }
                return note
            }
            return "\(relative) details: " + shown.joined(separator: ", ")
        }
        if let note = describeAvatarFiles("\(contentCache)/Compulsory/ios/gameassetbundles/avatar") {
            notes.append(note)
        }
        if let note = describeSizes("\(contentCache)/Compulsory/ios", limit: 4) {
            notes.append(note)
        }
        log(
            "patch: hot-update layout — "
                + (notes.isEmpty ? "nothing readable" : notes.joined(separator: " | ")),
            level: .info
        )
    }

    private static func rememberBundle(_ path: String, bundleID: String) {
        UserDefaults.standard.set(path, forKey: bundleCachePrefix + bundleID)
        log("patch: app bundle resolved at \(path)")
    }

    /// `<container>/<Name>.app`, matched by its Info.plist identifier.
    private static func appBundle(
        in container: String,
        bundleID: String,
        activating: Bool,
        anyReadable: inout Bool
    ) -> String? {
        var names = (try? FileManager.default.contentsOfDirectory(atPath: container)) ?? []
        if names.isEmpty {
            _ = activateSandboxAccess(to: container)
            names = (try? FileManager.default.contentsOfDirectory(atPath: container)) ?? []
        }

        for name in names where name.hasSuffix(".app") {
            let candidate = PatchPath.canonicalContainerPath(
                (container as NSString).appendingPathComponent(name)
            )
            if activating {
                _ = activateSandboxAccess(to: candidate)
            }
            guard let identifier = bundleIdentifier(atBundlePath: candidate) else { continue }
            anyReadable = true
            guard identifier == bundleID else { continue }
            let activated = activateSandboxAccess(to: candidate)
            guard activated
                || (try? FileManager.default.contentsOfDirectory(atPath: candidate)) != nil else {
                continue
            }
            return candidate
        }
        return nil
    }

    private static func bundleIdentifier(atBundlePath path: String) -> String? {
        let plistPath = (path as NSString).appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any] else {
            return nil
        }
        return plist["CFBundleIdentifier"] as? String
    }

    /// Grants this process a read-write sandbox extension for an absolute
    /// path. Two independent routes: worse_query (needs an App Group and is
    /// refused for everything outside the data containers) and the
    /// part-domain traversal in bad_query, which is the only one that reaches
    /// `/var/containers/Bundle/Application`. The traversal is tried with this
    /// build's own group first and with the system group as the fallback.
    static func activateSandboxAccess(to path: String) -> Bool {
        // worse_query only ever resolves inside the data volume, so the swap
        // is skipped for bundle paths instead of paying a refusal per call.
        let canonical = PatchPath.canonicalContainerPath(path)
        let inDataVolume = canonical.hasPrefix(
            PatchPath.canonicalContainerPath(appDataRoot) + "/"
        )
        if inDataVolume,
           let group = MCMAppGroupIdentifier(),
           activateEscape(path, group: group) {
            return true
        }
        return activateTraversalGrant(to: path)
    }

    /// Part-domain traversal (`bad_query`) for a directory tree. The 3105
    /// browser grants the app-data root before reading container metadata;
    /// without that grant a re-signed build only sees the containers it
    /// already holds sandbox tokens for.
    static func activateTraversalGrant(to path: String) -> Bool {
        let clean = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard clean.hasPrefix("/") else { return false }
        let key = PatchPath.canonicalContainerPath(clean)

        badQueryLock.lock()
        let alreadyGranted = traversalGrants.contains(key)
        badQueryLock.unlock()
        if alreadyGranted { return true }

        guard activateBadQuery(clean) else { return false }

        // Consumed extensions live for the life of the process, so a second
        // request for the same tree only burns another handle.
        badQueryLock.lock()
        traversalGrants.insert(key)
        badQueryLock.unlock()
        return true
    }

    private static let badQueryLock = NSLock()
    /// Consumed extensions stay consumed for the life of the process, so the
    /// handles are kept instead of released.
    private static var badQueryHandles: [Int64] = []
    /// Paths whose traversal grant already succeeded.
    private static var traversalGrants: Set<String> = []

    private static func activateBadQuery(_ path: String) -> Bool {
        let clean = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard clean.hasPrefix("/") else { return false }

        // Class 7 asks for a group this build is actually entitled to, and
        // containermanagerd resolves its part without confining part_domain
        // (that is the whole worse_query escape). Class 13 needs the
        // systemgroup identity of a build signed as com.apple.*, which a
        // re-signed app does not have: on 27.0.1 it answers `no result` (-3)
        // for /var/containers/Bundle/Application, so it goes last.
        if let group = MCMAppGroupIdentifier(),
           consumeBadQuery(clean, group: group) {
            log("patch: bad_query granted access to \(clean) via group \(group)")
            return true
        }
        if consumeBadQuery(clean, group: nil) {
            log("patch: bad_query granted access to \(clean) via system group")
            return true
        }
        return false
    }

    /// `create` is only a guard flag in bad_query.c (it skips the lstat), and
    /// the query itself is identical, so a target the sandbox cannot stat is
    /// still traversed.
    private static func consumeBadQuery(_ clean: String, group: String?) -> Bool {
        var pathC = clean.utf8CString.map { $0 }
        let handle: Int64
        if var groupC = group.map({ identifier in Array(identifier.utf8CString) }) {
            handle = groupC.withUnsafeMutableBufferPointer { buffer in
                bad_query(&pathC, true, buffer.baseAddress, false)
            }
        } else {
            handle = bad_query(&pathC, true, nil, false)
        }
        guard handle >= 0 else {
            log(
                "patch: bad_query refused \(clean) via \(group ?? "systemgroup") -> \(handle)",
                level: .info
            )
            return false
        }
        badQueryLock.lock()
        badQueryHandles.append(handle)
        badQueryLock.unlock()
        return true
    }

    // MARK: - Free route (worse_query, iOS 26.0–27.3)

    // containermanagerd mints a sandbox extension for the *resolved* part path
    // without checking that the resolution stays inside the container, so a
    // group's Library/Caches symlinked at a foreign container becomes a
    // read-write token for that container. Only an App Group entitlement is
    // needed, which AltStore / SideStore / Impactor provision with a free
    // Apple ID: no certificate, no kernel r/w, no MobileHouseArrest identity.

    static let escapeCachePrefix = "container.worse."
    static let escapeScanPrefix = "container.worse.scan."
    /// Container path reported by the pairing tunnel (InstallationProxy). It
    /// is exact, so it is tried before any inode walk.
    static let escapeHintPrefix = "container.hint."
    /// Rise of the inode walk when the group container's own inode is unknown.
    /// A fixed 2M cap stops before the newest containers: on iOS 27 the group
    /// container inode is already 16M, so every third-party app sits above it.
    static let escapeScanInodeBase: Int64 = 2_000_000
    /// Inodes walked on each side of the group container inode first; a miss
    /// falls back to the full range anchored to that same inode.
    static let escapeScanWindow: Int64 = 1_000_000
    /// A failed scan costs seconds; status refreshes call this repeatedly, so
    /// a miss backs off instead of stalling every refresh and the tunnel.
    static let escapeScanRetryInterval: TimeInterval = 20

    static func resolveByAppGroupEscape(bundleID: String) -> String? {
        guard let group = MCMAppGroupIdentifier() else {
            log("patch: worse_query unavailable — signature has no App Group", level: .warning)
            return nil
        }

        if let cached = cachedEscapeContainer(bundleID: bundleID),
           activateEscape(cached, group: group),
           containerBelongsTo(cached, bundleID: bundleID) {
            log("patch: worse_query reused cached container \(cached)")
            return PatchPath.canonicalContainerPath(cached)
        }

        // A path reported by the pairing tunnel costs one activate call, no
        // inode walk and no back-off wait, and it is the only way to reach a
        // container the scan window does not cover.
        if let hint = knownContainerHint(bundleID: bundleID),
           activateEscape(hint, group: group),
           containerBelongsTo(hint, bundleID: bundleID) {
            rememberEscapeContainer(hint, bundleID: bundleID)
            log(
                "patch: worse_query matched \(bundleID) at \(hint) (path from pairing)",
                level: .success
            )
            return PatchPath.canonicalContainerPath(hint)
        }

        // A miss is remembered briefly: the status view resolves the container
        // on every refresh, and repeating a full inode walk each time makes
        // the app unresponsive. The retry below still re-scans after 20s.
        let scanKey = escapeScanPrefix + bundleID
        if let lastAttempt = UserDefaults.standard.object(forKey: scanKey) as? Date {
            let elapsed = Date().timeIntervalSince(lastAttempt)
            if elapsed < escapeScanRetryInterval {
                log(
                    "patch: worse_query backoff — retrying in "
                        + "\(Int(escapeScanRetryInterval - elapsed))s",
                    level: .info
                )
                return nil
            }
        }
        UserDefaults.standard.set(Date(), forKey: scanKey)
        logEscapeScanWindow(group: group)

        // Containers are numbered by inode on the shared data volume and the
        // scan can only see up to the cap it is given. Recent iOS numbers the
        // app containers far above any fixed cap (the group container alone is
        // at 16M+ on 27.x), so the window around the group container's inode is
        // walked first and the full range still ends past it.
        var candidates = scanCandidates(group: group)
            .filter { isApplicationContainerPath($0) }
        if candidates.isEmpty {
            candidates = enumerateDirectories(path: appDataRoot)
                .filter { isApplicationContainerPath($0) }
        }
        guard !candidates.isEmpty else {
            log("patch: worse_query found no app containers to probe", level: .warning)
            return nil
        }

        // Containers are addressed by UUID, and the inode scan is the only
        // enumeration available before the escape is active. Probe them in
        // order and stop at the first one that answers for this bundle id.
        log(
            "patch: worse_query probing \(candidates.count) app containers, group \(group)",
            level: .info
        )
        var activated = 0
        var readable = 0
        var redirected = 0
        var seen: [String] = []
        for (index, candidate) in candidates.enumerated() {
            guard activateEscape(candidate, group: group) else {
                if index % 50 == 0 {
                    log("patch: worse_query probe \(index)/\(candidates.count) refused", level: .info)
                }
                continue
            }
            activated += 1

            // If containermanagerd answers with a different path than the one
            // the symlink points at, the token belongs to another container
            // and every read below fails no matter how the match is checked.
            if let resolved = MCMWorseQueryResolvedPath(candidate) {
                let canonicalResolved = PatchPath.canonicalContainerPath(resolved)
                let canonicalCandidate = PatchPath.canonicalContainerPath(candidate)
                if canonicalResolved != canonicalCandidate {
                    redirected += 1
                    if redirected <= 3 {
                        log(
                            "patch: worse_query resolved \(canonicalCandidate) as \(canonicalResolved)",
                            level: .warning
                        )
                    }
                }
            }

            if let identifier = containerIdentifierHint(candidate) {
                readable += 1
                if seen.count < 40, !seen.contains(identifier) {
                    seen.append(identifier)
                }
            }

            if containerBelongsTo(candidate, bundleID: bundleID) {
                rememberEscapeContainer(candidate, bundleID: bundleID)
                log("patch: worse_query matched \(bundleID) at \(candidate)", level: .success)
                return PatchPath.canonicalContainerPath(candidate)
            }
            MCMWorseQueryRelease(candidate)
        }

        MCMWorseQueryReleaseAll()
        log(
            "patch: worse_query probed \(candidates.count): activated \(activated),"
                + " identifiers readable \(readable), resolved elsewhere \(redirected)",
            level: .warning
        )
        if !seen.isEmpty {
            log("patch: worse_query containers seen: \(seen.sorted().joined(separator: ", "))")
        }
        if activated == 0 {
            log(
                "patch: worse_query could not activate any container — the App Group"
                    + " container is not writable by this signature",
                level: .warning
            )
        }
        log("patch: worse_query escaped but found no \(bundleID) container", level: .warning)
        return nil
    }

    /// Remembers the data container the pairing tunnel reported for a bundle
    /// id, so the escape can target it directly instead of walking the volume.
    static func noteContainerPath(_ path: String, bundleID: String) {
        let canonical = PatchPath.canonicalContainerPath(path)
        guard isApplicationContainerPath(canonical) else { return }
        if UserDefaults.standard.string(forKey: escapeHintPrefix + bundleID) != canonical {
            log("patch: remembered \(bundleID) container \(canonical)")
        }
        UserDefaults.standard.set(canonical, forKey: escapeHintPrefix + bundleID)
    }

    private static func knownContainerHint(bundleID: String) -> String? {
        guard let value = UserDefaults.standard.string(forKey: escapeHintPrefix + bundleID),
              isApplicationContainerPath(value) else {
            return nil
        }
        return value
    }

    private static func rememberEscapeContainer(_ path: String, bundleID: String) {
        UserDefaults.standard.set(path, forKey: escapeCachePrefix + bundleID)
        UserDefaults.standard.removeObject(forKey: escapeScanPrefix + bundleID)
    }

    private static func groupContainerInode(group: String) -> Int64? {
        guard let url = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: group
        ) else { return nil }
        var info = stat()
        return url.path.withCString { path in
            stat(path, &info) == 0 ? Int64(info.st_ino) : nil
        }
    }

    /// Full-range cap, anchored to the group container inode. A cap below that
    /// inode can never see a container installed on this iOS generation.
    private static func escapeScanInodeCap(group: String) -> Int64 {
        guard let inode = groupContainerInode(group: group) else {
            return escapeScanInodeBase
        }
        return max(escapeScanInodeBase, inode + escapeScanInodeBase)
    }

    private static func scanCandidates(group: String) -> [String] {
        var candidates: [String] = []
        var seen: Set<String> = []
        func collect(_ paths: [String]) {
            for path in paths where seen.insert(path).inserted {
                candidates.append(path)
            }
        }

        if let inode = groupContainerInode(group: group), inode > 1 {
            let lower = max(1, inode - escapeScanWindow)
            collect(MCMScanAppContainersRange(group, lower, inode + escapeScanWindow))
        }
        if candidates.isEmpty {
            collect(MCMScanAppContainersRange(group, 1, escapeScanInodeCap(group: group)))
        }
        return candidates
    }

    /// The inode window is the only lever when the escape finds nothing, so
    /// the group container's own inode is logged next to the ranges walked.
    private static func logEscapeScanWindow(group: String) {
        let inode = groupContainerInode(group: group)
        let fullCap = escapeScanInodeCap(group: group)
        let window = inode.map {
            "\(max(1, $0 - escapeScanWindow))…\($0 + escapeScanWindow) then 1…\(fullCap)"
        } ?? "1…\(fullCap)"
        log(
            "patch: worse_query scanning inodes \(window)"
                + " (group container inode \(inode.map(String.init) ?? "unknown"))"
        )
    }

    private static func containerIdentifierHint(_ path: String) -> String? {
        if let metadata = readContainerMetadata(containerPath: path), !metadata.bundleID.isEmpty {
            return metadata.bundleID
        }
        return MCMContainerIdentifierForPath(path)
    }

    static func activateEscape(_ path: String, group: String) -> Bool {
        var escapeError: NSString?
        let activated = MCMWorseQueryActivate(path, group, &escapeError)
        if !activated, let escapeError {
            log("patch: worse_query refused \(path) — \(escapeError)", level: .info)
        }
        return activated
    }

    private static func cachedEscapeContainer(bundleID: String) -> String? {
        guard let value = UserDefaults.standard.string(forKey: escapeCachePrefix + bundleID),
              isApplicationContainerPath(value),
              FileManager.default.fileExists(atPath: value) else {
            return nil
        }
        return value
    }

    /// Metadata first, then the container xattr, then files the game itself
    /// writes, so a wrong container is never patched.
    private static func containerBelongsTo(_ path: String, bundleID: String) -> Bool {
        if let metadata = readContainerMetadata(containerPath: path),
           metadata.bundleID == bundleID {
            return true
        }
        // The metadata keys have moved between iOS releases, so the record is
        // also searched as raw bytes before the container is written off.
        if metadataRecordContains(path, bundleID: bundleID) {
            return true
        }
        if MCMContainerIdentifierForPath(path) == bundleID {
            return true
        }
        let markers = [
            "Library/Preferences/\(bundleID).plist",
            "Library/Saved Application State/\(bundleID).savedState",
            "Library/Caches/\(bundleID)",
            "Documents/Data/Raw/ios/gameassetbundles/cache_res.fileinfo"
        ]
        if markers.contains(where: {
            FileManager.default.fileExists(
                atPath: (path as NSString).appendingPathComponent($0)
            )
        }) {
            return true
        }
        // Containers whose metadata was never readable were named from their
        // own saved state / preferences. Validate the hint the same way so a
        // path discovered by the Files tab can be reopened after a relaunch.
        return inferContainerIdentity(
            containerPath: path,
            knownIdentifiers: [bundleID]
        ) == bundleID
    }

    static func resolveByMetadataScan(bundleID: String) -> String? {
        // Raw metadata reads do not need kernel r/w: one traversal grant is
        // enough, and when the grant is denied the scan simply finds nothing.
        // Do not gate this on KernelExploit.hasSandboxAccess() — on iOS 26/27
        // that flag is false until the kernel exploit runs, while the free
        // App Group route is already usable.
        _ = activateTraversalGrant(to: appDataRoot)

        let directories = enumerateDirectories(path: appDataRoot)
        guard !directories.isEmpty else {
            log("patch: metadata scan found no app containers", level: .warning)
            return nil
        }

        var unreadable: [String] = []
        for directory in directories {
            guard UUID(uuidString: (directory as NSString).lastPathComponent) != nil else {
                continue
            }
            guard let metadata = readContainerMetadata(containerPath: directory) else {
                unreadable.append(directory)
                continue
            }
            guard metadata.bundleID == bundleID else { continue }
            let canonical = PatchPath.canonicalContainerPath(directory)
            guard isApplicationContainerPath(canonical) else { continue }
            noteContainerPath(canonical, bundleID: bundleID)
            return canonical
        }

        // The root grant did not cover these records (or was refused). 3105
        // requests a traversal grant for the individual container before
        // giving up on its metadata.
        for directory in unreadable {
            guard activateTraversalGrant(to: directory),
                  let metadata = readContainerMetadata(containerPath: directory),
                  metadata.bundleID == bundleID else {
                continue
            }
            let canonical = PatchPath.canonicalContainerPath(directory)
            guard isApplicationContainerPath(canonical) else { continue }
            noteContainerPath(canonical, bundleID: bundleID)
            return canonical
        }
        return nil
    }

    static func isApplicationContainerPath(_ path: String) -> Bool {
        let canonicalRoot = PatchPath.canonicalContainerPath(appDataRoot)
        let canonicalPath = PatchPath.canonicalContainerPath(path)
        guard canonicalPath.hasPrefix(canonicalRoot + "/") else { return false }
        return UUID(uuidString: (canonicalPath as NSString).lastPathComponent) != nil
    }

    /// Installed-app catalogue from LaunchServices. This is the primary
    /// source used by the 3105 Files tab: it names every app on the device.
    ///
    /// Unlike the first port of this function it keeps entries whose data
    /// container URL is hidden. iOS only reports another app's container URL
    /// to a process it trusts; a re-signed build usually gets a bundle id and
    /// a display name but an empty path. Dropping those entries here used to
    /// leave the Files tab with nothing but the two games and the hard-coded
    /// 3105 row even though the containers were on disk. The identifiers are
    /// still valuable: they name the metadata/xattr/inferred containers found
    /// by `installedContainers()` and confirm their identities.
    static func installedAppCatalog() -> [(
        bundleID: String, displayName: String, containerPath: String
    )] {
        let raw = MCMInstalledAppInfo() as? [String: Any] ?? [:]
        var result: [(bundleID: String, displayName: String, containerPath: String)] = []
        for (key, value) in raw {
            guard let bundleID = key as? String,
                  !bundleID.isEmpty,
                  let info = value as? [String: Any] else { continue }

            var path = info["container"] as? String ?? ""
            if !path.hasPrefix("/"), UUID(uuidString: path) != nil {
                // MobileInstallation reports `DataContainer` as the bare
                // container UUID on some releases; rebuild the absolute path.
                path = (appDataRoot as NSString).appendingPathComponent(path)
            }
            if !isApplicationContainerPath(path) {
                path = MCMActivateContainerPath(2, bundleID, false, nil) ?? ""
            }
            if !isApplicationContainerPath(path) {
                // Path lookup without an activation lease lacks the
                // MobileHouseArrest identity check, so it can still return
                // the path of an installed app on the free signature.
                path = MCMContainerPathForIdentifier(2, bundleID, false, nil) ?? ""
            }
            if !path.isEmpty, isApplicationContainerPath(path) {
                noteContainerPath(path, bundleID: bundleID)
                path = PatchPath.canonicalContainerPath(path)
            } else {
                path = ""
            }

            result.append((
                bundleID: bundleID,
                displayName: info["name"] as? String ?? "",
                containerPath: path
            ))
        }
        log(
            "patch: LaunchServices catalog returned \(result.count) apps"
                + " (\(result.filter { !$0.containerPath.isEmpty }.count) with a container path)"
        )
        return result
    }

    /// Every app container the device will name. Mirrors the 3105 discovery
    /// order: LaunchServices first, then MCM class-2 identifiers, then a
    /// traversal-granted walk of the data root. The filesystem pass is what
    /// recovers apps on builds where both MCM queries are refused.
    ///
    /// The result is memoised briefly because SwiftUI re-evaluates the Game
    /// tab's container list on every state change, and a discovery pass walks
    /// every container. Callers that must see a newly installed app pass
    /// `forceRefresh`.
    static func installedContainers(forceRefresh: Bool = false) -> [ContainerMetadata] {
        containerCatalogLock.lock()
        if !forceRefresh,
           let cached = cachedContainerCatalog,
           let cachedAt = cachedContainerCatalogAt,
           Date().timeIntervalSince(cachedAt) < containerCatalogTTL {
            containerCatalogLock.unlock()
            return cached
        }
        containerCatalogLock.unlock()

        let discovered = discoverInstalledContainers()

        containerCatalogLock.lock()
        cachedContainerCatalog = discovered
        cachedContainerCatalogAt = Date()
        containerCatalogLock.unlock()
        return discovered
    }

    private static let containerCatalogLock = NSLock()
    private static var cachedContainerCatalog: [ContainerMetadata]?
    private static var cachedContainerCatalogAt: Date?
    private static let containerCatalogTTL: TimeInterval = 20

    private static func discoverInstalledContainers() -> [ContainerMetadata] {
        var ordered: [ContainerMetadata] = []
        var seen: Set<String> = []

        func append(_ bundleID: String, _ displayName: String) {
            let identifier = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty,
                  !identifier.hasPrefix("systemgroup."),
                  seen.insert(identifier).inserted else { return }
            ordered.append(ContainerMetadata(
                bundleID: identifier,
                displayName: name.isEmpty ? identifier : name
            ))
        }

        // LaunchServices names are used for every later source, including
        // containers whose own metadata record is unreadable.
        let catalog = installedAppCatalog()
        var launchServicesNames: [String: String] = [:]
        var launchServicesIdentifiers: Set<String> = []
        for app in catalog {
            launchServicesIdentifiers.insert(app.bundleID)
            launchServicesNames[app.bundleID] = app.displayName
            if !app.containerPath.isEmpty {
                append(app.bundleID, app.displayName)
            }
        }

        // Class 2 is the app-data container class. Enumeration can succeed
        // even when `MCMActivateContainerPath` is refused (this build does not
        // carry the MobileHouseArrest identity), so an identifier from this
        // list is kept even without a path: the container provably exists.
        var enumerationError: NSString?
        let identifiers = MCMEnumerateIdentifiersForClass(2, 1_024, &enumerationError) as? [String] ?? []
        if identifiers.isEmpty {
            log(
                "patch: MCM class-2 enumeration unavailable — "
                    + (enumerationError.map(String.init) ?? "no identifiers"),
                level: .info
            )
        }
        for bundleID in identifiers where isPlausibleBundleIdentifier(bundleID) {
            var path = MCMActivateContainerPath(2, bundleID, false, nil) ?? ""
            if path.isEmpty {
                // The non-activating lookup is not gated on the
                // MobileHouseArrest identity and frequently succeeds where
                // the lease request is refused.
                path = MCMContainerPathForIdentifier(2, bundleID, false, nil) ?? ""
            }
            if !path.isEmpty, isApplicationContainerPath(path) {
                let name = readContainerMetadata(containerPath: path)?.displayName
                    ?? launchServicesNames[bundleID]
                    ?? ""
                noteContainerPath(path, bundleID: bundleID)
                append(bundleID, name)
            } else {
                append(bundleID, launchServicesNames[bundleID] ?? "")
            }
        }

        // Identifiers from either catalogue confirm an inferred container
        // identity. MCM names apps even when LaunchServices returned nothing.
        var knownIdentifiers = launchServicesIdentifiers
        for identifier in identifiers where isPlausibleBundleIdentifier(identifier) {
            knownIdentifiers.insert(identifier)
        }

        // The root traversal grant is the 3105 fallback: it makes every
        // container's metadata plist readable, and the xattr names the
        // container even when the plist itself is missing. Saved-state,
        // preference and snapshot files are the last identity source.
        let granted = activateTraversalGrant(to: appDataRoot)
        if !granted {
            log(
                "patch: no root traversal grant for \(appDataRoot);"
                    + " trying each container individually",
                level: .info
            )
        }

        var filesystemResolved = 0
        var unresolved = 0
        for directory in enumerateDirectories(path: appDataRoot) {
            guard isApplicationContainerPath(directory) else { continue }

            if let metadata = readableContainerMetadata(containerPath: directory),
               isPlausibleBundleIdentifier(metadata.bundleID) {
                let name = metadata.displayName.isEmpty
                    ? (launchServicesNames[metadata.bundleID] ?? "")
                    : metadata.displayName
                noteContainerPath(directory, bundleID: metadata.bundleID)
                append(metadata.bundleID, name)
                filesystemResolved += 1
                continue
            }

            if let identifier = MCMContainerIdentifierForPath(directory),
               isPlausibleBundleIdentifier(identifier),
               !identifier.hasPrefix("systemgroup.") {
                noteContainerPath(directory, bundleID: identifier)
                append(identifier, launchServicesNames[identifier] ?? "")
                filesystemResolved += 1
                continue
            }

            if let inferred = inferContainerIdentity(
                containerPath: directory,
                knownIdentifiers: knownIdentifiers
            ) {
                noteContainerPath(directory, bundleID: inferred)
                append(inferred, launchServicesNames[inferred] ?? "")
                filesystemResolved += 1
                continue
            }

            unresolved += 1
            log(
                "patch: could not name container \(directory)",
                level: .trace
            )
        }

        // LaunchServices still knows every installed app even when none of
        // their container paths was reportable. Keep those rows too: on this
        // signature the Files tab used to collapse to the two hard-coded games
        // because discovery dropped every app it could not pre-resolve.
        var catalogOnly = 0
        for app in catalog where !seen.contains(app.bundleID) {
            append(app.bundleID, app.displayName)
            catalogOnly += 1
        }
        if catalogOnly > 0 {
            log(
                "patch: added \(catalogOnly) LaunchServices apps without a discovered container",
                level: .info
            )
        }

        log(
            "patch: container catalog resolved \(ordered.count) apps"
                + " (LaunchServices \(catalog.count), filesystem \(filesystemResolved),"
                + " unresolved \(unresolved))"
        )
        return ordered.sorted { first, second in
            let lhs = first.displayName.isEmpty ? first.bundleID : first.displayName
            let rhs = second.displayName.isEmpty ? second.bundleID : second.displayName
            let order = lhs.localizedCaseInsensitiveCompare(rhs)
            if order == .orderedSame {
                return first.bundleID < second.bundleID
            }
            return order == .orderedAscending
        }
    }

    static func enumerateDirectories(path: String) -> [String] {
        let clean = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard clean.hasPrefix("/") else { return [] }

        if let names = try? FileManager.default.contentsOfDirectory(atPath: clean), !names.isEmpty {
            return names.map { (clean as NSString).appendingPathComponent($0) }
        }

        var pathC = clean.utf8CString.map { Int8($0) }
        guard let result = bad_query_list(&pathC, 2_000_000) else {
            log("enumerate: bad_query_list returned NULL for \(clean)", level: .warning)
            return []
        }
        defer { free(result) }
        let list = String(cString: result)
            .components(separatedBy: "\n")
            .filter { !$0.isEmpty }
        if !list.isEmpty {
            log("enumerate: inode fallback for \(clean) -> \(list.count) entries")
        }
        return list
    }

    private static func metadataRecordContains(_ containerPath: String, bundleID: String) -> Bool {
        let metadataPath = (containerPath as NSString).appendingPathComponent(
            ".com.apple.mobile_container_manager.metadata.plist"
        )
        guard let data = containerMetadataData(at: metadataPath), !data.isEmpty else {
            return false
        }
        var needles = [Data(bundleID.utf8)]
        if let utf16 = bundleID.data(using: .utf16LittleEndian) {
            needles.append(utf16)
        }
        return needles.contains { data.range(of: $0) != nil }
    }

    /// Metadata records are read with `fopen` first: on a sandbox-escaped
    /// process that succeeds even when `Data(contentsOf:)` cannot open the
    /// protected plist. This is the same read order the 3105 browser uses.
    private static func containerMetadataData(at path: String) -> Data? {
        if let handle = fopen(path, "r") {
            defer { _ = fclose(handle) }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while data.count < 262_144 {
                let count = fread(&buffer, 1, buffer.count, handle)
                if count <= 0 { break }
                data.append(contentsOf: buffer[0..<count])
            }
            if !data.isEmpty { return data }
        }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    static func readContainerMetadata(containerPath: String) -> ContainerMetadata? {
        let metadataPath = (containerPath as NSString).appendingPathComponent(
            ".com.apple.mobile_container_manager.metadata.plist"
        )
        guard let data = containerMetadataData(at: metadataPath),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any] else {
            return nil
        }

        let info = plist["MCMMetadataInfo"] as? [String: Any]
        let rawBundleID = firstNonEmptyString(
            in: plist,
            keys: ["MCMMetadataIdentifier", "CFBundleIdentifier"]
        ) ?? firstNonEmptyString(
            in: info,
            keys: ["CFBundleIdentifier", "ApplicationIdentifier", "MCMMetadataIdentifier"]
        ) ?? ""
        let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else { return nil }

        let rawDisplayName = firstNonEmptyString(
            in: info,
            keys: ["CFBundleDisplayName", "CFBundleName", "DisplayName"]
        ) ?? firstNonEmptyString(
            in: plist,
            keys: ["MCMMetadataDisplayName", "MCMMetadataInfoDisplayName"]
        ) ?? ""
        let displayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return ContainerMetadata(bundleID: bundleID, displayName: displayName)
    }

    /// Reads a container's metadata, retrying with a traversal grant for that
    /// single container when the root grant did not cover it. 3105 does the
    /// same before falling back to the files inside the container.
    private static func readableContainerMetadata(containerPath: String) -> ContainerMetadata? {
        if let metadata = readContainerMetadata(containerPath: containerPath) {
            return metadata
        }
        guard activateTraversalGrant(to: containerPath) else { return nil }
        return readContainerMetadata(containerPath: containerPath)
    }

    private static func firstNonEmptyString(
        in dictionary: [String: Any]?,
        keys: [String]
    ) -> String? {
        guard let dictionary else { return nil }
        for key in keys {
            if let value = dictionary[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    static func isPlausibleBundleIdentifier(_ value: String) -> Bool {
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty,
              identifier.utf8.count <= 255,
              identifier.contains("."),
              !identifier.contains(".."),
              identifier.first != ".",
              identifier.last != ".",
              UUID(uuidString: identifier) == nil,
              !identifier.hasPrefix("group."),
              !identifier.hasPrefix("systemgroup.") else {
            return false
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        return identifier.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Last-resort identity for a container whose metadata record is denied.
    /// A saved state is written by the owning app and is trusted directly; a
    /// preference or snapshot name is only accepted when LaunchServices or MCM
    /// also knows that bundle id. `nil` means the container stays unnamed and
    /// is not shown, exactly like 3105's UUID-only rows.
    private static func inferContainerIdentity(
        containerPath: String,
        knownIdentifiers: Set<String>
    ) -> String? {
        let library = (containerPath as NSString).appendingPathComponent("Library")
        let savedStates = directoryNames(
            at: (library as NSString).appendingPathComponent("Saved Application State")
        )
        let preferences = directoryNames(
            at: (library as NSString).appendingPathComponent("Preferences")
        )

        let savedCandidates = bundleCandidates(
            fromFileNames: savedStates,
            suffix: ".savedState",
            allowAppleIdentifier: true
        )
        if let strong = savedCandidates.first { return strong }

        let preferenceCandidates = bundleCandidates(
            fromFileNames: preferences,
            suffix: ".plist",
            allowAppleIdentifier: false
        )
        if let confirmed = preferenceCandidates.first(where: {
            knownIdentifiers.contains($0)
        }) {
            return confirmed
        }
        // LaunchServices can fail completely on a re-signed build. With no
        // identifiers to confirm against, one plausible preference file is
        // still the app that owns this container.
        if knownIdentifiers.isEmpty, preferenceCandidates.count == 1 {
            return preferenceCandidates[0]
        }

        let artifactDirectories = [
            "SplashBoard/Snapshots",
            "Caches/Snapshots",
            "Cookies",
            "WebKit"
        ]
        let artifactNames = artifactDirectories.flatMap {
            directoryNames(at: (library as NSString).appendingPathComponent($0))
        }
        return artifactBundleCandidates(from: artifactNames)
            .first(where: { knownIdentifiers.contains($0) })
    }

    private static func directoryNames(at path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }

    private static func isAcceptableCandidate(
        _ rawIdentifier: String,
        allowAppleIdentifier: Bool
    ) -> Bool {
        let identifier = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPlausibleBundleIdentifier(identifier) else { return false }
        return allowAppleIdentifier || !identifier.hasPrefix("com.apple.")
    }

    private static func bundleCandidates(
        fromFileNames names: [String],
        suffix: String,
        allowAppleIdentifier: Bool
    ) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for name in names where name.hasSuffix(suffix) {
            let identifier = String(name.dropLast(suffix.count))
            guard isAcceptableCandidate(identifier, allowAppleIdentifier: allowAppleIdentifier),
                  seen.insert(identifier).inserted else { continue }
            result.append(identifier)
        }
        return result
    }

    private static func artifactBundleCandidates(from names: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func append(_ rawIdentifier: String) {
            let identifier = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isAcceptableCandidate(identifier, allowAppleIdentifier: true),
                  seen.insert(identifier).inserted else { return }
            result.append(identifier)
        }

        for name in names {
            if name.hasSuffix(".binarycookies") {
                append(String(name.dropLast(".binarycookies".count)))
            } else if let separator = name.range(of: " - ") {
                append(String(name[..<separator.lowerBound]))
            } else {
                append(name)
            }
        }
        return result
    }

    static func containerExists(bundleID: String) -> Bool {
        var lookupError: NSString?
        if let path = MCMContainerPathForIdentifier(2, bundleID, false, &lookupError),
           isApplicationContainerPath(path) {
            return true
        }
        return resolveAppContainerPath(bundleID: bundleID) != nil
    }
}
