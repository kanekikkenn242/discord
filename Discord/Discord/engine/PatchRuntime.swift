import Foundation

enum PatchRuntime {
    /// Runs `body` with the first usable container backend. Order:
    /// 1. MCM / sandbox-escaped filesystem (iOS 17–18, 26 with kernel r/w)
    /// 2. On-demand kernel exploit, then MCM again
    /// 3. On-device pairing tunnel + House Arrest + AFC
    static func withFileSystem<T>(
        game: FreeFireGame,
        allowKernel: Bool,
        _ body: (PatchFileSystem) throws -> T
    ) throws -> T {
        try withFileSystem(target: .game(game), allowKernel: allowKernel, body)
    }

    static func withFileSystem<T>(
        target: PatchTarget,
        allowKernel: Bool,
        _ body: (PatchFileSystem) throws -> T
    ) throws -> T {
        if let root = accessibleLocalRoot(bundleID: target.bundleID) {
            let bundle = ContainerStore.resolveApplicationBundlePath(bundleID: target.bundleID)
            ContainerStore.logDataContainerLayout(root)
            ContainerStore.logAssetTreeSearch(root)
            log(
                "patch: backend = local container \(root)"
                    + (bundle.map { " + bundle \($0)" } ?? ""),
                level: .info
            )
            return try body(LocalPatchFileSystem(
                rootPath: root,
                bundleRoot: bundle,
                hotRoots: hotUpdateRoots(root: root, target: target)
            ))
        }

        if allowKernel, shouldTryKernel {
            log("patch: local container is not readable — running kernel exploit", level: .warning)
            let started = KernelExploit.run()
            if started, let root = accessibleLocalRoot(bundleID: target.bundleID) {
                let bundle = ContainerStore.resolveApplicationBundlePath(bundleID: target.bundleID)
                log("patch: backend = kernel/MCM after exploit", level: .success)
                return try body(LocalPatchFileSystem(
                    rootPath: root,
                    bundleRoot: bundle,
                    hotRoots: hotUpdateRoots(root: root, target: target)
                ))
            }
            log("patch: kernel route did not expose the container", level: .warning)
        }

        guard let pairingPath = PairingController.pairingFilePath() else {
            throw PatchServiceError.noAccess(
                "MCM did not resolve \(target.bundleID) and no pairing file is installed. "
                + "Import a pairing file, or start pairing and allow Developer Mode on this iPhone."
                + ContainerStore.diagnosticSuffix
            )
        }

        let tunnel = try AirliftTunnel()
        defer { tunnel.close() }

        log("patch: connecting pairing tunnel for \(target.bundleID)", level: .info)
        try tunnel.connect(pairingPath: pairingPath)
        log("patch: tunnel connected — vending \(target.bundleID)", level: .success)

        do {
            try tunnel.vendContainer(bundleID: target.bundleID)
        } catch {
            // House Arrest answers with a bare device string such as
            // `InstallationLookupFailed`; on its own it reads like a bug in
            // this app, so probe InstallationProxy before reporting it.
            let detail = tunnel.lastError
            log("patch: vend container refused — \(detail)", level: .error)

            // House Arrest only refused to *open* the container; the probe
            // still reports where it lives, and that path is all the free
            // worse_query escape needs. Try it before giving up.
            if PairingRouteDiagnosis.containerPath(
                pairingPath: pairingPath,
                bundleID: target.bundleID
            ) != nil,
               let root = ContainerStore.resolveAppContainerPath(bundleID: target.bundleID) {
                let bundle = ContainerStore.resolveApplicationBundlePath(bundleID: target.bundleID)
                log(
                    "patch: backend = worse_query at \(root) after the pairing probe",
                    level: .success
                )
                return try body(LocalPatchFileSystem(
                    rootPath: root,
                    bundleRoot: bundle,
                    hotRoots: hotUpdateRoots(root: root, target: target)
                ))
            }

            throw PatchServiceError.noAccess(
                PairingRouteDiagnosis.explain(
                    detail: detail,
                    target: target,
                    pairingPath: pairingPath
                )
                + ContainerStore.diagnosticSuffix
            )
        }

        let fileSystem = AirliftPatchFileSystem(tunnel: tunnel)
        return try body(fileSystem)
    }

    /// Free Fire does not read the shipped `Data/Raw/ios` from the signed
    /// bundle once it has started: the hot-update copy lives in its own
    /// container, either under `Library/Caches/<bundle id>` or under a
    /// `Documents/contentcache/<category>/ios` tree. Every existing one is
    /// offered to the file system so asset rules resolve where the game reads.
    private static func hotUpdateRoots(root: String, target: PatchTarget) -> [String] {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        var roots: [String] = []

        let caches = URL(fileURLWithPath: root)
            .appendingPathComponent("Library/Caches")
            .appendingPathComponent(target.bundleID)
        if fileManager.fileExists(atPath: caches.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            roots.append(caches.path)
        }

        let contentCache = URL(fileURLWithPath: root)
            .appendingPathComponent("Documents")
            .appendingPathComponent("contentcache")
        let categories = (try? fileManager.contentsOfDirectory(atPath: contentCache.path)) ?? []
        for category in categories.sorted() {
            let base = contentCache.appendingPathComponent(category)
            let ios = base.appendingPathComponent("ios")
            guard fileManager.fileExists(atPath: ios.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                continue
            }
            roots.append(base.path)
        }
        return roots
    }

    static func accessibleLocalRoot(bundleID: String) -> String? {
        guard let root = ContainerStore.resolveAppContainerPath(bundleID: bundleID) else {
            return nil
        }
        let fileManager = FileManager.default
        if (try? fileManager.contentsOfDirectory(atPath: root)) != nil {
            return root
        }
        // MCM can hand back the path without a token on a re-signed build.
        // One traversal grant makes the whole container readable, which the
        // file browser needs because it starts at the container root.
        if ContainerStore.activateSandboxAccess(to: root),
           (try? fileManager.contentsOfDirectory(atPath: root)) != nil {
            return root
        }
        let documents = (root as NSString).appendingPathComponent("Documents")
        if (try? fileManager.contentsOfDirectory(atPath: documents)) != nil {
            return root
        }
        return nil
    }

    private static var shouldTryKernel: Bool {
        let version = AppInfo.versionTuple
        return KernelExploit.isApplicable(
            major: version.major,
            minor: version.minor,
            patch: version.patch,
            build: AppInfo.osBuild
        )
    }

    static func backendDescription(game: FreeFireGame) -> String {
        backendDescription(target: .game(game))
    }

    static func backendDescription(target: PatchTarget) -> String {
        if accessibleLocalRoot(bundleID: target.bundleID) != nil {
            return "kernel/MCM"
        }
        if PairingController.pairingFilePath() != nil {
            return "pairing/AFC"
        }
        return "not available"
    }
}

/// Turns a bare House Arrest refusal into something the user can act on.
///
/// `InstallationLookupFailed` is the device's own answer, not an app error:
/// iOS vends the container of a development/enterprise-signed app over the
/// pairing tunnel, and refuses App Store apps even though their container
/// exists. Probing InstallationProxy separates "the game is not installed"
/// from "iOS will not hand this container out through House Arrest".
enum PairingRouteDiagnosis {
    static func explain(detail: String, game: FreeFireGame, pairingPath: String) -> String {
        explain(detail: detail, target: .game(game), pairingPath: pairingPath)
    }

    static func explain(detail: String, target: PatchTarget, pairingPath: String) -> String {
        let lowered = detail.lowercased()
        let lookupFailure = lowered.contains("installationlookup")
            || lowered.contains("applicationlookup")
        let permissionFailure = lowered.contains("perm_denied")
            || lowered.contains("permission")

        guard lookupFailure || permissionFailure else {
            return "House Arrest rejected the \(target.bundleID) container: \(detail)"
        }

        let container = containerPath(pairingPath: pairingPath, bundleID: target.bundleID)

        if let container {
            log(
                "patch: \(target.bundleID) is installed at \(container) — House Arrest still refused the vending",
                level: .warning
            )
            return "iOS refused to open the \(target.displayName) container (\(detail)). "
                + "The app is installed (\(container)), but the pairing tunnel only vends containers of "
                + "development/enterprise-signed apps — App Store apps are refused on this iOS version. "
                + "Use the MCM/kernel route, or sign and install the app with a development profile."
        }

        let other = FreeFireGame.allCases.first { $0.rawValue != target.bundleID }
        let otherInstalled = other.flatMap {
            containerPath(pairingPath: pairingPath, bundleID: $0.rawValue)
        }

        if let other, let otherInstalled {
            log("patch: \(other.rawValue) is installed at \(otherInstalled)", level: .warning)
            return "\(target.displayName) (\(target.bundleID)) is not installed on this iPhone. "
                + "\(other.displayName) is — switch the game in Profile › Game and try again."
        }

        return "No installed app with bundle id \(target.bundleID) answered InstallationProxy "
            + "(\(detail)). Install \(target.displayName) on this iPhone, or pick the other game in "
            + "Profile › Game. Also check that the imported pairing file belongs to this device."
    }

    /// Absolute data-container path from InstallationProxy. Unlike House
    /// Arrest this works for every installed app, so it is a reliable probe.
    static func containerPath(pairingPath: String, bundleID: String) -> String? {
        var container: UnsafeMutablePointer<CChar>?
        var error: UnsafeMutablePointer<CChar>?

        let code = pairingPath.withCString { path in
            bundleID.withCString { bundle in
                al_find_app_container(path, bundle, nil, nil, &container, &error)
            }
        }

        defer {
            if let error { al_string_free(error) }
            if let container { al_string_free(container) }
        }

        guard code == 0, let container else { return nil }
        let text = String(cString: container)
        guard !text.isEmpty else { return nil }
        // Hand the path to the escape: House Arrest refuses App Store apps,
        // but worse_query only needs to know which container to target.
        ContainerStore.noteContainerPath(text, bundleID: bundleID)
        return text
    }
}
