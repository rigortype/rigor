# `method_definers` sits on `Rigor::Reflection` as an engine-facing member, and the `resolve` call-site gate admits `candidate_set`

- **PR:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Issue:** [#3560](https://github.com/rigortype/rigor/issues/3560)
- **Class:** gate-row
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-02

## Background

ADR-119's amendment and `language-server.md` name the function `Rigor::Reflection.method_definers`.
`Rigor::Reflection` is a namespace `public-api.md` lists as public, the drift spec pins its singleton methods
(`REFLECTION_SINGLETON`), and a second spec requires `sig/rigor/reflection.rbs` to cover that list. Separately,
`spec/support/definer_resolution_case_in.rb` fails on any reference to `DefinerResolution` outside `lib/` that is
not a `resolve` call in the three-arm `case/in` shape, which a `candidate_set` call is not.

## Options and trade-offs

- **Where the function lives.** A module outside `Reflection` avoids the public namespace, and contradicts the
  name two binding documents and ADR-136 use. On `Reflection`, it is reachable by plugins, and its value names
  engine-internal types (`DefinerResolution::Candidates`, chain entries), which `public-api.md` says a public
  member must not.
- **The drift pin.** The snapshot row and the `.rbs` line are required for the gate to pass once the method
  exists. `SymbolId`, `MethodDefiners` and the `Candidates` value are `Data` classes, so their members are
  hand-written under the `# sig-gen gap: #1150` marker, as `ClassDeclaration` is in the same file; the coordinator
  asked for the full signature in review round 1, so that the verdicts a consumer branches on are typed.
- **The call-site gate.** Exempting `candidate_set` loosens a gate by one call name. The alternative is to shape
  `candidate_set`'s result as a `case/in` value, which the amendment's A1 (a value with members) rules out. The
  gate exists because `UNKNOWN` and `ABSENT` are truthy; `Candidates` has no decline that reads as an answer.

- **The self-typing ratchet.** The new files called into untyped surfaces and took the Dynamic call share past its
  pin (this PR's own delta was +0.047 points on a master already 0.090 over). The coordinator chose signatures
  over waiting for master: `DefinerCandidates`' functions with the returns sig-gen renders, and a first
  signature for `Scope::ResolutionChain` (typed constructor, readers, predicates, `Entry` and `Mark`). Three
  hand-written points in it: `Entry#name` is `untyped`, since it is nil on an external entry and callers test
  `external?` first, which the engine does not narrow on (`String?` reported eight reads in `lib/`); `self.for`
  carries `# sig-gen gap: #2326` (the chain comes back from a memo Hash); the `Walk` struct members carry
  `#1183`. Typing the chain also made `TopLevelDef.singleton_self_answers?` renderable, so its declared
  `untyped` became the generated `bool` and the `parameter_only` pin of `sig/rigor/inference.rbs` went from 30 to
  29, the direction the gate asks for. The ratchet pins were not moved: the head is 0.353 points better than the
  call-share pin and 0.226 better than the precision pin, and tightening is left to the maintainer.

## Decision

`method_definers` is on `Reflection`, pinned in the drift snapshot, and documented in `reflection.md` and
`public-api.md` as engine-facing and not plugin API. The call-site scanner admits a `DefinerResolution.candidate_set`
call and nothing else new: `public_send(:candidate_set)` and a stored `UNKNOWN` still fail, by two positive
controls.

## To undo

Moving the function means changing the name in ADR-119's amendment, `language-server.md` and ADR-136, and removing
the snapshot row, the `.rbs` line and the `public-api.md` paragraph. Restoring the gate means removing
`candidate_set_call?` from `spec/support/definer_resolution_case_in.rb`, after which
`lib/rigor/reflection/method_definers.rb` fails it.
