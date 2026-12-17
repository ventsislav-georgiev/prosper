import Foundation

/// Transport for the extension marketplace (`/market/*` on the Prosper backend).
///
/// Browse + download are public; publish + yank require the stored session
/// bearer (the same credential `SyncClient` uses). Downloaded artifacts carry an
/// Ed25519 signature over a canonical claim; integrity + signature verification
/// happen in `RemoteInstaller.fetchFromMarket` before anything is extracted.
enum MarketClient {

    // MARK: - DTOs

    /// One row in a browse/search listing.
    struct Package: Codable, Sendable, Identifiable, Equatable {
        let id: String
        let title: String
        let description: String
        let author: String
        let icon: String?
        let license: String?
        let latest_version: String
        let downloads: Int
        let updated_at: Int
        let kind: String?
        let preview: Preview?
        /// #2634: a native listing's code identities and its latest archive size; the server sends them on native rows
        /// only, so every other row decodes them as nil.
        var app_bundle_id: String? = nil
        var appex_bundle_id: String? = nil
        var archive_bytes: Int? = nil

        var latestVersion: String { latest_version }
        var isTheme: Bool { kind == "theme" }
        var isKit: Bool { kind == "kit" }
        /// #2634: an extension app delivered as an archive (docs/extension-api-v2.md section 7). Listed, not installable
        /// in this build (8b wires the install).
        var isNative: Bool { kind == "native" }
    }

    /// #919 S2: a listing's preview, read field by field: a field (or a whole preview) of a shape this build does not
    /// know reads as nil, so a newer server's preview never fails the page.
    struct Preview: Codable, Sendable, Equatable {
        var themes: [ThemePreview.Swatch]?
        var kit: KitListingPreview?

        init(themes: [ThemePreview.Swatch]? = nil, kit: KitListingPreview? = nil) { self.themes = themes; self.kit = kit }

        init(from decoder: any Decoder) throws {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            themes = (try? c?.decodeIfPresent([ThemePreview.Swatch].self, forKey: .themes)) ?? nil
            kit = (try? c?.decodeIfPresent(KitListingPreview.self, forKey: .kit)) ?? nil
        }
    }

    /// Look-and-feel preview for theme packages: each contributed theme's flat
    /// color-token map, computed at publish and rendered as a swatch strip.
    struct ThemePreview: Codable, Sendable, Equatable {
        struct Swatch: Codable, Sendable, Equatable {
            let title: String
            let appearance: String?
            let colors: [String: String]   // token name → hex
        }
        let themes: [Swatch]
    }

    struct BrowseResult: Sendable {
        let packages: [Package]
        let cursor: Int?
        /// True when the request itself failed (network/decode), as opposed to a
        /// successful empty page. Lets the UI tell "no results" from "couldn't reach
        /// the server" and avoid permanently ending pagination on a transient error.
        var failed = false
    }

    /// A downloaded artifact plus its signed claim (verified by the installer).
    struct Download: Codable, Sendable {
        let id: String
        let version: String
        let sha256: String
        let signature: String
        let publisher_email: String
        let published_at: Int
        let blob: String   // base64 gzipped tarball
    }

    /// #2655: a native version's manifest as the server stores it (docs/extension-api-v2.md section 7). Fields this build
    /// does not check (source, min_macos and the rest) are not decoded.
    struct NativeManifest: Codable, Sendable, Equatable {
        struct Archive: Codable, Sendable, Equatable {
            let sha256: String
            let bytes: Int
        }
        let kind: String
        let id: String
        let title: String
        let version: String
        let app_bundle_id: String
        var appex_bundle_id: String? = nil
        var min_prosper: String? = nil
        var grants: [String]? = nil
        let archive: Archive
    }

    /// #2655: the download reply of a native version (server/src/market.ts `download`): the signed claim (id, version,
    /// sha256, publisher_email, published_at, signed as `RemoteInstaller.marketClaimMessage`), the stored size, the
    /// manifest, `manifest_text` (the stored manifest text verbatim, the exact bytes the market build key signed, #2656),
    /// `manifest_signature` (base64url Ed25519 over those bytes; NativeInstall.checkReply verifies it, #2718) and the
    /// archive's path. No bytes.
    struct NativeDownload: Codable, Sendable, Equatable {
        let id: String
        let version: String
        let kind: String
        let sha256: String
        let signature: String
        let publisher_email: String
        let published_at: Int
        let size: Int
        let manifest: NativeManifest
        var manifest_text: String? = nil
        var manifest_signature: String? = nil
        let archive: String
    }

    enum MarketError: Error, LocalizedError {
        case notSignedIn
        case http(Int, String?)
        case decode
        /// #2542: a 413 "too_large" on publish: `kind` is what was being published ("kit", else extension wording),
        /// `maxBytes` the server's own cap from the reply's `max` (nil when absent or not a positive whole number).
        case tooLarge(kind: String, maxBytes: Int?)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let kind, let maxBytes):
                let noun = kind == "kit" ? "kit" : "extension"
                let cap = maxBytes.map { " (\($0 / 1024) KB max)" } ?? ""
                return "The \(noun) is too large to publish\(cap)."
            case .notSignedIn: return "Sign in to publish extensions."
            case .http(let code, let msg):
                if let msg, let friendly = MarketError.friendly[msg] { return friendly }
                return msg.map { "Marketplace error (\(code)): \($0)" } ?? "Marketplace error (\(code))."
            case .decode: return "The marketplace returned an unexpected response."
            }
        }

        /// Server `{error:"..."}` codes (market.ts) → human text.
        private static let friendly: [String: String] = [
            "rate_limited": "You're publishing too often. Try again in up to an hour.",
            "not_owner": "Another account already owns this extension id.",
            "version_exists": "That version is already published — bump the version and try again.",
            "preview_too_large": "The marketplace preview is too large to publish.",
            "kit_preview_missing": "A kit is published with its preview; this one had none.",
            "kind_change": "This id is already published as a different kind of package.",
            "invalid_id": "The extension id isn't a valid reverse-DNS identifier.",
            "invalid_version": "The version isn't valid semver (e.g. 1.2.3).",
            "missing_fields": "The manifest is missing a required field (name, title, or author).",
            "system_not_allowed": "A published extension can't be marked as a system extension.",
            "not_gzip": "The uploaded artifact wasn't a valid .tar.gz.",
            "yanked": "This extension version has been withdrawn.",
        ]
    }

    // MARK: - Public reads

    static func browse(query: String = "", sort: String = "updated_at", kind: String? = nil, cursor: Int = 0) async -> BrowseResult {
        guard let url = browseURL(query: query, sort: sort, kind: kind, cursor: cursor),
              let (data, code) = try? await get(url), code < 300,
              let resp = try? JSONDecoder().decode(BrowseResponse.self, from: data)
        else { return BrowseResult(packages: [], cursor: nil, failed: true) }
        return BrowseResult(packages: resp.packages, cursor: resp.cursor)
    }

    /// #919 S4: kits=1 on every page: this build shows kits, so the server lists them (in All and under kind "kit").
    /// #2634: native=1 likewise: this build shows native listings (Install disabled until 8b).
    static func browseURL(query: String = "", sort: String = "updated_at", kind: String? = nil, cursor: Int = 0) -> URL? {
        var comps = URLComponents(url: base("/market/packages"), resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "sort", value: sort), URLQueryItem(name: "kits", value: "1"),
                     URLQueryItem(name: "native", value: "1")]
        if !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if let kind { items.append(URLQueryItem(name: "kind", value: kind)) }
        if cursor > 0 { items.append(URLQueryItem(name: "cursor", value: String(cursor))) }
        comps?.queryItems = items
        return comps?.url
    }

    /// id -> latest_version for every active package (drives auto-update); nil when the index could not be loaded.
    static func index() async -> [String: String]? {
        guard let (data, code) = try? await get(base("/market/index")), code < 300,
              let resp = try? JSONDecoder().decode(IndexResponse.self, from: data) else { return nil }
        return Dictionary(resp.packages.map { ($0.id, $0.latest_version) }, uniquingKeysWith: { a, _ in a })
    }

    /// The latest published version of `id`, or nil if it was never published
    /// (404) or has been yanked. Drives the Publish/Published row UX.
    static func publishedVersion(id: String) async -> String? {
        guard let p = await packageDetail(id: id), p.status == "active" else { return nil }
        return p.latest_version
    }

    /// #919 S3: one package's listing as the server holds it now (any status); nil when it could not be loaded.
    struct PackageDetail: Codable, Sendable, Equatable {
        let kind: String?
        let latest_version: String
        let preview: Preview?
        let status: String
    }

    static func packageDetail(id: String) async -> PackageDetail? {
        guard let (data, code) = try? await get(base("/market/packages/\(id)")), code < 300
        else { return nil }
        struct Resp: Codable { let package: PackageDetail }
        return (try? JSONDecoder().decode(Resp.self, from: data))?.package
    }

    static func download(id: String, version: String) async throws -> Download {
        let url = base("/market/download/\(id)/\(version)")
        let (data, code) = try await get(url)
        guard code < 300 else { throw MarketError.http(code, errorText(data)) }
        guard let dl = try? JSONDecoder().decode(Download.self, from: data) else { throw MarketError.decode }
        return dl
    }

    /// #2655: a native version's signed claim and manifest (the same route as `download`; a native row answers no blob).
    static func nativeDownload(id: String, version: String) async throws -> NativeDownload {
        let (data, code) = try await get(base("/market/download/\(id)/\(version)"))
        guard code < 300 else { throw MarketError.http(code, errorText(data)) }
        guard let dl = try? JSONDecoder().decode(NativeDownload.self, from: data) else { throw MarketError.decode }
        return dl
    }

    /// #2655: a native version's archive bytes, read at most `maxBytes` (RemoteInstaller.capped throws at the first byte
    /// past it). The path is built from the id and version asked for, never from the reply's `archive` field.
    static func nativeArchive(id: String, version: String, maxBytes: Int) async throws -> Data {
        var r = URLRequest(url: base("/market/archive/\(id)/\(version)"))
        r.timeoutInterval = 30
        let (stream, resp) = try await URLSession.shared.bytes(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code < 300 else { throw MarketError.http(code, nil) }
        return try await RemoteInstaller.capped(stream, max: maxBytes)
    }

    // MARK: - Authenticated writes

    /// The manifest fields the server's `ManifestInput` accepts (re-encoded from the
    /// locally-parsed TOML). A published extension can never claim to be a system one.
    struct PublishManifest: Codable, Sendable {
        let id: String
        let name: String
        let title: String
        let description: String
        let version: String
        let author: String
        let icon: String?
        let license: String?
        let system = false
    }

    /// Publish a new package or push a new version. `blobBase64` is the base64
    /// gzipped tarball of the extension directory; `kind`/`preview` are the
    /// marketplace category + look-and-feel strip (set for theme packages).
    static func publish(manifest: PublishManifest, blobBase64: String,
                        kind: String = "extension", preview: Preview? = nil) async throws {
        guard let session = SupporterStore.load()?.session else { throw MarketError.notSignedIn }
        struct Body: Codable { let manifest: PublishManifest; let blob: String; let kind: String; let preview: Preview? }
        let body = try JSONEncoder().encode(Body(manifest: manifest, blob: blobBase64, kind: kind, preview: preview))
        let (data, code) = try await send("POST", path: "/market/publish", session: session, body: body)
        guard code < 300 else { throw httpError(code, data, publishing: kind) }
    }

    /// The error for a failed reply. A publish "too_large" keeps the reply's `max` and the kind being published (#2542);
    /// every other reply keeps only its `error` code, as before.
    static func httpError(_ code: Int, _ data: Data, publishing kind: String? = nil) -> MarketError {
        let text = errorText(data)
        guard text == "too_large", let kind else { return .http(code, text) }
        let reply = try? JSONDecoder().decode([String: String].self, from: data)
        let bytes = reply?["max"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        return .tooLarge(kind: kind, maxBytes: bytes)
    }

    static func yank(id: String) async throws {
        guard let session = SupporterStore.load()?.session else { throw MarketError.notSignedIn }
        let (data, code) = try await send("DELETE", path: "/market/packages/\(id)", session: session, body: nil)
        guard code < 300 else { throw MarketError.http(code, errorText(data)) }
    }

    // MARK: - HTTP helpers

    // appending(path:) percent-encodes the path itself (preserving "/" and ".").
    // Pass RAW id/version segments — pre-encoding them here double-encodes ("." ->
    // "%2E" -> "%252E"), which the server reads as a literal id and 404s.
    private static func base(_ path: String) -> URL { ProsperServer.baseURL.appending(path: path) }

    private static func get(_ url: URL) async throws -> (Data, Int) {
        var r = URLRequest(url: url)
        r.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: r)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func send(_ method: String, path: String, session: String, body: Data?) async throws -> (Data, Int) {
        var r = URLRequest(url: base(path))
        r.httpMethod = method
        r.timeoutInterval = 30
        r.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: r)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func errorText(_ data: Data) -> String? {
        (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
    }

    private struct BrowseResponse: Codable { let packages: [Package]; let cursor: Int? }
    private struct IndexResponse: Codable {
        struct Row: Codable { let id: String; let latest_version: String }
        let packages: [Row]
    }
}
