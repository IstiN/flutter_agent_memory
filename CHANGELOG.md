# Changelog

## 0.4.0

- **Embeddings (issue #8 POC graduated):** opt-in semantic retrieval on top
  of the unchanged lexical default.
  - `MemoryEmbeddingProvider` contract (id/dimension/embedDocument/
    embedQuery/close) — the host supplies the backend (local litertlm,
    OpenAI-compatible endpoint, fake in tests).
  - `MemoryEmbeddingIndex`: sqlite sidecar vector cache keyed by
    (record id, provider id), invalidated by the content fingerprint;
    cosine `nearest`.
  - `MemoryHybridSearch`: RRF (k=60) fusion of the BM25 leg and the vector
    leg; vector-only hits carry `MemoryMatchKind.semantic`.
  - `MemoryOpenAiEmbeddingProvider`: OpenAI-compatible `POST /embeddings`.
  - Benchmark (EmbeddingGemma 2 270m, live fa memories): 50 ms/note index,
    ~40 ms/query, hybrid fixes word-mismatch queries; see issue #8.
- **Memory HTTP service (issue #9):** memory files on a server, tools over
  HTTP; works from CLI, AOT binaries, Flutter apps and the browser.
  - `MemoryServer` (server-only entry `memory_server.dart`): REST
    `GET /v1/health`, `POST /v1/remember|preview|list|search|find-duplicate|
    merge|delete-by-text|reindex`, `GET|PATCH|DELETE /v1/record/{id}`;
    bearer auth (fail-closed), CORS headers + `OPTIONS` preflight; hybrid
    search when an embedding index is configured.
  - `MemoryHttpClient` (web-safe entry `memory_client.dart`, `package:http`)
    mirroring the store surface; `MemoryClientConfig.fromJson` — the complete
    config contract (backend, server.url/tokenEnv/timeoutMs,
    embeddings.mode/model/endpoint/apiKeyEnv, includeSensitive).
  - CLI `bin/memory_server.dart`, `Dockerfile`, Cloud Run recipe and
    `docs/memory/server.md`; release workflow now also builds the
    `memory_server` binaries (Linux/macOS/Windows).
- **Fixes (issue #5):**
  - `memory delete` CLI parser now declares `--text`, `--type` and
    `--no-graph` (handler-compatible) and `--id` is optional — exactly one
    of `--id` / `--text` is validated by the handler.
  - `purgeTombstones` (`memory gc`) is name-agnostic and sweeps
    tombstone-content files with double-fingerprint names too.
- `MemoryCapabilities`: `embeddings`, `server`, `httpClient` flags added;
  version `0.4.0`.

## 0.3.2

- **PR #3 (merged `fdab879`, author sigurdm):** prompt templates are now
  embedded in `embedded_prompts.dart`, so standalone AOT executables
  (`dart compile exe`, `dart install`) and web builds load prompts without
  `Isolate.resolvePackageUri` or the package source tree on disk.
- **Review follow-ups:**
  - VM test proving bundled prompts never hit `Isolate.resolvePackageUri`:
    `loadPromptFile` takes an optional `resolveUri` seam (default
    `Isolate.resolvePackageUri`) that must not be called for embedded prompts.
  - Embedded↔disk sync test is newline-robust (normalizes CRLF and trailing
    newline) while keeping byte-level equality, and reports which file drifted.
  - Documented the dual source of truth: edit both `*.xml` and
    `embedded_prompts.dart`; sync is enforced by
    `test/agents/prompts/prompt_loader_test.dart`.

## 0.3.1

- **Fix:** `MemoryCapabilities.version` is the package version now and
  reflects the release (`0.3.1`), not the old write-contract number; the
  `search` and `aliases` capability flags were added. A test enforces
  `MemoryCapabilities.version == pubspec.yaml version`, so the flags can
  never lag a release again.

## 0.3.0

- **Retrieval (issue #7, owner feedback point 1).** New additive
  `store.search(query, {limit, type, tags, includeSensitive})` →
  `List<MemorySearchHit{record, score, kind}>` — `id` on every hit,
  `MemoryMatchKind{exact, token, lemma, alias, bm25, semantic}`.
  - Local normalization: RU light stemming + EN Porter-lite
    (`memory_text_normalizer.dart`), conservative (no token below 3 chars).
  - `MemoryAliases`: deterministic word/phrase alias table (no LLM) —
    «как меня зовут» / «what is my name» resolve to canonical
    `имя`/`name` tokens; symmetric expansion (query and documents).
  - BM25 (k1=1.2, b=0.75) over text + tags + topics + area, boosted by
    importance, memory level and recency; deterministic tie-break by id.
  - `includeSensitive` filter (sensitive records excluded when false).
  - `KBSearchEngine` untouched — the new API is the preferred entry.

## 0.2.6

- **Write contract for agent UX (issue #6, owner feedback).**
  - `MemoryWriteResult { record, created, matchedBy }` + `rememberNote/
    rememberAnswer/rememberQuestion`: upsert semantics — identical
    normalized text returns the EXISTING record with `created=false`
    (previously the capture guard returned an unwritten record with a
    fresh id, indistinguishable from a real add); tombstone-blocked
    writes report `matchedBy: 'tombstone'`.
  - `previewNote(...)`: dry-run that returns exactly what would be
    stored (enrichment included) with zero writes.
  - `findDuplicate(text)` and `mergeRecords(keepId, dropIds,
    {mergeTags, mergeRelations, appendText})`: dropped ids are tombstoned
    through the ordinary (recoverable) deletion flow.
  - **Sensitive marking**: `sensitive: true` frontmatter flag,
    `sensitive:` parameter on add*/remember*/updateRecord (preserved
    across updates), `MemoryRecord.sensitive`, `list(sensitive: true|false)`;
    the interim `sensitive` free tag also matches (0.2.5 harness compat).
  - `MemoryCapabilities` feature flags (`version: 0.2.6`).
  - The 0.2.6 surface lives in `kb_memory_store_ux.dart` (part-file
    extensions) so the store class stays within its size gates;
    `updateRecord` now awaits the type-specific update before re-applying
    the sensitivity flag (the flag lives in raw frontmatter and is
    re-applied after every re-render).

## 0.2.5

- **CLI fix:** `agent_memory memory recover` was registered but never
  dispatched — a silent no-op (rc=0, zero output). The dispatch case and
  handler are restored (human report + `--json` AC9 audit document) and
  covered by process-level tests against a fixture git repo.

## 0.2.4

- **Git file layer (`MemoryFileMirror`).** The store projects into a plain
  directory as content-addressed per-note files
  (`note/<id>_<fingerprint8>.md`, tombstones under `deleted/`); an edit is
  a rename, and every pass converges the tree to exactly one live file per
  id with the winner's fingerprint (AC12). Boot import (`importFrom`)
  rebuilds the store from a fresh checkout (AC8); tombstone facts come
  exclusively from per-note files — `MEMORY.md` and `DELETIONS.md` are
  derived artifacts, regenerated wholesale and no longer committed.
- **History recovery (`MemoryHistoryRecovery` + `agent_memory memory
  recover`).** Recovers legacy notes from git history (`memory/note`,
  `memory/deleted`) with original content and dates (AC9): tombstoned
  notes are skipped and their tombstones are applied to the store,
  duplicates by id/fingerprint are skipped, and every decision lands in
  the report (restored vs skipped with reasons). `--dry-run` and `--json`
  supported.
- **`MemoryTombstoneStore`.** Tombstone-record + ledger machinery
  extracted from `MemoryDeletionService`; new APIs: `allDeletions()`,
  `applyExternalTombstone()`, `purgeTombstones()` (maintenance GC),
  `unprocessedDeletions()`/`markDeletionsProcessed()` set-difference
  consolidation progress.
- **Lamport clock (`MemoryClock`, items 1-2).** Every store write stamps
  `rev: N` into the record's frontmatter and ticks the local counter
  (`MEMORY.clock`, gitignored); merges observe remote revisions — ordering
  is logical, never wall-clock (E7).
- **Reconcile core (`MemoryReconcile`, pure functions).** Deterministic
  merge over snapshots: a stale add (rev <= tombstone deletedRev) never
  resurrects a deleted note (AC3); higher rev wins; equal-rev divergence
  resolves deterministically by fingerprint and is reported as a resolved
  conflict; tombstone sets merge by union keeping the max deletedRev.
- **Sync seam (`MemoryOpJournal` + `MemorySyncEngine` + `HostedMemoryBackend`,
  item 3).** Write-through offline queue (`queue/ops.jsonl`, gitignored):
  every store write/delete appends an op right after the store write (E1);
  a failed drain keeps the queue — never a silent drop (E4/E5); the
  backend dedups at-least-once pushes; sync = pull → reconcile → apply →
  push, with the tombstone convergence to deleted.
- **Secret redaction (AC6).** `KBSecretRedactionAgent` extended:
  fine-grained GitHub tokens (`github_pat_`), `sk-ant-`/`sk-proj-` keys,
  Slack `xox*`, Google `AIza*`; byte-scan regression test proves the store
  files never contain the secret bytes.
- **Revisit + GC (`MemoryRevisitPass`, item 5).** Explicit-criteria
  maintenance pass: expired `validUntil`, rot-tagged stale records,
  exact duplicates — report-only by default, `apply: true` tombstones via
  the ordinary (recoverable) deletion flow; full removal report with
  reasons (AC5); no age-based expiry without an explicit rot marker
  (owner decision).
- crap4dart updated to 0.32.0: all new code is gate-clean; pre-existing
  structural debt tracked in issue #4.

## 0.2.3

- **Per-record `deleted/` deletion record — concurrent agents can never
  conflict on deletions, and cleanup notices can never be lost across
  branches.** Every deletion now also creates one small deterministic
  file `deleted/<id>_<fingerprint8>.md` (no wall-clock fields): two
  branches deleting the same record produce the identical file (git
  merges them trivially), different deletions are independent files.
  Recording a deletion is only ever a file *creation* — there is no
  shared mutable file and no global `seq` counter anymore.
- **Consolidation progress is a local set difference, not a shared
  cursor.** New `unprocessedDeletions()` /
  `markDeletionsProcessed()` pair: the gitignored `.last_deletions`
  marker (added to `MemoryRepoInit` derivatives, union-safety
  `deleted/*.md merge=union` added to merge drivers) lists the
  fingerprints already fed to the local consolidation. The legacy
  `DELETIONS.md` `consolidatedUpTo` cursor is a global counter that does
  not survive branching — deletions merged in after the cursor was
  written were silently never reported to consolidation (deleted facts
  could resurrect in `MEMORY.md`). `pendingDeletions`/`markConsolidated`
  remain for backward compatibility; `consolidate()` uses the new API.
- `isDeleted` / `hasDeletedText` answer from `deleted/` first, with the
  legacy ledger as fallback for pre-0.2.3 stores; `deleted/` files are
  never rotated, so capture-time deduplication covers the full deletion
  history.
- New real-git acceptance test: independent deletions from two branches
  (each already consolidated locally) merge cleanly, and the deletion
  from the other branch still surfaces for consolidation afterwards.

## 0.2.2

- **Conflict-free deletions (issue #1).** Deleting a record no longer
  unlinks its entity file. On the git-backed file storage a deletion now
  rewrites the file in place as a **tombstone** (frontmatter marker
  `tombstone: true`), so git never sees a file deletion for
  `questions/answers/notes/*.md` and the classic **delete/modify conflict
  that blocked automated rebases cannot occur by construction**. Both
  sides of a merge only ever modify files.
- **Union merge drivers for entity files.** `MemoryRepoInit` now writes
  `questions/*.md merge=union`, `answers/*.md merge=union` and
  `notes/*.md merge=union` into `.gitattributes` (alongside the existing
  `DELETIONS.md merge=union`). The remaining modify/modify case (e.g. an
  update on one branch, a tombstone on the other) resolves line-wise; the
  tombstone marker survives a union merge, so **delete wins
  deterministically** and no rebase/merge ever needs manual resolution
  for memory churn.
- **New `KbTombstoneCapable` interface** implemented by `FileKbStorage`:
  `tombstoneEntity` (rewrite-in-place) and `purgeTombstones` (physical
  removal). `KbStorage.readEntity` on the file backend reports tombstoned
  entities as absent, so all readers (list, search, graph, overview) skip
  them. Storages without the capability keep the previous physical-delete
  behaviour.
- **New `agent_memory memory gc` command** (and
  `KBMemoryStore.purgeTombstones`) physically removes tombstone files.
  Run it only during maintenance when no concurrent agent writes memory:
  purging re-introduces file deletions into git history. The `DELETIONS.md`
  ledger is the durable deletion record, so purging loses no history.
- Tombstoned ids still occupy their index — record ids are never reused
  even after a purge.
- Acceptance coverage with the real `git` binary
  (`test/storage/delete_modify_conflict_test.dart`): tombstone-on-one-branch
  + edit-on-the-other rebases with zero conflicts; delete-on-both-branches
  merges cleanly through the union driver.

## 0.2.1

- **Fix: append-only deletion ledger (critical).** `DELETIONS.md` writes
  are now strictly append-only — a delete or a consolidation-cursor update
  adds lines without rewriting existing content. Previously a
  read-modify-write cycle could (a) clobber the whole ledger when its
  content failed to parse (e.g. an older or foreign format after a
  0.1.x → 0.2.0 upgrade) and (b) lose tombstones under concurrent deletes
  (last writer wins). The ledger is compacted only after growing past
  twice `maxLedgerEntries`, and compaction refuses to touch content it
  cannot parse.
- **`markConsolidated(seq)` is append-only too**: it appends a new
  `consolidatedUpTo:` line (the parser takes the max over all of them, and
  git merges them by union) instead of rewriting the file.
- **New `KbAppendCapable` interface + `KbStorageAppend` extension.**
  Storages with native append (implemented by `FileKbStorage` via
  `FileMode.append`) get atomic-enough appends so concurrent deletes both
  land; other backends fall back to documented best-effort
  read-modify-write. Custom `KbStorage` implementations should implement
  `KbAppendCapable` for the same guarantee.
- **Tolerant ledger parsing**: entries without a `type:` field derive it
  from the id prefix; missing fingerprints are recomputed from the text.

## 0.2.0

- **Git-backed memory.** Memory stores are now designed to live inside a
  git repository: cloning the repo gives every agent the full memory.
  - **Merge-friendly record ids.** New records get
    `<prefix>_<index>_<hash>` ids (`n_0447_a1b2`): the sequential index
    stays, plus a 4-char md5 suffix of the normalized record text (with an
    `answersQuestion` discriminator for answers). Parallel branches that
    allocate the same index produce distinct files that merge by union;
    branches that capture the same text produce the same id and merge
    cleanly. Legacy ids (`n_0001`) remain valid forever — no migration,
    existing stores keep working unchanged.
  - **Deterministic derivatives.** `GRAPH.md` is rebuilt with sorted
    nodes/edges and no wall-clock timestamps — rebuilding from the same
    records yields byte-identical output, so it can stay uncommitted.
    `MEMORY.revision` is strictly local (absent on a fresh clone = legacy
    content-hash path).
  - **Union-mergeable deletion ledger.** `DELETIONS.md` is a formalized
    append-only line log (the conflicting `count:` header line is gone);
    the parser tolerates git `merge=union` output: duplicate lines are
    collapsed by (seq, id), entries are sorted by seq, and the
    consolidation cursor is the max over all headers.
  - **`MemoryRepoInit` + `agent_memory memory init-git`** write
    `.gitignore` (derivatives: `GRAPH.md`, `MEMORY.revision`, `INDEX.md`,
    `.last_maintenance`) and `.gitattributes`
    (`DELETIONS.md merge=union`) into the store directory, idempotently
    and preserving user content.
- **Memory policy documents** in `docs/memory/` — `memory_add_policy.md`
  (durable facts only, the supersede rule: solved problems are deleted and
  re-added, project scope is public), `tag_taxonomy.md`,
  `consolidation_rules.md` — mirrored as Dart string constants in the new
  public `MemoryPolicy` class (sync enforced by tests) so hosted consumers
  can embed them in prompts without file access.
- New public API: `MemoryIdScheme` (allocate/hashSuffix/parseIndex/
  isLegacy/isValid), `MemoryRepoInit` (+ `MemoryRepoInitResult`),
  `MemoryPolicy`.

## 0.1.1

- Export `MemoryDeletionService` (+ `MemoryDeletion`, `MemoryDeleteResult`)
  and `MemoryRevisionService` (+ `MemoryRevision`,
  `ConcurrentRevisionException`) from the public barrels
  (`lib/flutter_agent_memory.dart` / `lib/storage.dart`) so consumers can use
  the deletion ledger (`pendingDeletions` / `markConsolidated`) and the
  consolidate revision contract directly.

## 0.1.0

- **`memory_delete` (safe tombstone deletion).**
  - `KBMemoryStore.deleteRecord(id, {rebuildGraph})` now returns `bool`,
    writes a tombstone into the `DELETIONS.md` ledger, bumps the MEMORY.md
    revision generation, and (by default) regenerates `GRAPH.md`.
  - New `KBMemoryStore.deleteRecordByText(text, {type, rebuildGraph})` deletes
    records by exact normalized text (optionally restricted to
    `question`/`answer`/`note`).
  - New `KBMemoryStore.isDeleted(id)` / `hasDeletedText(text)` ledger queries.
  - Capture-time tombstone guard (`respectTombstones`, default `true`): text
    deleted by one agent process is not re-captured by another.
  - `MemoryDeletionService` is public (ledger access,
    `pendingDeletions()`, `markConsolidated(seq)`); `consolidate()` now feeds
    deletion cleanup notices to the consolidation agent and skips them on the
    next run, so deleted records are not resurrected in MEMORY.md.
  - `MemoryRevisionService` mixes a generation counter (`MEMORY.revision`)
    into revision hashes: a consolidation running while a record is deleted
    fails its conditional write (`ConcurrentRevisionException`) instead of
    writing stale content.
  - Fixed `buildEntityTags` dropping system tags (`#note`, `#source_*`) when
    a note was re-rendered (relations, promote, access tracking).
- **Memory overview public data API** (`lib/src/overview/memory_overview.dart`).
  - `MemoryOverviewService.build({types, area, author, tags, limit})` builds a
    serializable snapshot: record list (`MemoryOverviewEntry`) plus a typed
    graph (`MemoryGraphNode`, `MemoryGraphEdge`, `MemoryOverviewGraph`) with
    scope/timestamp metadata; `toJson()`/`fromJson()` for transport.
  - `KBMemoryStore.overview({...})` convenience method.
  - Edge types: persisted relations (`supports`, `contradicts`, ...),
    `answers` (question↔answer/note), wiki-link `links_to`. Dangling edges are
    dropped so clients receive a self-contained graph.
- **Search hang fix.** `KBSearchEngine.searchByText` LLM stages (tag
  generation, reranking) are now bounded by `llmTimeout` (default 30s,
  constructor and per-call override). On timeout the search degrades
  gracefully to keyword-only matching / pre-rerank ranking and reports it in
  `KBTextSearchResult.warnings`.
- CLI: `agent_memory memory delete` supports `--text` (exact-text deletion,
  `--type` filter) in addition to `--id`; `--no-graph` skips graph rebuild.
- Refactors: `MemoryRecord`, `KBMemoryEnrichment` extracted from
  `kb_memory_store.dart` (public API unchanged).

## 0.0.6

- Web fix: `sqlite_kb_storage` (dart:ffi) is no longer re-exported from the
  package barrels — importing `flutter_agent_memory` compiles for web again.
  SQLite hosts import `src/storage/sqlite_kb_storage.dart` directly.

## 0.0.5

- `KBSearchEngine.searchByKeywords`: public keyword-only search that works
  without an LLM provider (used as the no-provider fallback by hosts).
- Keyword tokenization now keeps Cyrillic (`\u0400-\u04FF`) words.

## 0.0.3

- Published to pub.dev.
- Switched `fa_llm` dependency from git to hosted (`^0.1.0`).

## 0.0.2

- Adjusted dependencies for hosted publishing.
- Updated CI workflows.

## 0.0.1

- Initial release of `agent_memory`.
- CLI with commands: `process`, `regenerate`, `stats`, `search-tags`, `search`, `memory`, `skill`.
- LLM providers: OpenAI, OpenRouter, Ollama (OpenAI-compatible).
- Markdown knowledge base generation (questions, answers, notes, people, topics, areas, stats).
- Agent memory CRUD: add, ask, list, delete, rank, update.
- Memory levels for notes: `raw`, `consolidated`, `concept`.
- Typed relations between notes (`supports`, `contradicts`, `part_of`, etc.) and an Obsidian-compatible knowledge graph (`GRAPH.md` with Mermaid diagram).
- CLI memory subcommands: `relate`, `promote`, `graph`.
- Natural-language search with AI-generated tags.
- Cross-platform install scripts and native binary compilation.
- GitHub Actions workflows for CI, release, and pub.dev publishing.
- Pre-commit hooks with `dart analyze`, tests, coverage ratchet, and duplication gate.
