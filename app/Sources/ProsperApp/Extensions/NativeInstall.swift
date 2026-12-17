import CryptoKit
import Foundation
import ProsperEngineKernel
import ProsperExtensionKit
import Security

/// #2655 (Ext v2 8b1): the first four steps of the Marketplace native install path (docs/extension-api-v2.md section 7,
/// "Install path (checks before the first launch)"): download and verify, unpack into a staging folder, the route 1 code
/// requirement, then the appex's entitlement and the ids. The output is a verified staged bundle in a work folder under
/// `tempRoot`, or a refusal with its reason (the work folder removed). Nothing is moved into ~/Applications, registered
/// with LaunchServices or shown here: NativeInstaller (#2721) does that with the staged bundle.
///
/// What is signed: the Marketplace's Ed25519 claim (`RemoteInstaller.marketClaimMessage`: id, version, archive sha256,
/// publisher, published_at), verified with the key that verifies every Marketplace download. The manifest's own
/// `archive.sha256`, `archive.bytes`, `id` and `version` must equal what the claim and the reply carry, so the archive
/// bytes are bound to the signature through the sha256. The manifest itself is signed too (#2656, #2718): the reply's
/// `manifest_signature` is the market build key's Ed25519 signature over the UTF-8 bytes of `manifest_text`, verified
/// with `marketBuildPublicKey`; the manifest every later check uses is the one decoded from that signed text, and it
/// must equal the reply's parsed `manifest`. While the pinned key is empty every native install is refused.
enum NativeInstall {
    /// #2718: the market build key's raw 32-byte Ed25519 public key, base64url (43 characters), the public half of the
    /// key that signs every native manifest (docs/extension-api-v2.md section 7, #2656). The operator sets it once the
    /// key pair exists; until then it is empty and every native install is refused ("not configured yet").
    static let marketBuildPublicKey = ""
    /// The native archive cap (server/src/market.ts NATIVE_MAX_BYTES).
    static let maxArchiveBytes = 64 * 1_048_576
    /// The entitlement the appex must hold as true (section 3, item (b)).
    static let requiredEntitlement = "com.apple.security.app-sandbox"
    /// Every staging work folder starts with this (a RemoteInstaller.workPrefixes prefix, so its cleanup takes it).
    static let workPrefix = "prosper-market-native-"
    /// The unpacked tree caps, judged from the archive listing before `tar -xf` writes a byte (native-sized: an app
    /// bundle with frameworks, not a kit).
    static let maxUnpackedBytes = 512 * 1_048_576
    static let maxUnpackedEntries = 20_000

    /// The caps `unpack` holds the listing to; a row lowers them instead of building a huge fixture.
    struct Limits: Equatable, Sendable {
        var bytes: Int
        var entries: Int
        static let native = Limits(bytes: NativeInstall.maxUnpackedBytes, entries: NativeInstall.maxUnpackedEntries)
    }

    enum Refusal: Error, LocalizedError, Equatable {
        case downloadFailed(String)
        /// The reply is not the native version asked for (kind, id, version, or a claim that disagrees with the manifest).
        case listingMismatch(String)
        case tooLarge(bytes: Int)
        case sizeMismatch(expected: Int, got: Int)
        /// The archive stream ran past the listed size (the download stopped at the cap; how much more is unknown).
        case longerThanListed(bytes: Int)
        /// The listing says the archive unpacks past `Limits` (bytes or entries).
        case unpackedTooLarge(String)
        case sha256Mismatch
        case badSignature
        /// An absolute path, a `..` component, or an entry that is not a file, folder or link.
        case unsafeArchive(String)
        case linkLeavesBundle(String)
        case notOneApp(String)
        case unpackFailed(String)
        case codeRequirement(String)
        case entitlementMissing(String)
        case idMismatch(String)
        /// #2718: the pinned market build key is empty (fail closed until the operator sets it).
        case notConfigured
        /// #2718: the reply has no `manifest_text` or no `manifest_signature`.
        case unsignedManifest
        /// #2718: `manifest_signature` does not verify over `manifest_text` with the pinned market build key.
        case badManifestSignature
        /// #2718: the signed `manifest_text` does not decode, or decodes to a manifest other than the reply's.
        case manifestMismatch
        /// #2718 (q1806 r3): the archive does not start with a zip signature, so `tar` never reads it.
        case notAZip
        /// #2721 (QA q1810 r2): the signed manifest's grants and the app's own ProsperExtension grants (what the enable
        /// sheet offers) are not the same set.
        case grantsMismatch
        /// #2721 (QA q1811 r1): the app declares a grant name this Prosper does not know (the sheet would drop it).
        case unknownGrant(String)
        /// #2721 (QA q1811 r1): the app declares more grant names than the enable sheet reads (maxNames).
        case tooManyGrants(Int)

        var errorDescription: String? {
            let why: String
            switch self {
            case .downloadFailed(let m): why = "the download failed: \(m)."
            case .listingMismatch(let m): why = "the Marketplace reply does not match the listing: \(m)."
            case .tooLarge(let bytes):
                why = "the archive is \(bytes / 1_048_576) MB, over the \(NativeInstall.maxArchiveBytes / 1_048_576) MB limit."
            case .sizeMismatch(let expected, let got):
                why = "the archive is \(got) bytes, but the Marketplace lists \(expected) bytes."
            case .longerThanListed(let bytes):
                why = "the archive is more than \(bytes) bytes, but the Marketplace lists \(bytes) bytes."
            case .unpackedTooLarge(let m): why = "the archive is too large once unpacked: \(m)."
            case .sha256Mismatch: why = "the archive's checksum does not match the Marketplace's."
            case .badSignature: why = "the Marketplace signature does not verify."
            case .unsafeArchive(let m): why = "the archive holds an unsafe entry: \(m)."
            case .linkLeavesBundle(let m): why = "the archive holds a link that leads outside the app: \(m)."
            case .notOneApp(let m): why = "the archive must hold exactly one app at its top level: \(m)."
            case .unpackFailed(let m): why = "the archive could not be unpacked: \(m)."
            case .codeRequirement(let m): why = "the code signature is not the Marketplace's: \(m)."
            case .entitlementMissing(let m): why = "the app extension is not sandboxed: \(m)."
            case .idMismatch(let m): why = "\(m)."
            case .notConfigured: why = "native installs are not configured yet."
            case .unsignedManifest: why = "the Marketplace manifest is not signed."
            case .badManifestSignature: why = "the Marketplace manifest signature does not verify."
            case .manifestMismatch: why = "the Marketplace manifest does not match its signed text."
            case .notAZip: why = "the archive is not a zip archive."
            case .grantsMismatch: why = "the grants the app asks for are not the ones its Marketplace listing shows."
            case .unknownGrant(let name): why = "the app asks for a grant this Prosper does not know: \"\(name)\"."
            case .tooManyGrants(let n):
                why = "the app names \(n) grants, more than the \(ModeBNativeManifest.maxNames) Prosper reads."
            }
            return "Not installed: " + why + " Nothing was changed."
        }
    }

    /// A code requirement check: pass, or fail with a reason the user can read.
    enum CodeCheck: Equatable, Sendable {
        case pass
        case fail(String)
    }

    /// The I/O of the install path, each replaceable by a row (no network, no real signature in a test).
    struct Seams: Sendable {
        var download: @Sendable (_ id: String, _ version: String) async throws -> MarketClient.NativeDownload
        var archive: @Sendable (_ id: String, _ version: String, _ maxBytes: Int) async throws -> Data
        var verifyClaim: @Sendable (_ signatureB64URL: String, _ message: String) -> Bool
        var checkCode: @Sendable (_ code: URL, _ requirement: String) -> CodeCheck
        /// The signed entitlements of the code at the URL, as a property list; nil when they cannot be read.
        var entitlements: @Sendable (_ code: URL) -> Data?
        /// The market build public key (base64url, raw 32 bytes) `manifest_signature` is verified with; a row uses a key
        /// it made itself.
        var manifestKey: String = NativeInstall.marketBuildPublicKey

        static let live = Seams(
            download: { try await MarketClient.nativeDownload(id: $0, version: $1) },
            archive: { try await MarketClient.nativeArchive(id: $0, version: $1, maxBytes: $2) },
            verifyClaim: { SupporterToken.verifyDetached(signatureB64URL: $0, message: $1) },
            checkCode: { NativeInstall.liveCheckCode($0, requirement: $1) },
            entitlements: { NativeInstall.liveEntitlements($0) },
            manifestKey: NativeInstall.marketBuildPublicKey)
    }

    /// A verified staged bundle: the `.app` inside `work` (a direct child of the temp root), and the checked manifest.
    struct Staged: Equatable, Sendable {
        let app: URL
        let work: URL
        let manifest: MarketClient.NativeManifest
        /// #2721: the reply's `manifest_text`, the exact bytes the market build key signed (the install record keeps it).
        var signedText: String? = nil
    }

    // MARK: - the path

    static func stage(id: String, version: String, tempRoot: URL = FileManager.default.temporaryDirectory,
                      seams: Seams = .live, limits: Limits = .native) async -> Result<Staged, Refusal> {
        // Step 1: the signed claim and the manifest, then the bytes.
        let dl: MarketClient.NativeDownload
        do { dl = try await seams.download(id, version) } catch { return .failure(.downloadFailed(describe(error))) }
        // From here on only the manifest decoded from the signed text is used.
        let manifest: MarketClient.NativeManifest
        switch checkReply(dl, id: id, version: version, verifyClaim: seams.verifyClaim, manifestKey: seams.manifestKey) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let signed): manifest = signed
        }
        let bytes = manifest.archive.bytes
        let data: Data
        do { data = try await seams.archive(id, version, bytes) } catch {
            if let e = error as? RemoteInstaller.InstallError, case .unsafeArchive = e { return .failure(.longerThanListed(bytes: bytes)) }
            return .failure(.downloadFailed(describe(error)))
        }
        guard data.count == bytes else { return .failure(.sizeMismatch(expected: bytes, got: data.count)) }
        guard hex(SHA256.hash(data: data)) == manifest.archive.sha256.lowercased() else { return .failure(.sha256Mismatch) }

        // Step 2: unpack into a fresh work folder.
        let work = tempRoot.appendingPathComponent(workPrefix + UUID().uuidString, isDirectory: true)
        let staged: Result<Staged, Refusal>
        do {
            let app = try unpack(data, into: work, limits: limits)
            // Steps 3 and 4.
            if let refusal = checkBundle(app, manifest: manifest, seams: seams) {
                staged = .failure(refusal)
            } else {
                staged = .success(Staged(app: app, work: work, manifest: manifest, signedText: dl.manifest_text))
            }
        } catch let refusal as Refusal {
            staged = .failure(refusal)
        } catch {
            staged = .failure(.unpackFailed(describe(error)))
        }
        if case .failure = staged { RemoteInstaller.removeWorkFolder(work, tempRoot: tempRoot) }
        return staged
    }

    /// Step 1 before any byte of the archive is read: the manifest is signed by the market build key (`manifestKey`) and
    /// its signed text decodes to the reply's manifest, the reply is the native version asked for, its claim agrees with
    /// that manifest, the manifest's size is within the cap, and the claim's signature verifies. The manifest decoded
    /// from the signed text, or the refusal.
    static func checkReply(_ dl: MarketClient.NativeDownload, id: String, version: String,
                           verifyClaim: (String, String) -> Bool,
                           manifestKey: String) -> Result<MarketClient.NativeManifest, Refusal> {
        guard !manifestKey.isEmpty else { return .failure(.notConfigured) }
        guard let text = dl.manifest_text, let signature = dl.manifest_signature else { return .failure(.unsignedManifest) }
        guard verifyManifest(signatureB64URL: signature, text: text, publicKeyB64URL: manifestKey) else {
            return .failure(.badManifestSignature)
        }
        guard let m = try? JSONDecoder().decode(MarketClient.NativeManifest.self, from: Data(text.utf8)),
              m == dl.manifest else { return .failure(.manifestMismatch) }
        if let refusal = checkSigned(dl, manifest: m, id: id, version: version, verifyClaim: verifyClaim) {
            return .failure(refusal)
        }
        return .success(m)
    }

    /// Ed25519: `signatureB64URL` (base64url, 64 bytes) over the UTF-8 bytes of `text`, by the raw 32-byte public key
    /// `publicKeyB64URL` (base64url). False when either does not decode or the key is not a key.
    static func verifyManifest(signatureB64URL: String, text: String, publicKeyB64URL: String) -> Bool {
        guard let sig = SupporterToken.b64urlDecode(signatureB64URL), let raw = SupporterToken.b64urlDecode(publicKeyB64URL),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        return key.isValidSignature(sig, for: Data(text.utf8))
    }

    /// The reply against the signed manifest `m`: the native version asked for, the claim agreeing with `m`, the size
    /// within the cap, and the claim's signature.
    private static func checkSigned(_ dl: MarketClient.NativeDownload, manifest m: MarketClient.NativeManifest, id: String,
                                    version: String, verifyClaim: (String, String) -> Bool) -> Refusal? {
        guard dl.kind == "native", m.kind == "native" else { return .listingMismatch("not a native app") }
        guard dl.id == id, dl.version == version, m.id == id, m.version == version else {
            return .listingMismatch("served \(OutsideText.shown(m.id, max: 128))@\(OutsideText.shown(m.version, max: 32))")
        }
        guard m.archive.bytes >= 1 else { return .listingMismatch("no archive size") }
        guard m.archive.bytes <= maxArchiveBytes else { return .tooLarge(bytes: m.archive.bytes) }
        guard dl.size == m.archive.bytes, dl.sha256.lowercased() == m.archive.sha256.lowercased() else {
            return .listingMismatch("the signed archive is not the manifest's")
        }
        let message = RemoteInstaller.marketClaimMessage(id: dl.id, version: dl.version, sha256: dl.sha256,
                                                         publisherEmail: dl.publisher_email, publishedAt: dl.published_at)
        guard verifyClaim(dl.signature, message) else { return .badSignature }
        return nil
    }

    // MARK: - step 2: unpack

    /// Writes the zip into `work`, refuses an absolute or `..` entry from its listing, unpacks it into `work/staging`,
    /// then holds the tree to exactly one top-level `.app` whose links all stay inside it. The `.app` URL, or a throw.
    static func unpack(_ data: Data, into work: URL, limits: Limits = .native) throws -> URL {
        // q1806 r3: /usr/bin/tar also reads pax, tar, cpio, xar and iso, whose `-tvf` columns can shift (a pax uname
        // with a space) so checkListedBytes reads the wrong field. Only a zip reaches tar, refused before any write.
        guard isZip(data) else { throw Refusal.notAZip }
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("archive.zip")
        try data.write(to: zip)
        let listing = try RemoteInstaller.runDraining(["-tf", zip.path], captureOut: true)
        guard listing.status == 0 else { throw Refusal.unpackFailed(OutsideText.shown(listing.err, max: 160)) }
        let names = String(decoding: listing.out, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard names.count <= limits.entries else {
            throw Refusal.unpackedTooLarge("more than \(limits.entries) entries")
        }
        for raw in names {
            let entry = String(raw)
            if let why = RemoteInstaller.unsafeEntryReason(entry) {
                throw Refusal.unsafeArchive("\(why): \(RemoteInstaller.shownName(entry))")
            }
        }
        // The sizes the archive declares, summed before anything is written (a zip bomb is refused by its listing).
        // --numeric-owner: owner and group print as numbers, so a name with a space cannot shift the size column
        // (a tar whose first member is named "PK\3\4..." passes isZip, and bsdtar still reads it as tar; QA q1808).
        let verbose = try RemoteInstaller.runDraining(["--numeric-owner", "-tvf", zip.path], captureOut: true)
        guard verbose.status == 0 else { throw Refusal.unpackFailed(OutsideText.shown(verbose.err, max: 160)) }
        try checkListedBytes(String(decoding: verbose.out, as: UTF8.self), cap: limits.bytes)
        let staging = work.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let run = try RemoteInstaller.runDraining(["-xf", zip.path, "-C", staging.path], captureOut: false)
        guard run.status == 0 else { throw Refusal.unpackFailed(OutsideText.shown(run.err, max: 160)) }
        let top = try RemoteInstaller.entries(staging)
        guard top.count == 1, let only = top.first, only.type == S_IFDIR, only.name.hasSuffix(".app") else {
            let names = top.map { RemoteInstaller.shownName($0.name) }.sorted().joined(separator: ", ")
            throw Refusal.notOneApp(names.isEmpty ? "it is empty" : names)
        }
        let app = staging.appendingPathComponent(only.name, isDirectory: true)
        guard let root = resolved(app.path) else { throw Refusal.unpackFailed("the app folder cannot be resolved") }
        try checkTree(app, rel: [], root: root)
        return app
    }

    /// True when `data` starts with a zip local file header (PK\3\4) or, for an empty zip, the end of central
    /// directory record (PK\5\6; the one-.app rule refuses it later).
    static func isZip(_ data: Data) -> Bool {
        let head = Array(data.prefix(4))
        return head == [0x50, 0x4b, 0x03, 0x04] || head == [0x50, 0x4b, 0x05, 0x06]
    }

    /// The sum of the sizes in a `tar -tvf` listing (mode, links, owner, group, size, date, name: the size is the fifth
    /// field) held to `cap`. A line whose size cannot be read refuses the archive rather than counting it as nothing.
    static func checkListedBytes(_ listing: String, cap: Int) throws {
        var total = 0
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 6, fields[4].count <= 18, fields[4].allSatisfy({ $0 >= "0" && $0 <= "9" }), let size = Int(fields[4]),
                  size >= 0 else {
                throw Refusal.unpackFailed("the archive listing cannot be read")
            }
            guard size <= cap - total else { throw Refusal.unpackedTooLarge("more than \(cap) bytes") }
            total += size
        }
    }

    /// Every entry below the bundle: a link must stay inside it, first by its text (`linkLeaves`), then resolved on
    /// disk (realpath, through every link it meets) to a path under `root`, the bundle's own realpath; a dangling
    /// link counts as leaving. Anything that is not a file, a folder or a link is refused. Folders are entered,
    /// links never walked as folders.
    static func checkTree(_ dir: URL, rel: [String], root: String) throws {
        for (name, type) in try RemoteInstaller.entries(dir) {
            let url = dir.appendingPathComponent(name)
            if type == S_IFLNK {
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "/"
                let landsInside = resolved(url.path).map { isUnder($0, root: root) } ?? false
                if linkLeaves(from: rel, target: target) || !landsInside {
                    throw Refusal.linkLeavesBundle("\(RemoteInstaller.shownName((rel + [name]).joined(separator: "/"))) -> "
                        + RemoteInstaller.shownName(target))
                }
            } else if type == S_IFDIR {
                try checkTree(url, rel: rel + [name], root: root)
            } else if let why = RemoteInstaller.notFileReason(name, type: type) {
                throw Refusal.unsafeArchive(why)
            }
        }
    }

    /// True when a link in the folder `rel` (components below the bundle root) with `target` resolves outside the bundle:
    /// an absolute or empty target, or more `..` than the folders above it. This reads the target as text only, so it
    /// misses a `..` that follows another link (the kernel takes that `..` from where the link lands, not from its
    /// text); `checkTree` therefore also resolves every link on disk.
    static func linkLeaves(from rel: [String], target: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/") else { return true }
        var stack = rel
        for part in target.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                guard !stack.isEmpty else { return true }
                stack.removeLast()
            } else {
                stack.append(String(part))
            }
        }
        return false
    }

    // MARK: - steps 3 and 4: the code and the ids

    /// The route 1 requirement for `identifier` under Prosper's team; nil when the id is not a bundle id a record may
    /// carry (ExtensionPeerRequirement.validBundleID) or the team is not a team id.
    static func requirement(team: String = ProsperExtensionXPC.hostTeamID, identifier: String) -> String? {
        guard ExtensionPeerRequirement.validTeam(team), ExtensionPeerRequirement.validBundleID(identifier) else { return nil }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(identifier)\" and notarized"
    }

    /// The staged bundle against the manifest: the app's id and code, then (with an appex id) the appex's id, code,
    /// entitlement and the `ProsperExtension.id` of its plist. nil: every check passed.
    static func checkBundle(_ app: URL, manifest m: MarketClient.NativeManifest, seams: Seams) -> Refusal? {
        guard let root = resolved(app.path) else { return .unpackFailed("the app folder cannot be resolved") }
        let plist = { (bundle: URL) in NativeInstall.plist(bundle, app: app, root: root) }
        guard let appPlist = plist(app) else { return .idMismatch("the app has no readable Info.plist") }
        let appID = appPlist["CFBundleIdentifier"] as? String
        guard appID == m.app_bundle_id else {
            return .idMismatch("the app's bundle id \"\(OutsideText.shown(appID ?? "", max: 128))\" is not the listed "
                + "\"\(OutsideText.shown(m.app_bundle_id, max: 128))\"")
        }
        // Mode (b): the app's own ProsperExtension dict, when it has one, names the listing's id.
        let appExtID = (appPlist[ModeBAddFlow.manifestKey] as? [String: Any])?["id"] as? String
        if appPlist[ModeBAddFlow.manifestKey] != nil || m.appex_bundle_id == nil, appExtID != m.id {
            return .idMismatch("the app's ProsperExtension id \"\(OutsideText.shown(appExtID ?? "", max: 128))\" is not "
                + "\"\(OutsideText.shown(m.id, max: 128))\"")
        }
        // #2721 (QA q1810 r2): the enable sheet offers the app's own ProsperExtension grants (ModeBAddFlow.candidate,
        // through ModeBAddFlow.manifest), while the record and the held-grant review use the signed manifest's: the two
        // must be the same set. An app with no ProsperExtension dict declares none.
        let declared = (try? ModeBAddFlow.manifest(app).get())?.grants ?? []
        // #2721 (QA q1811 r1): the sheet reads them through ModeBNativeManifest(grantNames:), which keeps the first
        // maxNames, drops unknown names and dedupes: refuse what it would drop, then compare what it keeps.
        guard declared.count <= ModeBNativeManifest.maxNames else { return .tooManyGrants(declared.count) }
        let parsed = ModeBNativeManifest(title: "", grantNames: declared)
        if let unknown = parsed.unknownGrants.first { return .unknownGrant(unknown) }
        guard Set(parsed.grants) == Set(m.grants ?? []) else { return .grantsMismatch }
        if let refusal = checkCode(app, identifier: m.app_bundle_id, seams: seams) { return refusal }
        guard let appexID = m.appex_bundle_id else { return nil }

        guard let appex = findAppex(in: app, bundleID: appexID, root: root) else {
            return .idMismatch("no app extension in the app has the listed bundle id \"\(OutsideText.shown(appexID, max: 128))\"")
        }
        if let refusal = checkCode(appex, identifier: appexID, seams: seams) { return refusal }
        guard hasEntitlement(seams.entitlements(appex)) else {
            return .entitlementMissing("\(requiredEntitlement) is not true in its signature")
        }
        let attrs = plist(appex)?["EXAppExtensionAttributes"] as? [String: Any]
        let appexExtID = (attrs?[ModeBAddFlow.manifestKey] as? [String: Any])?["id"] as? String
        guard appexExtID == m.id else {
            return .idMismatch("the app extension's ProsperExtension id \"\(OutsideText.shown(appexExtID ?? "", max: 128))\" "
                + "is not \"\(OutsideText.shown(m.id, max: 128))\"")
        }
        return nil
    }

    static func checkCode(_ code: URL, identifier: String, seams: Seams) -> Refusal? {
        guard let text = requirement(identifier: identifier) else {
            return .codeRequirement("\"\(OutsideText.shown(identifier, max: 128))\" is not a usable bundle id")
        }
        if case .fail(let why) = seams.checkCode(code, text) { return .codeRequirement(why) }
        return nil
    }

    /// True only when the signed entitlements hold `requiredEntitlement` as the boolean true.
    static func hasEntitlement(_ data: Data?) -> Bool {
        guard let data, let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let value = dict[requiredEntitlement] else { return false }
        // A real boolean only: `as? Bool` would also take <integer>1</integer>.
        guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return false }
        return (value as? Bool) == true
    }

    /// The appex in `Contents/Extensions` or `Contents/PlugIns` whose Info.plist names `bundleID`. A folder reached
    /// through a link anywhere below the app is not listed (`plainPath`), and no appex is a link (lstat).
    static func findAppex(in app: URL, bundleID: String, root: String) -> URL? {
        for folder in ["Contents/Extensions", "Contents/PlugIns"] {
            let dir = app.appendingPathComponent(folder, isDirectory: true)
            guard plainPath(dir, app: app, root: root), let list = try? RemoteInstaller.entries(dir) else { continue }
            for (name, type) in list.sorted(by: { $0.name < $1.name }) where type == S_IFDIR && name.hasSuffix(".appex") {
                let appex = dir.appendingPathComponent(name, isDirectory: true)
                if plist(appex, app: app, root: root)?["CFBundleIdentifier"] as? String == bundleID { return appex }
            }
        }
        return nil
    }

    /// `<bundle>/Contents/Info.plist` as a dictionary, read only when it is a plain file of at most
    /// ModeBAddFlow.plistMaxBytes, and reached through no link at all below `app` (`plainPath`; lstat for the file).
    static func plist(_ bundle: URL, app: URL, root: String) -> [String: Any]? {
        let url = bundle.appendingPathComponent("Contents/Info.plist")
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= off_t(ModeBAddFlow.plistMaxBytes),
              plainPath(url, app: app, root: root), let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    // MARK: - the live seams (never run by a row)

    /// SecStaticCodeCheckValidity with the requirement (strict, every architecture, nested code), as
    /// ModeBAddFlow.readSignature and meetsPin check.
    nonisolated static func liveCheckCode(_ code: URL, requirement text: String) -> CodeCheck {
        var sc: SecStaticCode?
        guard SecStaticCodeCreateWithPath(code as CFURL, [], &sc) == errSecSuccess, let sc else { return .fail("it is not signed code") }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return .fail("the requirement does not compile")
        }
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(sc, strict, requirement)
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "error \(status)"
            return .fail("\(code.lastPathComponent): \(OutsideText.shown(reason, max: 160))")
        }
        return .pass
    }

    /// The signed entitlements (kSecCodeInfoEntitlementsDict) as a binary property list.
    nonisolated static func liveEntitlements(_ code: URL) -> Data? {
        var sc: SecStaticCode?
        guard SecStaticCodeCreateWithPath(code as CFURL, [], &sc) == errSecSuccess, let sc else { return nil }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        guard SecCodeCopySigningInformation(sc, flags, &info) == errSecSuccess, let d = info as? [String: Any],
              let ents = d[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: ents, format: .binary, options: 0)
    }

    // MARK: - helpers

    /// realpath(3) of `path`: every link on the way resolved; nil when it cannot be (dangling, a loop, missing).
    static func resolved(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// True when `path` is `root` or below it, by whole components.
    static func isUnder(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    /// True when `url`, below `app`, resolves to exactly the same components below `root` (the app's realpath): no
    /// component between the app and `url` is a link, even one that lands inside the app.
    static func plainPath(_ url: URL, app: URL, root: String) -> Bool {
        let base = app.path, p = url.path
        guard p.hasPrefix(base + "/"), let real = resolved(p) else { return false }
        return real == root + p.dropFirst(base.count)
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func describe(_ error: any Error) -> String {
        OutsideText.shown((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, max: 160)
    }
}
