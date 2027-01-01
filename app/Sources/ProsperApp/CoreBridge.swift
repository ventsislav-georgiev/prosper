import ProsperClipboard
import AppKit
import Carbon.HIToolbox
import Foundation
import ProsperEngineKernel
import NaturalLanguage

// MARK: - Codable models

struct Health: Codable {
    let ok: Bool
    let ollama: Bool
    let model: Bool
    let message: String
}

struct TranslationCandidate: Codable {
    let text: String
    let label: String?
    let explanation: String?
}

struct TranslationResult: Codable {
    let detectedLanguage: String?
    let primary: String
    let candidates: [TranslationCandidate]

    init(detectedLanguage: String?, primary: String, candidates: [TranslationCandidate]) {
        self.detectedLanguage = detectedLanguage
        self.primary = primary
        self.candidates = candidates
    }

    private enum CodingKeys: String, CodingKey {
        case detectedLanguage, primary, candidates
    }

    /// Tolerant decode. The prompt asks for `"primary": string`, but smaller
    /// models often emit it as a candidate object `{"text": ...}` (the same shape
    /// as `candidates`). Strict decoding would fail and dump raw JSON to the user.
    /// Accept a plain string, an object with `.text`, or fall back to the first
    /// candidate.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        detectedLanguage = try c.decodeIfPresent(String.self, forKey: .detectedLanguage)
        candidates = (try? c.decode([TranslationCandidate].self, forKey: .candidates)) ?? []
        if let s = try? c.decode(String.self, forKey: .primary), !s.isEmpty {
            primary = s
        } else if let obj = try? c.decode(TranslationCandidate.self, forKey: .primary) {
            primary = obj.text
        } else {
            primary = candidates.first?.text ?? ""
        }
    }
}

struct Suggestion: Codable {
    let suggestion: String?
    let error: String?
}

struct SetupProgress: Codable {
    let phase: String
    let status: String
    let completed: UInt64?
    let total: UInt64?
    let percent: Double?
}

// MARK: - CoreBridge

/// Swift facade over the inference engine. Previously backed by the Rust
/// `prosper_core` C ABI; now reimplemented on top of `MLXEngine` (Apple MLX).
/// The public method signatures and main-queue callback contract are preserved
/// so the UI layer (RunnerPanel, ModelSetup, AutocompleteEngine, MenuBar)
/// keeps compiling unchanged.
enum CoreBridge {

    // Translation system prompt — ported verbatim from the Rust core
    // (core/src/translate.rs SYSTEM_PROMPT) so behavior is unchanged.
    private static let translationSystemPrompt = """
    You are a professional translator with native fluency in every language. You \
    translate the text the user gives you and respond with STRICTLY a single JSON \
    object — no markdown, no code fences, no prose before or after it.

    Translate faithfully: preserve the original meaning, tone, register \
    (formal/casual), and intent. Do not answer, explain, censor, add to, or omit \
    from the text — only translate it. Keep names, numbers, URLs, code, and \
    placeholders intact, and mirror the input's formatting.

    The JSON must have this exact shape:
    {"detectedLanguage": string, "primary": string, "candidates": [{"text": string, "label": string, "explanation": string}]}
    - "detectedLanguage": the source language you detected (e.g. "en", "bg").
    - "primary": your single best translation, as a PLAIN STRING (never an object).
    - "candidates": 2 to 5 distinct alternatives, including the primary. Each has \
    "text" (the alternative), "label" (1-2 words: formal, casual, literal, \
    idiomatic, slang, …), and "explanation" (under 12 words on when to use it).

    CRITICAL: write every "label" and "explanation" in the TARGET language the user \
    asks for — never in the source language. The reader understands the target \
    language, not necessarily the source. If the input is a single word, give its \
    distinct senses or forms as the candidates.
    """

    // Stage-1 translation system prompt. The single best translation is produced
    // on its own, focused pass — small models (gemma e2b) bleed sister-language
    // spellings (Russian/Ukrainian into Bulgarian, etc.) when also forced to emit
    // labels, notes and alternatives as structured JSON in one shot. Isolating the
    // primary, with a hard orthography constraint and no JSON envelope, gives the
    // word the user actually pastes the best shot at correct native spelling.
    private static let primaryTranslationSystemPrompt = """
    You are a precise, faithful translator. Output ONLY the single best \
    translation of the user's text — nothing else. No quotes, no labels, no \
    explanation, no alternatives, no notes, no surrounding text.

    Use only correct, standard spelling, alphabet, and vocabulary of the target \
    language. Never use words, letters, or spellings borrowed from any other \
    language — especially closely related ones that share an alphabet (for \
    Bulgarian, never Russian or Ukrainian spellings; write "съществително", never \
    "существително"; "въплътен", never "втілесно").

    Preserve the original meaning, tone, and register (formal/casual). Do not \
    answer, explain, censor, add to, or omit from the text — only translate it. \
    Keep names, numbers, URLs, code, and placeholders intact.
    """

    // Stage-3 refinement system prompt. When the draft (stage 2) leaks a sister
    // language, instead of dropping the offending alternatives we hand the draft
    // back to the model as a proofreading task — easier than generation, and it
    // FIXES the words rather than removing them, so the candidate count and senses
    // are preserved. Catches both foreign-letter leaks and same-alphabet
    // misspellings that a character check cannot see.
    private static let refineTranslationSystemPrompt = """
    You are a meticulous proofreader. You receive a JSON object of translations \
    that may contain mistakes. Rewrite it so that EVERY string value — "primary", \
    and each candidate's "text", "label", and "explanation" — is correct, standard, \
    natural language of the requested target.

    Fix any word that is misspelled or borrowed from another language, especially a \
    closely related one that shares the alphabet (for Bulgarian, replace Russian or \
    Ukrainian forms with the correct Bulgarian word: "съществително" not \
    "существително"; "въплътен"/"въплътено" not "втілесно"; never use the letters \
    ы э ё і ї є ґ in Bulgarian).

    Keep the SAME JSON shape, the SAME number of candidates, and the SAME meaning, \
    sense, and register of each entry — only correct the language. Respond with \
    STRICTLY the corrected JSON object: no markdown, no code fences, no prose.

    Shape: {"detectedLanguage": string, "primary": string, "candidates": [{"text": \
    string, "label": string, "explanation": string}]}
    """

    // MARK: init

    /// No-op compatibility shim. The MLX engine has no connection/host config;
    /// the model id is read from `Preferences`. Kept so existing callers compile.
    @discardableResult
    static func initialize(host: String, model: String, timeoutMs: Int) -> Bool {
        return true
    }

    // MARK: health

    /// Reports model-loaded state. There is no Ollama daemon anymore, so `ollama`
    /// mirrors the model-loaded flag for backward compatibility with callers that
    /// check it (e.g. ModelSetup readiness gate).
    static func health(completion: @escaping @MainActor @Sendable (Health?) -> Void) {
        Task {
            let loaded = await MLXEngine.shared.isLoaded
            let result = Health(
                ok: loaded,
                ollama: loaded,
                model: loaded,
                message: loaded ? "Model loaded." : "Model not loaded."
            )
            await MainActor.run { completion(result) }
        }
    }

    // MARK: ensureModel

    /// Downloads + loads the model via `MLXEngine.load`, forwarding progress as a
    /// `SetupProgress` (fraction expressed as `percent` 0..100). Completion fires
    /// on the main queue with success/failure.
    static func ensureModel(
        progress: @escaping @MainActor @Sendable (SetupProgress) -> Void,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        Task {
            do {
                // llama path: the inline/translate model is the GGUF — download
                // if missing, load, done. No MLX residency, no draft, no LoRA
                // (both are MLX-inline machinery).
                if LlamaInlineEngine.isEnabled {
                    try await LlamaInlineEngine.downloadModel { fraction, status in
                        let update = SetupProgress(
                            phase: fraction >= 1.0 ? "done" : "download",
                            status: status, completed: nil, total: nil,
                            percent: max(0.0, min(fraction, 1.0)) * 100.0)
                        Task { @MainActor in progress(update) }
                    }
                    try await LlamaInlineEngine.shared.ensureLoaded(
                        params: LlamaInlineEngine.tunedParams())
                    await MainActor.run { completion(true) }
                    return
                }
                try await MLXEngine.shared.load { fraction, status in
                    let pct = max(0.0, min(fraction, 1.0)) * 100.0
                    let phase = fraction >= 1.0 ? "done" : "download"
                    let update = SetupProgress(
                        phase: phase,
                        status: status,
                        completed: nil,
                        total: nil,
                        percent: pct
                    )
                    Task { @MainActor in progress(update) }
                }
                await MainActor.run { completion(true) }
                // Warm the kernels/buffer pool off the readiness path so the first
                // real completion isn't paid cold.
                Task { await MLXEngine.shared.warmup() }
                // WS2: when speculative decoding is enabled, load the draft model off
                // the readiness path (best-effort, lazy, idempotent). On failure the
                // draft stays unloaded and `generateInlineRouted` keeps using the
                // single-model path — never worse than today.
                if Preferences.speculativeDecodingEnabled {
                    Task { try? await MLXEngine.shared.loadDraft { _, _ in } }
                }
                // WS6: when a trained LoRA adapter is active, load it off the readiness
                // path (best-effort, gated, idempotent). On failure the adapter stays
                // unloaded and inference is byte-identical to the base model. Gated on
                // the per-session A/B arm, NOT `loraServingActive` directly: a fraction
                // of sessions are held out as baseline (adapter NOT loaded) so both A/B
                // arms accrue samples and `LoRAEvaluator.shouldDisable` can fire.
                if LoRAEvaluator.sessionServesAdapter {
                    Task { await MLXEngine.shared.loadAdapter() }
                }
            } catch {
                NSLog("ProsperModelLoad error for \(Preferences.coreModel): \(error)")
                let update = SetupProgress(
                    phase: ModelSetup.isNetworkError(error) ? "network-error" : "error",
                    status: error.localizedDescription,
                    completed: nil,
                    total: nil,
                    percent: nil
                )
                await MainActor.run {
                    progress(update)
                    completion(false)
                }
            }
        }
    }

    /// Live-switch the running model to the currently-selected `Preferences.coreModel`:
    /// drops the old weights, then downloads (if missing) + loads + warms the new model
    /// through the SAME path as `ensureModel` (which also reloads the draft + LoRA
    /// adapter for the new model). Surfaces download progress so the picker can show the
    /// setup window. No app restart required.
    static func switchModel(
        progress: @escaping @MainActor @Sendable (SetupProgress) -> Void,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        Task {
            await MLXEngine.shared.prepareSwitch(to: Preferences.coreModel)
            ensureModel(progress: progress, completion: completion)
        }
    }

    /// Aborts an in-flight model load/download started by `ensureModel` /
    /// `switchModel`. Cancels the load task and frees any partial state via
    /// `MLXEngine.unload`. The pending `completion(false)` still fires.
    static func cancelModelLoad() {
        Task { await MLXEngine.shared.requestUnload() }
    }

    // MARK: translate

    /// Letters that are FOREIGN to a Cyrillic target language (sister-language
    /// alphabets sharing the script). On the llama path these become a
    /// decode-time constraint: tokens containing them are masked to -inf, so a
    /// Russian/Ukrainian spelling can never be sampled into a Bulgarian
    /// translation — strictly stronger than detecting the leak afterwards and
    /// asking the model to proofread itself (stage 3, which stays as the net
    /// for same-alphabet misspellings). Keyed like `nativeTargetDirectives`.
    private static let bannedForeignCharacters: [String: String] = {
        let table: [(chars: String, keys: [String])] = [
            ("ыэёіїєґЫЭЁІЇЄҐ", ["bulgarian", "bg", "bul", "български"]),
            ("іїєґІЇЄҐ", ["russian", "ru", "rus", "русский"]),
            ("ыэёъЫЭЁЪ", ["ukrainian", "uk", "ua", "ukr", "українська"]),
        ]
        var map: [String: String] = [:]
        for entry in table { for key in entry.keys { map[key] = entry.chars } }
        return map
    }()

    private static func bannedCharacters(forTarget target: String) -> String {
        bannedForeignCharacters[target.trimmingCharacters(in: .whitespaces).lowercased()] ?? ""
    }

    /// One generation call for the Translate pipeline. When the llama inline
    /// engine is active, translate runs on the SAME resident GGUF (no MLX
    /// residency at all — one runtime, one copy of the weights, plus the
    /// decode-time script ban). Otherwise the legacy MLX path, where the
    /// post-hoc refinement remains the only sister-language defense.
    private static func translateGenerate(
        prompt: String, system: String, maxTokens: Int, bannedCharacters: String = ""
    ) async throws -> String {
        if LlamaInlineEngine.isEnabled, LlamaInlineEngine.modelIsDownloaded {
            return try await LlamaInlineEngine.shared.generate(
                system: system, user: prompt,
                maxTokens: maxTokens, bannedCharacters: bannedCharacters)
        }
        // Lazy-load: the model is resident only while inline autocomplete is
        // on, so a host.llm/Translate call may arrive cold. `load` is
        // idempotent (no-op when already resident).
        try await MLXEngine.shared.load { _, _ in }
        return try await MLXEngine.shared.generate(
            prompt: prompt, system: system, maxTokens: maxTokens, temperature: 0)
    }

    /// One translate request's observable state. `status` walks
    /// loading → translating → enriching → done (or failed); `result` carries
    /// the primary translation from the "enriching" milestone on, so the UI can
    /// show the word the user actually wants while alternatives are still
    /// generating.
    struct TranslateSnapshot: Sendable {
        var status: String
        var result: TranslationResult?
    }

    /// Posted (main thread) whenever the active translate job reaches a new
    /// milestone. The runner re-invokes the handler on it and picks up the
    /// current snapshot.
    static let translateProgress = Notification.Name("ProsperTranslateProgress")

    @MainActor
    private static var translateJob: (key: String, snapshot: TranslateSnapshot, task: Task<Void, Never>)?

    /// Snapshot-returning translate. First call for a given request starts the
    /// staged pipeline and returns immediately; repeat calls (triggered by
    /// `translateProgress`) return the latest milestone. A different request
    /// cancels the previous job. ponytail: single job slot — the runner is
    /// single-flight anyway, concurrent translates can't happen.
    @MainActor
    static func translateStaged(_ input: String, target: String, source: String?) -> TranslateSnapshot {
        let key = "\(target)|\(source ?? "")|\(input)"
        if let job = translateJob, job.key == key { return job.snapshot }
        translateJob?.task.cancel()
        let snapshot = TranslateSnapshot(status: "loading", result: nil)
        let task = Task {
            await runTranslateJob(key: key, input: input, target: target, source: source)
        }
        translateJob = (key, snapshot, task)
        return snapshot
    }

    @MainActor
    private static func advanceTranslate(_ key: String, _ mutate: (inout TranslateSnapshot) -> Void) {
        guard var job = translateJob, job.key == key else { return }
        mutate(&job.snapshot)
        translateJob = job
        NotificationCenter.default.post(name: translateProgress, object: nil)
    }

    // MARK: - QuickChat (staged, streaming)

    /// One chat request's observable state. `status` walks
    /// loading → generating → done (or failed); `text` is the answer streamed so
    /// far. Mirrors the translate staging model, on the SAME resident GGUF.
    struct ChatSnapshot: Sendable {
        var status: String
        var text: String
    }

    /// Posted (main thread) as the active chat job streams tokens / finishes.
    /// The runner re-invokes the handler and picks up the current snapshot.
    static let chatProgress = Notification.Name("ProsperChatProgress")

    @MainActor
    private static var chatJob: (key: String, snapshot: ChatSnapshot, lastPost: CFAbsoluteTime, task: Task<Void, Never>)?

    private static let chatSystemPrompt =
        "You are a helpful, concise assistant. Answer the user's question or task directly and accurately in plain text."

    /// Snapshot-returning chat. First call for a prompt starts generation and
    /// returns immediately (status "loading"); repeat calls (driven by
    /// `chatProgress`) return the latest streamed text. A different prompt
    /// cancels the previous job. ponytail: single job slot — the runner is
    /// single-flight, concurrent chats can't happen.
    @MainActor
    static func chatStaged(_ input: String) -> ChatSnapshot {
        let key = input
        if let job = chatJob, job.key == key { return job.snapshot }
        chatJob?.task.cancel()
        let snapshot = ChatSnapshot(status: "loading", text: "")
        let task = Task { await runChatJob(key: key, input: input) }
        chatJob = (key, snapshot, 0, task)
        return snapshot
    }

    @MainActor
    private static func advanceChat(
        _ key: String, throttle: Bool = false, _ mutate: (inout ChatSnapshot) -> Void
    ) {
        guard var job = chatJob, job.key == key else { return }
        mutate(&job.snapshot)
        // Coalesce streamed partials to ~12Hz — a post per token stalls the
        // runner window (same lesson as the agent stream-delta coalescing). The
        // text is always stored; only the notification is throttled, and the
        // final "done" advance is unthrottled so no tail is lost.
        let now = CFAbsoluteTimeGetCurrent()
        if throttle, now - job.lastPost < 0.08 { chatJob = job; return }
        job.lastPost = now
        chatJob = job
        NotificationCenter.default.post(name: chatProgress, object: nil)
    }

    private static func runChatJob(key: String, input: String) async {
        do {
            if LlamaInlineEngine.isEnabled, LlamaInlineEngine.modelIsDownloaded {
                try await LlamaInlineEngine.shared.ensureLoaded(params: LlamaInlineEngine.tunedParams())
            } else {
                try await MLXEngine.shared.load { _, _ in }
            }
            if Task.isCancelled { return }
            await advanceChat(key) { $0.status = "generating" }

            let text: String
            if LlamaInlineEngine.isEnabled, LlamaInlineEngine.modelIsDownloaded {
                text = try await LlamaInlineEngine.shared.generate(
                    system: chatSystemPrompt, user: input, maxTokens: 512,
                    partialEvery: 4,
                    onPartial: { partial in
                        // Unstructured Tasks aren't ordering-guaranteed; only ever
                        // grow the text so a reordered partial can't shrink it.
                        Task { @MainActor in
                            advanceChat(key, throttle: true) {
                                if partial.count > $0.text.count { $0.text = partial }
                            }
                        }
                    })
            } else {
                // MLX fallback has no incremental sink here — one-shot, then done.
                text = try await MLXEngine.shared.generate(
                    prompt: input, system: chatSystemPrompt, maxTokens: 512, temperature: 0)
            }
            if Task.isCancelled { return }
            // Re-arm the shared idle-unload timer, exactly as translate/complete do,
            // so an on-demand chat load doesn't leak the resident model.
            await MainActor.run { ModelIdleUnloader.shared.noteUsage() }
            await advanceChat(key) { $0.status = "done"; $0.text = text }
        } catch is CancellationError {
            // Superseded by a newer prompt — leave the new job's state alone.
        } catch {
            await MainActor.run { ModelIdleUnloader.shared.noteUsage() }
            await advanceChat(key) { $0.status = "failed" }
        }
    }

    private static func runTranslateJob(
        key: String, input: String, target: String, source: String?
    ) async {
        do {
            // Explicit load step so the "loading" milestone is honest: while the
            // model is cold the UI says so; once resident this is a no-op.
            if LlamaInlineEngine.isEnabled, LlamaInlineEngine.modelIsDownloaded {
                try await LlamaInlineEngine.shared.ensureLoaded(params: LlamaInlineEngine.tunedParams())
            } else {
                try await MLXEngine.shared.load { _, _ in }
            }
            if Task.isCancelled { return }
            await advanceTranslate(key) { $0.status = "translating" }

            let banned = bannedCharacters(forTarget: target)
            // Stage 1 — the single best translation, on a focused pass for
            // maximum orthographic accuracy (this is the word the user pastes).
            let primaryPrompt = buildPrimaryTranslationPrompt(
                input: input, target: target, source: source)
            let primaryRaw = try await translateGenerate(
                prompt: primaryPrompt,
                system: primaryTranslationSystemPrompt,
                maxTokens: 96,
                bannedCharacters: banned
            )
            let primary = cleanPrimaryTranslation(primaryRaw)
            if Task.isCancelled { return }
            if !primary.isEmpty {
                await advanceTranslate(key) {
                    $0.status = "enriching"
                    $0.result = TranslationResult(
                        detectedLanguage: nil, primary: primary, candidates: [])
                }
            }

            // Stage 2 — alternatives + detected language (best-effort
            // enrichment). A leak here is cosmetic: extras are deduped against
            // the authoritative stage-1 primary and shown only as suggestions.
            let prompt = buildTranslationPrompt(input: input, target: target, source: source)
            let raw = try await translateGenerate(
                prompt: prompt,
                system: translationSystemPrompt,
                maxTokens: 320,
                bannedCharacters: banned
            )
            var enriched = parseTranslation(raw)
            if Task.isCancelled { return }

            // Stage 3 — refinement. Small models leak sister-language spellings
            // into the alternatives (Ukrainian/Russian into Bulgarian, …). A
            // character check is a cheap leak *detector*, but dropping the
            // offenders shrinks the list and can't see same-alphabet
            // misspellings. So when a leak is detected we hand the draft back to
            // the model to REWRITE every field in correct target language —
            // fixing the words while preserving their number and sense. The
            // common (clean) case skips this entirely, so it costs nothing then.
            let isForeign = foreignTextDetector(forTarget: target)
            let leaked = isForeign.map { f in
                enriched.candidates.contains { f($0.text) }
            } ?? false
            if leaked, let refined = await refineTranslation(enriched, target: target) {
                enriched = refined
            }

            // Final safety net: if refinement still left a foreign-letter
            // candidate (or no refinement ran), drop the residue so a clearly
            // wrong-alphabet word never reaches the user.
            let candidates = filterForeignCandidates(enriched.candidates, target: target)

            // Authoritative primary from stage 1; fall back to stage 2 only if
            // stage 1 produced nothing usable. The detected-language chip comes
            // from the on-device recognizer, NOT the model — small models
            // hallucinate it (typo'd English reported as "ru"). Low confidence
            // (short/ambiguous input) → nil → chip hidden.
            let result = TranslationResult(
                detectedLanguage: dominantLanguageName(of: input),
                primary: primary.isEmpty ? enriched.primary : primary,
                candidates: candidates)
            await MainActor.run { ModelIdleUnloader.shared.noteUsage() }
            await advanceTranslate(key) { $0.status = "done"; $0.result = result }
        } catch {
            await MainActor.run { ModelIdleUnloader.shared.noteUsage() }
            await advanceTranslate(key) { $0.status = "failed" }
        }
    }

    /// Stage-3 refinement: re-prompt the model with its own draft and ask it to
    /// rewrite every field in correct target language, preserving structure, count,
    /// and sense. Returns the corrected result, or nil if generation/parse fails
    /// (caller then keeps the draft + the character-level net).
    private static func refineTranslation(
        _ draft: TranslationResult, target: String
    ) async -> TranslationResult? {
        guard let payload = encodeTranslation(draft) else { return nil }
        let resolvedTarget = target.trimmingCharacters(in: .whitespaces).isEmpty
            ? "English"
            : target.trimmingCharacters(in: .whitespaces)
        let nativeLine = nativeTargetDirective(forTarget: resolvedTarget).map { "\($0)\n" } ?? ""
        let prompt = """
        \(nativeLine)Target language: \(resolvedTarget).
        Correct the following translation JSON so every value is proper \(resolvedTarget):

        \(payload)
        """
        guard let raw = try? await translateGenerate(
            prompt: prompt,
            system: refineTranslationSystemPrompt,
            maxTokens: 320,
            bannedCharacters: bannedCharacters(forTarget: resolvedTarget)
        ) else { return nil }
        let refined = parseTranslation(raw)
        // Guard against a degenerate refinement that returned nothing usable.
        guard !refined.primary.isEmpty || !refined.candidates.isEmpty else { return nil }
        return refined
    }

    /// Serialize a `TranslationResult` back to the compact JSON the refinement
    /// prompt expects (mirrors the model's own output shape).
    private static func encodeTranslation(_ r: TranslationResult) -> String? {
        let obj: [String: Any] = [
            "detectedLanguage": r.detectedLanguage ?? "",
            "primary": r.primary,
            "candidates": r.candidates.map { c -> [String: String] in
                var item = ["text": c.text]
                if let l = c.label { item["label"] = l }
                if let e = c.explanation { item["explanation"] = e }
                return item
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    /// Strip a stage-1 primary translation down to the bare text: drop code
    /// fences, take the first non-empty line, and remove wrapping quotes the model
    /// sometimes adds despite being told not to.
    private static func cleanPrimaryTranslation(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Drop a ```...``` fence if the model wrapped the answer in one.
        if s.hasPrefix("```") {
            s = s.replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // First non-empty line (focused prompt should yield exactly one).
        if let line = s.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) {
            s = line
        }
        // Strip a single pair of wrapping quotes (straight or typographic).
        for (open, close) in [("\"", "\""), ("'", "'"), ("“", "”"), ("«", "»")] {
            if s.hasPrefix(open), s.hasSuffix(close), s.count >= 2 {
                s = String(s.dropFirst(open.count).dropLast(close.count))
                    .trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return s
    }

    /// Remove candidates that contain a letter foreign to the target language's
    /// alphabet. Only languages with a known alphabet are policed; for any other
    /// target the candidates pass through unchanged.
    static func filterForeignCandidates(
        _ candidates: [TranslationCandidate], target: String
    ) -> [TranslationCandidate] {
        guard let isForeign = foreignTextDetector(forTarget: target) else { return candidates }
        return candidates.filter { !isForeign($0.text) }
    }

    /// Lowercase alphabets keyed by language name and ISO code. Only Cyrillic-
    /// script languages are listed: that is where small models confuse closely
    /// related alphabets (e.g. leaking Ukrainian `і` or Russian `э` into a
    /// Bulgarian translation). Each set is exactly the letters that language uses,
    /// so any Cyrillic letter NOT in the set is, by definition, foreign to it —
    /// which is how a Russian target now also rejects Ukrainian-only letters, etc.
    /// Latin and other scripts are intentionally absent: they fail differently
    /// (diacritics, not foreign letters), so an unlisted target disables filtering.
    private static let cyrillicAlphabets: [String: Set<Character>] = {
        let table: [(letters: String, keys: [String])] = [
            ("абвгдежзийклмнопрстуфхцчшщъьюя",
             ["bulgarian", "bg", "bul", "български"]),
            ("абвгдеёжзийклмнопрстуфхцчшщъыьэюя",
             ["russian", "ru", "rus", "русский"]),
            ("абвгґдеєжзиіїйклмнопрстуфхцчшщьюя",
             ["ukrainian", "uk", "ua", "ukr", "українська"]),
        ]
        var map: [String: Set<Character>] = [:]
        for entry in table {
            let set = Set(entry.letters)
            for key in entry.keys { map[key] = set }
        }
        return map
    }()

    /// True for a scalar belonging to a "hard-foreign" script — one whose presence
    /// in a Cyrillic-script translation is unambiguously wrong (a whole-other-script
    /// leak, e.g. Chinese 福音 or Japanese kana surfacing for a Bulgarian target).
    /// Latin is deliberately NOT here: loanwords, names, and codes legitimately use
    /// it. These are the blocks small models most often slip into.
    private static func isHardForeignScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x0370...0x03FF, 0x1F00...0x1FFF:  // Greek (+ extended)
            return true
        case 0x0590...0x05FF:  // Hebrew
            return true
        case 0x0600...0x06FF, 0x0750...0x077F:  // Arabic (+ supplement)
            return true
        case 0x0900...0x097F:  // Devanagari
            return true
        case 0x0E00...0x0E7F:  // Thai
            return true
        case 0x1100...0x11FF, 0xAC00...0xD7AF:  // Hangul (Jamo + syllables)
            return true
        case 0x3040...0x309F, 0x30A0...0x30FF:  // Hiragana, Katakana
            return true
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:  // CJK (ext-A, unified, compat)
            return true
        case 0x20000...0x2FA1F:  // CJK supplementary planes
            return true
        default:
            return false
        }
    }

    /// Maps a target-language name/code to a predicate that returns true when the
    /// text is foreign to that target: either a Cyrillic letter outside the
    /// target's alphabet (sister-language leak), or any character from a wholly
    /// different non-Latin script (CJK, kana, Hangul, Arabic, …). Returns nil
    /// (filtering disabled) for any language without a known alphabet.
    private static func foreignTextDetector(forTarget target: String) -> ((String) -> Bool)? {
        let key = target.trimmingCharacters(in: .whitespaces).lowercased()
        guard let allowed = cyrillicAlphabets[key] else { return nil }
        return { text in
            for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
                var hasLatin = false
                var hasCyrillic = false
                for ch in word {
                    for scalar in ch.unicodeScalars {
                        let v = scalar.value
                        // Whole-other-script leak (the common small-model failure
                        // that the Cyrillic-only check below could never see).
                        if isHardForeignScalar(v) { return true }
                        // A Cyrillic letter not in this language's alphabet.
                        if (0x0400...0x04FF).contains(v) {
                            hasCyrillic = true
                            if !allowed.contains(ch) { return true }
                        } else if (0x61...0x7A).contains(v) {
                            hasLatin = true
                        }
                    }
                }
                // One word mixing Latin and Cyrillic letters ("embodене") is
                // model garbage, not a loanword — whole-Latin words (names,
                // codes, "Swift") remain legitimate.
                if hasLatin && hasCyrillic { return true }
            }
            return false
        }
    }

    /// A short imperative, written IN the target language, telling the model to
    /// answer only in that language. Small models steer far more reliably when the
    /// instruction itself is in the target tongue than when an English sentence
    /// merely names it. Only languages we have a hand-checked native phrasing for
    /// are listed; any other target returns nil (the English prompt, which already
    /// names the target, is left to do the work). Keyed by the same names/codes as
    /// `cyrillicAlphabets`.
    private static let nativeTargetDirectives: [String: String] = {
        let table: [(directive: String, keys: [String])] = [
            ("ВАЖНО: Превеждай само на български език. Използвай единствено български думи и букви — никога руски, украински или думи от друг език.",
             ["bulgarian", "bg", "bul", "български"]),
            ("ВАЖНО: Переводи только на русский язык. Используй только русские слова и буквы — никакие другие языки.",
             ["russian", "ru", "rus", "русский"]),
            ("ВАЖЛИВО: Перекладай лише українською мовою. Використовуй лише українські слова та літери — жодних інших мов.",
             ["ukrainian", "uk", "ua", "ukr", "українська"]),
        ]
        var map: [String: String] = [:]
        for entry in table {
            for key in entry.keys { map[key] = entry.directive }
        }
        return map
    }()

    /// Native-language directive for `target`, or nil when none is known.
    private static func nativeTargetDirective(forTarget target: String) -> String? {
        nativeTargetDirectives[target.trimmingCharacters(in: .whitespaces).lowercased()]
    }

    // MARK: complete

    /// Requests an inline completion. Returns the backing `Task` so the caller can
    /// `cancel()` it the instant the request is superseded (next keystroke) —
    /// cancellation propagates into `MLXEngine.generate`, which aborts prefill/decode
    /// rather than draining the GPU on output that will be discarded anyway.
    @discardableResult
    /// Benchmark-only: dump the exact (system, prompt, raw model output) to the file
    /// named by PROSPER_BENCH_LOG, so we can see the ground truth of what the model
    /// receives and returns without guessing. No-op unless the env var is set.
    static func benchLog(system: String, prompt: String, raw: String, temp: Float) {
        guard let path = ProcessInfo.processInfo.environment["PROSPER_BENCH_LOG"] else { return }
        let block = "\n===== temp=\(temp) =====\n--- SYSTEM ---\n\(system)\n--- PROMPT ---\n\(prompt)\n--- RAW ---\n\(raw)\n--- END ---\n"
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(block.utf8)); try? h.close() }
        else { try? block.write(toFile: path, atomically: true, encoding: .utf8) }
    }

    /// One frozen capture of the volatile prompt blocks, shared by every inline
    /// request within an app+site so the prompt HEAD stays byte-identical and
    /// the KV prefix survives (see the freeze logic in `complete`).
    struct FrozenInlineContext {
        let key: String            // bundleId|siteHost
        let capturedAt: Date
        let clipboard: String?
        let frequentWords: [String]
        let onScreenText: String?
        let onScreenIsConversation: Bool
        // The prompt's grounding line sits ahead of the text tail; a windowTitle
        // that flaps mid-session (unsaved-dot, chat unread count) re-prefilled
        // everything after it. Freeze both with the volatile blocks.
        let fieldLabel: String?
        let windowTitle: String?
        // Latinica-only grounding samples (see the personalization comment in
        // `complete`). They sit ahead of the text tail too, and the history
        // store can commit new samples mid-session — re-fetching per request
        // flapped the prompt head bytes exactly like windowTitle did.
        let writingSamples: [String]
    }
    @MainActor static var frozenInlineContext: FrozenInlineContext?
    // ponytail: fixed 30s staleness window; make it a pref if chat contexts
    // prove to need faster conversation-OCR refresh.
    static let frozenContextTTL: TimeInterval = 30

    // Sticky per-app site host (see the call site in `complete`): the
    // BrowserURL/ChromiumPasteboard reads are flaky AX/pasteboard probes that
    // transiently return nil. The frozen-context key is bundleId|siteHost, so a
    // single missed read re-keyed the snapshot and forced a full re-prefill
    // (250-400ms) with no real navigation. Same contract as the sticky language:
    // nil never downgrades the last good host for the app; a different host
    // switches immediately (real navigation must not lag).
    private static let stickyHostLock = NSLock()
    nonisolated(unsafe) private static var stickyHostByApp: [String: String] = [:]
    static func stickySiteHost(bundleId: String?, read: String?) -> String? {
        let key = bundleId ?? ""
        stickyHostLock.lock()
        defer { stickyHostLock.unlock() }
        if let read {
            stickyHostByApp[key] = read
            return read
        }
        return stickyHostByApp[key]
    }

    // Sticky per-app language detection (see the call site in `complete`).
    private static let stickyLangLock = NSLock()
    nonisolated(unsafe) private static var stickyLangByApp: [String: String] = [:]
    static func stickyDetectedLanguage(bundleId: String?, detected: String?) -> String? {
        let key = bundleId ?? ""
        stickyLangLock.lock()
        defer { stickyLangLock.unlock() }
        if let detected {
            stickyLangByApp[key] = detected
            return detected
        }
        return stickyLangByApp[key]
    }

    static func complete(
        before: String,
        after: String,
        bundleId: String? = nil,
        caretScreenRect: CGRect? = nil,
        fieldLabel: String? = nil,
        windowTitle: String? = nil,
        burst: Bool = false,
        onCandidates: (@MainActor @Sendable (CandidateBuffer) -> Void)? = nil,
        completion: @escaping @MainActor @Sendable (String?) -> Void
    ) -> Task<Void, Never> {
        // Agent mode owns the GPU + RAM: the inline model is unloaded while a coding
        // agent run is active (ModelResidencyCoordinator). Skip silently rather than
        // trigger a multi-GB reload that would fight the agent for memory.
        if ModelResidencyCoordinator.isAgentActive {
            TraceLog.emit("complete: skipped — coding agent owns the GPU")
            return Task { await MainActor.run { completion(nil) } }
        }
        let length = Preferences.completionLength
        let maxTokens = length.maxTokens
        let maxWords = length.maxWords
        // Pin the completion language to the language the user is typing in —
        // detection is on-device and stable while typing the same text, so the
        // system prompt (KV-cache prefix) only re-prefills on a genuine switch.
        let detectedLanguage = dominantLanguageName(of: before)
        // Cyrillic mirror of the shlyokavitsa redirect below: on short Cyrillic
        // context detection is nil (or "Russian" for shared words) and the model
        // completes in Russian. If the OS languages say the user writes Bulgarian
        // (and not Russian), pin Bulgarian from the first keystroke.
        let language = Self.shouldPinBulgarianCyrillic(before: before, detected: detectedLanguage)
            ? "Bulgarian" : detectedLanguage
        // Bulgarian typed in Latin letters ("shlyokavitsa") is read by the
        // recognizer as another Latin-script Slavic language (Croatian, Serbian,
        // Czech…) — and the model then happily continues in THAT language. When the
        // detector confidently lands on such a language over Latin-script text,
        // treat it as transliterated Bulgarian and steer the model there. Gated on
        // a confident Slavic-Latin hit so it never fires on English fragments
        // (which detect as English or nil, not Croatian).
        let latinBulgarian = Self.looksLikeTransliteratedBulgarian(before)
        // Sticky detection: on short/ambiguous context the recognizer flips
        // between a confident language and nil on ADJACENT keystrokes, which
        // alternated two different system-prompt wordings per request — flapping
        // the model's instructions AND collapsing the KV prefix at the system
        // prompt (live trace: "reuse collapsed at token 220", ~250ms re-prefill
        // per flap). nil never downgrades a previous confident detection for the
        // same app; a different confident detection switches immediately (a real
        // language switch must not lag).
        let stickyLanguage = Self.stickyDetectedLanguage(bundleId: bundleId, detected: language)
        // Word-level Russian gate is armed by the user's OS languages (preferred
        // + keyboard input sources): Bulgarian present, Russian absent. Adding a
        // Russian layout disarms it — Russian output becomes expected.
        let osLangs = Self.osLanguagesList()
        let rejectRussianWords = osLangs.contains("Bulgarian") && !osLangs.contains("Russian")
        let system = completionSystemPrompt(
            custom: AppOverrideResolver.effectivePromptAddendum(forBundleId: bundleId),
            length: length, language: latinBulgarian ? nil : stickyLanguage,
            transliteratedBulgarian: latinBulgarian, userLanguages: osLangs
        )
        // Volatile context blocks (clipboard, frequent words, on-screen OCR) are
        // FROZEN per app+site and shared by EVERY request — burst and pause
        // alike. They sit EARLY in the prompt, so re-capturing them per request
        // changed the head bytes and invalidated the whole KV prefix: live
        // traces showed "reused 0/480, prefilled 480" on nearly every request
        // (~250–410ms each; bursts died cancelled mid-prefill) because typing
        // alternates burst↔pause constantly and each pause re-captured. One
        // frozen snapshot gives every request the SAME prompt shape and head →
        // ~30-token incremental prefills. Pause requests refresh an expired
        // snapshot (TTL below); if the re-captured bytes come back identical the
        // prefix survives even that. Bursts accept a stale snapshot (never pay
        // capture latency); a burst with NO snapshot goes light once and the
        // next pause freezes for everyone.
        return Task {
            // Personalization blocks CUT from the inline prompt (2026-07-02, user
            // directive: "personalization can be disabled if reducing quality").
            // Live evidence: writing samples / frequent words leaked the user's
            // vocabulary into unrelated completions ("oncall", "the usual spot",
            // comma-joined frequent-word lists as the whole suggestion) — the
            // dominant junk class in the reference-app head-to-head. The history
            // pipeline and prefs stay; re-introduce only behind a quality eval
            // that proves the samples help (accepted-rate A/B, like LoRA).
            //
            // ONE exception, evidence-backed the other way: transliterated
            // Bulgarian ("shlyokavitsa"). There the user's own samples are what
            // grounds the spelling style, and cutting them dropped latinica
            // regress coverage 98% → 92% while EN/BG stayed green. Latinica is
            // also never the context that produced the vocab-leak junk.
            // Fetched in the pause-capture branch below and FROZEN with the
            // other volatile blocks — the store commits new samples
            // mid-session, and a per-request fetch flapped the prompt head.
            // App context: name + writing surface (chat/email/code/…) so the model
            // matches the tone and length the situation calls for. For browsers and
            // Electron apps the active web host is the most specific context (e.g.
            // web.telegram.org → chat), so prefer it and infer the surface from it.
            // Resolved before OCR because the surface decides *how* we capture.
            let profile = AppProfile.profile(for: bundleId)
            let appName = AppProfile.displayName(for: bundleId)
            let rawSiteHost: String? = await MainActor.run {
                if profile.kind == .browser { return BrowserURL.currentHost() }
                if profile.isElectron, ChromiumPasteboard.hasChromiumFlavors() {
                    return ChromiumPasteboard.sourceHost()
                }
                return nil
            }
            let siteHost = Self.stickySiteHost(bundleId: bundleId, read: rawSiteHost)
            let appSurface = siteHost != nil
                ? AppProfile.surface(forHost: siteHost)
                : AppProfile.surface(for: bundleId, kind: profile.kind)
            // Frozen volatile blocks (see the comment above the Task). Key on
            // app+site so a tab/app switch re-freezes; content only refreshes on
            // a pause request once the TTL lapses.
            let key = (bundleId ?? "") + "|" + (siteHost ?? "")
            let cached: FrozenInlineContext? = await MainActor.run {
                if let f = Self.frozenInlineContext, f.key == key { return f }
                return nil
            }
            let cachedFresh = cached.map {
                Date().timeIntervalSince($0.capturedAt) < Self.frozenContextTTL
            } ?? false
            let clipboard: String?
            let frequentWords: [String]
            let onScreenText: String?
            let onScreenIsConversation: Bool
            let promptFieldLabel: String?
            let promptWindowTitle: String?
            let writingSamples: [String]
            if let cached, burst || cachedFresh {
                clipboard = cached.clipboard
                frequentWords = cached.frequentWords
                onScreenText = cached.onScreenText
                onScreenIsConversation = cached.onScreenIsConversation
                promptFieldLabel = cached.fieldLabel
                promptWindowTitle = cached.windowTitle
                writingSamples = cached.writingSamples
            } else if burst {
                // Cold snapshot on a mid-typing keystroke: never pay capture
                // latency here. Light prompt once; the next pause freezes.
                clipboard = nil
                frequentWords = []
                onScreenText = nil
                onScreenIsConversation = false
                promptFieldLabel = fieldLabel
                promptWindowTitle = windowTitle
                writingSamples = []
            } else {
                // Pause request with no (or expired) snapshot: capture + freeze.
                // OCR: on a conversational surface (chat/email/social) the dialog
                // scrolls *above* the input field, so capture a tall region
                // reaching upward and feed it as conversation history; elsewhere
                // the thin band hugging the caret. Recovers context where AX
                // exposes little (Electron/Chromium, Qt apps like Telegram).
                clipboard = Preferences.useClipboardContext
                    ? await MainActor.run { clipboardContextSnippet() } : nil
                frequentWords = [] // cut with the other personalization blocks (see above)
                let wantsScreenText = Preferences.useScreenshotContext || Preferences.useOCRContext
                let conv = wantsScreenText && appSurface.isConversational
                onScreenText = (wantsScreenText && caretScreenRect != nil)
                    ? await MainActor.run {
                        ScreenContextCache.shared.onScreenText(
                            around: caretScreenRect!, conversation: conv
                        )
                    }
                    : nil
                onScreenIsConversation = conv
                promptFieldLabel = fieldLabel
                promptWindowTitle = windowTitle
                writingSamples = latinBulgarian
                    ? await TypingHistoryStore.shared.writingSamples(bundleId: bundleId) : []
                let snapshot = FrozenInlineContext(
                    key: key, capturedAt: Date(), clipboard: clipboard,
                    frequentWords: frequentWords, onScreenText: onScreenText,
                    onScreenIsConversation: onScreenIsConversation,
                    fieldLabel: fieldLabel, windowTitle: windowTitle,
                    writingSamples: writingSamples
                )
                await MainActor.run { Self.frozenInlineContext = snapshot }
            }
            // KNOWN COST (structural): `after` (the text after the caret) sits in
            // the prompt AHEAD of the final instruction+`before` tail, so typing
            // MID-LINE shifts those bytes every keystroke and re-prefills roughly
            // the after-head + instruction (~100 tokens, ~40-60ms) per request.
            // End-of-line typing (the primary trigger; `after` empty/stable) keeps
            // the full prefix. Fixing this means a FIM-style prompt reorder — a
            // model-behavior change, not a caching tweak. Documented, not fixed.
            // Ladder reprompt directive (used by nudgedPromptLazy below). Declared
            // BEFORE the prompt build because its length is reserved in the char
            // budget, so rung-0 and reprompt prompts clip context identically and
            // share a KV prefix.
            let nudge = "IMPORTANT: You must output a continuation — returning "
                + "nothing or an empty answer is not allowed. Even if the text "
                + "already reads as complete, write the next few words the user "
                + "would most plausibly type (up to \(maxWords) words). Do not "
                + "repeat words already in the text. Write in the same language "
                + "as the text\(language.map { " (\($0))" } ?? "").\n\n"
            // Proper-port split: `user` carries instructions/context (frozen per
            // burst — KV-stable), `prefill` carries the text tail seeded into the
            // MODEL turn so the reply is its continuation by construction.
            let promptParts = buildCompletionPromptParts(
                before: before, after: after,
                clipboard: clipboard, frequentWords: frequentWords,
                hasImage: false, onScreenText: onScreenText,
                onScreenIsConversation: onScreenIsConversation && onScreenText != nil,
                appName: appName, appSurface: appSurface, siteHost: siteHost,
                fieldLabel: promptFieldLabel, windowTitle: promptWindowTitle,
                writingSamples: writingSamples,
                // Reserve the reprompt directive too: the nudged rungs add ~70
                // tokens to the SAME budget, and without the reservation they
                // overflowed `maxPromptTokens` — the front-cut then beheaded the
                // system prompt and every reprompt rung decoded garbage (bench:
                // "prompt overflow backstop fired" on rungs 2-3 only). The +240
                // pad covers the echo-latch CRITICAL block (~235 chars worst case).
                reservedSystemChars: system.count + nudge.count + 240
            )
            let prompt = promptParts.user + (promptParts.prefill ?? "")
            // Quality tuning: low temperature for determinism, nucleus sampling,
            // hard stop at the first newline so a completion stays on one line, and
            // a word cap (maxWords) so decode stops as soon as the target word count
            // is reached — the primary latency lever now that accept is word-by-word.
            //
            // NOTE: we intentionally do NOT pass a repetition penalty. The vendored
            // mlx-swift-lm repetition-penalty processor aborts with a fatal
            // `[broadcast_shapes] Shapes (N) and (M) cannot be broadcast` for this
            // model whenever the prompt is longer than `repetitionContextSize`
            // (N = context size, M = sequence length) — an unrecoverable abort, not
            // a catchable error. Loop/echo suppression is instead handled by the
            // newline stop, the word cap, the short token budget, and `sanitizeCompletion`.
            // Superseded before we reached the model? Drop without touching the
            // engine — the next keystroke already scheduled a fresh request.
            if Task.isCancelled { return }
            // Cold-start guard (P0.4): unlike translate/generate, this path never
            // explicitly loaded the model — on the rare genuinely-cold case
            // (autocomplete just toggled on, model still warming) the first
            // generation would race the next keystroke's cancel and silently drop.
            // load() is idempotent and coalesced (no-op once resident), so the warm
            // path pays nothing; the accessory stays `.thinking` meanwhile.
            // Swap-not-add: while the llama inline engine is active the MLX
            // inline model stays UNLOADED — only one inline model resident.
            let llamaActive = LlamaInlineEngine.isEnabled && LlamaInlineEngine.modelIsDownloaded
            if !llamaActive {
                do { try await MLXEngine.shared.load { _, _ in } }
                catch { if Task.isCancelled { return } }
            }
            if Task.isCancelled { return }
            // Always-suggest contract: whether the text is "enough" is the USER's
            // decision, never the model's. If a generation comes back empty (or
            // sanitization eats it as an echo), retry up the ladder: first resample
            // with higher temperature, then REPROMPT with an explicit "you must
            // continue" directive. A new keystroke cancels this task, so the ladder
            // never races a fresh request; the nudged prompt changes the cached
            // prefix (one extra prefill) only on the retry rungs, so the common
            // first-try path is byte-identical to before.
            // Reprompt rungs place the nudge as a `directive` INSIDE the prompt,
            // right before the final instruction line — the context prefix stays
            // byte-identical, so the KV cache re-prefills only the short
            // instruction+tail instead of the whole prompt (the old `nudge + prompt`
            // prepend invalidated everything). Built LAZILY on the first reprompt
            // rung: bursts (1 rung) and fast rung-0/1 successes never use it, and
            // an eager build ran the full budget/clip pipeline on every keystroke.
            var nudgedPrompt: (user: String, prefill: String?)?
            func nudgedPromptLazy(rejects: [String]) -> (user: String, prefill: String?) {
                if let nudgedPrompt { return nudgedPrompt }
                // Echo latch: greedy AND sampled rungs can all return the message's
                // own opening verbatim (live: every rung echoed "дали може днес да
                // пуснем "). The generic "do not repeat" line is ignored — name the
                // banned opening explicitly; small models do respect a concrete
                // "never begin with X".
                var directive = nudge
                if rejects.contains(where: { $0.localizedCaseInsensitiveContains("echo") }) {
                    let opening = before
                        .split(whereSeparator: { $0.isWhitespace })
                        .prefix(4).joined(separator: " ")
                    if !opening.isEmpty {
                        directive += "CRITICAL: your previous attempt repeated the "
                            + "text itself. NEVER begin with \"\(opening)\" — those "
                            + "words are already written. Output only the NEW words "
                            + "that come after the END of the text.\n\n"
                    }
                }
                let built = buildCompletionPromptParts(
                    before: before, after: after,
                    clipboard: clipboard, frequentWords: frequentWords,
                    hasImage: false, onScreenText: onScreenText,
                    onScreenIsConversation: onScreenIsConversation && onScreenText != nil,
                    appName: appName, appSurface: appSurface, siteHost: siteHost,
                    fieldLabel: promptFieldLabel, windowTitle: promptWindowTitle,
                    writingSamples: writingSamples,
                    directive: directive,
                    // SAME reservation as rung-0: identical context clipping keeps
                    // the KV prefix shared between the plain and nudged prompts.
                    reservedSystemChars: system.count + nudge.count + 240
                )
                nudgedPrompt = built
                return built
            }
            // Ladder rungs carry per-rung sampling. Gemma 4's own GGUF recommends
            // temp=1.0 / top_k=64 / top_p=0.95; that bounded-nucleus high-temp is what
            // keeps completions COHERENT (esp. low-resource scripts) instead of the
            // fragment/echo collapse a sharp temp=0.2 distribution produces. So every
            // high-temp rung is capped by top_k=64/top_p=0.95 rather than left unbounded.
            //
            // ALL scripts start at gemma-native sampling — this is what the reference app
            // runs for everything (it is the sampling embedded in their GGUF), and
            // it is what produces natural first-try completions in Bulgarian too;
            // the old deterministic 0.2 first rung was the fragment/echo regime
            // ("сне,"-style garbage) that live BG typing kept hitting because
            // bursts only ever ran that rung.
            typealias Rung = (temperature: Float, topK: Int?, topP: Float, reprompt: Bool)
            // First rung is GREEDY (argmax): the same context then always yields
            // the same ghost, which is where the reference app's felt stability/precision
            // comes from — temp-1.0 first tries resampled a DIFFERENT random
            // continuation on every refresh (live: "side of the road" → "s in
            // the box on" → "side by side" while typing one sentence), and the
            // ghost-stability contract then pinned whichever junk landed first.
            // Regress: greedy keeps EN+BG fully green; only transliterated
            // Bulgarian (latinica) loses coverage (90% vs 98%) — greedy argmax
            // over ambiguous Latin-Slavic text collapses to empty — so THAT
            // context keeps the gemma-native sampled first rung. Retry rungs
            // stay sampled for recovery diversity when rung 0 gets sanitized.
            let firstRung: Rung = latinBulgarian
                ? (1.0, 64, 0.95, false)   // gemma-native (latinica needs it)
                : (0.0, nil, 1.0, false)   // greedy — deterministic per context
            // Rung 1 is the plain gemma-native SAMPLED retry (no directive):
            // when greedy argmax collapses to empty (borderline transliterated
            // text the latinica detector missed), this recovers exactly the old
            // first-rung behavior before the reprompt rungs change the prompt.
            let ladder: [Rung] = [
                firstRung,
                (1.0, 64,  0.95, false),  // gemma-native, plain retry
                (1.0, 64,  0.95, true),   // + must-continue directive
                (0.8, 64,  0.95, true),   // slightly tighter nucleus
            ]
            // Burst request (fired mid-typing): only the first rung. It must land
            // inside a typing gap to be showable at all; climbing the ladder there
            // can't finish in time and just keeps the GPU saturated while the user
            // types (felt as system-wide input lag). The pause-fire (trailing
            // debounce) still runs the full ladder.
            let attempts = burst ? Array(ladder.prefix(1)) : ladder
            var result: String?
            var rungsRun = 0
            // Per-rung reject reasons (see `lastRejectReason`) — surfaced in the
            // summary trace so a starved case names its killer guard.
            var rungRejects: [String] = []
            // Wall-clock ladder budget: the pause ladder has no natural bound
            // (nothing cancels while the user is paused — the exact case it
            // runs), so a slow climb blew past the <1s worst-case bar (bench
            // lat13: 1444ms). Rung 0 always runs; later rungs only start while
            // inside the budget. Starts AFTER the cold-load guard above so a
            // first-ever generation isn't starved by model load time.
            let ladderDeadline = Date().addingTimeInterval(0.9)
            // Guided decoding (B1, opt-in): constrain to the user's script so
            // cross-script garbage can't be generated. Latinica is exempt — it is
            // Latin-script Bulgarian and a Cyrillic constraint would be wrong; it
            // also keeps the sampled ladder for coverage. Constant per request.
            let requiredScript: ScriptClassifier.Target? =
                (Preferences.guidedScriptDecoding && !latinBulgarian)
                ? ScriptClassifier.target(for: before) : nil
            // Acceptance gate, shared by the ladder and the n-best candidate pass:
            // sanitize + the echo/screen/sister-language rejections. Returns the
            // accepted suggestion or nil (⇒ reject this raw output).
            let accept: (String) async -> String? = { raw in
                // Latinica path: the Russian word gate must see the RAW output —
                // sanitizeCompletion transliterates Cyrillic to Latin first, which
                // erases exactly the evidence the gate keys on ("хочу" → "hochu"
                // passes every downstream check as plausible latinica).
                if rejectRussianWords, latinBulgarian,
                   await MainActor.run(body: { Self.containsRussianOnlyCyrillicWord(raw, before: before) }) {
                    TraceLog.emit("complete: rejected Russian word in raw latinica output")
                    return Self.reject("russianWordRaw")
                }
                guard let suggestion = sanitizeCompletion(
                        raw, before: before, after: after,
                        transliterateCyrillic: latinBulgarian,
                        bulgarianCyrillic: language == "Bulgarian"
                            && Self.isCyrillicScript(before)),
                      !suggestion.isEmpty
                else { return nil } // sanitizeCompletion recorded lastRejectReason
                // Small quantized models latch onto few-shot example lines and
                // return them VERBATIM; reject a copy of a writing sample.
                if echoesWritingSample(suggestion, samples: writingSamples) {
                    return Self.reject("sampleEcho")
                }
                // The frequent-words hint line gets parroted the same way.
                if echoesWritingSample(
                    suggestion,
                    samples: frequentWords.isEmpty
                        ? [] : [frequentWords.joined(separator: ", ")]) {
                    return Self.reject("freqWordsEcho")
                }
                // Same latch, other context block: quoting an on-screen line.
                if echoesScreenContext(suggestion, screen: onScreenText) {
                    return Self.reject("screenEcho")
                }
                // Sister-language word gate: a Bulgarian user (no Russian layout)
                // must never be offered a Russian word.
                if rejectRussianWords,
                   await MainActor.run(body: { Self.containsRussianOnlyCyrillicWord(suggestion, before: before) }) {
                    TraceLog.emit("complete: rejected Russian-only word in \"\(suggestion.prefix(24))\"")
                    return Self.reject("russianWord")
                }
                // Glued mid-word continuation must FORM a word. The model fumbles
                // rare Cyrillic fragments by starting a fresh lowercase word flush
                // against them ("прахосму" + "работува") — the mid-word capital
                // guard only catches capitalized restarts (live report 2026-07-03).
                if await MainActor.run(body: { Self.gluedCyrillicNonWord(suggestion, before: before) }) {
                    TraceLog.emit("complete: rejected glued Cyrillic non-word \"\(suggestion.prefix(24))\"")
                    return Self.reject("gluedNonWord")
                }
                return suggestion
            }

            // reference-machinery pass (llama.cpp threshold beam, ON by default —
            // see LlamaInlineEngine.isEnabled): ONE beam call returns
            // ranked n-best candidates behind a confidence gate, so it replaces
            // both the MLX n-best pass and the ladder below. When the gate
            // yields nothing, nothing is shown — with beam alternatives behind
            // it that is a legitimate answer (the reference app behavior), not the
            // banned-EOT forced-junk failure the single greedy path had; the
            // always-suggest ladder must NOT run after it or the junk returns.
            var llamaHandled = false
            if llamaActive, !Task.isCancelled {
                do {
                    // Phase D: the partial word under the caret rides as the
                    // byte-level required prefix, not as prompt text — see
                    // splitRequiredPrefix. Candidates come back continuing the
                    // FULL `before`, so accept()/sanitize see the usual shape.
                    let split = LlamaInlineEngine.splitRequiredPrefix(promptParts.prefill ?? "")
                    let cands = try await LlamaInlineEngine.shared.complete(
                        system: system, user: promptParts.user,
                        prefill: split.prefill, requiredPrefix: split.required,
                        params: LlamaInlineEngine.tunedParams())
                    llamaHandled = true
                    var accepted: [CandidateBuffer.Candidate] = []
                    var seen = Set<String>()
                    for c in cands {
                        benchLog(system: system, prompt: prompt, raw: c.text, temp: 0)
                        if let s = await accept(c.text), seen.insert(s).inserted {
                            accepted.append(.init(text: s, avgLogprob: c.avgLogprob))
                        }
                    }
                    if !accepted.isEmpty {
                        let buffer = CandidateBuffer(anchorBefore: before, candidates: accepted)
                        // B2 instant-swap stays OPT-IN (nBestCandidates > 1): handing
                        // the beam's alternates over unconditionally armed
                        // tryCandidateSwap for every llama user — a keystroke rendered
                        // a stale alternate that the burst response then replaced ~1s
                        // later (live report: BG double ghost swap, "first suggestion
                        // looked better").
                        if let onCandidates, Preferences.nBestCandidates > 1 {
                            await MainActor.run { onCandidates(buffer) }
                        }
                        result = buffer.best
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // Engine unavailable/decode failure: fall through to MLX.
                    NSLog("prosper complete: llama pass failed: %@", String(describing: error))
                }
            }

            // N-best pause pass (B2, opt-in): generate several continuations sharing
            // the prompt prefill, keep the accepted ones ranked by avg-logprob, show
            // the best and hand the rest to the engine's `CandidateBuffer` so a
            // diverging keystroke can swap without a model round trip. Pause-only —
            // bursts must land in a typing gap and can't afford K decodes.
            let nBest = Preferences.nBestCandidates
            if !burst, nBest > 1, !llamaHandled, !Task.isCancelled { // UNUSED by default: MLX inline fallback (llama engine disabled)
                do {
                    let cands = try await MLXEngine.shared.generateInlineCandidates(
                        prompt: promptParts.user, system: system, maxTokens: maxTokens,
                        temperature: 1.0, topP: 0.95, stop: ["\n"], maxWords: maxWords,
                        topK: 64, requiredScript: requiredScript, k: nBest,
                        prefillText: promptParts.prefill)
                    var accepted: [CandidateBuffer.Candidate] = []
                    var seen = Set<String>()
                    for c in cands {
                        benchLog(system: system, prompt: prompt, raw: c.text, temp: 1.0)
                        if let s = await accept(c.text), seen.insert(s).inserted {
                            accepted.append(.init(text: s, avgLogprob: c.avgLogprob))
                        }
                    }
                    if !accepted.isEmpty {
                        let buffer = CandidateBuffer(anchorBefore: before, candidates: accepted)
                        if let onCandidates { await MainActor.run { onCandidates(buffer) } }
                        result = buffer.best
                    }
                } catch {
                    if Task.isCancelled { return }
                    NSLog("prosper complete: n-best pass failed: %@", String(describing: error))
                }
            }

            // Ladder: the single-candidate path (or the fallback when n-best found
            // nothing acceptable). `generateInlineRouted` reuses the KV cache and
            // picks the decode path internally (WS2 speculative when enabled).
            // Skipped when the llama beam ran: its empty is the confidence gate
            // speaking, and the MLX model isn't resident anyway (swap-not-add).
            if result == nil, !llamaHandled { // UNUSED by default: MLX inline fallback (llama engine disabled)
                for attempt in attempts {
                    if Task.isCancelled { return }
                    if rungsRun > 0, Date() > ladderDeadline {
                        rungRejects.append("deadline")
                        break
                    }
                    rungsRun += 1
                    let rungParts = attempt.reprompt ? nudgedPromptLazy(rejects: rungRejects) : promptParts
                    do {
                        let raw = try await MLXEngine.shared.generateInlineRouted(
                            prompt: rungParts.user,
                            system: system,
                            maxTokens: maxTokens, temperature: attempt.temperature,
                            topP: attempt.topP, stop: ["\n"], maxWords: maxWords,
                            topK: attempt.topK, requiredScript: requiredScript,
                            prefillText: rungParts.prefill
                        )
                        benchLog(system: system, prompt: rungParts.user + (rungParts.prefill ?? ""),
                                 raw: raw, temp: attempt.temperature)
                        if let suggestion = await accept(raw) {
                            result = suggestion
                            break
                        }
                        rungRejects.append(Self.lastRejectReason ?? "modelEmpty")
                    } catch {
                        if Task.isCancelled { return }
                        // Transient engine error (e.g. a guarded MLX runtime error):
                        // treat like an empty result and climb to the next rung.
                        NSLog("prosper complete: attempt failed (temp %.1f): %@",
                              attempt.temperature, String(describing: error))
                    }
                }
            }
            let rejectsNote = rungRejects.isEmpty
                ? "" : ", rejects=[\(rungRejects.joined(separator: ","))]"
            TraceLog.emit("complete: \(result == nil ? "EMPTY" : "ok(\(result!.count)ch)") after \(rungsRun) rung(s), lang=\(language ?? "auto")\(rejectsNote)")
            // A keystroke may have cancelled us while the last rung was decoding;
            // the engine result is then stale against the new text. The engine
            // callback path already guards with requestToken, but this emit is
            // the one seam a stale suggestion could still slip through.
            if Task.isCancelled { return }
            await MainActor.run { completion(result) }
        }
    }

    /// Fixed instruction phrases the writing-samples block injects. A small quantized
    /// model at high temperature occasionally CONTINUES the instruction header instead
    /// of the user's text (observed: latinica case → "Examples of how the user").
    /// Guarded so that leak never surfaces as a suggestion. Normalized (letters/numbers
    /// only) prefixes of the rendered header text.
    private static let instructionEchoMarkers: [String] = [
        "examplesofhowtheuser",   // "Examples of how the user usually writes…"
        "matchtheirvoice",
        "donotcopyorrepeat",
        "clipboardcontext",
        "theuserfrequentlywrites",
    ]

    /// True when the suggestion is essentially a copy of one of the writing-sample
    /// example lines (the few-shot voice block) OR an echo of the block's own
    /// instruction header, rather than a continuation of the user's text. Normalized
    /// substring match, gated at ≥8 letters so short natural overlaps ("blagodarq")
    /// are never rejected.
    static func echoesWritingSample(_ suggestion: String, samples: [String]) -> Bool {
        guard !samples.isEmpty else { return false }
        let norm = { (s: String) -> String in
            s.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let n = norm(suggestion)
        guard n.count >= 8 else { return false }
        // Verbatim-lift guard, not a phrase ban: the samples ARE the user's own
        // stock phrases, and the model reproducing one is often the RIGHT
        // completion (their sign-off, their thanks line). Reject only when the
        // suggestion is long or covers most of a sample line — the observed
        // failure was whole example lines returned verbatim.
        if samples.contains(where: { sample in
            let ns = norm(sample)
            return ns.contains(n) && (n.count >= 24 || n.count * 5 >= ns.count * 3)
        }) { return true }
        // Instruction-header leak: the suggestion IS (a prefix of) an injected marker.
        // A truncated echo must cover most of the marker — a lone real word that
        // happens to open one ("clipboard" vs "clipboardcontext") is not an echo.
        return instructionEchoMarkers.contains { marker in
            n.hasPrefix(marker) || (marker.hasPrefix(n) && n.count * 4 >= marker.count * 3)
        }
    }

    /// True when the suggestion is a verbatim copy of text visible on screen (the
    /// conversation-OCR block), not a continuation. Normalized substring match like
    /// `echoesWritingSample`, gated at ≥12 letters/digits so short natural overlaps
    /// (a name, "не знам") are never rejected — only whole quoted lines are.
    /// ponytail: normalization drops spaces, so a match may span an OCR line break;
    /// a ≥12-char cross-line coincidence is unlikely enough to ignore.
    static func echoesScreenContext(_ suggestion: String, screen: String?) -> Bool {
        guard let screen, !screen.isEmpty else { return false }
        let norm = { (s: String) -> String in
            s.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let n = norm(suggestion)
        guard n.count >= 12 else { return false }
        return norm(screen).contains(n)
    }

    /// Bulgarian Cyrillic → Latin (shlyokavitsa) transliteration, matching the
    /// convention the completion system prompt teaches (щ→sht, я→q, ъ→a, ж→zh,
    /// ч→ch, ш→sh, ю→yu; NO č/š/ž). Multi-char maps first. Non-Cyrillic passes
    /// through unchanged, so a mixed "на обqd" becomes "na obqd". Casing preserved
    /// for single-letter maps; multigraphs follow the leading letter's case.
    static func transliterateCyrillicToLatin(_ text: String) -> String {
        // Order matters only in that each Cyrillic scalar maps independently; there
        // are no multi-Cyrillic-letter source keys, so a straight per-character walk
        // is correct and keeps Latin/punctuation/spacing intact.
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ж": "zh",
            "з": "z", "и": "i", "й": "i", "к": "k", "л": "l", "м": "m", "н": "n",
            "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f",
            "х": "h", "ц": "c", "ч": "ch", "ш": "sh", "щ": "sht", "ъ": "a", "ь": "y",
            "ю": "yu", "я": "q",
        ]
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            let lower = Character(ch.lowercased())
            guard let latin = map[lower] else { out.append(ch); continue }
            if ch.isUppercase {
                // Uppercase source → capitalize the multigraph's first letter.
                out.append(latin.prefix(1).uppercased() + latin.dropFirst())
            } else {
                out.append(latin)
            }
        }
        return out
    }

    /// Cleans raw model output into a usable inline continuation, or nil.
    /// - strips surrounding quotes/backticks and a leading restatement of `before`
    /// - removes a leading overlap where the model re-emits the tail of `before`
    /// - rejects any echo of text already written (leading, interior, or of the
    ///   text after the caret) and cuts internal word/phrase loops
    /// - collapses runaway whitespace and trims trailing blank lines
    /// Why the last `sanitizeCompletion` / ladder-accept call rejected its input.
    /// Diagnostic only (TraceLog/bench): requests are single-flight, so the
    /// last-writer-wins race on concurrent calls is acceptable. Without this the
    /// ladder's ~15 rejection sites are indistinguishable `return nil`s and a
    /// starved bench case (bginc07) cannot be attributed to a guard.
    nonisolated(unsafe) static var lastRejectReason: String?

    /// Records the reject reason and returns nil — `return Self.reject("x")`
    /// keeps every guard a one-liner.
    private static func reject(_ reason: String) -> String? {
        lastRejectReason = reason
        return nil
    }

    static func sanitizeCompletion(
        _ raw: String, before: String, after: String = "",
        transliterateCyrillic: Bool = false,
        bulgarianCyrillic: Bool = false
    ) -> String? {
        Self.lastRejectReason = nil
        var s = raw

        // Shlyokavitsa salvage: when the user is typing transliterated Bulgarian
        // (Latin-script), this small model often produces the RIGHT Bulgarian words
        // in the WRONG script (Cyrillic, or mixed "на обqd") — the mismatchedScript
        // guard can't catch the mixed case. Transliterating Cyrillic→Latin here turns
        // that coherent-but-wrong-script output into valid shlyokavitsa instead of
        // burning a retry rung. No-op on all-Latin text.
        if transliterateCyrillic {
            s = transliterateCyrillicToLatin(s)
        }

        // Strip a leading code fence the model may have wrapped output in.
        if s.hasPrefix("```") {
            if let nl = s.firstIndex(of: "\n") { s = String(s[s.index(after: nl)...]) }
            if let fence = s.range(of: "```") { s = String(s[..<fence.lowerBound]) }
        }

        // Strip matched surrounding quotes/backticks.
        for q in ["\"", "'", "`"] {
            if s.hasPrefix(q) && s.hasSuffix(q) && s.count >= 2 {
                s = String(s.dropFirst().dropLast())
            }
        }

        // Markdown/junk markers: a chat-tuned model occasionally emits emphasis
        // syntax ("**tato") — never wanted in plain-text ghost text. Trim marker
        // runs off the edges (the words are usually fine); reject a completion
        // still carrying one mid-string as real markdown and let the retry rung
        // rewrite it.
        let junkMarkers = ["**", "__", "~~", "||", ">>", "<<"]
        var trimmedJunk = true
        while trimmedJunk {
            trimmedJunk = false
            for m in junkMarkers {
                if s.hasPrefix(m) { s = String(s.dropFirst(m.count)); trimmedJunk = true }
                if s.hasSuffix(m) { s = String(s.dropLast(m.count)); trimmedJunk = true }
            }
        }
        // Mid-string, only markdown EMPHASIS pairs are junk ("**tato"). `||`,
        // `<<`, `>>` are ordinary code operators — rejecting them killed every
        // `a || b` / `std::cout << x` completion in code fields; they stay
        // edge-trimmed above but allowed in the body.
        if ["**", "__", "~~"].contains(where: { s.contains($0) }) {
            return Self.reject("markdown")
        }

        // Prompt-scaffold guard: with near-empty context (a single word in a web
        // form) small instruct models sometimes parrot the INSTRUCTION instead of
        // continuing — the literal "Continue this text. Output only the
        // continuation:" ends up as the ghost. None of the echo guards below can
        // catch it (they compare against the user's text, not the prompt), so
        // reject any output containing a distinctive prompt/nudge phrase and let
        // the retry ladder reprompt.
        if Self.echoesPromptScaffold(s) { return Self.reject("promptScaffold") }

        // Drop a leading overlap: the longest suffix of `before` that the model
        // re-emits at the head of `s` (it echoing what the user already typed). The
        // bound covers a full-line restatement, not just the last few words. We try
        // the raw head first, then a whitespace-trimmed head, since the model often
        // prefixes the echo with a stray space ("the quick" + " quick brown").
        let beforeTail = String(before.suffix(400))
        let tailChars = Array(beforeTail)
        if let stripped = Self.dropLeadingOverlap(s, tail: tailChars) {
            s = stripped
        } else {
            let lead = s.prefix { $0 == " " || $0 == "\t" }
            if !lead.isEmpty,
               let stripped = Self.dropLeadingOverlap(String(s.dropFirst(lead.count)), tail: tailChars) {
                s = stripped
            }
        }

        // Regurgitation guard: small models often re-emit a word that's already on
        // screen instead of continuing from the cursor. Worst case is mid-word: with
        // `before` = "website d" the model returns "website", which glues onto the
        // partial word as "dwebsite". `dropLeadingOverlap` can't catch this — the
        // echo isn't a prefix/suffix overlap, it's a word lifted from earlier in the
        // buffer. Drop the whole suggestion when its first word duplicates a recently
        // typed word, so we show nothing rather than garbage.
        if Self.echoesRecentWord(s, before: before) { return Self.reject("echoRecentWord") }

        // Regurgitation guard #2: head/middle echo. Instruct models (gemma-it) told
        // to "continue this text" often RESTATE the document instead of continuing it
        // — e.g. after "…what happens after " they emit "Dear team, thank", the
        // sentence's own opening. `dropLeadingOverlap` only catches an echo of the
        // *tail* of `before`; `echoesRecentWord` only the last word. Neither catches a
        // span lifted from the *start/middle*. Detect it: if the completion's leading
        // multi-word span appears verbatim earlier in `before`, it is a restatement —
        // show nothing rather than a duplicated, wrongly-capitalised fragment.
        if Self.echoesEarlierSpan(s, before: before) { return Self.reject("echoEarlierSpan") }

        // Language guard: a continuation in a visibly different script than the
        // user's text (Bulgarian typed, English suggested) is never wanted —
        // reject so the retry ladder reprompts instead of showing it.
        if Self.mismatchedScript(s, before: before) { return Self.reject("mismatchedScript") }

        // Foreign-script garbage guard: reject a burst of letters from a script the
        // user isn't writing (e.g. Devanagari in Cyrillic text) — high-temperature
        // noise that `mismatchedScript` can't see because those blocks aren't counted.
        if Self.containsForeignScript(s, before: before) { return Self.reject("foreignScript") }

        // Mid-word capital guard: continuing an unfinished lowercase word with an
        // uppercase letter glued on ("иска" + "Мнение…") is never a continuation
        // of that word — it is the model starting a fresh sentence mid-word
        // (observed live). A new-word suggestion legitimately starts with its
        // separating space, so only the glued capital is rejected.
        // ponytail: also fires on camelCase code identifiers ("my" + "Name");
        // acceptable — prose is the product, revisit if code fields complain.
        // Scope: only when the trailing token is an UNFINISHED fragment. The model
        // often omits the leading space on a legit new word ("and"+"Docker",
        // "das"+"Auto") — `applyWordBoundary` adds it downstream; a capital after
        // a complete lexicon-known word is that case, not mid-word glue.
        if let lastBefore = before.last, lastBefore.isLowercase,
           let first = s.first, first.isUppercase {
            var word = ""
            for ch in before.reversed() { if ch.isLetter { word.append(ch) } else { break } }
            let trailing = String(word.reversed())
            if !Lexicon.shared.isKnownWord(trailing.lowercased()) {
                return Self.reject("midWordCapital")
            }
        }

        // Mixed-script word guard: a single word blending Cyrillic and Latin
        // letters ("овrição") is always high-temperature garbage — a legitimate
        // loanword is a PURE-Latin token ("купих си iPhone"). `mismatchedScript`
        // can't catch it: such words are shorter than the ≥8-letter drift
        // threshold that protects proper nouns.
        if Self.mixesScriptsWithinWord(s) { return Self.reject("mixedScriptWord") }

        // Russian-marker guard: the letters ы/э/ё do not exist in Bulgarian. When
        // the user is writing Bulgarian Cyrillic (language pin above), a suggestion
        // containing one is the model drifting into Russian ("запустить тестовый…"
        // observed live on short context) — mismatchedScript can't see it (same
        // script), so reject on the marker letters that make it unambiguous.
        if bulgarianCyrillic,
           s.unicodeScalars.contains(where: { "ыэёЫЭЁ".unicodeScalars.contains($0) }) {
            return Self.reject("russianMarker")
        }

        // Regurgitation guard #3: interior echo. The leading-span guard above only
        // inspects the completion's HEAD; a suggestion can start fresh and then
        // lift a phrase verbatim from earlier text ("…thanks for the report. I
        // will" + "review thanks for the report"). Reject when ANY multi-word
        // window of the completion appears verbatim in `before` — the user never
        // wants to be offered words they already wrote.
        if Self.echoesAnywhere(s, before: before) { return Self.reject("echoAnywhere") }

        // Answer-mode guard: the text is the user's own OUTGOING message, so a
        // trailing question is ADDRESSED to someone — the model must never
        // continue with the recipient's reply ("how are you doing?" →
        // "I'm doing fine, thanks", observed live). The system prompt says so
        // too, but the chat-tuned model's answer bias wins often enough that a
        // reply must be a hard reject (user directive: no-go, lowest rank).
        if Self.answersPrecedingQuestion(s, before: before) {
            return Self.reject("answersOwnQuestion")
        }

        // Internal loop guard: small models sometimes stutter ("the the", "in the
        // in the …"). Cut the suggestion at the first immediate word/bigram repeat
        // so at least the clean head survives instead of showing the loop.
        s = Self.cutImmediateRepeat(s)

        // Mid-line gap fill: never re-emit what already sits AFTER the caret.
        // Drop the longest tail of the suggestion that equals the head of `after`
        // (the model "completing into" existing text); if the whole suggestion was
        // such an echo this leaves it empty and the final emptiness check rejects.
        if !after.isEmpty {
            s = Self.dropTrailingOverlap(s, afterHead: String(after.prefix(400)))
            // Near-echo net: the exact-overlap trim is defeated by a one-word
            // variant ("…the deployment" vs after's "…the deploy."), leaving a
            // suggestion that only paraphrases what already sits after the
            // caret. First 3 words matching the after-head word-for-word means
            // it adds nothing at the gap — reject so the ladder retries.
            if Self.echoesAfterHead(s, afterHead: String(after.prefix(400))) {
                return Self.reject("echoAfterHead")
            }
        }

        // Clean-boundary stop (B3): the word cap ends on a word boundary but can
        // still leave a dangling clause tail — a trailing opener/comma or a lone
        // connector ("…going to the store, and", "…on the (") — that reads as
        // unfinished. Trim it back to the last clean boundary so the ghost ends on a
        // complete phrase. Conservative: never empties a completion, keeps ≥1 word.
        s = Self.trimDanglingTail(s)

        // New-sentence casing: after a sentence terminator the continuation must
        // start with a capital ("…lazy dog. " → "The fence…", never "the fence…",
        // observed live). Deterministic transform, not a reject — burning a
        // ladder rung on casing wastes 100ms+ for a one-character fix.
        s = Self.capitalizeNewSentence(s, before: before)

        // Trim trailing blank lines, keep at most a single trailing newline run.
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        while s.hasSuffix("\n\n") { s = String(s.dropLast()) }

        let trimmedEnds = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedEnds.isEmpty
            ? Self.reject("emptyAfterTrim")
            : s.hasPrefix(" ") || s.hasPrefix("\n") ? s : trimmedEnds
    }

    /// Terminator tails after which a lowercase continuation is legitimate (the
    /// sentence has not actually ended). ponytail: tiny fixed list, extend if
    /// live traces surface more.
    private static let nonTerminalTails: [String] = [
        "...", "…", "e.g.", "i.e.", "vs.", "т.е.", "напр.",
    ]

    /// Uppercase the first letter of a completion that starts a NEW sentence
    /// (the text before the caret ends with . ! or ?). The model sometimes
    /// continues lowercase after a full stop; fix it deterministically instead
    /// of rejecting. Leaves the completion alone when it does not begin at a
    /// plain sentence start (leading digits/quotes) or when the terminator is
    /// an ellipsis/abbreviation.
    static func capitalizeNewSentence(_ s: String, before: String) -> String {
        guard let last = before.last(where: { !$0.isWhitespace }),
              ".!?".contains(last) else { return s }
        // No whitespace after the terminator and none opening the completion:
        // glued continuation ("example." + "com"), not a new sentence.
        if before.last?.isWhitespace != true && s.first?.isWhitespace != true { return s }
        let beforeTail = String(before.suffix(16))
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if nonTerminalTails.contains(where: { beforeTail.hasSuffix($0) }) { return s }
        guard let idx = s.firstIndex(where: { $0.isLetter }),
              s[s.startIndex..<idx].allSatisfy({ $0.isWhitespace }),
              s[idx].isLowercase else { return s }
        return s.replacingCharacters(in: idx...idx, with: s[idx].uppercased())
    }

    /// Words that OPEN a reply to a question ("Yes, …", "Добре, …"). First-word
    /// match after a trailing "?" is treated as answer-mode.
    private static let answerOpeners: Set<String> = [
        "yes", "no", "sure", "fine", "да", "не", "добре",
    ]

    /// Function words excluded from the content-overlap test below.
    private static let questionStopwords: Set<String> = [
        "how", "are", "you", "your", "what", "when", "where", "why", "who",
        "is", "was", "do", "does", "did", "can", "could", "will", "would",
        "the", "a", "an", "to", "of", "in", "on", "for", "and", "or", "it",
        "как", "какво", "кога", "къде", "защо", "кой", "ли", "си", "сте", "е",
        "да", "не", "на", "в", "за", "и", "или", "ти", "те", "ви", "аз",
    ]

    /// True when the completion reads as the RECIPIENT's answer to a question
    /// the user just asked ("how are you doing?" → "I'm doing fine"). Two
    /// signals, both requiring `before` to end with "?": a classic answer
    /// opener as the first word, or a first-person start that echoes a content
    /// word of the question ("doing"). A first-person continuation that shares
    /// nothing with the question ("I hope this message finds you") passes.
    /// ponytail: word-match heuristic, no stemming/POS — extend from live
    /// traces if answer-mode slips through in other shapes.
    static func answersPrecedingQuestion(_ s: String, before: String) -> Bool {
        guard before.last(where: { !$0.isWhitespace }) == "?" else { return false }
        let words = s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" })
        guard let first = words.first else { return false }
        if answerOpeners.contains(String(first)) { return true }
        let firstPerson = ["i", "i'm", "im", "съм"].contains(String(first))
        guard firstPerson else { return false }
        // Question sentence = text after the previous terminator, sans the "?".
        let tail = String(before.suffix(200))
        // Last non-blank segment: the trailing "? " leaves a whitespace-only
        // segment after the terminator, which is not the question.
        let question = tail.split(whereSeparator: { ".!?\n".contains($0) })
            .last(where: { $0.contains(where: { $0.isLetter }) }) ?? ""
        let qContent = Set(
            question.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" })
                .map(String.init)
                .filter { $0.count >= 3 && !questionStopwords.contains($0) })
        guard !qContent.isEmpty else { return false }
        return words.prefix(8).contains { qContent.contains(String($0)) }
    }

    /// Common clause connectors (EN + BG/Cyrillic) that read as unfinished when a
    /// completion ends on one. Lowercased for case-insensitive match.
    private static let danglingConnectors: Set<String> = [
        "and", "or", "but", "so", "the", "a", "an", "to", "of", "in", "on", "for",
        "with", "at", "by", "as", "that", "if", "when", "while", "which",
        "и", "а", "но", "да", "на", "в", "във", "с", "със", "за", "от", "че", "ще", "или",
    ]

    /// Trailing punctuation that leaves a clause visibly open: an unclosed opener or
    /// a trailing dash. Commas/semicolons/colons are deliberately NOT here — they are
    /// valid clause boundaries a gap-fill completion legitimately ends on when it
    /// merges into the text after the caret.
    private static let danglingTrailingPunct: Set<Character> = [
        "(", "[", "{", "\"", "'", "“", "‘", "«", "—",
    ]

    /// Clean-boundary trim (B3): removes a trailing dangling opener/separator and a
    /// single trailing connector word so a word-capped completion ends on a complete
    /// phrase instead of mid-clause. Preserves the leading whitespace run (the
    /// new-word separator the downstream contract depends on) and never empties the
    /// completion — a bare connector is only dropped when ≥1 content word remains.
    static func trimDanglingTail(_ s: String) -> String {
        // Preserve the exact leading whitespace run.
        let leading = String(s.prefix { $0 == " " || $0 == "\t" || $0 == "\n" })
        var body = String(s.dropFirst(leading.count))
        func rstripWhitespace() { while let l = body.last, l.isWhitespace { body.removeLast() } }
        rstripWhitespace()
        guard !body.isEmpty else { return s }

        // Strip trailing openers/separators (possibly several: "… (", "…, —").
        while let last = body.last, danglingTrailingPunct.contains(last) {
            // An apostrophe/straight quote directly after a letter is a plural
            // possessive ("the players'") or a closer, not a dangling opener.
            if last == "'" || last == "\"",
               body.count >= 2,
               body[body.index(body.endIndex, offsetBy: -2)].isLetter {
                break
            }
            body.removeLast()
            rstripWhitespace()
            if body.isEmpty { return s }
        }

        // Drop a single trailing connector word when at least one other word remains.
        let words = body.split(whereSeparator: { $0.isWhitespace })
        if words.count >= 2, let last = words.last,
           danglingConnectors.contains(last.lowercased()) {
            body = String(body.dropLast(last.count))
            rstripWhitespace()
        }
        guard !body.isEmpty else { return s }
        return leading + body
    }

    /// Returns `s` with its longest leading run removed that equals a suffix of
    /// `tail` (the user's preceding text, as a char array), or nil if there is no
    /// overlap. Scans longest-first so the maximal echo is stripped.
    static func dropLeadingOverlap(_ s: String, tail: [Character]) -> String? {
        let sChars = Array(s)
        var overlap = min(tail.count, sChars.count)
        while overlap > 0 {
            if Array(tail.suffix(overlap)) == Array(sChars.prefix(overlap)) {
                return String(sChars.dropFirst(overlap))
            }
            overlap -= 1
        }
        return nil
    }

    /// True when the completion's first word duplicates a word the user just typed
    /// — the small-model "regurgitation" failure (e.g. continuing "website d" with
    /// "website"). Two cases are treated as echoes:
    ///   * mid-word: `before` ends without a separator, so the completion glues onto
    ///     the partial word; any first-word match against the last few typed words
    ///     is almost certainly an echo.
    ///   * otherwise: only an exact repeat of the immediately preceding word.
    /// First words shorter than 3 characters (a, to, the, …) are ignored, since
    /// short-word repeats are frequently legitimate.
    /// Render-time echo re-check against the LIVE text. sanitizeCompletion's
    /// guards compare against the REQUEST-time `before`; when the AX read lagged
    /// the keyboard, the words the user typed last are missing from it, so a
    /// suggestion echoing exactly those words passes every request-time guard and
    /// renders the user's own words back as a ghost. Called by the engine with
    /// the fresh render-time text just before showing.
    static func echoesLiveContext(_ s: String, liveBefore: String) -> Bool {
        // Whole-suggestion tail echo: everything the model produced is already
        // the tail of what's on screen.
        if let stripped = dropLeadingOverlap(s, tail: Array(liveBefore.suffix(400))),
           stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return echoesEarlierSpan(s, before: liveBefore) || echoesAnywhere(s, before: liveBefore)
    }

    static func echoesRecentWord(_ s: String, before: String) -> Bool {
        let head = s.drop { $0 == " " || $0 == "\t" }
        let firstWord = String(head.prefix { $0.isLetter || $0.isNumber }).lowercased()
        guard firstWord.count >= 3 else { return false }
        let recentWords = before.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
        let midWord = before.last.map { $0.isLetter || $0.isNumber } ?? false
        if midWord, Set(recentWords.suffix(8)).contains(firstWord) { return true }
        return firstWord == recentWords.last
    }

    /// True when the completion's leading multi-word span appears verbatim somewhere
    /// in `before` — the instruct-model "restatement" failure, where the model echoes
    /// the document's own opening/middle instead of continuing it (e.g. after
    /// "…what happens after " it emits "Dear team, thank", the sentence's start).
    /// `dropLeadingOverlap`/`echoesRecentWord` only guard the tail/last word; this
    /// catches an interior span lifted from anywhere earlier.
    ///
    /// Normalises both sides (lowercase, collapse whitespace) and tests progressively
    /// shorter leading spans of the completion (5→2 words). A match counts only when
    /// the span is ≥12 chars AND ≥2 words, so legitimate short connectors
    /// ("of the", "and so") are not rejected. Returns true → caller shows nothing.
    static func echoesEarlierSpan(_ s: String, before: String) -> Bool {
        // Punctuation-insensitive: the model's echo often differs from the typed
        // text only by a comma or period ("Здравей, как си" vs "Здравей как си"),
        // which defeated the previous exact-substring compare.
        func norm(_ t: String) -> String {
            t.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
                .map { $0.filter { $0.isLetter || $0.isNumber } }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        let nBefore = norm(before)
        guard !nBefore.isEmpty else { return false }
        let compWords = norm(s).split(separator: " ").map(String.init)
        guard compWords.count >= 2 else { return false }
        var k = min(5, compWords.count)
        while k >= 2 {
            let span = compWords.prefix(k).joined(separator: " ")
            if span.count >= 12, nBefore.contains(span) { return true }
            k -= 1
        }
        return false
    }

    /// True when ANY 3-word window of the completion (≥12 chars, so legitimate
    /// short connectors like "of the and" survive) appears verbatim in `before`.
    /// Generalizes `echoesEarlierSpan` from the completion's head to its whole
    /// body: a suggestion that starts fresh but then lifts a phrase the user
    /// already wrote is still a regurgitation and must be rejected.
    /// Distinctive phrases from `buildCompletionPrompt`, the retry-ladder nudge,
    /// and the system prompt. A completion containing any of these is the model
    /// regurgitating its instructions, never user text — reject outright.
    private static let promptScaffoldPhrases: [String] = [
        "continue this text",
        "output only the continuation",
        "unfinished text begins your reply",
        "continue it seamlessly",
        "next few words the user would type",
        "output only the text",
        "fill the gap at the cursor",
        "before cursor",
        "after cursor",
        "you must output a continuation",
        "do not repeat words already",
        "write in the same language",
        "suggested words (likely",
        "suggested completions of that word",
        "clipboard context (may be relevant",
        "on-screen text near the cursor",
        "the user frequently writes these words",
        "the conversation visible on screen",
        "output nothing",
        "inline autocomplete",
    ]

    /// True when the model parroted prompt scaffolding instead of continuing the
    /// user's text (happens with near-empty context). Case-insensitive contains.
    static func echoesPromptScaffold(_ s: String) -> Bool {
        let lower = s.lowercased()
        return Self.promptScaffoldPhrases.contains { lower.contains($0) }
    }

    static func echoesAnywhere(_ s: String, before: String) -> Bool {
        // Punctuation-insensitive (same rationale as echoesEarlierSpan).
        func norm(_ t: String) -> [String] {
            t.lowercased()
                .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
                .map { String($0.filter { $0.isLetter || $0.isNumber }) }
                .filter { !$0.isEmpty }
        }
        // Scan only the recent tail: echo regurgitation lifts from the context
        // the model just saw, while a legitimate continuation in a LONG document
        // may reuse a 3-word phrase written pages earlier — scanning the whole
        // field would suppress those as false positives.
        let beforeNorm = norm(String(before.suffix(600))).joined(separator: " ")
        guard !beforeNorm.isEmpty else { return false }
        let words = norm(s)
        guard words.count >= 3 else { return false }
        for i in 0...(words.count - 3) {
            let window = words[i ..< i + 3].joined(separator: " ")
            if window.count >= 12, beforeNorm.contains(window) { return true }
        }
        return false
    }

    /// Cuts the suggestion at the first immediate repetition — a word directly
    /// followed by itself ("the the") or a bigram directly followed by itself
    /// ("in the in the") — keeping the clean head. Case-insensitive; single-char
    /// repeats ("a a") are left alone (can be legitimate, and are harmless).
    /// Preserves the suggestion's leading whitespace (it carries word-boundary
    /// meaning for insertion).
    /// Deliberate doublings that must survive the stutter cut ("very very good",
    /// "ha ha", BG "много много"). Genuine decode loops ("je je.") stay cut.
    private static let legitReduplications: Set<String> = [
        "very", "so", "no", "really", "ha", "haha",
        "много", "така", "ха", "не", "да",
    ]

    static func cutImmediateRepeat(_ s: String) -> String {
        let lead = String(s.prefix { $0 == " " || $0 == "\t" })
        let words = s.dropFirst(lead.count)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        guard words.count >= 2 else { return s }
        // Compare punctuation-stripped, lowercased forms so a trailing mark doesn't
        // hide a stutter ("je je." → tokens "je","je." must still register as a repeat).
        func key(_ w: String) -> String { w.lowercased().filter { $0.isLetter || $0.isNumber } }
        let k = words.map(key)
        var cut = words.count
        for i in 0 ..< words.count - 1 {
            let a = k[i]
            if a.count >= 2, a == k[i + 1], !Self.legitReduplications.contains(a) { cut = i + 1; break }
            if i + 3 < words.count,
               a == k[i + 2],
               k[i + 1] == k[i + 3],
               (a + k[i + 1]).count >= 4 {
                cut = i + 2
                break
            }
        }
        guard cut < words.count else { return s }
        return lead + words.prefix(cut).joined(separator: " ")
    }

    /// English display name of the dominant language of `text` ("Bulgarian",
    /// "German", …), or nil when detection is not confident / text is too short.
    /// Used to pin the completion language explicitly in the system prompt — a
    /// small model told merely to "match the language" still drifts to English;
    /// naming the language holds it. On-device (NaturalLanguage), microseconds.
    ///
    /// The confidence bar is HIGH on purpose: transliterated text (Bulgarian
    /// typed in Latin letters, "iskam da prodyljim…") confuses the recognizer
    /// into low-confidence guesses of other Latin-script languages; pinning a
    /// wrong language would be worse than no pin. Below the bar we return nil
    /// and the prompt falls back to the generic "match the text's language,
    /// never switch" rule, which imitates whatever the text looks like —
    /// including latinica.
    static func dominantLanguageName(of text: String) -> String? {
        let sample = String(text.suffix(300))
        guard sample.count >= 4 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let lang = recognizer.dominantLanguage,
              let confidence = recognizer.languageHypotheses(withMaximum: 1)[lang],
              confidence >= 0.8 else { return nil }
        return Locale(identifier: "en").localizedString(forLanguageCode: lang.rawValue)
    }

    /// English-localized names of the Latin-script Slavic languages the recognizer
    /// tends to pick for Bulgarian written in Latin letters. Used only to redirect
    /// such text back to transliterated Bulgarian.
    private static let slavicLatinLanguageNames: Set<String> = [
        "Croatian", "Serbian", "Bosnian", "Slovenian", "Czech", "Slovak", "Polish",
    ]
    static func isSlavicLatinLanguage(_ name: String?) -> Bool {
        guard let name else { return false }
        return slavicLatinLanguageNames.contains(name)
    }

    /// True when the text looks like Bulgarian written in Latin letters
    /// ("shlyokavitsa"). Two independent signals, either sufficient:
    ///   1. The recognizer's TOP hypothesis over Latin-script text is a Slavic-Latin
    ///      language (Croatian/Czech/Slovak…). We deliberately do NOT require the 0.8
    ///      confidence `dominantLanguageName` uses — shlyokavitsa lands there but
    ///      diffusely (Slovak 0.48, Czech 0.39…), and that low confidence is itself
    ///      the tell that it isn't real English (English dominates strongly).
    ///   2. Orthographic markers real English essentially never has: a `q` not
    ///      followed by `u` (Bulgarian я/ъ → "q": "vashiq", "prosledq") or the "sht"
    ///      digraph (щ → "sht": "shte", "oshte"). Catches cases the recognizer misreads
    ///      as English/Danish outright (e.g. "tragnah, shte sam…").
    static func looksLikeTransliteratedBulgarian(_ text: String) -> Bool {
        guard isLatinScript(text) else { return false }
        let sample = String(text.suffix(300)).lowercased()
        guard sample.count >= 6 else { return false }
        // Marker signal (cheap, checked first).
        if sample.contains("sht") { return true }
        // Bare `q` (я/ъ) counts only inside an ALL-LOWERCASE word: lowercasing
        // the sample first made acronyms and proper nouns ("SQL", "FAQ", "QA",
        // "Iraq", "Qatar") read as markers and steered English tech prose into
        // the latinica path. Genuine shlyokavitsa is lowercase chat prose.
        for word in text.suffix(300).split(whereSeparator: { !$0.isLetter }) {
            guard word.allSatisfy({ $0.isLowercase }) else { continue }
            let chars = Array(word)
            for (i, ch) in chars.enumerated() where ch == "q" {
                let next = i + 1 < chars.count ? chars[i + 1] : " "
                if next != "u" { return true }
            }
        }
        // Recognizer signal: top hypothesis is Slavic-Latin (no 0.8 floor).
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let top = recognizer.languageHypotheses(withMaximum: 1).first, top.value >= 0.30
        else { return false }
        let name = Locale(identifier: "en").localizedString(forLanguageCode: top.key.rawValue)
        return isSlavicLatinLanguage(name)
    }

    /// True when the recent text is dominantly Cyrillic-script. Threshold is ONE
    /// letter (not isLatinScript's 3): the Bulgarian pin below must hold from the
    /// very first keystroke — that is exactly when the recognizer is blind and the
    /// model free-falls into Russian (the dominant Cyrillic language in training).
    static func isCyrillicScript(_ text: String) -> Bool {
        var cyr = 0, other = 0
        for scalar in text.suffix(300).unicodeScalars where scalar.properties.isAlphabetic {
            if (0x0400...0x052F).contains(scalar.value) { cyr += 1 } else { other += 1 }
        }
        let total = cyr + other
        return total >= 1 && Double(cyr) / Double(total) >= 0.7
    }

    /// Detected-language names the recognizer confuses Bulgarian Cyrillic with.
    private static let cyrillicConfusables: Set<String> = [
        "Russian", "Macedonian", "Ukrainian", "Serbian", "Belarusian",
    ]

    /// True when Cyrillic text should be pinned to Bulgarian despite the detector:
    /// the user's OS languages include Bulgarian (and NOT Russian), the text is
    /// Cyrillic, and detection is absent or a known Cyrillic confusable. On 1–3
    /// keystrokes of context the recognizer returns nil (or "Russian" for words
    /// both languages share, "как ти") and the unpinned model completes in Russian
    /// ("запустить тестовый сценарий") — observed live. The pin is soft ("trust
    /// the text itself over this guess"), so a genuinely-Russian paste still wins.
    /// Word-level sister-language gate. The alphabet filter above ("ыэё") only
    /// catches Russian-exclusive LETTERS; most Russian words are spelled entirely
    /// with letters Bulgarian shares ("пятница", "сегодня", "который") and sailed
    /// through a Bulgarian-pinned prompt (live bench: gap02 bg → "пятница.").
    /// A Cyrillic word is rejected only when the Bulgarian dictionary flags it
    /// AND the Russian dictionary accepts it — a confidently-Russian word. Words
    /// both dictionaries flag (names, slang, bg-dict gaps like "петък") survive,
    /// so the gate can't starve completions over dictionary coverage.
    /// NSSpellChecker wants the main thread — call via MainActor (the ladder does).
    /// ponytail: bg-vs-ru hardcoded — the one real confusable pair; generalize to
    /// a per-language matrix if another Cyrillic layout ever ships.
    /// Per-word verdict memo for `containsRussianOnlyCyrillicWord`. The gate runs
    /// per ladder rung (and per candidate with n-best on) on the completion path,
    /// and each miss costs up to two synchronous main-thread spell checks — the
    /// same words recur constantly while typing, so cache verdicts. Capped; a
    /// full cache just resets (session-scoped scratch, not a durable store).
    @MainActor private static var russianWordVerdicts: [String: Bool] = [:]

    /// One-shot disarm warning: the gate FAILS OPEN when the spell server is
    /// unreachable (headless runs, XPC failure) or the bg/ru dictionaries are
    /// missing — Russian words then ship silently ("завтра." observed in bench).
    /// Shout once so a disarmed gate is visible in logs instead of masquerading
    /// as a model-quality problem.
    @MainActor private static var warnedRussianGateDisarmed = false

    @MainActor
    static func containsRussianOnlyCyrillicWord(_ s: String, before: String = "") -> Bool {
        let checker = NSSpellChecker.shared
        let langs = checker.availableLanguages
        guard langs.contains("bg"), langs.contains("ru") else {
            if !warnedRussianGateDisarmed {
                warnedRussianGateDisarmed = true
                NSLog("prosper: ru-word gate DISARMED — spellchecker languages missing bg/ru (%d available)", langs.count)
            }
            return false
        }
        func isWord(_ w: String, _ lang: String) -> Bool {
            checker.checkSpelling(of: w, startingAt: 0, language: lang, wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
        // Mid-word continuation: when the completion glues onto an unfinished word
        // ("прахосму" + "качка"), the leading token is a FRAGMENT — spellcheck the
        // joined word, not the fragment ("качка" alone is Russian-only, joined
        // "прахосмукачка" is valid Bulgarian).
        let beforeFragment = (s.first?.isLetter == true)
            ? String(before.reversed().prefix(while: { $0.isLetter }).reversed()) : ""
        var isFirst = true
        for word in s.split(whereSeparator: { !$0.isLetter }) {
            let joined = (isFirst && word.startIndex == s.startIndex && !beforeFragment.isEmpty)
                ? Substring(beforeFragment + word) : word
            isFirst = false
            let word = joined
            guard word.count >= 3 else { continue }
            let scalars = word.unicodeScalars
            guard scalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) else { continue }
            // Lowercase before memo/check: "Завтра" and "завтра" are the same
            // verdict, and sentence-start capitals were missing the cache.
            let w = String(word).lowercased()
            if let cached = russianWordVerdicts[w] {
                if cached { return true }
                continue
            }
            let verdict = !isWord(w, "bg") && isWord(w, "ru")
            if russianWordVerdicts.count >= 4096 { russianWordVerdicts.removeAll(keepingCapacity: true) }
            russianWordVerdicts[w] = verdict
            if verdict { return true }
        }
        return false
    }

    /// True when the completion glues onto an unfinished Cyrillic word and the
    /// joined token is not a Bulgarian word ("прахосму" + "работува" =
    /// "прахосмуработува"). A correct mid-word finish ("качка" →
    /// "прахосмукачка") passes. Fails open without the bg dictionary, matching
    /// `containsRussianOnlyCyrillicWord`.
    @MainActor
    static func gluedCyrillicNonWord(_ s: String, before: String) -> Bool {
        guard s.first?.isLetter == true else { return false }
        let fragment = String(before.reversed().prefix(while: { $0.isLetter }).reversed())
        guard !fragment.isEmpty,
              fragment.unicodeScalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) })
        else { return false }
        let leading = String(s.prefix(while: { $0.isLetter }))
        let joined = (fragment + leading).lowercased()
        guard joined.count >= 5,
              joined.unicodeScalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) })
        else { return false }
        let checker = NSSpellChecker.shared
        guard checker.availableLanguages.contains("bg") else { return false }
        return checker.checkSpelling(
            of: joined, startingAt: 0, language: "bg", wrap: false,
            inSpellDocumentWithTag: 0, wordCount: nil
        ).location != NSNotFound
    }

    static func shouldPinBulgarianCyrillic(before: String, detected: String?) -> Bool {
        guard isCyrillicScript(before) else { return false }
        let langs = osLanguagesList()
        guard langs.contains("Bulgarian"), !langs.contains("Russian") else { return false }
        guard let detected else { return true }
        return cyrillicConfusables.contains(detected)
    }

    /// True when the recent text is dominantly Latin-script (≥3 letters, ≥70%).
    static func isLatinScript(_ text: String) -> Bool {
        var lat = 0, other = 0
        for scalar in text.suffix(300).unicodeScalars where scalar.properties.isAlphabetic {
            if (0x0041...0x024F).contains(scalar.value) || (0x1E00...0x1EFF).contains(scalar.value) {
                lat += 1
            } else { other += 1 }
        }
        let total = lat + other
        return total >= 3 && Double(lat) / Double(total) >= 0.7
    }

    /// True when the completion's script visibly disagrees with the script the
    /// user is writing in — e.g. Cyrillic (Bulgarian) text continued in Latin
    /// (English). Compares the dominant Unicode script of the letters on each
    /// side; both sides need ≥3 letters and ≥70% dominance before a mismatch is
    /// declared, so mixed text (a Bulgarian sentence quoting an English product
    /// name) and symbol-only completions are never rejected.
    static func mismatchedScript(_ s: String, before: String) -> Bool {
        func dominantScript(_ text: String) -> (script: String, share: Double, letters: Int)? {
            var counts: [String: Int] = [:]
            var total = 0
            for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
                let script: String
                switch scalar.value {
                case 0x0041...0x024F, 0x1E00...0x1EFF: script = "latin"
                case 0x0400...0x052F: script = "cyrillic"
                case 0x0370...0x03FF: script = "greek"
                case 0x0590...0x05FF: script = "hebrew"
                case 0x0600...0x06FF, 0x0750...0x077F: script = "arabic"
                case 0x4E00...0x9FFF, 0x3040...0x30FF: script = "cjk"
                case 0xAC00...0xD7AF: script = "hangul"
                default: continue
                }
                counts[script, default: 0] += 1
                total += 1
            }
            guard total >= 3, let top = counts.max(by: { $0.value < $1.value }) else { return nil }
            return (top.key, Double(top.value) / Double(total), total)
        }
        guard let beforeScript = dominantScript(String(before.suffix(300))),
              let sugScript = dominantScript(s),
              beforeScript.share >= 0.7, sugScript.share >= 0.7,
              // A short foreign token can be a legitimate proper noun ("купих си
              // iPhone"); only a substantial run in the wrong script is a
              // language drift worth rejecting.
              sugScript.letters >= 8 else { return false }
        return beforeScript.script != sugScript.script
    }

    /// True when any single letter-run mixes two scripts (≥2 letters of each) —
    /// always model garbage ("овrição", "могամ"), never a loanword: loanwords are
    /// pure-Latin tokens, and hyphenated compounds ("IT-специалист") split into
    /// separate pure runs at the hyphen. Bucket-based so it also catches mixes
    /// `containsForeignScript` misses when the foreign run is under its ≥3-letter
    /// threshold (observed live: "могամ" — 2 Armenian letters inside a BG word).
    static func mixesScriptsWithinWord(_ s: String) -> Bool {
        var counts: [String: Int] = [:]
        for scalar in s.unicodeScalars {
            guard let bucket = scriptBucket(scalar) else {
                counts.removeAll(keepingCapacity: true)
                continue
            }
            counts[bucket, default: 0] += 1
            if counts.count >= 2, counts.values.filter({ $0 >= 2 }).count >= 2 {
                return true
            }
        }
        return false
    }

    /// Classify a scalar into a coarse script bucket, or nil if it is not a letter.
    /// Unlisted alphabetic blocks (Devanagari, Thai, …) fall into "other" — a small
    /// quantized model at high temperature occasionally emits a burst of these as
    /// pure garbage (observed: Cyrillic prompt → "заर्डर."), and they must never ship.
    private static func scriptBucket(_ scalar: Unicode.Scalar) -> String? {
        guard scalar.properties.isAlphabetic else { return nil }
        switch scalar.value {
        case 0x0041...0x024F, 0x1E00...0x1EFF: return "latin"
        case 0x0400...0x052F: return "cyrillic"
        case 0x0370...0x03FF: return "greek"
        case 0x0590...0x05FF: return "hebrew"
        case 0x0600...0x06FF, 0x0750...0x077F: return "arabic"
        case 0x4E00...0x9FFF, 0x3040...0x30FF: return "cjk"
        case 0xAC00...0xD7AF: return "hangul"
        default: return "other"
        }
    }

    /// True when the suggestion contains a run of letters from a script FOREIGN to the
    /// user's text — a script neither present in `before` nor Latin (Latin is always
    /// allowed: loanwords, latinica, code, URLs). Catches the high-temperature garbage
    /// bursts that `mismatchedScript` misses, since those tokens live in Unicode blocks
    /// it doesn't count at all. Threshold ≥3 foreign letters so a lone stray accent or
    /// emoji-adjacent mark never trips it.
    static func containsForeignScript(_ s: String, before: String) -> Bool {
        var allowed: Set<String> = ["latin"]
        for scalar in before.suffix(300).unicodeScalars {
            if let b = scriptBucket(scalar) { allowed.insert(b) }
        }
        var foreign = 0
        for scalar in s.unicodeScalars {
            if let b = scriptBucket(scalar), !allowed.contains(b) {
                foreign += 1
                if foreign >= 3 { return true }
            }
        }
        return false
    }

    /// Returns `s` with its longest trailing run removed that equals a prefix of
    /// `afterHead` (the text already sitting after the caret) — the gap-fill
    /// failure where the model re-types the upcoming text instead of stopping at
    /// it. Scans longest-first so the maximal echo is stripped; returns `s`
    /// unchanged when there is no overlap.
    static func dropTrailingOverlap(_ s: String, afterHead: String) -> String {
        let sChars = Array(s)
        // Match against the head as-is AND with its leading whitespace dropped:
        // `after` usually starts with the separator (" was caused…"), so a
        // suggestion echoing it verbatim ("was caused…") never aligns with the
        // raw head — the regress fill-gap case shipped the whole after-text as
        // the "completion" because of exactly this one-space offset.
        let heads = [Array(afterHead), Array(afterHead.drop(while: { $0.isWhitespace }))]
        for headChars in heads {
            var overlap = min(headChars.count, sChars.count)
            while overlap > 0 {
                if Array(sChars.suffix(overlap)) == Array(headChars.prefix(overlap)) {
                    // Only cut at a word boundary: the whole suggestion, or the cut
                    // point touches whitespace. A bare shared letter ("dog" vs after
                    // "great") must NOT shave characters off the final word.
                    let boundaryOK = overlap == sChars.count
                        || sChars[sChars.count - overlap - 1].isWhitespace
                        || sChars[sChars.count - overlap].isWhitespace
                    if boundaryOK { return String(sChars.dropLast(overlap)) }
                }
                overlap -= 1
            }
        }
        return s
    }

    /// True when the suggestion's first 3+ words duplicate the after-head's first
    /// words (word-normalized, case/punctuation-insensitive) — a near-echo of the
    /// text after the caret that the exact-overlap trim can't catch.
    static func echoesAfterHead(_ s: String, afterHead: String) -> Bool {
        func words(_ t: String) -> [String] {
            t.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
        }
        let sw = words(s), aw = words(afterHead)
        let n = min(3, sw.count)
        guard n >= 3, aw.count >= n else { return false }
        return Array(sw.prefix(n)) == Array(aw.prefix(n))
    }

    // MARK: generate

    /// Generic single-shot generation. Returns trimmed output, or nil on error.
    static func generate(
        prompt: String,
        system: String?,
        maxTokens: Int = 256,
        temperature: Float = 0.2,
        completion: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        Task {
            do {
                // Lazy-load: the model is resident only while inline autocomplete is
                // on, so a host.llm call may arrive cold. `load` is idempotent.
                try await MLXEngine.shared.load { _, _ in }
                let raw = try await MLXEngine.shared.generate(
                    prompt: prompt,
                    system: system,
                    maxTokens: maxTokens,
                    temperature: temperature
                )
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    ModelIdleUnloader.shared.noteUsage()
                    completion(trimmed.isEmpty ? nil : trimmed)
                }
            } catch {
                await MainActor.run {
                    ModelIdleUnloader.shared.noteUsage()
                    completion(nil)
                }
            }
        }
    }

    // MARK: - Prompt construction

    /// Inline-completion system prompt, optionally augmented with the user's
    /// custom instructions (tone/language/style) from Preferences.
    /// The user's habitual languages, from OS preferences (e.g. "English, Bulgarian").
    /// The reference app injects exactly this (`osLanguagesString`) so the model reads
    /// Latin-script Slavic text as the user's actual language (Bulgarian
    /// transliteration) instead of guessing Croatian/Russian — no per-text detection.
    static func osLanguagesList() -> String {
        var seen = Set<String>(), names: [String] = []
        // Preferred UI languages UNION enabled keyboard input sources: the user
        // treats their keyboard layouts as "my languages" (directive: adding a
        // Russian layout tomorrow should make Russian completions expected),
        // and either list alone can miss one (a bg keyboard with an en-only UI).
        let ids = Array(Locale.preferredLanguages.prefix(4)) + enabledInputSourceLanguageCodes()
        for id in ids {
            let code = Locale(identifier: id).language.languageCode?.identifier ?? id
            guard let name = Locale(identifier: "en").localizedString(forLanguageCode: code),
                  seen.insert(name).inserted else { continue }
            names.append(name)
        }
        return names.joined(separator: ", ")
    }

    // Cached: `complete` runs per keystroke burst; the TIS list changes rarely.
    nonisolated(unsafe) private static var inputSourceLangsCache: (codes: [String], at: Date)?
    private static let inputSourceLangsLock = NSLock()

    /// Language codes of the ENABLED keyboard input sources (e.g. ["en", "bg"]).
    /// Layout-only sources with no language (e.g. "Unicode Hex Input") drop out.
    static func enabledInputSourceLanguageCodes() -> [String] {
        inputSourceLangsLock.lock()
        defer { inputSourceLangsLock.unlock() }
        if let c = inputSourceLangsCache, Date().timeIntervalSince(c.at) < 30 { return c.codes }
        var codes: [String] = []
        if let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] {
            for src in list {
                guard let catPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceCategory),
                      (Unmanaged<CFString>.fromOpaque(catPtr).takeUnretainedValue() as String)
                        == (kTISCategoryKeyboardInputSource as String),
                      let langsPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages),
                      let langs = Unmanaged<CFArray>.fromOpaque(langsPtr).takeUnretainedValue() as? [String],
                      let first = langs.first, !first.isEmpty
                else { continue }
                codes.append(first)
            }
        }
        inputSourceLangsCache = (codes, Date())
        return codes
    }

    static func completionSystemPrompt(
        custom: String, length: CompletionLength = .medium, language: String? = nil,
        transliteratedBulgarian: Bool = false, userLanguages: String? = nil
    ) -> String {
        // Language pinning. The generic "match the user's language" rule is not
        // enough for a small model — with English few-shot examples it drifts to
        // English on non-English text. Naming the detected language as a hard
        // rule (and disclaiming the examples) holds it.
        // Mirror the text's EXACT language, script and spelling style — do not
        // translate, romanize, or de-romanize it. A hard "must be in <detected>"
        // pin backfires when detection mislabels the input (e.g. Bulgarian typed in
        // Latin letters / "shlyokavitsa" is read as English or Croatian, and the
        // model then switches to that language). Naming the detected language as a
        // soft hint still helps the confident cases without forcing a wrong one.
        let languageRule: String
        if transliteratedBulgarian {
            languageRule = """
            The text is Bulgarian written in Latin letters (transliteration / \
            "shlyokavitsa") — it is NOT Croatian, Serbian, Russian, Czech, or \
            English. Continue in that SAME transliterated Bulgarian: keep Latin \
            letters and spell Bulgarian words phonetically (щ→sht, я/ъ→q, ж→zh, \
            ч→ch, ш→sh). Write Bulgarian words like "blagodarq", "shte", \
            "kakvo", "molq" — NEVER their Croatian/Russian equivalents \
            ("hvala", "ćemo", "dlya", "da li") and never diacritics \
            (č/š/ž). Never translate to English. Match the user's tone and casing.
            """
        } else if let lang = language {
            languageRule = """
            Continue in the SAME language and writing system as the text (it looks \
            like \(lang), but trust the text itself over this guess). Never \
            translate it, switch languages, or change its script/spelling \
            style — if it is written in Latin letters keep Latin letters, if \
            Cyrillic keep Cyrillic. Match the user's tone, casing, and punctuation.
            """
        } else {
            languageRule = """
            Continue in the EXACT same language, script and spelling style as the \
            text. Never translate it or switch to another language — if it is \
            written in Latin letters keep Latin letters even when the words are \
            not English (e.g. transliterated Bulgarian). Match tone and casing.
            """
        }
        // Length steering. maxWords/maxTokens only HARD-CAP the output; without a
        // matching instruction gemma defaults to the shortest possible continuation
        // (one word), so the "Long" setting never produced longer suggestions. This
        // line tells the model the TARGET span to aim for, scaled to the user's
        // chosen band, and replaces the old unconditional "prefer the shortest"
        // guidance that actively fought the longer settings.
        let lengthDirective: String = {
            switch length {
            case .short:
                return "Aim for the next one to three words — the immediate next word or two. Stop at a natural boundary."
            case .medium:
                return "Aim for the next three to five words — a brief phrase. Stop at a natural boundary."
            case .long:
                return "Aim for a fuller continuation of about five to seven words — a complete phrase or clause, not just one word. Stop at a natural boundary."
            }
        }()
        // Few-shot examples must DEMONSTRATE the chosen band: with uniformly short
        // examples the model imitates their length and the "Long" setting collapses
        // back to one word regardless of the directive above. Scale the example
        // outputs to the band so the examples and the directive agree.
        let examples: String = {
            switch length {
            case .short:
                return """
                Examples (→ is the cursor; output is exactly what follows it):
                "The quick brown fox jumps over the lazy →"            → "dog."
                "Thanks for your email. I'll get back to →"            → "you shortly."
                Mid-word, suggestion "download": "Visit the website and downlo→" → "ad"
                """
            case .medium:
                return """
                Examples (→ is the cursor; output is exactly what follows it):
                "The quick brown fox jumps over the lazy →"            → "dog lying by the fence."
                "Thanks for your email. I'll get back to →"            → "you shortly with the details."
                "Let me know if you →"                                 → "have any questions about this."
                Mid-word, suggestion "download": "Visit the website and downlo→" → "ad the latest version"
                """
            case .long:
                return """
                Examples (→ is the cursor; output is exactly what follows it):
                "The quick brown fox jumps over the lazy →"            → "dog that was lying by the fence."
                "Thanks for your email. I'll get back to →"            → "you shortly with all the details you need."
                "Let me know if you →"                                 → "have any questions about this proposal."
                Mid-word, suggestion "download": "Visit the website and downlo→" → "ad the latest version from the page"
                """
            }
        }()
        // Kept deliberately SHORT. A 2B/4-bit model treats a long instruction wall +
        // few-shot examples as content to imitate — it was echoing the example
        // sentences ("Visit the website and downlo…") and any word-list verbatim.
        // A few crisp rules continue the text far more reliably than a page of them.
        _ = examples
        // OS-languages grounding (the reference app's `osLanguagesString`): naming the user's
        // habitual languages lets the model read Latin-script Slavic text as the user's
        // own language (Bulgarian in Latin / "shlyokavitsa") rather than defaulting to
        // Croatian/Russian — this is what makes latinica work without per-text pinning.
        let languagesContext = (userLanguages?.isEmpty == false)
            ? "The user commonly writes in these languages: \(userLanguages!). Continue in "
                + "whichever language and writing system the text is already in — if it is in "
                + "Latin letters but looks Slavic, it is almost certainly one of the user's "
                + "languages written in Latin (e.g. Bulgarian transliteration), NOT Croatian "
                + "or Russian.\n\n"
            : ""
        let base = languagesContext + """
        Complete the user's text inline, like a phone keyboard's next-word suggestion. \
        You are given the text up to the cursor; output ONLY the text that comes next — \
        the words this person would type, in their own voice. Not an answer, not a reply.

        Rules:
        - Output only the raw continuation. No quotes, no labels, no commentary, and \
        never restate what the user already typed.
        - If the text ends mid-word, output only the letters that finish that word \
        (after "downlo" → "ad"); do not restart the word or glue on a new one.
        - If the text already ends with a space, do NOT begin your output with a space.
        - The text is the user's own OUTGOING message. If it ends with a question, \
        the user is asking someone else — NEVER answer it; continue with what the \
        sender would write next in the same message, not the recipient's response.
        - After sentence-ending punctuation (". " "! " "? ") start a NEW sentence \
        with a capital letter.
        - \(languageRule)
        - \(lengthDirective) Keep it to one line.
        - Always give a plausible continuation; never reply with nothing.
        """
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        return base + "\n\nAbout the user (for voice/topic only, do not quote):\n" + trimmed
    }

    /// Build the stage-1 user prompt: just translate, no JSON envelope.
    private static func buildPrimaryTranslationPrompt(
        input: String,
        target: String,
        source: String?
    ) -> String {
        let resolvedTarget = target.trimmingCharacters(in: .whitespaces).isEmpty
            ? "English"
            : target.trimmingCharacters(in: .whitespaces)
        let resolvedSource: String
        if let source {
            let trimmed = source.trimmingCharacters(in: .whitespaces)
            resolvedSource = (!trimmed.isEmpty && trimmed.lowercased() != "auto")
                ? trimmed
                : "auto-detect"
        } else {
            resolvedSource = "auto-detect"
        }
        let nativeLine = nativeTargetDirective(forTarget: resolvedTarget).map { "\($0)\n" } ?? ""
        return """
        \(nativeLine)Translate the following text into \(resolvedTarget). Source language: \(resolvedSource).
        Output only the translation in correct, standard \(resolvedTarget).

        Text:
        \(input)
        """
    }

    /// Build the translation user prompt — ported from `core/src/translate.rs`.
    private static func buildTranslationPrompt(
        input: String,
        target: String,
        source: String?
    ) -> String {
        let resolvedTarget = target.trimmingCharacters(in: .whitespaces).isEmpty
            ? "English"
            : target.trimmingCharacters(in: .whitespaces)
        let resolvedSource: String
        if let source {
            let trimmed = source.trimmingCharacters(in: .whitespaces)
            resolvedSource = (!trimmed.isEmpty && trimmed.lowercased() != "auto")
                ? trimmed
                : "auto-detect"
        } else {
            resolvedSource = "auto-detect"
        }
        let nativeLine = nativeTargetDirective(forTarget: resolvedTarget).map { "\($0)\n" } ?? ""
        return """
        \(nativeLine)Translate the following text into \(resolvedTarget). Source language: \(resolvedSource).
        Write the "primary" translation, and every "label" and "explanation", in \(resolvedTarget).
        Use only correct, standard \(resolvedTarget) spelling, alphabet, and vocabulary. \
        Do NOT mix in words, letters, or spellings borrowed from any other language — \
        especially closely related ones that share an alphabet (e.g. for Bulgarian do not \
        use Russian spellings: write "съществително", never "существително").

        Text:
        \(input)
        """
    }

    /// One sentence describing where the user is typing, or nil when there's
    /// nothing useful to say. Names the web site when present (it's the most
    /// specific context), otherwise the app and what kind of writing it implies.
    static func situationLine(appName: String?, siteHost: String?, surface: AppProfile.Surface?) -> String? {
        if let siteHost, !siteHost.isEmpty {
            let inApp = appName.map { " in \($0)" } ?? ""
            return "The user is typing on the website \(siteHost)\(inApp) on macOS."
        }
        let s = surface ?? .generic
        if let appName {
            let qualifier = s != .generic ? " (\(s.label))" : ""
            return "The user is typing into \(appName)\(qualifier) on macOS."
        }
        if s != .generic {
            return "The user is typing into \(s.label) on macOS."
        }
        return nil
    }

    // MARK: - Context budget guard

    /// Mirror of `MLXEngine.maxPromptTokens` (the hard prompt-token cap). Kept as a
    /// local `static let` so the budget allocator does not import `MLXEngine` and
    /// risk a build cycle. If the engine cap changes, update this to match.
    static let maxPromptTokensMirror = 480

    /// Cheap chars≈tokens heuristic: ~4 characters per token, no tokenizer.
    private static let charsPerToken = 4

    /// One optional context piece competing for the leftover prompt budget. `order`
    /// is the cut priority — **higher cuts first** (clipboard/OCR before frequent
    /// words before persona), so the most predictive context survives longest.
    struct ContextPiece {
        let name: String
        let length: Int
        let order: Int
    }

    /// Per-piece character allowances after reserving the recent-text tail.
    ///
    /// The text immediately before the cursor (the "tail") is the single most
    /// predictive signal, so it is reserved FIRST — up to `tailFloorChars` is held
    /// for it unconditionally and never truncated here. Whatever budget remains is
    /// then handed out to the optional pieces in best-keep order (lowest `order`
    /// first), so when space runs short the high-`order` pieces (clipboard/OCR) are
    /// starved before the low-`order` ones (persona/frequent words).
    ///
    /// Pure and deterministic: no I/O, no Preferences reads. `maxPromptTokens`
    /// defaults to the engine cap mirror; callers may inject a smaller cap in tests.
    /// Returns a `[name: allowedChars]` map; a piece absent from the map (or mapped
    /// to 0) gets nothing. Pieces already within budget keep their full length.
    static func contextCharBudgets(
        recentTextChars: Int,
        pieces: [ContextPiece],
        maxPromptTokens: Int = maxPromptTokensMirror,
        tailFloorChars: Int = 320,
        reservedSystemChars: Int = 0,
        cyrillicTail: Bool = false
    ) -> [String: Int] {
        // Honest window math. The 480-token cap covers system prompt + chat
        // template + user prompt TOGETHER; budgeting the user prompt as if it
        // owned the whole window overflowed it live, and the engine's front-cut
        // then beheaded the system prompt — the model lost its instructions and
        // hallucinated. Subtract the system share (English, ~4 chars/token) and
        // template overhead first, and convert with a script-honest ratio:
        // Cyrillic runs ~2 chars/token, half the English density.
        let templateTokens = 24
        let systemTokens = reservedSystemChars / charsPerToken
        let userTokens = max(0, maxPromptTokens - systemTokens - templateTokens)
        let perToken = cyrillicTail ? 2 : charsPerToken
        let totalChars = max(0, userTokens * perToken)
        // Reserve the tail first: at least the floor, but never more than the whole
        // budget. The tail is allowed to consume everything if it is long enough.
        let tailReserved = min(totalChars, max(tailFloorChars, min(recentTextChars, totalChars)))
        var remaining = max(0, totalChars - tailReserved)

        // The tail reservation is now ENFORCED by the caller (the tail used to be
        // reserved-but-unclipped, so a long document blew the window regardless).
        var result: [String: Int] = ["tail": tailReserved]
        // Best-keep first (lowest cut order): these get fed before the easy-to-cut
        // pieces, so a tie on budget exhaustion starves clipboard/OCR last-fed.
        for piece in pieces.sorted(by: { $0.order < $1.order }) {
            guard piece.length > 0 else { continue }
            let granted = min(piece.length, remaining)
            result[piece.name] = granted
            remaining -= granted
        }
        return result
    }

    /// Truncates `text` to at most `budget[name]` characters (0 / missing ⇒ empty),
    /// preserving the prefix. Returns `nil` when nothing of the piece survives so
    /// callers can skip emitting an empty context block.
    private static func clip(_ text: String, to name: String, in budget: [String: Int]) -> String? {
        let allowed = budget[name] ?? 0
        guard allowed > 0 else { return nil }
        if text.count <= allowed { return text }
        return String(text.prefix(allowed))
    }

    /// Build a continuation prompt from the text surrounding the caret, with
    /// optional clipboard context prepended.
    /// Legacy single-string form: user content + prefill concatenated. Byte-identical
    /// to the pre-split prompt, so tests, echo markers, and KV prefixes are unchanged
    /// for callers that don't thread the model-turn prefill (debug endpoint, LoRA).
    static func buildCompletionPrompt(
        before: String, after: String,
        clipboard: String?, frequentWords: [String] = [],
        hasImage: Bool = false, onScreenText: String? = nil,
        onScreenIsConversation: Bool = false,
        candidates: CompletionCandidates? = nil,
        appName: String? = nil, appSurface: AppProfile.Surface? = nil,
        siteHost: String? = nil,
        fieldLabel: String? = nil, windowTitle: String? = nil,
        writingSamples: [String] = [],
        directive: String? = nil,
        reservedSystemChars: Int = 0
    ) -> String {
        let parts = buildCompletionPromptParts(
            before: before, after: after,
            clipboard: clipboard, frequentWords: frequentWords,
            hasImage: hasImage, onScreenText: onScreenText,
            onScreenIsConversation: onScreenIsConversation,
            candidates: candidates,
            appName: appName, appSurface: appSurface, siteHost: siteHost,
            fieldLabel: fieldLabel, windowTitle: windowTitle,
            writingSamples: writingSamples,
            directive: directive,
            reservedSystemChars: reservedSystemChars,
            split: false
        )
        return parts.user + (parts.prefill ?? "")
    }

    /// Proper-port prompt split (the reference app mechanism): the instruction/context lives
    /// in the USER turn (`user`); the text being continued is returned separately
    /// (`prefill`) so the engine can seed it into the MODEL turn token-level. The
    /// model's reply then IS the continuation — echoing the text back is impossible
    /// by construction, and the per-keystroke prompt delta is a pure suffix append
    /// (maximal KV reuse). `prefill` is nil for the gap-fill (after-cursor) case,
    /// which keeps the instruction-style prompt.
    static func buildCompletionPromptParts(
        before: String, after: String,
        clipboard: String?, frequentWords: [String] = [],
        hasImage: Bool = false, onScreenText: String? = nil,
        onScreenIsConversation: Bool = false,
        candidates: CompletionCandidates? = nil,
        appName: String? = nil, appSurface: AppProfile.Surface? = nil,
        siteHost: String? = nil,
        fieldLabel: String? = nil, windowTitle: String? = nil,
        writingSamples: [String] = [],
        directive: String? = nil,
        reservedSystemChars: Int = 0,
        split: Bool = true
    ) -> (user: String, prefill: String?) {
        var ctx = ""
        // Situational context: where the user is typing (app, and the web site if
        // it's a browser/Electron surface) and what kind of writing that implies.
        // Steers tone/length so a chat message stays casual and an email composed.
        if let line = situationLine(appName: appName, siteHost: siteHost, surface: appSurface) {
            let hint = (appSurface ?? .generic).promptHint
            ctx += hint.isEmpty ? "\(line)\n\n" : "\(line) \(hint)\n\n"
        }
        // Grounding context (cheap AX reads — see CaretContext.fieldLabel/windowTitle):
        // WHO/WHAT the user is writing to. This is the reference app's strongest edge — it feeds
        // the field label ("Message to Jane Doe") + window title so the model
        // continues in the right register AND the right language, without us pinning a
        // (mis)detected language. Keep it terse; it precedes the text so the model reads
        // it as scene-setting, not content to echo.
        let grounding = [
            windowTitle.map { "Window: \($0)" },
            fieldLabel.map { "Field: \($0)" },
        ].compactMap { $0 }.joined(separator: " · ")
        if !grounding.isEmpty {
            ctx += "\(grounding)\n\n"
        }
        if hasImage {
            ctx += "A screenshot of the area around the cursor is attached for "
                + "visual context (surrounding UI/text). Use it only to disambiguate "
                + "intent; never describe the image.\n\n"
        }
        // Context-budget guard. The recent-text tail (`before` for end-of-line
        // completions, or `before` + `after` for a gap fill) is the single most
        // predictive signal, so it is reserved FIRST; the optional context pieces
        // below may only consume the leftover prompt budget. When the user's
        // clipboard/OCR capture is enormous it gets truncated here instead of
        // pushing the tail past `MLXEngine.maxPromptTokens`. Cut priority (highest
        // `order` cut first): on-screen text and clipboard go before the frequent
        // words. Pieces that fit entirely are untouched, so the common small-context
        // path is byte-identical to passing them through directly.
        let frequentWordsJoined = frequentWords.isEmpty
            ? ""
            : frequentWords.joined(separator: ", ")
        // Only feed examples written in the SAME script as the current text. A
        // Cyrillic example under a Latin-script (e.g. transliterated-Bulgarian)
        // prefix drags the model cross-script — observed as "помощь"/"че сте"
        // continuations of shlyokavitsa. Same-script examples steer voice without
        // flipping the alphabet.
        let scriptMatchedSamples = writingSamples.filter { !mismatchedScript($0, before: before) }
        let samplesJoined = scriptMatchedSamples.isEmpty
            ? ""
            : scriptMatchedSamples.map { "- \($0)" }.joined(separator: "\n")
        // The after-cursor side gets a fixed HEAD cap: mid-document typing in a
        // long file would otherwise ship the entire rest of the document and blow
        // the token window (the same beheading failure the before-tail cut fixes).
        // 400 chars matches dropTrailingOverlap's window — the model only needs
        // enough to make the gap read naturally. The cap point never moves while
        // typing at the caret (insertions land in `before`), so it is KV-stable.
        let afterHead = after.count > 400 ? String(after.prefix(400)) : after
        let tailChars = before.count + afterHead.count
        // Script-honest budgeting: Cyrillic tokenizes ~2 chars/token vs ~4 for
        // Latin, so a char budget sized for English overflows the token window
        // on Bulgarian text.
        let recentTail = before.suffix(300)
        let cyrLetters = recentTail.unicodeScalars.filter { (0x0400...0x04FF).contains($0.value) }.count
        let allLetters = max(1, recentTail.unicodeScalars.filter { $0.properties.isAlphabetic }.count)
        let cyrillicTail = Double(cyrLetters) / Double(allLetters) > 0.3
        let budget = contextCharBudgets(
            recentTextChars: tailChars,
            pieces: [
                ContextPiece(name: "onScreen", length: onScreenText?.count ?? 0, order: 2),
                ContextPiece(name: "clipboard", length: clipboard?.count ?? 0, order: 2),
                ContextPiece(name: "samples", length: samplesJoined.count, order: 2),
                ContextPiece(name: "frequent", length: frequentWordsJoined.count, order: 1),
            ],
            reservedSystemChars: reservedSystemChars,
            cyrillicTail: cyrillicTail
        )
        // ENFORCE the tail reservation with a KV-stable cut. The tail was
        // reserved-but-never-clipped, so a long document pushed the tokenized
        // prompt past the window cap and the engine's front-cut beheaded the
        // system prompt. Cut the tail's FRONT in 256-char blocks (not a sliding
        // `suffix()`): the cut point stays fixed while the user types, so
        // consecutive prompts share their prefix and the KV cache stays
        // incremental; it jumps one block only every ~256 typed chars.
        let tailAllowance = budget["tail"] ?? tailChars
        // The allowance covers BOTH tail sides; charge afterHead first so a short
        // `before` plus a 400-char afterHead can't ride over the reservation
        // (only the engine's system-beheading backstop would catch it). Floor at
        // 256 so `before` — the side the model actually continues — never starves.
        let beforeAllowance = max(tailAllowance - afterHead.count, 256)
        var beforeTail = before
        if before.count > beforeAllowance {
            let overflow = before.count - beforeAllowance
            let cut = ((overflow / 256) + 1) * 256
            beforeTail = String(before.dropFirst(min(cut, before.count - 1)))
        }
        if let onScreenText, let clipped = clip(onScreenText, to: "onScreen", in: budget) {
            if onScreenIsConversation {
                ctx += "The conversation visible on screen so far (oldest first, the "
                    + "most recent message last). The text after \"Before cursor\" is "
                    + "the reply the user is currently typing — continue only that "
                    + "reply in their voice; do not quote, repeat, or answer earlier "
                    + "lines:\n\(clipped)\n\n"
            } else {
                ctx += "On-screen text near the cursor (for context only; do not repeat "
                    + "it verbatim):\n\(clipped)\n\n"
            }
        }
        if let clipboard, let clipped = clip(clipboard, to: "clipboard", in: budget) {
            ctx += "Clipboard context (may be relevant):\n\(clipped)\n\n"
        }
        if !samplesJoined.isEmpty,
           let clipped = clip(samplesJoined, to: "samples", in: budget) {
            ctx += "Examples of how the user usually writes — match their voice, tone, "
                + "and language (including transliterated/Latin-script text); do not "
                + "copy or repeat these lines:\n\(clipped)\n\n"
        }
        if !frequentWordsJoined.isEmpty,
           let clipped = clip(frequentWordsJoined, to: "frequent", in: budget) {
            ctx += "The user frequently writes these words; prefer them when natural: "
                + clipped + ".\n\n"
        }
        // NO mid-word hint. The old "typing a word that starts with …" block changed
        // on EVERY keystroke and sat BEFORE the text, invalidating the KV-cache
        // suffix per key (full re-prefill = the live typing lag), and the small
        // model mangled/regurgitated it as garbage completions ("сне,",
        // "1. чекиран…"). A raw continuation prompt that simply ENDS mid-word is
        // what makes the model finish the word naturally ("дне" → "с?") — that is
        // the reference app's behavior. Dictionary candidates remain for the non-LLM
        // instant-ghost path only.
        if let directive {
            ctx += directive
        }
        if afterHead.isEmpty {
            if split {
                // Split form (proper reference port): the text tail is prefilled
                // into the MODEL turn, so the instruction must name that contract
                // — an instruct model otherwise reads its prefilled turn as a
                // finished answer and emits end-of-turn immediately (live: empty
                // rung-0 outputs). No separating newline: the prefill continues
                // the model turn mid-stream, and a blank line reads as "answer
                // complete".
                return ("\(ctx)The user's unfinished text begins your reply. "
                        + "Continue it seamlessly from exactly where it stops — "
                        + "add the next few words the user would type.",
                        beforeTail)
            }
            // Legacy concatenated form: exact pre-split bytes (tests, KV prefixes,
            // scaffold markers).
            return ("\(ctx)Continue this text. Output only the continuation:",
                    "\n\(beforeTail)")
        }
        return ("""
        \(ctx)Fill the gap at the cursor (between the two parts). Output only the \
        text that belongs at the cursor — it must read naturally before "After cursor".

        Before cursor:
        \(beforeTail)

        After cursor:
        \(afterHead)
        """, nil)
    }

    /// Reads a capped snippet of the current clipboard text for completion context.
    private static func clipboardContextSnippet(limit: Int = 500) -> String? {
        guard let text = Pasteboard.general.string(forType: .string) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= limit { return trimmed }
        return String(trimmed.prefix(limit))
    }

    /// Prefix completions for `fragment` from the OS lexicon (NSSpellChecker), as
    /// full words. Zero-bundle, locale-aware, and complements the bundled
    /// dictionary (e.g. proper nouns / words the dictionary lacks). Runs on the
    /// main actor as AppKit requires; returns [] for short fragments or on miss.
    static func osLexiconCompletions(for fragment: String, limit: Int = 6) async -> [String] {
        guard fragment.count >= 2 else { return [] }
        return await MainActor.run {
            let checker = NSSpellChecker.shared
            let range = NSRange(location: 0, length: (fragment as NSString).length)
            let words = checker.completions(
                forPartialWordRange: range,
                in: fragment,
                language: nil,
                inSpellDocumentWithTag: 0
            ) ?? []
            return limit < words.count ? Array(words.prefix(limit)) : words
        }
    }

    // MARK: - Translation parsing (ported from core/src/translate.rs)

    /// Robustly parse model output into a `TranslationResult`.
    /// Handles clean JSON, ```-fenced JSON, JSON preceded by prose, and pure
    /// non-JSON (falls back to using the raw text as the primary translation).
    static func parseTranslation(_ raw: String) -> TranslationResult {
        if let slice = extractJSONObject(raw) {
            // First try the slice as-is. If it fails, the usual culprit is a
            // string value that quotes a word with unescaped `"` (e.g. an
            // explanation: `means "foo" or bar`), which prematurely closes the
            // string and makes the whole object unparseable — historically this
            // dumped the raw JSON blob at the user. Repair the stray quotes and
            // retry before giving up.
            for candidate in [slice, repairUnescapedQuotes(slice)] {
                if let data = candidate.data(using: .utf8),
                   let result = try? JSONDepth.decode(TranslationResult.self, from: data) {
                    return result
                }
            }
        }
        // Fallback: treat the raw model output as the translation itself.
        return TranslationResult(
            detectedLanguage: nil,
            primary: raw.trimmingCharacters(in: .whitespacesAndNewlines),
            candidates: []
        )
    }

    /// Escape double quotes that appear *inside* a JSON string value/key — the
    /// single most common malformation in small-model JSON output. We walk the
    /// text tracking string state; a `"` only closes the current string when the
    /// next significant character terminates a value or key (`:` `,` `}` `]`, or
    /// end of input). Any other in-string `"` is treated as literal content and
    /// escaped. Already-escaped sequences (`\"`, `\\`) pass through untouched.
    private static func repairUnescapedQuotes(_ s: String) -> String {
        let chars = Array(s)
        var out = String()
        out.reserveCapacity(chars.count + 16)
        var inString = false
        var i = 0
        func nextSignificant(after idx: Int) -> Character? {
            var j = idx + 1
            while j < chars.count, chars[j] == " " || chars[j] == "\n"
                || chars[j] == "\r" || chars[j] == "\t" { j += 1 }
            return j < chars.count ? chars[j] : nil
        }
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                // Preserve an escape sequence (backslash + the char it escapes).
                out.append(ch)
                if i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                i += 1; continue
            }
            if ch == "\"" {
                if !inString {
                    inString = true
                    out.append(ch)
                } else {
                    switch nextSignificant(after: i) {
                    case nil, ":", ",", "}", "]":
                        inString = false
                        out.append(ch)            // structural close
                    default:
                        out.append("\\\"")        // stray inner quote → escape
                    }
                }
                i += 1; continue
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    /// Strip code fences and slice the outermost `{...}` from arbitrary text.
    private static func extractJSONObject(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let start = trimmed.firstIndex(of: "{"),
            let end = trimmed.lastIndex(of: "}"),
            start <= end
        else {
            return nil
        }
        return String(trimmed[start...end])
    }
}
