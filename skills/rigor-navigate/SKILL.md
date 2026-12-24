---
name: rigor-navigate
description: >-
  Look up where a Ruby method or class is defined and used with Rigor before changing it. Use when about
  to rename, remove, or change the signature of a method or class in a project that uses Rigor; not for
  type lookups (`rigor-type-oracle`), questions about Rigor (`rigor-ask`), or a `rigor unused` report
  (`rigor-unused-adjudicate`).
license: MPL-2.0
metadata:
  version: 0.1.0
  homepage: https://github.com/rigortype/rigor
---

# Rigor Navigate

You are about to rename, remove or re-sign something. Ask what defines it and
what spells its name before you edit, and treat the answer as **a list of
places to read, never as proof that there are no others**.

The commands behind this skill (`rigor definition`, `rigor references`,
`rigor symbols`) are **experimental**: their flags and `navigation/v0` JSON
may change between releases.

## First: load the version-current copy

Flags, field names, reason codes and limits drift between releases, so follow
the copy that ships with the **installed** Rigor:

```sh
rigor skill --full rigor-navigate   # this body + all its references/, inline
```

If you already loaded this skill *via* `rigor skill`, you have the current
copy. If `rigor` is not on `PATH`, run **`rigor-next-steps`** first. If the
installed Rigor lacks these commands, say so and work from a text search.

## Phase 1 — Name the target

Name it by symbol: `Foo`, `Foo#bar` (instance method), `Foo.baz` (singleton
method). When you are unsure of the spelling or the namespace, run
`rigor symbols QUERY` with part of the name and pass back a name it prints. An
ambiguous name lists candidates; ask again with one. Do not pick one silently
when the request could mean either.

`FILE:LINE:COL` also works, for "which method does this call reach". Where a
position is refused, ask again by symbol.

## Phase 2 — Read the definition, then the references

```sh
rigor definition 'Demo::Invoice#total'
rigor references 'Demo::Invoice#total'
```

Run both from the project root, on saved files.

- **`definition`** prints every site that defines the target. For a signature
  change or a rename add `--overrides`: a subclass's or includer's own
  definition has to change with it.
- **`references`** takes methods only. It prints every row of the name's
  ledger, or counts it:
  - a **`bound`** row is a definition or call Rigor can attribute to this method;
  - an **unresolved** row is one it could not decide, with a reason code. It
    is *not* a non-caller: read the line and decide yourself;
  - a **mention** (`mention.*`) is the name written as a symbol, a string, a
    template word, a comment and so on. A `before_action :name` or a view may
    be the only caller, so read them;
  - `foreign`, `inert` and `other_name` rows were decided not to be this
    method. That is evidence, not proof; list them when you doubt one.

For a **class or module**, there is no ledger. `definition` gives the places
that declare it; find its uses with a text search.

## Phase 3 — Look where the answer cannot see

Every answer says what it does not see (`not seen:` in text, `not_seen` in
JSON): names built at run time, callers outside the project's files, git-ignored
files, and calls that do not spell the name.

**No count licenses a deletion**, and an answer with nothing but the `def` is
the most misleading one: a method reached only through
`public_send("export_#{kind}")` looks exactly like dead code. Before you
remove or rename, fall back to a text search, and do it always when:

- the ledger is empty or thin beside what the name suggests;
- the target is a class, a module or an operator, or the command refused;
- the name has a shared prefix or suffix a caller could assemble
  (`export_`, `_handler`): search for the **fragment**, and for `send`,
  `public_send`, `method(`, `define_method` near it;
- the method is reachable from outside: a gem's public API, a framework hook,
  a serializer or configuration file that names it, a git-ignored or vendored
  directory.

The command set and the search recipes:
[`references/02-reading-the-answer.md`](references/02-reading-the-answer.md).

## Phase 4 — Decide, then check

- **Rename or signature change:** edit the definitions, every `bound` call, and
  each unresolved row and mention you judged to be this method. Then run the
  tests and `rigor check`. A clean run does not prove no caller was missed.
- **Removal:** delete only when you can say why each row, and each thing the
  answer does not see, is not a caller. If a computed name, an outside caller
  or an undecided row could reach it, do not delete on your own: show the
  evidence and ask.

You are done when the report says what you changed, which rows you judged and
how, what you searched beyond the ledger, and what stays unverified.

## With the MCP server connected

`rigor_definition`, `rigor_references` and `rigor_symbols` are the same three
questions as tool calls, returning the same `navigation/v0` documents. Prefer
them to shelling out: the server keeps the project world between calls.
Arguments, flags, exit statuses and JSON fields:
[`references/01-commands.md`](references/01-commands.md).
