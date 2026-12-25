# Architecture Decision Records

Each ADR records **one decision, its reasoning, and what it costs** — the "why" behind a
choice that is expensive to reverse.

## Relationship to the spec

`SPEC.md` is the contract; ADRs are the reasoning behind it. Where a rule is normative,
the spec holds the text and the ADR links to it — deliberately, so there is exactly one
copy to keep correct. An ADR that finds itself reproducing a spec table is drifting.

On any conflict, **the spec wins** (per `CLAUDE.md`) and the ADR is stale — fix the ADR.

## Amending the spec

`SPEC.md` changes only with the owner's approval. The order is: audit, propose the
amendment, get approval, implement.

1. Write the proposed edits to a scratch draft and get sign-off item by item. *Then* touch
   `SPEC.md`.
2. Record each item in the open revision's appendix. A new revision opens a new appendix.
3. **Sweep for each amendment's retired wording, not just for stale markers.** An appendix
   item usually quotes the sentence it replaces. Grep for those phrases verbatim, then for
   the noun, then for "proposed for rev", then check ⚠️ markers, OQ numbers and quoted spec
   text. Checking citations alone misses docs that assert the old contract without citing
   anything: rev 7 left three stale comments that way, and rev 8 left the `LedgerError` and
   verb docs stating a superseded throw contract.

The sweep is a manual step. It covers `Sources/**`, `SPEC.md`, this directory, `ROADMAP.md`,
`CLAUDE.md` and `README.md` (M9-PLAN D71), and the four files split out of `CLAUDE.md`:
`TESTING.md`, `TOOLCHAIN.md`, `INTERNALS.md` and `DEMO.md`. Appendices are exempt, because
the body paraphrases and the appendices quote.

- The grep finds candidates, not verdicts. One sweep had nine hits, and five were unrelated.
- Paraphrase retired wording when you correct it. Quoting it makes every later sweep report
  the fixed site again.
- Treat restated counts as targets too. Where a document restates a machine-checked number, it
  must say which copy is authoritative.

## Status values

| Status | Meaning |
|---|---|
| **Draft** | Recorded, still moving. Safe to change without ceremony. |
| **Accepted** | Decided and implemented. Reversal needs a superseding ADR. |
| **Superseded** | Replaced. Kept forever — the reasoning stays useful. |

## Index

| # | Title | Status | Ratifies at |
|---|---|---|---|
| [001](ADR-001-event-encoding.md) | Tagged-JSON event encoding & discriminator registry | **Accepted** (ratified at M9 Phase 4; D-1–D-3 had closed at M4) | M9 |
| [002](ADR-002-identifiers.md) | Identifier design | Accepted | M1 |
| [003](ADR-003-persistence-dependency.md) | Persistence dependency: GRDB behind an internal seam | **Accepted** (ratified at M4 Phase 1, by wiring) | M4 |
