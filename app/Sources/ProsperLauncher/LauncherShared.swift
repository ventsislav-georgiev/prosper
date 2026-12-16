import Foundation
import ProsperCore
import ProsperEngineKernel

// #2686 (docs/prosper-as-library.md section 3 step 12): the shared instances of ProsperCore's launcher stores, moved
// from ProsperApp's Commands/CoreServices.swift. They read the app's one defaults store, `AppDefaults.store` (the
// object `Preferences.defaults` returns).

extension FrecencyStore {
    package static let shared = FrecencyStore(defaults: AppDefaults.store, pathState: FrecencyStore.livePathState)
}

extension CurrencyService {
    package static let shared = CurrencyService(defaults: AppDefaults.store)
}
