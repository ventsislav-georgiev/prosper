import Foundation
import ProsperCore
import ProsperEngineKernel
import ProsperExtensions

// #2732 (engine step 14, phase 5): install from the Marketplace with the kit listing recheck (KitValidator,
// RemoteInstaller), moved from ExtensionRegistry.swift unchanged. The download seams (marketFetch, marketDetail,
// marketIndex, marketTempRoot) stay in the core: an extension holds no stored property.

/// The refusal ExtensionError.marketKitRefused carries: the Kit folder's listing check (KitListing.swift).
typealias MarketListingRefusal = KitListingRefusal

extension ExtensionRegistry {
    /// Fetch + install (or upgrade) an extension from the marketplace. The download
    /// is integrity- and signature-verified in `RemoteInstaller.fetchFromMarket`
    /// before extraction. The installed copy lands UNTRUSTED (see trust gate) unless
    /// it was already trusted under the same id — an auto-update of a trusted package
    /// stays trusted. Stamps `prosper://market/<id>` as the update origin (force —
    /// overrides any author-declared update_url so updates always come from us).
    /// #919 S3: the Install button and the auto-update both come here, so both get the kit recheck.
    @discardableResult
    func installFromMarket(id: String, version: String, listedKind: String? = nil) async throws -> ExtensionRecord {
        let prepared = try await prepareFromMarket(id: id, version: version, listedKind: listedKind)
        defer { discard(prepared) }
        return try install(prepared)
    }

    /// #919 S3: a market download fetched, bound to its id and version and, for a kit, checked against its listing.
    /// It holds the work folder until `discard`.
    struct PreparedMarketInstall: Sendable {
        let id: String
        let version: String
        let directory: URL
    }

    /// Fetch, bind and recheck; on a throw the work folder is already removed. `listedKind`: the kind the caller's
    /// listing shows (nil: not known, as in the update check); "kit" makes a non-kit archive fetch the listing too.
    /// A non-kit archive not listed as a kit makes no listing call.
    /// `installedKit` (the update check only): whether the installed record is a kit; an archive of the other kind is refused.
    func prepareFromMarket(id: String, version: String, listedKind: String? = nil,
                           installedKit: Bool? = nil) async throws -> PreparedMarketInstall {
        let prepared = PreparedMarketInstall(id: id, version: version, directory: try await marketFetch(id, version))
        do {
            let loaded = try bindMarketIdentity(extDir: prepared.directory, expected: id, expectedVersion: version)
            try await recheckKitListing(prepared, manifest: loaded.manifest, listedKind: listedKind)
            if let installedKit, installedKit != (loaded.manifest.contributes?.kit != nil) {
                throw ExtensionError.marketKindChanged(id: OutsideText.shown(id))
            }
        } catch {
            discard(prepared)
            throw error
        }
        return prepared
    }

    /// Stamps `prosper://market/<id>` as the update origin and installs the prepared folder.
    func install(_ prepared: PreparedMarketInstall, review: PermissionReview? = nil) throws -> ExtensionRecord {
        injectUpdateURL("prosper://market/\(prepared.id)", intoManifestAt: prepared.directory, force: true)
        return try installLocal(from: prepared.directory, review: review)
    }

    func discard(_ prepared: PreparedMarketInstall) { RemoteInstaller.removeWorkFolder(holding: prepared.directory, tempRoot: marketTempRoot) }

    /// #919 S3 (spec 4.12): a kit archive is checked against its listing as the server holds it now (kind, version, status,
    /// and the preview recomputed from the archive); the validator sees the other installed kits' names as taken.
    private func recheckKitListing(_ p: PreparedMarketInstall, manifest: ExtensionManifest, listedKind: String?) async throws {
        let isKit = manifest.contributes?.kit != nil
        guard isKit || listedKind == "kit" else { return }
        let shownID = OutsideText.shown(p.id)
        guard let listing = await marketDetail(p.id) else { throw ExtensionError.marketListingUnavailable(id: shownID) }
        var tarballKit: KitValidation?, readme = ""
        if isKit {
            let others = Set(records.filter { $0.id != p.id && $0.manifest.contributes?.kit != nil }.map(\.manifest.extension.name))
            tarballKit = KitValidator.validate(kitDir: p.directory, manifest: manifest, source: .market, otherKitSlugs: others)
            readme = (try? BoundedFileRead.data(p.directory.appendingPathComponent("README.md"), maxBytes: KitValidator.maxTextBytes))
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
        if let why = KitListingCheck.verify(tarballKit: tarballKit, readme: readme, listing: listing, version: p.version) {
            throw ExtensionError.marketKitRefused(id: shownID, why)
        }
    }

}
