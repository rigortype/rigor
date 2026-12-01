# The write-signature code action answers only refactor requests the user made: not the quick-fix menu, not the client's automatic requests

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
  lightbulb. But VS Code's quick-fix menu (Ctrl+.) sends `Invoked` with no `only`, so a user who wants #3494's
  suppression on a diagnostic inside a `def` still waits seconds, with hover and completion held behind it.
- Answer only requests whose `context.only` names `refactor` or `refactor.rewrite` (and are not `Automatic`): the
  Refactor menu (VS Code's Ctrl+Shift+R sends `only: ["refactor"]`). The action is absent from the quick-fix menu and
  the lightbulb; the stall happens only when the user asked for refactorings.

## Decision

The fourth. Review round 1 accepted the third; review round 2 found the quick-fix-menu stall and the coordinator ruled
for the fourth. It matches #3494's precedent of withholding rather than risking a wrong or costly answer, and the inlay
hints' precedent of defaulting off what types the whole file on requests the editor sends unasked.

## To undo

Drop `SIGNATURE_KINDS`, `#signature_requested?`, `TRIGGER_AUTOMATIC` and their checks in `CodeActionProvider#provide`,
the examples "types nothing for a request without `only`…" and "is not offered on a refactor request the client made on
its own" in `spec/rigor/language_server/code_action_provider_spec.rb`, and the bullet in
`docs/internal-spec/language-server.md` § "Writing the inferred signature" and manual ch. 9.
