# The write-signature code action answers only requests the user made, not the client's automatic ones

- **PR:** [#3495](https://github.com/rigortype/rigor/pull/3495)
- **Issue:** [#2728](https://github.com/rigortype/rigor/issues/2728)
- **Class:** open-choice
- **Precedent:** [#3494](https://github.com/rigortype/rigor/pull/3494)
- **Decided:** 2026-12-01

## Background

#2728's second part adds "write the inferred signature" to `rigor lsp`'s code actions. The coordinator settled what
it writes (sig-gen's own line, through sig-gen's own merge) and that one request must not run sig-gen over the
project. Generating the line still means typing the source file: the generator indexes the whole file before it
classifies a single `def`, and review round 1 ruled out keeping a run between requests (it went stale when
another file or `sig/` changed). On a 2,351-line survey file (`parser`'s `lib/parser/builders/default.rb`, its `sig/`
removed so every method is undeclared) each request takes 3.2–3.3 s with the project context warm. Editors ask for code
actions on their own on every cursor move (VS Code's lightbulb), and the server answers requests one at a time on its
loop, so hover and completion would wait behind every cursor move into a method.

## Options and trade-offs

- Answer every request. The action shows in the lightbulb, at the cost of a multi-second stall on every cursor move
  into a method of a large file.
- Return the action without its edit and compute the edit in `codeAction/resolve`. Whether to offer it at all is
  sig-gen's classification (declared, private, `untyped` return, …), which needs the same typing, so this saves
  nothing unless the action is offered on a cheaper guess that sig-gen may then contradict.
- Answer only requests with `context.triggerKind` other than `2` (`Automatic`): the refactor and quick-fix menus send
  `Invoked`, and a client that sends no `triggerKind` is treated as invoked. The action is not in the automatic
  lightbulb; the stall happens only when the user asked.

## Decision

The third: skip the signature action on `triggerKind: 2`; the coordinator accepted it in review round 1. It matches
#3494's precedent of withholding rather than risking a wrong or costly answer, and the inlay hints' precedent of
defaulting off what types the whole file on requests the editor sends unasked.

## To undo

Drop `TRIGGER_AUTOMATIC` and its check in `CodeActionProvider#provide`, the example "is not offered on a request the
client made on its own" in `spec/rigor/language_server/code_action_provider_spec.rb`, and the bullet in
`docs/internal-spec/language-server.md` § "Writing the inferred signature" and manual ch. 9.
