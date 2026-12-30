# Measuring Rigor

Read this when a task measures something: running the engine against an external project, comparing
diagnostics before and after a change, benchmarking, or probing what the engine inferred. It is the
conditional detail pointed to by `AGENTS.md`.

The recurring failure in all of it is a **confident wrong answer** rather than an error, so each
section below is written around the mechanism that produces one.

## Running against a survey project

Validation targets live under `~/repo/ruby/rigor-survey/` as separate repositories analysed *as
data* — the engine is never added to their `Gemfile`. Onboarding one follows the
[`rigor-project-init`](../../skills/rigor-project-init/SKILL.md) workflow.

Two things make the invocation non-obvious. The engine and its native `rbs`/`prism` gems resolve
only inside this repo's Flake shell and bundle, so the call always goes through `bundle exec`; and
baseline paths and config discovery are both cwd-based, so cwd must be the *target*. Running from
the Rigor repo instead writes `../rigor-survey/...` into `.rigor-baseline.yml`, those paths never
match the diagnostic stream, and the baseline silently suppresses nothing.

```sh
nix develop --command bash -c '
  cd ~/repo/ruby/rigor-survey/<project> &&
  BUNDLE_GEMFILE=<rigor>/Gemfile bundle exec <rigor>/exe/rigor <subcommand>'
```

From a worktree, substitute the worktree in all three places once its `vendor/bundle` exists.

**Choosing a target.** Few targets ship their own RBS (9 of 53 had a `sig/` when counted on
2026-10-15), so a change gated on project-declared RBS is barely exercised by a default sweep; pick
for it deliberately.

- `dependabot-core`, `mangrove` and `strap` are real Sorbet/Tapioca apps, the best ground for
  `rigor-sorbet` false positives. Harden the mainstream idioms (sigils, `T::*` generics, `attr_*`
  sigs, generated DSL modules) before exotic ones. `dependabot-core` carries 13 MB of RBI, so analyse
  subsets with `rbi_paths: []`.
- `textbringer` ships 52 handwritten RBS files. Once a project's own types are typed, its coverage
  ceiling is its RBS completeness: pushing past it surfaces RBS-gap false positives, not precision.
- `redmine` needs `RUBYOPT=-I<dir>/rigor-ext` for its private plugin. `mastodon` ships
  `db/schema.rb`, so it never reached the ActiveRecord string-retention cliff `redmine` did.
- The serializer targets (`alba`, `typelizer`, `protobufable`, and the alba-using apps
  `conference-app`, `pages`, `swapmyvote`, `sponsor-app`, `spree`) ship no `.rigor.yml`: pass a config
  from a scratch directory with `--config` and a scratch `cache.path`.
- `gitlab` is a blobless partial clone. A pull that the remote aborts can leave tracked files deleted
  with `HEAD` unmoved; `git restore --worktree --source=HEAD` on those paths repairs it, and
  `git status` after every pull shows whether it happened.

**A target under measurement is exclusive state.** Its `.rigor.yml`, `.rigor/cache` and
`.rigor-effects.yml` live in the target's directory, and `rigor effects update` writes into cwd. Two
agents on one target corrupt each other silently: in August 2026 an agent writing a manual chapter
used the same checkout for real CLI output, wrote its own `.rigor.yml` and deleted `.rigor/cache`
mid-run, so a whole interleaved A/B batch ran cold under both arms and was void. Give every agent that
runs Rigor in a target its own target, measuring or not, or have it `rsync` a private copy first, and
say so in every brief: agents do not know about each other. When a collision is found late, rerun the
batch rather than trust it.

## Corpus before/after diff

To claim "no new firings across the corpus" for an engine change, the SAME engine must analyse each
target twice. Do not use a `git worktree` checkout as the baseline arm: its bundler cannot
materialise gems for that worktree's `Gemfile` path, so every baseline run errors to empty JSON and
reports a bogus `base=0`. Toggle the changed file in the working tree instead — save the HEAD and
changed versions, run all targets on each, diff the diagnostic sets per target, and wrap the whole
thing in a `trap restore EXIT`.

Attribute each delta to a sub-change rather than to the branch. In your own worktree, with the change committed,
set `base=$(git merge-base HEAD origin/master)`, `git checkout "$base" -- <files the sub-change modified>` and `rm
<files it added>`, check that `git diff --stat HEAD` lists exactly that sub-change, re-run only the affected
targets, and restore with `git checkout HEAD -- <files>` under the same `trap … EXIT`. Never `git stash` for this:
the stash stack lives in the `.git` every worktree shares, so a pop can take another session's work. When each
sub-change is its own commit, [`tool/engine_diag_diff.rb`](#diagnostic-differential-across-commits) `--base
<parent> --head <commit>` needs no toggle at all. A new always-falsey or always-truthy cluster under a precision
change usually means a **stale-fold family upstream**, not a defect in the change — find or file the
family before blaming the lever.

**Know what the sweep does not exercise.** `signature_paths` defaults to `nil`, which means
auto-discovery: a target's `sig/` loads whether or not the config names it, so adding
`signature_paths: [sig]` changes nothing. Of the 34 checkouts the 2026-12-06 consult ran (listed under
"Surface-write census" below), 33 have a `sig/` on this machine (recounted 2026-12-09; kaminari has none),
but only 4 track it upstream (alba, conference-app, herb, textbringer). The other 29 hold an untracked
`sig/` an earlier `rigor sig-gen --write` produced, so a sweep over them reads Rigor's own past proposals:
a sig-gen change moves their diagnostics only after `sig/` is regenerated, on a private copy, by both
engines. "Zero new diagnostics across the corpus" is still close to vacuous for any change gated on a
*project-declared* ancestor the generated `sig/` does not happen to declare. Such a change needs a
targeted fixture that forces the condition.

A spec that cannot reproduce a corpus fold is a pin, not a regression catcher — some folds need the
target's full class context. Say so, and let the corpus run with its exact command and counts be the
evidence rather than faking discrimination with a fixture that cannot fail.

## Diagnostic differential across commits

`tool/engine_diag_diff.rb --base REV --head REV [--corpus REV | --corpus-dir DIR] [--target PATH] [--rule RULE]
[--require-rows-in PATH:N] [--require-files N] [--adjudication FILE | --advisory]` (`--target` repeats; with none, the corpus configuration's `paths:`, falling back to `lib` only when it names none, and the run's first line says which) archives each engine whole (`lib data plugins`), runs each in a fresh process over one corpus,
and prints the diagnostic rows the head removed and added, keyed by path, line, column, rule and message. It exits
non-zero when a removed or added row of `--rule` is not in the adjudication file (a YAML list of `{base, path,
line, column, message, verdict, reason}`, `base` being the merge-base sha the run prints: `fp-silenced` or `tp-lost` for a removed row, `named-mechanism` for an added one,
as ADR-119 WD2 allows a new firing only for a mechanism the change names), when an entry for the current base matches no row (entries for another base are ignored, so a landed change's go
dormant), when an entry sits under a floored path, or when a floor (`--require-base-rows N`,
`--require-rows-in PATH:N`, held in the base and the head; `--require-files N`, the files each engine found) is not met. Both engines run under this checkout's
`Gemfile.lock` and the corpus's configuration, so a dependency or configuration change in the head can make the base
run fail loudly rather than compare. Use it, rather than a flag or an in-tree copy of the old rule, for any "no new firings,
every removal adjudicated" claim: a frozen copy still reads the live scope and tables a change moves, and would
agree with the change by construction. Pass the merge base as `--base`; a survey checkout goes in as `--corpus-dir`.
Both arms use `--no-baseline`: a corpus baseline would otherwise hide the rows being compared; with `--rule`, the summary also reports each arm's reach before that filter, and it warns when either arm has no diagnostic rows.
CI's `Arity differential` job runs it over `spec/integration/fixtures/arity_differential/` and
`spec/integration/fixtures/declaration_witness/` for the `call.wrong-arity` rule (ADR-119 WD2, `SourceArity`'s
decision point) on every PR that changes code, with the floor held by the `survivors/` shapes; the lane-2 corpus run
is the same command with the survey checkouts.
CI's advisory `Mastodon diagnostics` job runs it with `--advisory` over Mastodon, at the tag and configuration in
`data/oss-sweep/`, on every ready PR that changes code: it lists the changed rows in the job summary (200 of each kind at most; the log has all) and warns, fails only when an
engine run fails or either engine found fewer files than `--require-files`, and skips a PR whose `lib`, `data`
and `plugins` are unchanged. Both engines run on the PR's `Gemfile.lock`, so it never shows what a gem update changes.

## Typing census across commits

`tool/typing_census.rb --base REV --head REV --corpus-dir DIR [--target PATH]... [--classes REGEX] [--json FILE]` archives
each engine whole, runs each in a fresh process (`rigor check --no-cache --workers 0`) with a module prepended over
the user-method rung (`CallLadder::UserMethod.infer`, or `ExpressionTyper#try_user_method_inference` in an engine from
before ADR-116 WD12's slice S6), and prints the (class, method) pairs the base typed at least once and the
head never does, with the typed and untyped call totals of each side. It is ADR-119 WD7(f)'s "census of reads
answering `Dynamic`" for the instance typing site, taken from the engine's own scopes. Run it with `bundle exec`, one
heavy job at a time.

## Ivar nil census

`tool/ivar_nil_census.rb [--json FILE] CORPUS_DIR TARGET...` runs this checkout's engine in one process
(`rigor check --no-cache --no-baseline --workers 0`) with a module prepended over the class-ivar pre-pass, and prints,
for each class ivar a method reads before any write, whether the read-before-write gate added `nil`, took a
constructor write, or took the ADR-58 WD3 credit for a same-class call from `initialize` (#4011). A Prism pass over
the same files counts the construction paths each ivar-writing class defines (`initialize`, `initialize_copy`, a
singleton method calling `allocate` or `new`). It measures one engine; compare two with `tool/engine_diag_diff.rb`.
Run it with `bundle exec`, one heavy job at a time. The 2026-12-17 figures are in
[`20261217-ivar-construction-path-census.md`](../notes/20261217-ivar-construction-path-census.md).

## Surface-write census

`tool/surface_write_census.rb [--rows] [--json FILE] PROJECT_DIR...` counts the sites of a checkout that can write a
method table or an ancestor list, by what the text says of their target and payload
([ADR-137](../adr/137-surface-writes.md)). It parses with Prism and runs no engine, so it reads a survey checkout in
place and is not a heavy job. It answers "how common is this channel", never "what does Rigor answer": its classes
are the census's own coarse ones, not the rows the engine files, and a constant resolves by suffix against the
project's own declarations. `--rows` lists the sites with no bound.

ADR-137's figures (7,227 sites, of which 26 are `top × every` in 8 checkouts) are over the 34 survey checkouts
the consult of 2026-12-06 ran, at the revisions checked out that day: alba, concurrent-ruby, conference-app,
dependabot-core, erubi, faraday, haml, hamlit, herb, jbuilder, kaminari, kramdown, liquid, mail, marcel, mastodon,
net-ssh, oj, pages, parser, protobuf, pycall, rbnacl, redmine, rgl, rubocop-ast, slim, sponsor-app, spree,
swapmyvote, tdiary-core, textbringer, typelizer and yard. The survey directory held 14 more that the consult did
not run: the two largest (gitlab, rails), the algorithm and benchmark collections
(Algorithms-and-Data-Structures-in-Ruby, Data-Structures-and-Algorithms-in-Ruby, JSONSerializerBenchmarks, Ruby,
ac-library-rb, algorithms), and hexlet-basics, mangrove, numo-narray, ox, protobufable and strap. Over all 48 the
tool counts 38,073 sites, 27,922 of them gitlab's, so a figure quoted without its checkout list says little.

## Inline-RBS reader differential

`bundle exec ruby tool/inline_reader_diff.rb [--require-magic-comment] [--json FILE] PROJECT_DIR...` runs the
`rbs-inline` plugin's synthesizer under both readers ([ADR-141](../adr/141-builtin-inline-rbs-reader-default.md)
WD6), the gem and the built-in `RBS::InlineParser`, over every `.rb` file of a checkout, and prints per file which
reader contributes, the built-in facts the gem does not declare (`builtin-new`, each a wrong fact on one side to
adjudicate), the gem facts the built-in left out (`gem-only`), the built-in notices and either reader's error, then
a summary with notices counted by kind. Facts are normalised by `InlineReaderDiff::Facts`, which the WD6 gate
(`spec/integration/plugins/rbs_inline_reader_differential_spec.rb`) calls too. It runs no engine and writes nothing,
so it reads a survey checkout in place; run it at an `rbs` or `rbs-inline` bump and at release prep. It does not say
what the engine does with the text: a dropped annotation can still move a diagnostic, and a class can fail to build
on text both readers render alike, so pair it with `rigor check --no-cache --no-baseline` on a private copy under
each reader (`reader:` in the copy's configuration). The first run is
[`docs/notes/20261207-inline-reader-flip-survey.md`](../notes/20261207-inline-reader-flip-survey.md).

## Probes that lie

- **The run-result cache (ADR-45) serves an unanalyzed result.** A probe reads "No diagnostics" in
  0.2 s and the bug looks fixed. Use `--no-cache` when adjudicating; a suspiciously fast wall time
  is the tell. `coverage --protection` has no cache flag but still reads the target's `.rigor/cache`,
  so clear it between A/B protection runs.
- **`rigor type-of` is not `rigor check`.** It builds an environment without the plugin registry (so
  no rbs-inline source-RBS synthesis), it parses a single file with a single-file scope index (so
  every cross-file declaration reads `Dynamic[top]` — `class Foo` coming back `Dynamic[top]` is the
  tell), and it cannot see discovery-seeded joins (so a both-arms-`Dynamic` A/B proves nothing).
  A cross-file `def` is not merely absent but can be overridden: a `pre_eval:` patch on an ancestor
  types the call even where another file's nearer `def` wins under `check` (#1708).
  Attribute check-path behaviour with `check --no-cache --workers=0` plus a same-file positive
  control.
- **`check` does not load stdlib RBS the project never required**, so `Time.now` is `Dynamic` under
  `check` while `type-of` resolves it to `Time`; a control built on `Time` exercises the decline path
  instead of the one you meant.
- **A literal-built collection folds to a shape carrier.** `["a", "b"].map { … }` is a tuple, so
  `.first` resolves through shape dispatch and never reaches the RBS overload under test — use a
  genuine nominal source when the tier under test is RBS dispatch.
- **`BUNDLE_PATH` is the relative `vendor/bundle`**, so a Flake command with cwd outside the repo
  falls back to host gems and dies on a native-extension mismatch. `BUNDLE_GEMFILE` does not fix it.
- **`rigor check` is only an oracle for the tree it was loaded from.** `exe/rigor` puts the `lib/`
  beside it first on the load path, so the path you typed picks the engine, not the branch you are
  on: `<main clone>/exe/rigor` run from a worktree analyses `master`, and a bare `rigor` outside
  `bundle exec` runs whatever release is installed on the host. Neither errors, and every one of them
  prints the same `--version`. A spec-style `Analysis::Runner` harness in the worktree and a CLI
  resolved this way then disagree on exactly the behaviour the branch changes, and "the CLI is silent
  where the harness fires, even with `--no-cache`" reads as an engine or worker-pool gap. It is not
  one: a same-tree `Runner`, `check --no-cache --workers=0` and `--workers=2` report the same
  diagnostics (#1029's fixtures, cold and warm). Before diffing the two, prove they share a tree —
  `bundle exec ruby -e 'require "rigor/cli"; puts $LOADED_FEATURES.grep(%r{rigor/cli\.rb$})'` under
  the same `BUNDLE_GEMFILE` — or add a control call that only the branch answers.

- **Steep reads inline `.rb` annotations only under `check "lib", inline: true`** in the Steepfile.
  Without it every class is `Ruby::UnknownConstant` and a clean run measured nothing; prove binding
  with a control (a body returning `1` under `-> String` must report).

The rule that covers all of them: **when a probe says "no", prove the harness can say "yes" first.**
Pair every silence probe with a control that must fire. A fixture built on an undefined class name
cannot distinguish "correctly declined" from "never analysed" — both read as silence.

## Specs and gates that pass without checking

The same failure inside the suite: a green example that would stay green with the fix removed.

- **A spec that fails on mutation can still assert nothing of value.** Raising-only checks
  (`not_to raise_error`), `status.success?`, and standalone single-file `*_cold_load_spec.rb`
  `require` pins fail when the fix is removed, yet leave the stated behaviour (e.g. surviving
  diagnostics, inferred types, emitted RBS) unverified.

- **Prove a gate by mutating what it protects**, never by reading it; reading shows what the author
  intended. A mutant must live in the tree rspec loads: `spec/spec_helper.rb` puts its own `../lib`
  first, so mutating a copied `lib` and running rspec from another checkout tests the original.
- **A load-time `Dir[]` that generates examples can generate none**, and zero examples is zero
  failures. Assert non-vacuity explicitly, as `spec/docs/plugin_io_boundary_spec.rb` does. A floor
  with slack (`>= 15` of 20) suits only a corpus that grows; on a static one any file can go green.
- **The same `Dir[]` can generate too many, and then the gate answers per machine.** Where a tree
  keeps ignored artifacts beside the content a gate is for, a glob admits them. #3213: a glob over
  `.pi/` took in 25 pages from `.pi/npm/node_modules/`, five with links their package does not ship,
  so `make docs-check` failed on a clone that had run the pi install and passed in CI, which checks
  out without it — two review rounds and a full CI run green on a commit that was red on the author's
  machine. Take corpus *membership* from the index (`TrackedFiles.call`,
  `spec/support/tracked_files.rb`, which carries the `-z` / byte-exact / hook-environment reasoning);
  content still comes from the working tree, which is the point of a pre-push run. For a tree that
  also holds uncommitted drafts worth catching, the next bullet and #3214 hold the open choice
  between that and merely excluding ignored paths.
- **Not every local-only failure is that bug**, and most gates here read the working tree on purpose:
  `make lint`, `check`, `coverage` and a dozen `spec/docs/` corpora walk a directory, and
  `bin/verify-changed` checks whitespace on untracked files, so that a new `docs/` page with a dead
  link is caught before the commit rather than after. Two more that answer differently by design and
  are not defects: the `references/ruby` examples in `spec/docs/c_effects_raises_gate_spec.rb`, which
  execute on a clone that has run `make sync-references` and `skip` in every CI job, and the Nix devShell,
  which CI never runs at all (it builds the package instead) — `AGENTS.md` § "Validation" answers
  that one with a local `make verify`. Shell scripts have no linter on either side: nothing runs
  `shellcheck`, and `ci.yml`'s `skip_re` puts `.sh` and `bin/`'s bash scripts outside code detection.
  A PR that changes only such files runs the specs that use scripts (`make script-check`) in the
  docs-check job, and a script no spec uses is gated by nothing. That is accepted, not an
  oversight; it is also the reason a script change is reviewed by reading it. Keep gates only one side
  can run few, and verify such a gate *executed* before believing it
  ([`rigor-worktree`](../../.claude/skills/rigor-worktree/SKILL.md)); do not read their asymmetry as
  the bug below.
  The bug is narrower: the same gate, on the same content, executing in both places and returning two
  verdicts. Where a tree holds ignored artifacts beside the content a gate is for, excluding ignored
  paths says that more precisely than taking only tracked ones, and #3214 holds the corpora where the
  choice is open.
- **A gate that cannot build its corpus reports nothing, and a green run looks the same.** Both of
  these raise at load time, which costs every example in the file, the unrelated ones included:
  interpolating a byte-exact path into a message holding a non-ASCII character
  (`Encoding::CompatibilityError`), and `File.read` on a path the index holds and the working tree
  does not (`ENOENT`). Scrub what a person reads, skip what is not there, and let the floors report
  the loss.
- **A guard that keeps breaking is usually a bad proxy**, not a missing case. Replace the proxy with
  the real check (`Prism.parse` for "does it parse") rather than adding one rule per spelling.
- **A spec rewrite is verified by comparing payloads**, the sources each example analyses, not
  example names; a `--dry-run` diff pins only the count and numbering.
- **Inline RBS `-> A | B` is a parse error** (`unexpected token for method type`). The run only prints
  the error, so every "no diagnostic" assertion passes. Write `-> (A | B)`
  and pair each "no mismatch" example with a control that must fire under the same signature.
- **A bare `analyze(source)` never widens project discovery**, so census- or seed-dependent
  behaviour answers differently than in a project run (the example is at `RunnerHelpers#analyze`).
  Use `analyze(files: { "code.rb" => source })` for anything the pre-pass seeds.
- **A child Ruby inherits `bundler/setup`.** The suite's `RUBYOPT` and the `gemspec` line in the
  `Gemfile` define `Rigor` in the child before it runs, and clearing a few env vars does not undo it.
  Spawn through `RubyRun.capture` (`spec/support/ruby_run.rb`) or `Bundler.with_unbundled_env`.
- **A decline assertion (`to be_nil`) passes on any construction error**, which also yields nil.
  Pair it with the neighbouring case that must succeed.
- **A local formatter hook can rewrite the `.rb` file you just edited.** `.claude/settings.json` is not
  tracked, but a local one may run `rubocop --autocorrect` after each Edit or Write of a
  `.rb` file, and even safe-only autocorrect changes what a fixture says: multi-line `->(x) do`
  becomes `lambda do |x|` (`Style/Lambda`), `/a\-b/` loses its escape
  (`Style/RedundantRegexpEscape`), and void literals and unused assignments are deleted
  (`Lint/Void`, `Lint/UselessAssignment`). The mangled code still runs and still passes. Under an
  earlier RuboCop the `*` was stripped from `tuple(*Array.new(65) { … })`, leaving a one-element
  tuple, so the example tested a shape decline instead of the 64-pair limit it claimed, and shipped
  that way (fb4aca115); `Lint/RedundantSplatExpansion` still strips `tuple(*[a, b])` and
  `[*Array.new(n) { … }]`. Write syntax-sensitive fixtures and repros through a shell heredoc (or as
  `.txt`, then copy), re-read the region after any Edit or Write of a `.rb` file, and prefer a
  construction with nothing to strip (`Rigor::Type::Tuple.new(array)` over `tuple(*array)`).
- **A failure that passes when its file runs alone is spec order.** Rerun the pair with `--order
  defined` to find the spec that polluted shared state; v0.4.3's `lens_spec` failed only after a spec
  that required the plugin directly, which left the plugin loader's gem-to-id memo unrecorded.

## CRuby-oracle row states

A harness that asks Ruby for the truth runs each row's program under CRuby (the witness) and under the
engine, and reports every row in one of three states (H-F0, #3554):

- `sound`: the engine's answer admits what Ruby computed;
- `stale(#N)`: it rejects it (a finding on correct code, or a type Ruby refutes), and open issue #N
  tracks the mechanism;
- `withheld(rule)`: it admits it only because the named rule gave up the precise fact.

The harnesses stay separate; each tests its own observable. What they share is
`spec/support/oracle_rows.rb`. A harness keeps its rows and their pinned states in
`spec/fixtures/oracle_rows/<harness>.yml`, loads them with `OracleRows.load_harness`, and its spec
proves every pin against both runs. The helper fails a row whose state is spelled any other way, a
`stale` row naming an issue `spec/fixtures/oracle_rows/registry.yml` does not hold open, and a
`withheld` row naming a rule the registry does not list. A harness spec must also prove it ran:
that the witness reached the program's end, that the engine analysed the file (a sentinel it must
report), and that each `stale` row really disagrees. The first adopter,
`spec/integration/mut_soundness_matrix_spec.rb` (135-M0), shows each. A `withheld` row's rule is an
attribution by the row's route, checked only against the registry's list: no harness asks the engine
which rule floored the answer.

One harness asks Ruby and keeps its rows elsewhere: `spec/integration/optimistic_doubt_matrix_spec.rb`
(#3773 S1) runs a program per carrier under CRuby on a real miss and under the engine, and pins a letter
per cell in the spec itself, grouped under "flip these when" comments, in five states of its own (held,
leak, proof, over-declined, blind). It is outside `spec/fixtures/oracle_rows/` and outside the published
count below; a leak there corresponds to `stale(#N)`.

A harness of correct programs reads every finding as a disagreement. One that also holds positive
controls cannot: `spec/integration/run_point_matrix_spec.rb` (ADR-138 R0) judges each finding against
the witness (`spec/support/run_point_matrix.rb`), so a `sound` row may fire when Ruby confirms the
finding, and such a row is marked `control: must-report` and fails when the engine goes silent.

The registry is the network-free copy of "this issue is open", so it needs keeping current:

- `spec/tool/oracle_rows_spec.rb` fails on a pinned issue no `stale` row cites and on a listed rule no
  row names, so the PR that flips a row to `sound` drops the issue with it;
- a PR that closes an issue `registry.yml` pins runs `tool/oracle_rows.rb --check-issues` and repins
  the rows citing it, in the same PR;
- an issue closed for another reason (a duplicate, a re-scope) leaves a pinned issue that is no longer
  open. `nix develop --command ruby tool/oracle_rows.rb --check-issues` asks `gh` about every pinned
  issue and exits 1 naming the closed ones and the rows citing them: re-point each row to the open
  issue that now tracks its mechanism, or to #601 for a content-fact row with none.

**The published count.** `ruby tool/oracle_rows.rb` prints the pinned states by state and by harness
as a Markdown table. It runs nothing: the counts are true because CI holds every pin. Release prep
runs it with `--check-issues` and puts the table in the release PR's body
([`rigor-release-prep`](../../.claude/skills/rigor-release-prep/SKILL.md)), so each release states
the false-positive corpus as one number per state and harness. The total counts only Ruby programs:
a harness whose file names a `witness` other than CRuby (`slot-landing-sites`, whose rows are engine
sites compared with the `SlotLanding` kernel) is printed on its own line after the total and is not
added to it.

## Shell commands that answer wrong silently

These hold for any shell work, not only measurement; `AGENTS.md` points here. The command runs and its
output looks right, but it acted on the wrong input or measured the wrong thing.

- **When the agent shell is zsh** (`$ZSH_VERSION` is set):
  - an unquoted `$VAR` does not word-split, so `for f in $FILES` iterates once and `rspec $FILES` gets
    one argument; use an array or `${=VAR}`;
  - `${PIPESTATUS[0]}` is empty (zsh's is `$pipestatus`, 1-based); run the guarded command unpiped and
    test `$?`;
  - `"$B:lib/path"` applies the `:l` modifier and eats a letter; write `"${B}:lib/path"`;
  - an unquoted glob in an argument (`--include=*_spec.rb`) aborts with `no matches found`, so
    `files=$(…)` comes back empty and a later `rspec $files` runs the whole suite; quote globs meant for
    the tool and guard `[ -n "$files" ]` before a targeted run;
  - `echo ===` fails; quote it;
  - a multi-line snippet written for bash runs as written only under `bash -c` or from a script file.
- **`cmd | grep -q` under `pipefail` reports no match on large inputs**: grep exits at the first match,
  the producer dies of SIGPIPE (141), and the pipeline fails. Use `grep … >/dev/null` or `grep -c` so
  grep drains its input (#2150 hit this in `verify-changed`).
- **`pgrep -f PATTERN` inside a wait loop matches the loop's own shell.** The agent's Bash tool runs
  the whole command line under `zsh -c`, so `until ! pgrep -f "bin/lane-push"; do sleep 5; done` finds
  its own process and never exits. On 2026-11-10, 16 such loops left behind by lanes and reviewers were
  still polling 4 to 26 hours after the work they waited on had finished. The same applies to
  `while pgrep -f "make verify-changed"`. Instead, wait on the command itself by running it in the
  background and letting the harness notify you, poll for its output file, or use a pattern that cannot
  match the loop's own text, such as `pgrep -f "[b]in/lane-push"`. Bound any loop with an iteration
  cap.
- **`rg -r` is `--replace`**, not recursive: `rg -rn PATTERN` rewrites every match to the literal `n`.
  rg is recursive by default.
- **An unquoted heredoc runs every backtick span** in the script as a command, so a Python or Ruby
  edit whose strings hold Markdown code is mangled before it runs. Quote it (`<<'EOF'`) and pass values
  through the environment.
- **`timeout N` must wrap the command inside `--command`**; wrapping `nix develop` itself lets the
  shell setup eat the budget.
- **Never run `mise` as a read-only probe** (`mise ls`, `where`, `current`). On the maintainer's machine any
  mise command can auto-prune superseded tool versions from the global config; read mise's files and
  install directories instead, or use a throwaway `MISE_DATA_DIR` and `MISE_CONFIG_DIR`. A lane or reviewer
  brief that may touch mise says so.
- Inside the Flake, `sed` is GNU sed (see [`parallel-lanes.md`](parallel-lanes.md)).

`gh` traps are in [`contribution-flow.md`](contribution-flow.md) § "GitHub and git traps".

## Controls, benchmarks and the instrument

- **Search for a prior measurement before publishing one.** `docs/notes/` and the
  [`rigor-prior-art`](../../.claude/skills/rigor-prior-art/SKILL.md) skill answer "have we measured
  this before?", and reconciling against an existing number is what distinguishes a finding from an
  artifact. Name the commits that could even explain a delta.
- **Non-overlapping ranges are not a control.** `max(off) < min(on)` shows the reps separated under
  whatever conditions prevailed; it cannot tell a real effect from a host artifact that was steady
  across the batch.
- **A phased A/B confounds phase with treatment.** "Run every project on one arm, then switch and run
  them all again" has reported a 45 % regression that did not exist; re-running the same code with
  the arms alternated rep by rep, each with its own cache directory, showed a 34 % improvement. The
  phase boundary and the treatment are perfectly confounded in the phased shape, and the correct
  form costs only a few extra file copies.
- **A cost harness needs a zero-work guard more than it needs precision.** A config's relative
  `paths:` resolve against the config file's own directory, so variant configs written to a tmpdir
  analysed nothing, finished in 0.18 s and reported an improvement. Both arms must analyse a positive
  and identical file count, or the run aborts.
- **Wall time is noise; allocations are the signal.** Running heavy projects back to back throttles
  later ones. A perf hypothesis is decided by the deterministic allocation delta plus held
  diagnostic counts.
- **Allocations do not see retention, and the reported `Memory peak` sees it only in a sequential
  run.** A memo that never frees what it caches is invisible on the allocation axis: bounding
  `ExpressionTyper#class_graph_buckets` to one slot dropped 28.7 MB of held heap and moved `lib`
  allocations by −368 objects, i.e. nothing. The two RSS readings to hand are worse than merely
  noisy. `RunStats.peak_rss_bytes` has no `/proc` on macOS and falls back to `ps -o rss=` — CURRENT
  RSS of THIS process, read on first use: straight after the analysis, before any `--coverage` scan or
  output (#1529) — and `Runner::PoolCoordinator` analyses every slice
  in a forked child, so under `--workers=N` the figure cannot see a worker's retention at all: the
  same A/B that separates cleanly at the default `parallel.workers: 0` reported ~257 MB on both arms
  at `--workers=4`. `tool/bench.rb`'s `peak_rss_kb` is `nil` off Linux, so a local `make bench-perf`
  gates wall and allocations while the Linux CI run also gates RSS (`rss_pct` in
  `bench/thresholds.yml`). Decide a retention hypothesis on what the run still HOLDS instead:
  analyse in-process with `--workers=0`, then `GC.start(full_mark: true, immediate_sweep: true)` a
  few times and read `GC.stat(:heap_live_slots)` and `ObjectSpace.memsize_of_all`
  (`require "objspace"`). Those two hold to a few hundred slots and 0.2 MB across reps — two orders
  of magnitude inside the effect — where the reported `Memory peak` spans ~7 % per arm and needs
  most of a dozen alternated reps to separate 5 %. A retention change also wants its own spec: the
  answers stay correct and only the residue differs, so no diagnostic assertion can fail. Pin the
  storage shape (`spec/rigor/inference/class_graph_memo_slot_spec.rb`) and check the spec fails
  against the unbounded arm before trusting it.
- **An engine A/B already exists.** `tool/engine_alloc_ab.rb --base REV --head REV|WORKTREE` runs two engines
  over one frozen corpus (the base's tree by default), each in a fresh process with a load-path proof, and prints
  the allocation delta; CI runs it on every engine PR as the advisory "Engine allocations" job. Reach for it
  before building arms by hand, and pass the merge base as `--base`: `origin/master` charges a branch with every
  engine change merged since it was cut. For a question it cannot answer (another corpus, a CPU profile), build
  arms as it does: `git archive` each engine's `lib data plugins`, and run from the repository root so the
  bundle resolves. It is not steady to a few hundred objects: five runs of one base engine over `lib` spanned
  about 15,000 objects of 201 million (2026-11-19, #3364). For a change expected near zero, run it three times
  and report the range, not one delta.
- **Wall is decided on CI Linux, not here.** The "Engine wall A/B" workflow (`engine-wall.yml`,
  `tool/engine_wall_ab.rb`) alternates two engines in ABBA order off this host and reports whether their
  ranges separate beyond chance: two runs per arm separate a third of the time with no difference at all, so
  the verdict needs five per arm. `bench/README.md` has the dispatch line. A local wall A/B is a smoke test.
- **Warm and incremental latency has its own harness.** `tool/engine_warm_ab.rb`, dispatched on Mastodon by
  `engine-warm.yml`, times null, leaf-edit and hub-edit runs for the default cache and `--incremental`. It checks
  that each edit run was a miss and each incremental run warm, and compares each warm answer with a plain
  `--no-cache` run. Two traps it was built around: `--incremental --no-cache` is a cold full analysis that neither
  reads nor writes the incremental snapshot or the run-result slot (#1525), so it is a valid oracle for a warm run
  but says nothing about warm latency; and `--verify-incremental`'s "N/M files re-analyzed" is a fixed half
  of the tree, not an edit's closure (#1526). For the same reason a plain `--verify-incremental` OK proves
  nothing about invalidation edges (#1967): it replays no edit. Only a warm-against-cold comparison after an
  edit does — a session spec that edits between baseline and recheck, or `--verify-incremental-edits=N`, which
  replays up to four edits per sampled file (emptied, reduced to its class/module skeleton, and up to two
  with one class/module body statement dropped, visibility calls first, #2277) and so covers only removals;
  an edge that only an addition exercises is not tested.
  On `lib` (607 files) each sampled file cost about 95–105 s with two edits. Measured with four edits (#2277) on the first sampled file: 113 s for `--verify-incremental-edits=0`, 267 s for `=1`, so 153 s for the four replays (about 38 s each). The cold tools (`bench-perf`, the A/Bs) all pass `--no-cache` and
  say nothing about a warm run.
- **In a CPU profile, prefer vernier to stackprof.** stackprof's `:cpu` mode charges samples taken inside a long C
  call (Prism's parse) to the next interrupt check. During #1507 that made `IO.read` read as ~460 ms and
  `File.realpath` as ~200 ms of a run; timed directly, reading every file took 11 ms and the 922 realpath calls
  22 ms.
- **rperf gives a quick first CPU profile, not a ranking of I/O or a GC share.** `rperf record -o FILE.json.gz CMD`,
  then `rperf report --text FILE.json.gz`, needs no Go. Neither rperf nor vernier is in the bundle: install either in a
  throwaway `GEM_HOME`. Four traps, measured with rperf 0.11.1 on macOS in cpu mode (2026-12-30; Linux and wall mode not
  tried):
  - It overcharges short calls that release the GVL: it samples at each release and charges that stack with all the
    time since the previous sample. In one `rigor check` of a single file, `File.read` read as 1,029 ms against 303 ms
    timed directly, and `File.stat` as 213 ms against 15 ms. Confirm an I/O lever with vernier or a direct timer.
  - Its GC figures are wall time even in cpu mode, and "CPU execution" still contains the CPU that GC used, so the
    percentages in `rperf stat` do not partition the run. Size GC from its `[Ruby ] GC time` line.
  - Pass `--workers=0` to `rigor check`. A forked worker ends in `exit!`, which skips the `at_exit` that writes the
    child's profile, so its samples go missing without a warning.
  - It reports no line numbers and no per-method allocations; for the latter use stackprof's `:object` mode.
- **Size a lever against the whole run before calling it one.** A phase that gets 30% faster is worth 30%
  of that phase's share of the run. During #1507 the declaration-walk merge (#1197) cut the table build by
  26–46% per slice and was prioritised as the wall lever. The next four walkers measured were worth about
  0.2% of a cold `rigor check lib`, and warm null runs never reach them. Put the saving against the command's
  end-to-end wall, from a profile of the journey the user runs, before ranking it.
- **Coverage ratios compare only within one instrument and one kind.** #535 changed the precision
  lens's seed, so a ratio from before it does not compare with one after; precision (type quality of
  expressions) and protection (receiver concreteness at dispatch sites) never compare with each other.
- **Keep the instrument.** A note in `docs/notes/` records the numbers, not the harness that produced
  them — the positive control, the trap-clearing flags, the classifier. Push the instrumented build
  as its own branch and name it in the note's limitations section; a follow-up question against the
  same subsystem is the normal case, not the exception.

### Attributing an allocation delta

- **`ObjectSpace.each_object` tracing misses `T_IMEMO`.** Run each arm in-process with GC disabled
  and diff `ObjectSpace.count_objects` and `ObjectSpace.count_imemo_objects` around
  `Rigor::CLI.new(["check", "--no-cache", "--workers=0", ...]).run`. Paired `imemo_ifunc` and
  `imemo_memo` growth means a C-implemented Enumerable method taking a block on a hot path.
- **Hot-path idioms that allocate.** `reduce`/`inject` with a block (not with a Symbol) allocates even over an empty
  Array (guard with `empty?` or use `each`); `when *CONST` copies the array on every evaluation; a
  `return` out of a `rigor_each_child` block allocates once per frame it unwinds, which goes
  quadratic when a caller re-asks the scan at every level (write `found ||= scan?(child)` instead).
  The same holds for a `return` out of a plain `each` block on Ruby 4.0.5: one object per answering
  call. Walking `MethodDispatcher`'s tier arrays that way cost about 170,000 objects per `lib` check,
  and an index walk with `while` removed them (#3364). A copy method taking `**changes` (`CallContext#with`)
  allocate the keyword Hash as well as the copy, so a hot re-entry builds with a positional
  constructor instead (#3366). A
  docstring's "allocation-free" holds only if `GC.stat(:total_allocated_objects)` says so on a deep
  synthetic input.
- **A zero diagnostic diff does not mean the change did nothing.** A change to overload or facet
  selection can flip hundreds of picks that never reach a diagnostic: count the flips with an
  ENV-gated log in `OverloadSelector` or `FacetDistribution` on a copy of the arm. For sig-gen and
  effect-summary changes, diff `rigor sig-gen --format=json` and `rigor effects --full --format json`
  per arm instead of `check` diagnostics. The host Ruby defaults to US-ASCII, so read sweep JSON with
  `encoding: "UTF-8"`.

### The self-typing ratchet

`make coverage` runs `tool/coverage_ratchet.rb --config .rigor.gates.yml lib` (#3315). That is one in-process
`rigor coverage --format json` scan, and it holds three of its figures to the pins in
`tool/coverage_ratchet.yml`:

- **precision**: `precise_count / expressions_typed`.
- **Dynamic call share**: `dynamic_call_count / call_sites`. A call site is a `Prism::CallNode`. It is Dynamic when
  `PrecisionScanner` classifies its result as `dynamic_top` or `dynamic_specific`: a whole `Dynamic`, or a union
  whose worst member is one. A `Top` result does not count, and neither does a union of `Dynamic` and `Top`.
- **shaped share** (#3556): `by_tier.shaped.count / expressions_typed`. The shaped tier is a `Tuple`, a `HashShape`,
  a range carrier, an `App`, a struct or data instance, or a bound method; `Array[Integer]` is nominal. Precision
  counts both tiers alike, so a change that floors `[1, 2]` to `Array[Integer]` moves only this figure. M-A's floor
  patch on `56b1b2e9f` turned 835, 824 and 117 shapes nominal in its three arms and left precision where it was
  (`docs/notes/20261202-v050-design-mut.md` Appendix B); this figure reads exactly those deltas from the arms'
  scans. Its slack, 0.0002 (about 83 expressions), is provisional until it is calibrated over fifteen merged PRs.
  The figure also drops when a type gets *more* precise: a union is classified by its worst member and `refined`
  ranks above `shaped`, so refining a sibling moves the union out of the tier, and a `Tuple` that folds to a
  `Constant` leaves it too. A failure of this figure therefore starts with `by_tier` from base to head. If the lost
  shapes went to `refined`, `constant` or `bot`, the move is legitimate and the PR re-pins with those deltas as its
  evidence. If they went to `nominal` or a Dynamic tier, find the erasure.

The ratchet is one-sided. A figure worse than its pin by more than `slack` fails. A figure better than its pin by
more than `slack` passes and prints a notice with the tighter pin lines. Nobody is failed for a gain. The counts are
integers and the edge comparison carries an epsilon, so a figure exactly at the slack passes. Five runs on one tree
gave identical counts, and so did `RIGOR_RACTOR_WORKERS=4`: the key-off scan forks nothing (`parameter_inference:` is
the only part of the precision lens that forks). The slack is therefore the drift ordinary changes may carry against
the pin, not noise margin. Ordinary refactors moved a figure by 0.02 to 0.047 points each, measured over 17 merged
PRs, and the pins file records the rest. The tool also fails a run under any config other than the pinned one, a
scan without the fields it reads, a parse error, a scan under the floors, and a move from the pin larger than
`max_step` in either direction, which only an instrument change produces.

**A failure is measured against the pin, not against the change's base.** Part of the distance can be earlier
changes' drift. To see the change's own delta, run the same scan at the merge base, with that commit's own engine,
and at `HEAD`. Then compare the two `summary` objects (and `by_tier.shaped` for the shaped share), and the
`by_file` rows to find where the delta is:

```sh
base=$(git merge-base HEAD origin/master) && rm -rf tmp/ratchet-base && mkdir -p tmp/ratchet-base &&
  git archive "$base" exe lib sig data plugins .rigor.dist.yml .rigor.gates.yml | tar -x -C tmp/ratchet-base &&
  (cd tmp/ratchet-base && BUNDLE_GEMFILE="$OLDPWD/Gemfile" bundle exec exe/rigor coverage --config \
    .rigor.gates.yml --format json lib) > tmp/ratchet-base.json &&
  bundle exec exe/rigor coverage --config .rigor.gates.yml --format json lib > tmp/ratchet-head.json
```

Until #3362 is fixed, build the head arm from `git archive HEAD` the same way. Scanned from the checkout, the head
picks up untracked and ignored files the base arm lacks, and a row such as `lsp_command.rb` moves on PRs that never
touched it. The failure message prints the same command. Run it inside the Flake: two scans, each as long as `make coverage`. A merge base older than #3356 has no call-site fields, so only precision compares there. Then:

1. If the delta is the change's own, declare in `sig/` what it left untyped. `rigor sig-gen --print PATH` proposes
   it.
2. Otherwise, or if the loss is deliberate (a soundness fix that widens a type), the pin moves the worse way. That is
   a gate-row decision, not a commit-message reason, and needs an `approval-queue.d/` entry of class `gate-row`.
   [`contribution-flow.md`](contribution-flow.md) § "Decisions and the approval queue" lists "a residue pin moving
   up where no precedent of the same kind exists (the same gate file, for the same kind of reason)" among the
   serious decisions. So the first such move in `tool/coverage_ratchet.yml` waits for the maintainer, and a later
   one for the same kind of reason cites it as precedent.

**Tightening has two owners.** A gain stays unclaimed until someone writes it in, and `make coverage-tighten` does
that. It is the same scan and writes every figure that is better than its pin into the pins file, rounded toward the
worse side; it never loosens a pin. The PR that lands a typing batch may run it and should, and release prep runs
it (`rigor-release-prep`'s checklist).

What it does not see: the scan runs with `parameter_inference:` off, as the gates config sets it. A regression in
declarations or in the engine moves it; a regression in parameter inference itself does not. To measure with the
key on, run `rigor coverage --format json lib` under `.rigor.dist.yml` by hand; it takes about three times as long.

The call-site tally reconciles with #3315's scratch instrument. That instrument was an in-process `rigor check` that
recorded `type_of` from the check's own scopes. On `8ef9d1e3a` it counted 51,004 Dynamic of 101,807 call sites;
the lens counts 50,996 of 101,806. #3354's three `sig/` files moved the instrument by −265 and the lens by −265
too (to 50,731). The 8-site gap comes from the two scope sources, not from the definition.

### Refreshing verify-changed's spec cost table

`tool/spec_costs.tsv` prices each spec under or beside a mirror directory for `bin/verify-changed`'s
time budget (#3289). No ordinary PR edits it: a new spec is priced at the default and a deleted
one's row is ignored. Refresh it with `nix develop --command bundle exec ruby tool/spec_costs.rb`
(or name spec directories and files to refresh only those) when the not-covered line keeps naming
a spec you know is cheap, after a split or move of many spec files, or when `spec_costs_spec`
says the table is no longer mostly live or covering. Anyone may run it; run one at a time, on a
host whose load is near the header's, and push the result as its own small PR. Rows within a
factor of two of their new value stay, so the diff is the specs that really moved.
