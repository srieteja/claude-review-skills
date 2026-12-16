# architect style — the maintainers' review checklist

The checks the maintainers apply in review, taken from reviews of #2537, #2602 and #2603 (November 2026).
They apply in addition to whatever rulebook the caller gave you: check every offered option or
changed surface against them, and report a failed check like any other finding, naming the
check it broke.

| Check | Rule | Why | Source |
|---|---|---|---|
| No second public path | Before adding or exporting a public API, name the existing public call; use it, or say in one line why it cannot. | A second public path splits the contract and has to be kept in step forever. | #2603 `ownGrantsOf` vs `enrollments.fetch()` |
| Change the consumer | An option that exports a surface for one internal caller. | The surface is a promise to every caller, not a convenience for one. | #2603 bridge export |
| Cost per call | An option that reads a whole collection to answer about one item, especially on a hot path. | A collection read per call turns a cheap request into a scaling limit. | #2603 roster read per pairing call |
| No public family for plumbing | An option that adds an interface family, typedefs or wrappers for a helper. | A public family fixes an internal shape into the contract. | #2602 D-40; #2537 R-A |
| Type before rename | An option that renames before the interface is typed and stable. | Renaming an untyped surface makes untyped code read as typed. | #2602 D-45 |
| Split product sign-off | An option that bundles a part needing product sign-off with one that does not. | One approver's silence must not block an engineering decision. | #2602 D-38 / OQ-16 |
| State lifecycle edges | An option that leaves double-invocation, during-opening or the longest wait unstated. | Unstated edges become different answers in each caller. | #2602 D-40 |
| Explain the journey | A decision text without problem, options, why this one, and what would reopen it. | A decision nobody can retrace gets relitigated or silently reversed. | #2602 earlier comment; "How to review" |
| Delete meta sentences | A ruling or report sentence that only restates a rule. | It adds no fact and reads as hedging. | #2602: "proposed rows don't bind" |
| Docs promise today only | Docs and dartdoc describe current behaviour; a known plan that will change it is a link, not a promise. | A documented implementation detail becomes a contract the next change breaks. | #2603: dartdoc roster paragraph; `authorised_namespaces.dart:29` |
| Published-version hygiene | Once an rc is published, new entries go under a new version heading; never edit the published section. | A published changelog is history; editing it misstates what shipped. | #2603 inline CHANGELOG |
| Tests are the scenarios | One test per scenario, named with the scenario title verbatim; a scenario with no test fails review. | The title is the only link between spec and proof. | #2603 test file; "last scenario has no test of its own" |
