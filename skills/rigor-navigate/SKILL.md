---
name: rigor-navigate
description: >-
  Look up where a Ruby method or class is defined and used with Rigor before changing it. Use when about
  to rename, remove, or change the signature of a method or class in a project that uses Rigor; not for
  writing a type (`rigor-type-oracle`), questions about Rigor or the types it sees, a lookup with no
  edit planned (`rigor-ask`), or a `rigor unused` report (`rigor-unused-adjudicate`).
license: MPL-2.0
metadata:
  version: 0.1.1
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
rigor definition --overrides 'Demo::Invoice#total'
rigor references 'Demo::Invoice#total'
```

Run both from the project root, on saved files. A call can take tens of
seconds on a large project. How to print the rows an answer only counts or
cuts is in [`references/01-commands.md`](references/01-commands.md).

- **`definition`** prints the sites that define the target in the files under
  `paths:`, and, as run above, those of subclasses and includers, which have to
  change with it (a `super` in one breaks on removal). It does not look upward,
  and beyond noting that overrides come from the configured files, it does not
  say what it left unread.
- **`references`** takes methods only and reads the project's files that git
  does not ignore. Read its first line, then the rows:
  - The first line names the **family** the rows belong to, which can be more
    classes than you asked about: a subclass that overrides a method shares it
    with its parent. A rename covers **the whole family or none of it**,
    ancestors included.
  - A **`bound`** row is a definition or call Rigor attributes to that family.
  - An **unresolved** row is one it could not decide, with a reason code. It
    is *not* a non-caller: read the line and decide yourself.
  - A **mention** is an unresolved row where the name is written but not
    called: a symbol, a string, a template word, a code-like comment. A
    `before_action :name` or a view may be the only caller.
  - The rest were decided to be something else, and only counted. That is
    evidence, not proof. Prose comments and strings are among them: list them
    when docs or messages name the method.
  - It may **print only some rows**. Compare what you read with the totals in
    the headers and ask for the rest.
- **An attribute (`attr_*`)** is two methods. Ask `references` about `Foo#bar`
  *and* `Foo#bar=`: neither binds the other's calls. The `attr_*` line is not a
  `bound` definition, and rows for `@bar` are among those decided to be
  something else, so list them too. What changes together is the `attr_*`
  symbol, `@bar`, the reader calls and the writer calls. A parameter, local or
  keyword that only shares the name, listed beside them, is separate: a keyword
  argument (`new(bar: 5)`) is the constructor's signature, not this rename.
  `definition` refuses an attribute.

For a **class or module**, there is no ledger. `definition` gives the places
under `paths:` that declare it; find its uses with a text search.

A refusal is not an empty answer. What each reason means and what to do next,
with the flags and JSON fields:
[`references/01-commands.md`](references/01-commands.md).

## Phase 3 — Search where the answer cannot see

Each `references` answer ends with what it does not see: names built at run
time, callers outside the project's files, git-ignored files, and calls that do
not spell the name. **No count licenses a deletion**, and an answer with
nothing but the `def` is the most misleading one: a method reached only through
`public_send("export_#{kind}")` looks exactly like dead code.

So **search the text before every removal or rename**, whatever the answer
holds. Look hardest when:

- the ledger is empty or thin beside what the name suggests;
- the target is a class, a module or an operator, or a command refused;
- a caller could assemble the name: search for the **fragment** (`export_`,
  `_handler`) and for the reflective calls;
- the method is reachable from outside: a gem's public API, a framework hook,
  an override of a gem's or Ruby's own method (the library calls it, and no
  command here shows that ancestor), a serializer or configuration file that
  names it, a git-ignored or vendored directory.

Worked answers and the search recipes:
[`references/02-reading-the-answer.md`](references/02-reading-the-answer.md).

## Phase 4 — Decide, then check

- **Rename or signature change:** edit every definition in the family, every
  `bound` call, and each unresolved row, mention and attribute row you judged
  to be this method. Then run the tests and `rigor check`. A clean run does not
  prove no caller was missed.
- **A class or module:** there are no rows to judge, so work from the search:
  the declarations, every use of the constant, the file name and the `require`s
  that spell it, and the strings and symbols a framework derives from it.
- **Removal:** delete only when you can say why each row, each search hit and
  each thing the answer does not see is not a caller. If a computed name, an
  outside caller or an undecided row could reach it, do not delete on your own:
  show the evidence and ask.

You are done when the report says what you changed, which rows you judged and
how, what you searched beyond the ledger, and what stays unverified.

## With the MCP server connected

`rigor_definition`, `rigor_references` and `rigor_symbols` are the same three
questions as tool calls, returning the same `navigation/v0` documents. Prefer
them to shelling out: the server keeps the project world between calls.
