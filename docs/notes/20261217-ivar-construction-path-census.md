# Ivar construction-path census (#4011)

Status: measured 2026-12-17 against `e4825fac0` (the head adds the [ADR-58](../adr/58-ivar-field-typing.md) WD3
amendment of the same date). Feeds that amendment; records a null result for the per-construction-path axis.

## Question

Issue [#4011](https://github.com/rigortype/rigor/issues/4011) asked whether typing an ivar per construction path,
after Wöß et al. 2014 (the Truffle object storage model; see
[`20261216-zruby-spec-and-papers-survey.md`](20261216-zruby-spec-and-papers-survey.md) § 4.1), would remove a
declaration-sourced `nil` that correct code carries. Two things were counted:

1. how many classes that write an ivar build instances by a path other than `initialize`;
2. for every class ivar a method reads before any write, what the class-ivar pre-pass decides about its
   read-before-write `nil`.

## Method

`tool/ivar_nil_census.rb` (in this PR) runs `rigor check --no-cache --no-baseline --no-stats --workers 0` in one
process with the working directory at the corpus, and prepends a module over
`ClassIvarIndex.contribute_read_before_write_nil!` and `CtorCallCredit.credit!`. Each (class, ivar) with
read-before-write evidence and a census entry gets one outcome, counted once per class and ivar:

- `nil_added`: no constructor write was credited, so the entry gained `nil`;
- `ctor_write`: `initialize`, a plugin initializer or the class body writes the ivar, as before #4011;
- `ctor_call`: `initialize` assigns it only through a same-class call WD3 proves, the amendment's credit. Each of
  these read `nil` before the amendment.

The construction-path half parses the same files with Prism: per class or module that writes an ivar in a `def`,
whether it defines `initialize`, `initialize_copy`, and a singleton method (`def self.x` or one in `class << self`)
that calls `allocate` or `new` on the implicit or `self` receiver. Constants are named by lexical nesting and not
resolved.

The diagnostic differential is `tool/engine_diag_diff.rb --base e4825fac0 --head <branch> --corpus-dir DIR --target
…` on the same targets. Each run printed the loaded engine (`…/rigor-wt/ivar-wd3-credits-init-writes/lib/rigor/cli.rb`)
and a nonzero file count.

Corpora and revisions: CRuby `lib` at `references/ruby` `15c71c929a`; Redmine `app lib` at `b6767e225`; Mastodon
`app/models` at `cf82613ff7`; the algorithm corpora kanwei `algorithms` `lib` (`72bb2c8`), ADSR `.` (`92b952f`),
DSAR `.` (`50e3b02`) and TheAlgorithms `Ruby` `.` (`bda11bd`); and Rigor's own `lib` at the head.

## Results

| Corpus | Files | Ivar classes | Not only `initialize` | `nil_added` | `ctor_write` | `ctor_call` | Diagnostics base → head |
| --- | --- | --- | --- | --- | --- | --- | --- |
| CRuby `lib` | 626 | 576 | 112 | 175 | 1286 | 26 | 211 → 211 |
| Redmine | 364 | 166 | 5 | 207 | 95 | 2 | 1852 → 1852 |
| Mastodon `app/models` | 263 | 55 | 2 | 22 | 26 | 0 | 504 → 504 |
| kanwei `algorithms` | 14 | 13 | 0 | 1 | 24 | 1 | 1 → 1 |
| ADSR | 259 | 41 | 0 | 5 | 58 | 0 | 32 → 32 |
| DSAR | 118 | 12 | 0 | 0 | 6 | 0 | 26 → 26 |
| TheAlgorithms | 192 | 20 | 0 | 3 | 16 | 0 | 40 → 40 |
| Rigor `lib` | 914 | 407 | 62 | 162 | 1492 | 25 | 1 → 1 |

"Not only `initialize`" is every class with a path besides `initialize`. On every corpus that path is a singleton
factory calling `new` on itself or an `initialize_copy`: CRuby `lib` has 109 factories and 7 `initialize_copy`, Rigor
`lib` 62 and 1, Redmine 5 factories and Mastodon 2. **No class that writes an ivar in a `def` has a singleton method
that calls `allocate` on itself**, the one Ruby path that skips `initialize`. The closest is
`Gem::Commands::GenerateIndexCommand.new` (`lib/rubygems/commands/generate_index_command.rb:43`), which allocates
and then calls `initialize` through `send`, and whose class writes no ivar in a `def`.

No diagnostic row changes on any corpus. The first head removed two CRuby rows, `lib/uri/ldap.rb:159` and `:164`
(`def.return-type-mismatch` on `dn` and `set_dn`, "declared String, inferred `Dynamic[top]?`" and
"`Dynamic[top] | String | nil`"): `URI::LDAP#initialize` reaches `@dn` through `parse_dn`, so the `nil` was the
read-before-write seed. The reviewed head keeps them, because that `initialize` calls `super` before `parse_dn`, and
a parent constructor is code the def table does not show.

On Redmine and Mastodon the differential reports 3 and 4 `rbs.coverage.plugin-signature-stood-down` rows as both
removed and added. Each pair differs only in the archived engine's temporary path inside the message (`…/base/plugins/…`
against `…/head/plugins/…`), so these are the same rows, not a change.

The `ctor_call` entries: CRuby `lib` has `Gem::Installer` (11 option ivars set by `process_options`),
`Bundler::PubGrub::PartialSolution` (7, `reset!`), `SyntaxSuggest::CodeLine` and `LexValue` (5) and three singletons
(`Bundler::CLI::Config::Base`, `Bundler::Settings::Mirror`, `Gem::ConfigFile`); Redmine `CvsRevisionHelper#@base` and
`#@revision`; kanwei `Containers::RubySplayTreeMap#@header`; Rigor `lib` 25 across 6 classes (`Plugin::Registry` 7,
`Lens::Run` 5, `References::ReverseAncestry` 5, `Protection::ClosureKillOracle` 3, `BlockParameterBinder` 3,
`Configuration` 2).

The figures are of the reviewed head, which withholds the credit when construction may read the ivar first, runs
code the def table does not follow, or may not run the def the table shows (see the next section). The first head
credited every WD3 proof and counted 35, 2, 1 and 41, removing the two uri/ldap rows; its census also overcounted entries a class-body write or a reopening's
`initialize` already exempted, which the tool no longer does.

## Reading

- **The per-construction-path axis is a null result.** Every class builds its instances through `initialize`; a
  factory that calls `new` runs `initialize` and then mutates another receiver, which WD2 declined to read, and
  `initialize_copy` copies the ivars first, so it never invalidates a constructor fact. The reads that carry the
  `nil` are `@x` reads on `self`, whose construction path the method cannot know, so tracking the receiver's
  path would buy nothing here.
- **The gap was WD3's reach.** WD3 proved the same-class-call assignment but only `dead_transient_nil_writes` read
  the proof. 54 entries (26 + 2 + 1 + 25) carry a read-before-write `nil` the constructor rules out and pass every guard.
  Crediting them changes no diagnostic row on the corpora, Rigor's own `lib` included; the gain is the narrower
  field type at each read.
- **The issue's "never a new finding" premise does not hold as stated.** A seed `nil` also suppresses rows, so the
  credit re-arms `call.undefined-method` and `flow.always-truthy-condition` where a direct write in `initialize`
  already gets them (`spec/integration/ctor_call_definite_assignment_spec.rb`). None appeared on the corpora.
- **A credited call is not a direct write in one respect**: it runs code while the ivar is still `nil`. The
  reset idiom (`def reset = (log(@count) if @count; @count = 0)`) reads the old value first, so the credit is
  withheld there, and wherever construction runs `super`, `yield`, a reflective self call, hands `self` on or
  calls a method the class's defs do not answer, a def is possible or redefined by other means, or the owner is a
  module or a class the file names elsewhere or prepends to (`ctor_call_credit_spec.rb`). The direct-write
  gate has the same gaps, filed as [#4022](https://github.com/rigortype/rigor/issues/4022) and
  [#4024](https://github.com/rigortype/rigor/issues/4024).

## Limits

- One run per corpus on a shared machine. Redmine and Mastodon carry untracked generated `sig/` (Redmine's
  `sig/models/query.rbs` fails its definition build), which can replace census seeds; the counts are of what Rigor
  answers there today, not of the code alone.
- The outcome is per census entry, not per read; how many reads each `ctor_call` entry types is not counted.
- Outside these corpora the credit is unmeasured. The 34-checkout survey list was not run.
- Not sized: an ancestor `initialize` reached through `super` or inherited, a constructor in another file, and a
  subclass `initialize` that skips `super`, each of which needs a census row recording the writing method.
- A singleton-side write joining the instance entry (`def self.reset = @n = nil` makes an instance `@n` read `1?`,
  probed on the head) is a separate gap, tracked by [#1958](https://github.com/rigortype/rigor/issues/1958).

## Reproduce

Inside `nix develop`, from the branch checkout, one corpus at a time:

```sh
bundle exec ruby tool/ivar_nil_census.rb --json out.json ~/repo/ruby/rigor-survey/redmine app lib
bundle exec ruby tool/engine_diag_diff.rb --base e4825fac0 --head HEAD \
  --corpus-dir ~/repo/ruby/rigor-survey/redmine --target app --target lib
```
