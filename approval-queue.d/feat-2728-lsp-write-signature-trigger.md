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
classifies a single `def`. On a 2,351-line survey file (`parser`'s `lib/parser/builders/default.rb`, its `sig/`
removed so every method is undeclared) the first request takes 2.7–3.8 s with the project context warm, and a repeat
on the same file version about 10 ms. Editors ask for code actions on their own on every cursor move (VS Code's
lightbulb), and the server answers requests one at a time on its loop, so hover and completion would wait behind that
first request after every save.

## Options and trade-offs

- Answer every request. The action shows in the lightbulb, at the cost of a multi-second stall on the first cursor
  move into a method after each save of a large file.
- Return the action without its edit and compute the edit in `codeAction/resolve`. Whether to offer it at all is
  sig-gen's classification (declared, private, `untyped` return, …), which needs the same typing, so this saves
  nothing unless the action is offered on a cheaper guess that sig-gen may then contradict.
- Answer only requests with `context.triggerKind` other than `2` (`Automatic`): the refactor and quick-fix menus send
  `Invoked`, and a client that sends no `triggerKind` is treated as invoked. The action is not in the automatic
  lightbulb; the stall happens only when the user asked.

## Decision

The third: skip the signature action on `triggerKind: 2`. It matches #3494's precedent of withholding rather than
risking a wrong or costly answer, and the inlay hints' precedent of defaulting off what types the whole file on
requests the editor sends unasked. The generator run is memoised per file content and context generation, so a second
request on the same version is cheap.

## To undo

Drop `TRIGGER_AUTOMATIC` and its check in `CodeActionProvider#provide`, the example "is not offered on a request the
client made on its own" in `spec/rigor/language_server/code_action_provider_spec.rb`, and the bullet in
`docs/internal-spec/language-server.md` § "Writing the inferred signature" and manual ch. 9.
