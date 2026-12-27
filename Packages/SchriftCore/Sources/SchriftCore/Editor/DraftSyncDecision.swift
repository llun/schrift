import Foundation

/// The server state a queued offline edit descends from. Carried on `PendingDraft`
/// so the draft-replay path can tell "the server moved on while I was offline" (a
/// real conflict) from "the server only looks different because my own earlier
/// save landed" (not a conflict).
///
/// `serverUpdatedAt` is the server's own `updated_at`, so comparisons against it
/// are server-clock-to-server-clock and — unlike `pendingDraftClockTolerance` —
/// need no slack. It is nil after a void save (the save PATCHes return no server
/// timestamp) or when the baseline was restored from a cache entry written before
/// that field existed; the `markdown` still anchors a content comparison in either
/// case.
///
/// `title` is the server's title at that same moment. A save PATCHes content **and**
/// title, so without it a replay pushes whatever title the draft was made with and
/// silently reverts a co-author's rename — a rename leaves the body untouched, which is
/// precisely rule 2's body-equality `.push`. It is optional for the same reason
/// `serverUpdatedAt` is: drafts and cache entries written before this field existed decode
/// as nil, and a nil title simply means "unknown", which keeps the title rule inert and the
/// legacy behavior exactly as it was.
///
/// `markdownIsLocal` is `true` when `markdown` is not a server copy at all but the user's own
/// body, stamped by a "keep mine" resolution that had no baseline to carry forward. The
/// conflict rules only need *some* body there, but the Docs 6 save's block preservation reads
/// `markdown` as what the user started from, and must not treat the user's own edits as
/// untouched (`DocumentSaveCoordinator.start`). `nil` (every other baseline, and every one
/// decoded from before the field existed) means a server copy.
///
/// `bodyIsUnknown` is `true` when `markdown` is an empty placeholder: the timestamp-only
/// baseline a first native open seeds before its deferred refresh fetches the server body.
/// Rule 2's body tiebreak skips it and `serverMarkdown` is `nil` for it, so the placeholder
/// never matches an emptied server document. `nil` (every other baseline, and every one decoded
/// from before the field existed) means `markdown` is a real body.
public struct DraftBaseline: Codable, Equatable, Sendable {
    public let serverUpdatedAt: Date?
    public let markdown: String
    public let title: String?
    public let markdownIsLocal: Bool?
    public let bodyIsUnknown: Bool?

    public init(
        serverUpdatedAt: Date?, markdown: String, title: String? = nil, markdownIsLocal: Bool? = nil,
        bodyIsUnknown: Bool? = nil
    ) {
        self.serverUpdatedAt = serverUpdatedAt
        self.markdown = markdown
        self.title = title
        self.markdownIsLocal = markdownIsLocal
        self.bodyIsUnknown = bodyIsUnknown
    }

    /// The same ancestor, once the server is known to hold `title`.
    public func titled(_ title: String) -> DraftBaseline {
        DraftBaseline(
            serverUpdatedAt: serverUpdatedAt, markdown: markdown, title: title, markdownIsLocal: markdownIsLocal,
            bodyIsUnknown: bodyIsUnknown)
    }

    /// `markdown` when it is the server copy the edit descends from, else `nil`.
    public var serverMarkdown: String? {
        (markdownIsLocal == true || bodyIsUnknown == true) ? nil : markdown
    }
}

/// *Why* a replay is safe. The distinction is load-bearing: rules 0 to 2 prove
/// something about **content** (the server holds our body, or ours descends from it).
/// `mergesWithServer` proves only that the save cannot overwrite. Rule 3
/// proves nothing at all — it only says the draft's *client* clock is within tolerance of the
/// server's `updated_at`. Releasing an already-surfaced conflict on that basis pushed a full
/// overwrite over the co-author with no prompt, because the user typing *after* the conflict
/// landed bumps the draft's clock past the server's and rule 3 then starts answering `.push`.
public enum PushEvidence: Equatable, Sendable {
    /// Rule 0: the server body already **equals our local body** — a push overwrites nothing.
    case serverHoldsOurBody
    /// Rule 1: the server body is what **we last pushed** — its most recent writer was us.
    case serverHoldsOurLastPush
    /// Rule 2: the draft still **descends from the server** (baseline evidence).
    case descendsFromBaseline
    /// Rule 3: **no content evidence at all** — only the legacy client-vs-server clock
    /// tolerance, for a baseline-less draft. Never sufficient to release a standing conflict.
    case clockToleranceOnly
    /// The server's text **moved on**, and the save merges into it instead of overwriting it
    /// (`mergesBody`). Says nothing about content, so it never releases a standing conflict.
    case mergesWithServer
}

/// What to do with a queued draft when reconciling it against the current server copy.
public enum DraftSyncDecision: Equatable {
    /// Replay the draft (a full-overwrite save, or a merging one for a replica draft), PATCHing `title`, and *why*
    /// that replay is safe (`evidence`).
    ///
    /// The title is part of the decision — not the caller's to choose — because a save
    /// writes the title too: it is the draft's own, or the **server's** when a remote
    /// rename must be adopted (see `draftTitleOutcome`). Every replay site takes it from
    /// here, so none of them can push a stale title. `evidence` says which rule proved the
    /// push safe; a standing conflict may be released only on *content* evidence
    /// (`PushEvidence` / the editor's `releaseConflictIfProven`).
    case push(title: String, evidence: PushEvidence)
    /// The server changed under the draft — surface it and ask the user; never
    /// silently pick a winner.
    case conflict
    /// A legacy, baseline-less draft the server has already moved past — callers keep the
    /// draft and record a conflict rather than dropping waiting edits automatically.
    case discardServerWins
}

/// Which title a replay must carry once the body rules have said `.push`. Private: the only
/// sanctioned way to ask is `draftSyncDecision`, which returns the title *with* the push it
/// belongs to — a caller that could take one without the other could push a title the
/// decision never sanctioned.
private enum DraftTitleOutcome: Equatable {
    /// Push the draft's own title (nothing to merge, or nothing known to merge against).
    case keepDraft
    /// A co-author renamed the document and the user did not — take their title.
    case adoptServer(String)
    /// Both renamed, differently: the user has to pick.
    case conflict
}

/// The baseline a draft descends from once its replay's title has been resolved.
///
/// **Adopting the server's title advances the baseline's title with it.** The draft now
/// descends from *that* server title, and a baseline left on the old one would make the
/// adopted title look like a **local** rename to the next reconcile — so a *second* remote
/// rename would read as "both renamed, differently" and raise a `.conflict` the user never
/// created, holding their body push behind a dialog about a title they never touched.
///
/// Nothing else moves: the body still descends from the same server state, so `markdown`
/// and `serverUpdatedAt` are untouched. A push that keeps the draft's own title advances
/// nothing at all — writing the *user's* rename into the baseline would make the next
/// reconcile see `draftTitle == baselineTitle`, decide the server's (older) title was a
/// rename they never made, and adopt it straight back over their own.
public func adoptedBaseline(_ baseline: DraftBaseline?, draftTitle: String, pushingTitle: String) -> DraftBaseline? {
    guard let baseline, pushingTitle != draftTitle else { return baseline }
    return DraftBaseline(
        serverUpdatedAt: baseline.serverUpdatedAt, markdown: baseline.markdown, title: pushingTitle,
        markdownIsLocal: baseline.markdownIsLocal, bodyIsUnknown: baseline.bodyIsUnknown)
}

/// Canonical markdown for equality comparisons: the same normalization the
/// editor's own `serverChanged` uses (parse → serialize), so cosmetic differences
/// between the server's markdown export and ours (`*`→`-`, list renumbering) never
/// read as a change.
///
/// **Insensitive to leaf nesting.** The server's markdown export flattens a photo
/// or file nested under a list item to a column-zero line — and restarts the list
/// it interrupted at the top level — while the app writes it nested
/// (`serializeMarkdown`). Without flattening here too, a draft holding a nested
/// leaf would never equal the server's export of the very body it pushed, and
/// every reconcile would raise a conflict against the user's own save. So both
/// sides go through `flattenedLikeServerExport`, the model of exactly what the
/// export does (zeroing leaf indents alone re-attaches a second sibling after the
/// leaf, which the export does not). Nesting a leaf therefore never counts as a
/// body change on its own — the content and its order still do.
func canonicalMarkdown(_ markdown: String) -> String {
    serializeMarkdown(flattenedLikeServerExport(parseEditorBlocks(markdown)))
}

/// `canonicalMarkdown` for `draftSyncDecision`'s body rules only, also blind to how inline
/// marks are **spelled**: the app writes italic `_x_` (`InlineMarkdownWriter`, the formatting
/// bar) where the server's export writes `*x*`, so a strict compare read every save of an
/// italic document as a server change and raised a conflict against the user's own push.
///
/// Each `rendersInlineMarkdown` block's text is replaced by an encoding of the runs it parses
/// to (`InlineMarkdown.parse`, the reading every save encodes): each run's exact text and its
/// marks as a sorted set, links by their value, adjacent runs with the same set joined. Only
/// delimiter spelling, escapes and mark order drop out — no whitespace moves, so texts compare
/// equal exactly when they encode the same content. Everything else stays strict
/// (`canonicalMarkdown`): those callers reinstall or preserve blocks, where order matters.
public func syncCanonicalMarkdown(_ markdown: String) -> String {
    serializeMarkdown(
        flattenedLikeServerExport(parseEditorBlocks(markdown)).map { block in
            guard rendersInlineMarkdown(block.kind), !block.text.isEmpty else { return block }
            var runs: [(text: String, marks: [[String]])] = []
            for run in InlineMarkdown.parse(block.text) where !run.text.isEmpty {
                let marks = run.marks.map { [$0.key, $0.valueJSON] }.sorted { $0.lexicographicallyPrecedes($1) }
                if let last = runs.last, last.marks == marks {
                    runs[runs.count - 1].text += run.text
                } else {
                    runs.append((run.text, marks))
                }
            }
            let encoded = runs.map { [$0.text, $0.marks] as [Any] }
            // Arrays of strings only, so serialization cannot fail; JSON escapes every newline,
            // so the encoding never splits the block.
            guard let data = try? JSONSerialization.data(withJSONObject: encoded),
                let text = String(data: data, encoding: .utf8)
            else { return block }
            var block = block
            block.text = text
            return block
        })
}

/// Decides how to reconcile a queued draft with the server copy fetched at sync time.
///
/// Rules, applied in order (every markdown comparison is `syncCanonicalMarkdown`):
///
/// 0. The server body **already equals our local body** → there is nothing to conflict
///    about: replaying is a content no-op (it still lands the title). This is the backstop
///    for the case rule 1 cannot see — a content PATCH whose *response* was lost. The save
///    threw, so nothing recorded a push, but the server applied it anyway; without this the
///    next reconcile would compare our own text against a stale baseline and raise a
///    **conflict against the user's own writing**. It can never destroy a real conflict:
///    if the bodies are equal there is nothing for a push to overwrite.
/// 1. The server body still equals what we last pushed → the server's most recent
///    writer was us, so replaying is safe. This kills false conflicts right after
///    our own mid-session saves, including across a relaunch: `DocumentSaveCoordinator`
///    persists `lastPushedMarkdown` onto the draft (`enqueue`/`finish`), so a draft
///    written after a confirmed save carries it here even on a fresh process.
/// 2. A baseline is present (the draft was made from a known server state): the
///    draft still descends from the server copy when the server is no newer than
///    the baseline (`serverUpdatedAt <= baseline.serverUpdatedAt`, when the baseline
///    carries a timestamp) **or** its body still equals the baseline body (a web
///    title-only rename bumps `updated_at` without touching content) → `.push`;
///    otherwise the server genuinely moved on → `.conflict`. A baseline-carrying
///    draft is **never** silently discarded.
/// 3. No baseline (a legacy draft written before the field existed): fall back to
///    the device-vs-server clock tolerance — within the window replay, beyond it
///    return `.discardServerWins`, which callers record as a conflict rather than
///    deleting the waiting draft.
/// 4. Every `.push` then resolves **which title** it carries (`draftTitleOutcome`) when
///    `checksTitle` is `true` (classic drafts, renamed replica drafts, and legacy drafts
///    without the rename flag): title and body are independent fields, so a one-sided rename
///    is merged, not dialogued — but two different renames escalate the push to a `.conflict`.
///    When `checksTitle` is `false` (a body-only replica draft that will not PATCH a title),
///    no title conflict is raised and the server's title is preferred over the draft's.
/// 5. When `mergesBody` is `true` (a replica draft, whose save the server merges), a body
///    `.conflict` or `.discardServerWins` becomes a `.push` on `.mergesWithServer`, and only
///    the titles can still ask: also when no baseline title says who renamed. Otherwise both
///    stand, whatever the titles do.
public func draftSyncDecision(
    baseline: DraftBaseline?,
    lastPushedMarkdown: String?,
    localMarkdown: String,
    draftTitle: String,
    draftUpdatedAt: Date,
    serverTitle: String?,
    serverUpdatedAt: Date,
    serverMarkdown: String,
    tolerance: TimeInterval = pendingDraftClockTolerance,
    checksTitle: Bool = true,
    mergesBody: Bool = false
) -> DraftSyncDecision {
    var body = draftSyncBodyDecision(
        baseline: baseline,
        lastPushedMarkdown: lastPushedMarkdown,
        localMarkdown: localMarkdown,
        draftUpdatedAt: draftUpdatedAt,
        serverUpdatedAt: serverUpdatedAt,
        serverMarkdown: serverMarkdown,
        tolerance: tolerance)
    if mergesBody {
        switch body {
        case .push: break
        case .conflict, .discardServerWins:
            if checksTitle, baseline?.title == nil, let serverTitle, serverTitle != draftTitle { return .conflict }
            body = .push(.mergesWithServer)
        }
    }
    switch body {
    case .conflict:
        return .conflict
    case .discardServerWins:
        return .discardServerWins
    case .push(let evidence):
        // A body-only replica draft sends no title PATCH, so title rules never conflict and
        // never overwrite the server's title.
        guard checksTitle else {
            return .push(title: serverTitle ?? draftTitle, evidence: evidence)
        }
        // The body rules proved the push safe and *why* (`evidence`); the title rule decides
        // which title it carries. The evidence rides through unchanged — it is a fact about
        // the body, and a one-sided rename does not weaken it.
        switch draftTitleOutcome(
            baseline: baseline, draftTitle: draftTitle, serverTitle: serverTitle, serverUpdatedAt: serverUpdatedAt)
        {
        case .keepDraft:
            return .push(title: draftTitle, evidence: evidence)
        case .adoptServer(let serverTitle):
            return .push(title: serverTitle, evidence: evidence)
        case .conflict:
            return .conflict
        }
    }
}

/// Rules 0–3 in isolation: the body half of the decision. It carries the `PushEvidence` but
/// no title — its own type, rather than a `DraftSyncDecision` with a placeholder title, so
/// there is no moment at which a `.push` exists without the title it must actually PATCH.
private enum DraftSyncBodyDecision {
    case push(PushEvidence)
    case conflict
    case discardServerWins
}

private func draftSyncBodyDecision(
    baseline: DraftBaseline?,
    lastPushedMarkdown: String?,
    localMarkdown: String,
    draftUpdatedAt: Date,
    serverUpdatedAt: Date,
    serverMarkdown: String,
    tolerance: TimeInterval
) -> DraftSyncBodyDecision {
    let serverCanonical = syncCanonicalMarkdown(serverMarkdown)

    if syncCanonicalMarkdown(localMarkdown) == serverCanonical {
        return .push(.serverHoldsOurBody)
    }

    if let lastPushedMarkdown, syncCanonicalMarkdown(lastPushedMarkdown) == serverCanonical {
        return .push(.serverHoldsOurLastPush)
    }

    if let baseline {
        if let baselineDate = baseline.serverUpdatedAt, serverUpdatedAt <= baselineDate {
            return .push(.descendsFromBaseline)
        }
        if baseline.bodyIsUnknown != true, syncCanonicalMarkdown(baseline.markdown) == serverCanonical {
            return .push(.descendsFromBaseline)
        }
        return .conflict
    }

    if serverUpdatedAt <= draftUpdatedAt.addingTimeInterval(tolerance) {
        return .push(.clockToleranceOnly)
    }
    return .discardServerWins
}

/// Which title a `.push` carries. Titles are independent of the body, so the answer is a
/// **merge** wherever only one side moved — a remote rename must not raise a dialog, and must
/// not be reverted either.
///
/// Let `b` be the baseline's title (the server title the draft descends from), `d` the
/// draft's, `s` the server's now:
///
/// - `b` or `s` unknown → keep `d`. A pre-title draft/cache entry decodes `b` as nil and
///   `FormattedDocumentContent.title` is optional; neither is evidence of a rename, so the
///   rule stays inert and legacy drafts behave exactly as they did.
/// - The server is no newer than the baseline → keep `d`. It cannot have been renamed since a
///   baseline it hasn't been written since. This is also what makes a **"keep mine" answer
///   stick**: that resolution advances the draft's baseline to the server state the user chose
///   to overwrite, so the retry after a failed push lands here rather than re-raising the
///   identical title conflict forever.
/// - `s == d` → keep `d`. The titles already agree (our own title PATCH landed, or the
///   co-author renamed it to the same thing).
/// - `d == b` → **adopt `s`**: only the server renamed, and the user's draft has no claim on
///   the title. Reverting it here is the bug this rule exists to fix.
/// - `s == b` → keep `d`: only the user renamed, and that rename is the edit being replayed.
/// - otherwise → `.conflict`: both renamed, differently.
private func draftTitleOutcome(
    baseline: DraftBaseline?,
    draftTitle: String,
    serverTitle: String?,
    serverUpdatedAt: Date
) -> DraftTitleOutcome {
    guard let baseline, let baselineTitle = baseline.title, let serverTitle else { return .keepDraft }
    if let baselineDate = baseline.serverUpdatedAt, serverUpdatedAt <= baselineDate { return .keepDraft }
    if serverTitle == draftTitle { return .keepDraft }
    if draftTitle == baselineTitle { return .adoptServer(serverTitle) }
    if serverTitle == baselineTitle { return .keepDraft }
    return .conflict
}

/// Whether a failed content save should be **queued for later sync** rather than
/// surfaced as a hard failure. Transient/transport problems are retryable; anything
/// the server rejected on the merits, or an expired session, is not — it would just
/// fail again on every resync trigger, so it stays a visible `.failed`.
///
/// A 3xx is retryable too: it is a redirect this client refused (another origin, or an
/// access gateway's login page), so the request never reached the server — the same
/// "try again later" as a dropped connection, not a rejection.
///
/// Wired into `DocumentSaveCoordinator.finish()`, which routes a retryable failure
/// to the `.pendingSync` save state.
public func retryableSaveFailure(_ error: DocsAPIError) -> Bool {
    switch error {
    case .network, .rateLimited:
        return true
    case .server(let statusCode):
        return (300..<400).contains(statusCode) || (500..<600).contains(statusCode)
    case .sessionExpired, .forbidden, .notFound, .routeNotFound, .decoding:
        return false
    }
}
