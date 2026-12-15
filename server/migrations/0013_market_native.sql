-- #2634 (Ext v2 phase 8a): the Marketplace kind "native", an extension app delivered as an archive.
-- The archive bytes live in R2 (binding MARKET_ARCHIVES) under "native/<sha256>"; package_versions keeps the
-- manifest, the size, the sha256 and the server's claim signature as for every kind, and artifact_key holds the R2 key.
-- 0001-0012 are shipped: additive only. Existing rows keep NULL in every new column.

-- The code identities the install and the XPC peer check match (docs/extension-api-v2.md section 7). A listing's
-- ids never change once published (market.ts publishNative). NULL for every other kind.
ALTER TABLE packages ADD COLUMN app_bundle_id TEXT;
ALTER TABLE packages ADD COLUMN appex_bundle_id TEXT;
-- Two listings can never claim one id. Case-folded, as the publish check compares them. SQLite (and D1) treat
-- NULLs as distinct, so the rows of the other kinds never collide here. The cross-column case (one listing's app id
-- as another's appex id) is refused by the publish check; an index cannot span two columns.
CREATE UNIQUE INDEX IF NOT EXISTS idx_packages_app_bundle_id ON packages(lower(app_bundle_id));
CREATE UNIQUE INDEX IF NOT EXISTS idx_packages_appex_bundle_id ON packages(lower(appex_bundle_id));

-- The manifest signature the native publish carries (base64url), kept beside the server's claim signature.
-- NULL for every other kind.
ALTER TABLE package_versions ADD COLUMN manifest_signature TEXT;
