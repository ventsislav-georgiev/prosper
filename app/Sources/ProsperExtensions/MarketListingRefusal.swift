import Foundation

/// #2733: moved from ProsperApp/Kit/KitListing.swift (where it is still named KitListingRefusal) so ExtensionError, in
/// ProsperExtensions, can carry it. #919 S3: why a downloaded package is not installed against its Marketplace listing. Each is a refusal of what was
/// downloaded, except `versionMovedOn` (the listing changed during the install: a later try can pass).
/// #2760: public as a type only (ExtensionError.marketKitRefused carries it); its members stay `package`.
public enum MarketListingRefusal: Equatable, Sendable {
    case kitListedAsOther          // the archive is a kit, the listing is not of kind "kit"
    case listedKitNotKit           // the listing is a kit, the archive is not
    case versionMovedOn            // the listing's version is no longer the one downloaded
    case notActive                 // the listing is withdrawn
    case noPreview                 // the listing has no kit preview to check against
    case validator(String)         // the kit validator refused the archive (its reasons, joined)
    case previewMismatch           // the archive's summary or README differs from what the listing shows

    package var isRefusal: Bool { self != .versionMovedOn }

    package var sentence: String {
        switch self {
        case .kitListedAsOther: return "the package is an agent kit, but the Marketplace does not list it as one."
        case .listedKitNotKit: return "the Marketplace lists an agent kit, but the package is not one."
        case .versionMovedOn: return "the Marketplace listing changed while it was downloading. Try again."
        case .notActive: return "the Marketplace no longer offers this version."
        case .noPreview: return "the Marketplace listing has no kit preview to check the package against."
        case .validator(let why): return "the kit is refused: " + why
        case .previewMismatch: return "the package does not match what its Marketplace listing shows."
        }
    }
}
