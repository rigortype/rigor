# Effects default-on: what the flip changes on real code

Status: measurement note for [#409](https://github.com/rigortype/rigor/issues/409)'s acceptance ("the corpus numbers
recorded in a `docs/notes/` note"), written 2026-12-05 on PR [#3690](https://github.com/rigortype/rigor/pull/3690)
after its first review round. The flip itself, and the rules this round added, are in
[ADR-103](../adr/103-effect-labels.md) WD15, WD18, WD19 and WD20. Local paths are replaced by placeholders.

## Method

Each target was checked twice with the PR's engine, `rigor check --no-cache --format json`, under one configuration
that writes no `effects:` key (the new default, collection on) and one identical except for `effects: false`. The
two diagnostic streams are compared row by row. A run-level row that names the configuration file it was loaded from
(`rbs.coverage.*` at `<config>:1:1`) differs only in that path, and is counted as identical.

## Results

| Target | Files | Rows, `effects: false` | Rows, default | Outside `effect.*` | `effect.*` rows added |
| --- | ---: | ---: | ---: | --- | ---: |
| `spec/integration/fixtures` (no `sig/` read) | 387 | 886 | 886 | identical | 0 |
| Steep `lib` + `sig` (a `rigor-references` copy at `2fb6e64`, 12 signature files carry `%a{pure}`) | — | 156 | 158 | identical | 2 |

The review of the first head (`89dbce736`) measured the fixtures and the redmine survey checkout the same way and
found no difference outside `effect.*`; on Steep it found 11 added `effect.envelope-exceeded` rows and classified
them. This round's head adds 2, and the 9 others are gone:

- 7 of the 9 rows the review read as memoizing readers (`@x ||= …`) are silent, now `mutate.self.memo`, which every
  envelope tolerates (WD20): six `Collection#*_type` rows reaching `Factory#type_name_resolver`, and
  `ModuleContext#class_variables`.
- Both constructor rows (`Proc#initialize`, `Union.build → Union#initialize`), which charged their caller
  `mutate.self` for the object `new` had just allocated, are silent: that write now reaches the caller as
  `mutate.local`.
- The remaining 2 of the 9 memo-shaped rows are the two below; they stay.

What remains is both rows on `Steep::Project::Options#collection_lock` (declared `%a{pure}`), reached through
`load_collection_lock`:

- `io.fs.read` (`Pathname#file?`): the memoized value is a lazy read of the lockfile. WD20 excuses the memo write,
  never what the memoized expression does, so this is the envelope working as specified.
- `mutate.self` (`ivar-write`): `load_collection_lock(force: false)` also writes `@collection_lock = nil if force`.
  That second, unguarded write disqualifies the memo shape, because a forced reload is a state change a caller can
  observe. The rule is deliberately narrow (WD20 § decision 2).

Both are findings on a declaration the Steep authors wrote; neither is a false positive under the rules as ratified.

## Engine cost of the round

`tool/engine_alloc_ab.rb` over the base commit's tree (corpus `e21713949`), run like for like: that corpus's
configuration writes no `effects:` key, so both engines ran the generated `.rigor.effects-off.yml`
(`effects: false`). Base 89,614,199 allocations, head 89,617,369: +3,170 (+0.00%) against a 1.0% band. The cost of
collection itself is WD19's documented figure, not re-measured here.
