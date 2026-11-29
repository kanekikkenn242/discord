import Foundation
import CryptoKit
import CommonCrypto

struct PatchRule: Equatable {
    let source: String
    let destination: String
}

struct PatchPackage {
    let metaName: String
    let rawLength: Int?
    let compressed: Bool
    let files: [String: Data]
    let digests: [String: String]
    let rules: [PatchRule]
    let sourceURL: URL

    static let sharedPassword = "shared-server-secret"
    static let headerSize = 128
    private static let schemaMagic = Data("3105PATCH\0".utf8)

    var displayName: String {
        metaName.isEmpty ? sourceURL.deletingPathExtension().lastPathComponent : metaName
    }

    var totalPayloadBytes: Int {
        files.values.reduce(0) { $0 + $1.count }
    }

    var needsCacheToken: Bool {
        rules.contains { $0.destination.contains("{gz}") }
    }

    static func load(from url: URL, password: String = sharedPassword) throws -> PatchPackage {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)

        // The 3105 editor writes schema packages as a binary-plist envelope
        // behind `3105PATCH\0`, not the fixed 128-byte v1 header. Both formats
        // resolve to the same rules/files shape so the patch engine does not
        // need a second apply path.
        if data.count > schemaMagic.count,
           Data(data.prefix(schemaMagic.count)) == schemaMagic {
            return try loadSchema(from: data, sourceURL: url, password: password)
        }

        guard data.count >= headerSize else {
            throw PatchServiceError.invalidPackage("file is shorter than the 128-byte header")
        }

        let magic = String(data: data.subdata(in: 0..<4), encoding: .ascii) ?? ""
        guard magic == "3105" else {
            throw PatchServiceError.invalidPackage("bad magic '\(magic)'")
        }

        let version = readU32(data, 4)
        guard version == 1 else {
            throw PatchServiceError.unsupportedVersion(Int(version))
        }

        let salt = data.subdata(in: 8..<24)
        let iterations = readU32(data, 24)
        guard iterations > 0, iterations <= 1_000_000 else {
            throw PatchServiceError.invalidPackage("unreasonable PBKDF2 iteration count \(iterations)")
        }

        let wrappedKeyLength = readU32(data, 28)
        guard wrappedKeyLength == 32 else {
            throw PatchServiceError.invalidPackage("wrapped key length is \(wrappedKeyLength), expected 32")
        }

        let wrappedKey = data.subdata(in: 32..<64)
        let wrapNonce = data.subdata(in: 64..<76)
        let wrapTag = data.subdata(in: 76..<92)
        let payloadNonce = data.subdata(in: 92..<104)
        let payloadTag = data.subdata(in: 104..<120)
        let cipherLength = readU64(data, 120)

        let expectedSize = UInt64(headerSize) + cipherLength
        guard UInt64(data.count) == expectedSize else {
            throw PatchServiceError.invalidPackage(
                "size \(data.count) does not match header length \(expectedSize)"
            )
        }

        let kek = try deriveKey(
            password: password,
            salt: salt,
            iterations: UInt32(iterations)
        )

        let contentKey: Data
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: wrapNonce),
                ciphertext: wrappedKey,
                tag: wrapTag
            )
            contentKey = try AES.GCM.open(box, using: SymmetricKey(data: kek))
        } catch {
            throw PatchServiceError.decryptionFailed("content key unwrap failed")
        }

        guard contentKey.count == 32 else {
            throw PatchServiceError.decryptionFailed("content key has wrong length")
        }

        let ciphertext = data.subdata(in: headerSize..<(headerSize + Int(cipherLength)))
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: payloadNonce),
                ciphertext: ciphertext,
                tag: payloadTag
            )
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: contentKey))
        } catch {
            throw PatchServiceError.decryptionFailed("payload authentication failed")
        }

        return try parse(plaintext: plaintext, sourceURL: url)
    }

    private static func parse(plaintext: Data, sourceURL: URL) throws -> PatchPackage {
        guard let root = try JSONSerialization.jsonObject(with: plaintext) as? [String: Any] else {
            throw PatchServiceError.invalidPackage("payload is not a JSON object")
        }

        guard let fileMap = root["files"] as? [String: String], !fileMap.isEmpty else {
            throw PatchServiceError.invalidPackage("payload has no files")
        }

        var files: [String: Data] = [:]
        for (name, base64) in fileMap {
            guard let bytes = Data(base64Encoded: base64, options: []) else {
                throw PatchServiceError.invalidPackage("file '\(name)' is not valid Base64")
            }
            files[name] = bytes
        }

        let digestMap = (root["digests"] as? [String: String]) ?? [:]
        var digests: [String: String] = [:]
        for (name, value) in digestMap {
            digests[name] = value.lowercased()
        }

        guard let rawRules = root["rules"] as? [[String: Any]], !rawRules.isEmpty else {
            throw PatchServiceError.invalidPackage("payload has no rules")
        }

        var rules: [PatchRule] = []
        for entry in rawRules {
            guard let source = entry["src"] as? String,
                  let destination = entry["dst"] as? String,
                  !source.isEmpty, !destination.isEmpty else {
                throw PatchServiceError.invalidPackage("a rule is missing src/dst")
            }
            _ = try PatchPath.safeRelative(destination)
            guard files[source] != nil else {
                throw PatchServiceError.invalidPackage("rule source '\(source)' is not in files")
            }
            guard let digest = digests[source], digest.count == 64 else {
                throw PatchServiceError.invalidPackage("rule source '\(source)' has no SHA-256 digest")
            }
            let actual = PatchPath.sha256Hex(files[source]!)
            guard actual == digest else {
                throw PatchServiceError.digestMismatch(expected: digest, actual: actual, file: source)
            }
            rules.append(PatchRule(source: source, destination: destination))
        }

        let destinations = Set(rules.map { $0.destination })
        guard destinations.count == rules.count else {
            throw PatchServiceError.invalidPackage("two rules target the same path")
        }

        let meta = (root["meta"] as? [String: Any]) ?? [:]
        let metaName = (meta["name"] as? String)
            ?? sourceURL.deletingPathExtension().lastPathComponent

        var rawLength: Int?
        if let value = meta["rawLength"] as? Int {
            rawLength = value
        } else if let value = meta["rawLength"] as? NSNumber {
            rawLength = value.intValue
        }

        var compressed = false
        if let value = meta["compressed"] as? Bool {
            compressed = value
        } else if let value = meta["compressed"] as? NSNumber {
            compressed = value.boolValue
        }

        return PatchPackage(
            metaName: metaName,
            rawLength: rawLength,
            compressed: compressed,
            files: files,
            digests: digests,
            rules: rules,
            sourceURL: sourceURL
        )
    }

    // MARK: - 3105PATCH schema v1–v3

    private struct SchemaEnvelope: Codable {
        let schemaVersion: Int
        let keyAADVersion: Int?
        let packageID: UUID
        let isPasswordProtected: Bool
        let kdfSalt: Data?
        let kdfIterations: Int?
        let wrappedContentKey: Data?
        let publicContentKey: Data?
        let keyFingerprint: Data
        let encryptedPayload: Data
    }

    private struct SchemaPayload: Codable {
        let project: SchemaProject
        let replacementDigests: [String: Data]
    }

    private struct SchemaProject: Codable {
        let id: UUID
        let name: String
        let author: String?
        let isPrivate: Bool?
        let createdAt: Date?
        let updatedAt: Date?
        let bundleIdentifiers: [String]?
        let directories: [SchemaDirectory]?
        let rules: [SchemaRule]
    }

    private struct SchemaDirectory: Codable {
        let id: UUID?
        let bundleID: String
        let relativePath: String
    }

    private struct SchemaRule: Codable {
        let id: UUID
        let bundleID: String
        let relativePath: String
        let replacementFilename: String
        let replacementData: Data
    }

    private static func loadSchema(
        from data: Data,
        sourceURL: URL,
        password: String
    ) throws -> PatchPackage {
        let encoded = Data(data.dropFirst(schemaMagic.count))
        let envelope: SchemaEnvelope
        do {
            envelope = try PropertyListDecoder().decode(SchemaEnvelope.self, from: encoded)
        } catch {
            throw PatchServiceError.invalidPackage(
                "3105PATCH envelope is not a valid property list"
            )
        }

        guard (1...3).contains(envelope.schemaVersion) else {
            throw PatchServiceError.unsupportedVersion(envelope.schemaVersion)
        }
        guard envelope.keyFingerprint.count == 32,
              envelope.encryptedPayload.count >= 28 else {
            throw PatchServiceError.invalidPackage("3105PATCH envelope is incomplete")
        }

        let contentKey: Data
        if envelope.isPasswordProtected {
            guard envelope.publicContentKey == nil,
                  let salt = envelope.kdfSalt, salt.count == 16,
                  let iterations = envelope.kdfIterations,
                  iterations >= 100_000, iterations <= 1_000_000,
                  let wrappedKey = envelope.wrappedContentKey else {
                throw PatchServiceError.invalidPackage("3105PATCH key envelope is malformed")
            }
            let keyVersion = envelope.keyAADVersion ?? envelope.schemaVersion
            guard (1...3).contains(keyVersion) else {
                throw PatchServiceError.unsupportedVersion(keyVersion)
            }
            let wrappingKey = try deriveKey(
                password: password,
                salt: salt,
                iterations: UInt32(iterations)
            )
            do {
                let box = try AES.GCM.SealedBox(combined: wrappedKey)
                let aad = Data(
                    "3105PATCH/v\(keyVersion)/key/\(envelope.packageID.uuidString)".utf8
                )
                contentKey = try AES.GCM.open(
                    box,
                    using: SymmetricKey(data: wrappingKey),
                    authenticating: aad
                )
            } catch {
                throw PatchServiceError.decryptionFailed(
                    "3105PATCH content key unwrap failed"
                )
            }
        } else {
            guard envelope.kdfSalt == nil,
                  envelope.kdfIterations == nil,
                  envelope.wrappedContentKey == nil,
                  let key = envelope.publicContentKey,
                  key.count == 32 else {
                throw PatchServiceError.invalidPackage(
                    "3105PATCH public key envelope is malformed"
                )
            }
            contentKey = key
        }

        guard contentKey.count == 32,
              Data(SHA256.hash(data: contentKey)) == envelope.keyFingerprint else {
            throw PatchServiceError.decryptionFailed("3105PATCH key fingerprint mismatch")
        }

        let payload: SchemaPayload
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.encryptedPayload)
            let aad = Data(
                "3105PATCH/v\(envelope.schemaVersion)/payload/\(envelope.packageID.uuidString)".utf8
            )
            let plaintext = try AES.GCM.open(
                box,
                using: SymmetricKey(data: contentKey),
                authenticating: aad
            )
            payload = try PropertyListDecoder().decode(SchemaPayload.self, from: plaintext)
        } catch {
            throw PatchServiceError.decryptionFailed(
                "3105PATCH payload failed to open or decode"
            )
        }

        return try schemaPackage(envelope: envelope, payload: payload, sourceURL: sourceURL)
    }

    private static func schemaPackage(
        envelope: SchemaEnvelope,
        payload: SchemaPayload,
        sourceURL: URL
    ) throws -> PatchPackage {
        let project = payload.project
        guard project.id == envelope.packageID else {
            throw PatchServiceError.invalidPackage(
                "3105PATCH project id does not match its envelope"
            )
        }
        if project.isPrivate == true {
            guard envelope.schemaVersion >= 3, envelope.isPasswordProtected else {
                throw PatchServiceError.invalidPackage(
                    "private 3105PATCH packages require schema v3 and a password"
                )
            }
        }
        guard !project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !project.rules.isEmpty else {
            throw PatchServiceError.invalidPackage("3105PATCH project has no name or rules")
        }
        guard payload.replacementDigests.count == project.rules.count else {
            throw PatchServiceError.invalidPackage(
                "3105PATCH digest map does not cover every rule"
            )
        }

        var files: [String: Data] = [:]
        var digests: [String: String] = [:]
        var rules: [PatchRule] = []
        var ruleIDs = Set<UUID>()
        var destinations = Set<String>()

        for (index, rule) in project.rules.enumerated() {
            guard ruleIDs.insert(rule.id).inserted else {
                throw PatchServiceError.invalidPackage("3105PATCH has a duplicate rule id")
            }
            let destination = try PatchPath.safeRelative(rule.relativePath)
            guard destinations.insert(destination).inserted else {
                throw PatchServiceError.invalidPackage(
                    "3105PATCH has two rules for \(destination)"
                )
            }
            let digest = Data(SHA256.hash(data: rule.replacementData))
            guard let expected = payload.replacementDigests[rule.id.uuidString],
                  expected == digest else {
                throw PatchServiceError.invalidPackage(
                    "3105PATCH rule \(rule.id.uuidString) digest mismatch"
                )
            }

            // A schema package replaces its target verbatim. The patch engine
            // keys that behaviour off the source name, so give every rule a
            // synthetic `fluck_` source that opts into an in-place write
            // instead of the content-addressed rename path.
            let source = "fluck_\(index)_\(rule.replacementFilename)"
            files[source] = rule.replacementData
            digests[source] = PatchPath.sha256Hex(rule.replacementData)
            rules.append(PatchRule(source: source, destination: destination))
        }

        return PatchPackage(
            metaName: project.name,
            rawLength: files.values.map { $0.count }.max(),
            compressed: false,
            files: files,
            digests: digests,
            rules: rules,
            sourceURL: sourceURL
        )
    }

    private static func deriveKey(password: String, salt: Data, iterations: UInt32) throws -> Data {
        var derived = [UInt8](repeating: 0, count: 32)
        let passwordBytes = Array(password.utf8CString)
        let status = passwordBytes.withUnsafeBufferPointer { passwordBuffer -> Int32 in
            salt.withUnsafeBytes { saltBuffer -> Int32 in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBuffer.baseAddress,
                    passwordBytes.count - 1,
                    saltBuffer.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw PatchServiceError.decryptionFailed("PBKDF2 failed with status \(status)")
        }
        return Data(derived)
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readU64(_ data: Data, _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(data[offset + index]) << (8 * UInt64(index))
        }
        return value
    }
}
