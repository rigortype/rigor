---
name: rigor-ask
description: >-
  Answer a question about Rigor from bundled docs and tool output, or look up who defines or calls a name
  in a project that uses Rigor. Use when the user asks why a diagnostic fired, how a type/config/flag
  works, how Rigor compares with another tool, or "who calls X?" with no edit planned; not when they ask
  you to set up, fix, reduce, or write a type, or are about to change a method or class.
license: MPL-2.0
metadata:
  version: 0.3.0
  homepage: https://github.com/rigortype/rigor
---

# Ask Rigor anything

Someone has a question about Rigor. It might be about a diagnostic, the
type model, a flag, how Rigor stacks up against another type checker,
whether Rigor can handle their framework, how typing works in Rigor, who
calls a method — or just "what is this, and should I use it?" Whatever it is,
**answer from the source, not from memory.**

Two things make that easy, and you have both offline:

- **Rigor's own docs ship inside the gem.** `rigor docs` serves the full
  handbook and manual, always matching the user's installed version, no
  network. This is the authoritative copy: a rule's exact firing
  condition, a flag's spelling, a config default — all drift release to
  release, and `rigor docs` is the copy that shipped with *this* install,
  so an answer drawn from it cannot disagree with the binary they run.
- **Rigor can read the user's actual code.** When the question is about
  *their* program — "why is this flagged?", "what type does Rigor see
  here?", "how well-typed is my project?" — `rigor check` / `annotate` /
  `type-of` / `triage` / `coverage` answer from what Rigor inferred. A
  concrete inferred type beats any abstract explanation.

This is the user's shortcut: they only ever need to remember three
skills — **`rigor-next-steps`** ("what should we do next?"),
**`rigor-ask`** ("answer this about Rigor"), and **`rigor-type-oracle`**
("before you write a type, ask Rigor"). They ask in plain language; *you*
turn it into the right lookup or analysis so they never have to remember
the command.

## Prefer the live map over this skill's tables

The doc-page names and command flags below are a snapshot; Rigor's pages
and CLI move release to release, and a vendored copy of this skill (e.g.
added via `npx skills`) lags further still. Treat the tables as
orientation, then confirm against the **installed** Rigor, which is always
current:

```sh
rigor docs --list              # the live doc map — what pages exist in THIS version
rigor --help                   # the live command + flag list
rigor skill --full rigor-ask   # the current version of this skill itself
```

Cite a page, flag, or rule id only after you have seen it in this
install — `rigor docs`, `rigor --help`, `rigor explain`, or the gem's own
files (see "If the docs don't cover it").

If `rigor` is not installed, answer what you can from the web copy,
<https://rigor.typedduck.fail/llms.txt> and the pages it links, and say
plainly that the answer is not matched to any installed version. **Do not
install Rigor to answer a question.** When the answer depends on the
version or on their code, offer the install as the user's choice, through
`rigor-next-steps`.

## The toolbox

Everything here is read-only and needs no network.

### Reading the docs

| Command | Use |
| --- | --- |
| `rigor docs` | The offline doc index (`llms.txt`) — the map. Start here when you don't know which page. |
| `rigor docs --list [manual\|handbook]` | List every bundled page with its path (optionally one category). |
| `rigor docs <name>` | Print a page. `<name>` is a category-qualified path (`handbook/03-narrowing`), a prefixed basename (`03-narrowing`), or a unique short name (`narrowing`). Pages that exist in **both** trees (e.g. `plugins`) must be qualified — `manual/07-plugins` vs `handbook/09-plugins`. |
| `rigor explain <rule>` | The catalogue entry for a diagnostic id (`rigor explain call.undefined-method`) — what it means, why it fires, how to address it. It rejects `plugin.*` ids: read that plugin's page instead. |

### Grounding the answer in the user's code

| Command | Use |
| --- | --- |
| `rigor check <path>` | Run the analysis. Scope it to a file or directory for a quick answer — don't analyse the whole project just to settle one question. `--format json` exposes structured fields (`receiver_type`, `method_name`, `evidence_tier`, …). |
| `rigor annotate <file>` | Reprint the file with the inferred type of each line in the margin — *what Rigor actually sees*. |
| `rigor type-of <file>:<line>:<col>` | The inferred type at one position. |
| `rigor triage` | Cluster the project's diagnostics by rule / receiver / method — for "what's the shape of my errors?". |
| `rigor coverage [--protection]` | Type / type-protection coverage — for "how well-typed is this?" and "where are the holes?". |
| `rigor plugin --list` | The plugins Rigor ships — for "is there a plugin for <gem>?", which is only part of gem support (see "Gem and framework support"). The entries under "Example plugins (tutorials)" are not support for a gem. |
| `rigor plugins` | The activation status of the plugins *this project* configures — for "is it enabled and loading here?". |
| `rigor sig-gen <path>` | Print the signatures Rigor would newly propose for a file, without writing them. `No candidates` means nothing new to propose (already declared, private, or an untyped return), not that nothing is inferred. |

### Looking a name up

For a question about where something is defined or used, when no edit is
planned. These three commands are **experimental**: their flags and output
may change between releases.

| Command | Use |
| --- | --- |
| `rigor symbols <query>` | The project's classes, modules, methods and constants whose full name contains the query. |
| `rigor definition <target>` | The sites that define a symbol, or the name at `file:line:col`. |
| `rigor references <target>` | The places a method's name is spelled, sorted by what Rigor could decide about them. Methods only. |

A target is `Foo`, `Foo#bar`, `Foo.baz` or `FILE:LINE:COL`. Run them from
the project root. The answers are lists of places to read. No answer, not
even an empty one, proves that a method is unused. `references` may print
only some rows, so compare them with the totals it gives before you call a
list complete. Before you report "nothing calls it", read
`rigor docs navigating-code` for what an answer does not see.

For where a class, module or constant is *used*, or when `rigor` or these
commands are not there, search the text and say that is what you did. If
the user is about to rename, remove or re-sign a method or class, hand off
to **`rigor-navigate`**.

## Where the answer lives

Classify the question, then go to the page(s) — and, for anything about
*their* code, the command(s) — that own it. When unsure where a page is,
`rigor docs` (the index) or `rigor docs --list handbook` routes you.

| The question is about… | Go to |
| --- | --- |
| **A specific diagnostic** — "why is this flagged?", "what does this error mean?", "is this a false positive?" | `rigor explain <rule>`, then `rigor docs diagnostics`. If it's *their* code, also `rigor annotate <file>` / `rigor type-of` to see the inferred types the rule fired on. For a false positive, continue with "When it may be a false positive" below. |
| **The type model / a concept** — narrowing, refinements, tuple & hash shapes, `Dynamic`, RBS interop, lightweight HKT | The handbook: `rigor docs --list handbook`, then the chapter — `handbook/03-narrowing`, `04-tuples-and-shapes`, `07-rbs-and-extended`, `12-lightweight-hkt`, … |
| **Operating Rigor** — a config key, CLI flag, baseline, plugins, CI, caching | The manual: `rigor docs configuration`, `cli-reference`, `baseline`, `manual/07-plugins`, `ci`, `caching`, `troubleshooting`. |
| **How Rigor compares to another tool** — Sorbet, Steep, RBS, TypeScript, mypy, PHPStan, TypeProf, Go, Rust, Java/C# | The chapter/appendix written for exactly that: `handbook/10-sorbet`, `appendix-steep`, `appendix-typescript`, `appendix-mypy`, `appendix-phpstan`, `appendix-typeprof`, `appendix-rust`, `appendix-go`, `appendix-java-csharp` (`rigor docs --list handbook` shows them all). |
| **Whether Rigor can do X** — generics, Rails, RSpec, a specific gem, concurrency | The handbook for the language feature; for a gem or framework, "Gem and framework support" below. |
| **How typing works** — which ways there are to type code, what a notation means | Handbook `07-rbs-and-extended` + `11-sig-gen`; manual `rbs-extended-annotations`. |
| **What Rigor infers here** — "what type does it see for this?" | `rigor annotate <file>` / `rigor type-of <file>:<line>:<col>` on their code. |
| **Where a name is defined or used** — "who calls X?", "where is X defined?", no edit planned | `rigor symbols`, `rigor definition`, `rigor references` (experimental; see "Looking a name up"). |
| **What Rigor is / why use it / is it right for me** | Handbook `01-getting-started` for the pitch, `handbook/02-everyday-types` for a quick mental model of the type zoo. Ground "is it right for *my* project" in a scoped `rigor check` / `rigor coverage` so they see Rigor on their real code. |

## Gem and framework support

A plugin is only one way a gem gets types: Rigor also ships RBS for some
gems that have no plugin, and reads a bundled gem's own `sig/` and the
project's rbs collection. So do not answer from the plugin list alone.

- **Are its types loaded here?** Run `rigor type-of` on the gem's class
  name in their code, or on the `.new` call on it. A named type
  (`singleton(Redis)`, `Redis`) means signatures are loaded; `Dynamic[top]`
  there means none are. `rigor annotate` types a whole line, so it answers
  this only where the line's value is that class or object. With no such
  place, say you could not check.
- **Is there a plugin, and what does it add?** `rigor plugin --list`, then
  `rigor docs rigor-<gem>` (e.g. `rigor docs rigor-sidekiq`). A few
  plugins have no page: `rigor plugin --path <name>` prints the directory
  holding their `README.md` and `lib/`.
- **Is it enabled here?** `rigor plugins`.

## Answer from the page, name the page

Quote or paraphrase the relevant passage and **say which page you drew
from** (e.g. "per `rigor docs handbook/03-narrowing` …"), so the user can
re-read it with the same command. Prefer the doc's own wording over a
remembered approximation. When you ran a command against their code, show
the relevant line of output — a concrete inferred type is more convincing
than prose, and it proves the answer rather than asserting it.

## When it may be a false positive

Explaining the rule is not the end of the answer. Take it through:

1. **Confirm against Ruby.** Check what Ruby really does with the flagged
   line, with a small reproduction (ask before running code of theirs that
   has side effects). Test what the rule claims (`rigor explain <rule>`,
   or the plugin's page for a `plugin.*` id). The claim is not always an
   exception: a condition said to be always truthy runs cleanly whether or
   not it holds. If Ruby behaves as Rigor says, it is not a false positive.
2. **Rule out missing signatures.** `rigor docs troubleshooting` § "A
   diagnostic is wrong (a false positive)" says which configuration
   warnings to look for.
3. **Offer what to do about it** — the edit and the report are the user's
   call:
   - Suppress the single site with `# rigor:disable <rule>`
     (`rigor docs diagnostics` § "Suppressing a diagnostic"). Prefer this
     to a project-wide `disable:`.
   - A baseline (`rigor docs baseline`) is for diagnostics that are
     *correct* and not yet fixed, not the first choice for a false one.
   - Report it: a genuine false positive is a Rigor bug.
     `rigor docs troubleshooting` § "Reporting a bug" asks for a GitHub
     issue with the Rigor version, the command, a minimal reproduction and
     what they expected Rigor to infer. Draft it for them to file, and
     keep their private code out of the reproduction.

## When the question is really "do X for me"

Some questions are a task in disguise: *"how do I get Rigor into CI?"*,
*"how do I shrink this baseline?"*, *"how do I set Rigor up here?"* The
useful reply is **short**: orient the user — what the thing is, the one
decision that actually matters, the rough shape of it — then **hand the
doing to the skill built for it.** Resist pasting the full procedure
inline (the entire CI workflow YAML, the whole baseline-reduction loop):
that skill owns the steps, keeps them correct, and updates as the tool
moves, so duplicating them here only bloats the answer and drifts out of
date. The line is *explaining* the thing (yours) versus *wiring it in*
(the setup skill's).

A good hand-off is two or three sentences of orientation plus the pointer:

- setup / "what next?" → **`rigor-next-steps`** (it probes the project and routes)
- CI → **`rigor-ci-setup`** · editor → **`rigor-editor-setup`** · MCP agent → **`rigor-mcp-setup`**
- baseline reduction → **`rigor-baseline-reduce`** · coverage holes → **`rigor-protection-uplift`**
- a DSL that signatures cannot express → **`rigor-plugin-author`** · monkey-patch clusters → **`rigor-monkeypatch-resolve`**
- about to *write* a type (RBS, `#:`, a Sorbet `sig`, a YARD tag, a doc sentence) → **`rigor-type-oracle`**. "How do I type this method?" names a concrete method to be typed, so it goes there too; how typing works in general stays here.
- about to rename, remove or re-sign a method or class → **`rigor-navigate`**
- auditing, fixing, or contributing RBS declarations (a gem's `sig/`, a gem_rbs_collection entry) → **`rigor-rbs-contract`**

When in doubt, give less and point — it respects the user's "three skills
to remember" promise and keeps each answer to the part only `rigor-ask`
can give.

## If the docs don't cover it

The bundled set is the **drive-Rigor** corpus (manual + handbook). The
normative **type specification**, the internal spec, and the ADRs are
contributor-facing and stay web-only — they are *not* in `rigor docs`; if
a question genuinely needs them, say so and point at
<https://rigor.typedduck.fail/llms.txt> rather than guessing.

But before you defer, remember Rigor installs from RubyGems **with its
full source** — the per-plugin pages under the gem's `docs/manual/plugins/`,
the analyzer and plugin code under `lib/`. For a detail no doc page spells
out (a plugin's exact rule, a default baked into the code), reading the
bundled file directly is a perfectly good way to ground the answer, and
beats a guess. The rule that never bends: **never invent a flag, rule id,
config key, behaviour, or command output** — read the page, read the
source, or run the command, and quote only output you actually saw. A
confident wrong answer about a type checker is worse than "let me check."

## Examples

**A diagnostic on their code** — *"Why is Rigor flagging `s.lenght`?"*

```sh
rigor explain call.undefined-method   # what the rule means and why it fires
rigor annotate demo.rb                # the inferred type of `s` on that line
```

Answer from both: Rigor inferred a concrete `String` receiver for `s`,
and `String` has no `lenght` (a typo for `length`) — grounded in what
`annotate` showed, not in a guess.

**A comparison** — *"How is Rigor different from Sorbet?"*

```sh
rigor docs handbook/10-sorbet         # the chapter written for this
```

Answer from the chapter's framing (RBS-superset, gradual `Dynamic`,
inference-first) rather than a remembered summary, and name it so they
can read on.

**A capability** — *"Does Rigor understand our Sidekiq workers?"*

```sh
rigor type-of app/workers/report_worker.rb:2:11  # where Sidekiq::Job is named: typed here?
rigor plugin --list                              # is there a plugin?
rigor docs rigor-sidekiq                         # what it adds
rigor plugins                                    # is it enabled and loading here?
```

Take the position from their own file, and read the results as in "Gem and
framework support". Add, if useful, a scoped
`rigor check app/workers` so they see Rigor on their real workers.

**A typing question** — *"What does Rigor infer for this method?"*

```sh
rigor annotate path/to/file.rb         # the inferred type of each line
```

Show the method's lines. Use `rigor sig-gen` only when the question is what
signature Rigor would write for the file.

**A lookup** — *"Who calls `Demo::Invoice#total`?"*

```sh
rigor references 'Demo::Invoice#total'
```

Report the rows with their verdicts — an unresolved row is not a
non-caller — and what the answer says it did not see.
