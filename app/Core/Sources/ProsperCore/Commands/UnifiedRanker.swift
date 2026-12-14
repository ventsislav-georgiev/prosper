import Foundation

/// The app-and-quicklink half of the launcher's unified search (#2573, moved from
/// `CommandRouter.unifiedSearch`). Pure over plain values so both platforms rank
/// the same way; the app merges bookmarks, extension commands, its own actions and
/// menu rows into the result and sorts the merged list with `SearchScore.before`.
public enum UnifiedRanker {
    /// App and quicklink hits for a bare launcher query, best first
    /// (`SearchScore.before`), uncapped. Empty when the query has no token.
    ///
    /// - `query`: the trimmed query as typed; lowercased here.
    /// - `apps`: the catalog's entries plus their parallel lowercased names
    ///   (`AppCatalog.entriesWithLower()`), so no per-app string is built here.
    /// - `links`: the saved quicklinks.
    public static func rank(query: String, apps: (apps: [AppEntry], lower: [String]),
                            links: [QuicklinkHit]) -> [SearchHit] {
        let q = query.lowercased()
        let tokens = q.split(whereSeparator: { $0 == " " }).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let alias = AppCatalog.aliasTarget(for: q)

        var hits: [SearchHit] = []

        // Apps (alias support — "settings" → System Settings). Lowercased names are
        // precomputed in AppIndex, so this loop allocates no per-app strings.
        for (app, lower) in zip(apps.apps, apps.lower) {
            if let s = SearchScore.score(q: q, tokens: tokens, matchText: lower,
                                         tieLen: lower.count, isAlias: alias == lower) {
                hits.append(SearchHit(kind: .app, title: app.name, subtitle: "",
                                      score: s, appURL: app.url))
            }
        }

        // Quicklinks — matched on NAME (same predictability as the old bare path).
        // "gh some/repo": a templated link takes trailing args, so when the full
        // query doesn't match the name we fall back to an EXACT first-token match
        // (exact, so two-word app searches aren't shadowed) — Enter opens the link
        // with the rest as its argument.
        let firstToken = tokens.first
        for link in links {
            let name = link.name.lowercased()
            var s = SearchScore.score(q: q, tokens: tokens, matchText: name, tieLen: name.count)
            if s == nil, tokens.count > 1, name == firstToken {
                s = SearchScore.score(q: name, tokens: [name], matchText: name, tieLen: name.count)
            }
            if let s {
                let sub = link.description.isEmpty ? link.target : link.description
                hits.append(SearchHit(kind: .quicklink, title: link.name, subtitle: sub,
                                      score: s, openTarget: link.target, quicklink: link))
            }
        }

        hits.sort(by: SearchScore.before)
        return hits
    }
}
