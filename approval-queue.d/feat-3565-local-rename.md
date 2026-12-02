# Local rename decides a name collision by re-parsing, adds six refusal codes, and refuses some correct renames

- **PR:** [#3616](https://github.com/rigortype/rigor/pull/3616)
- **Issue:** [#3565](https://github.com/rigortype/rigor/issues/3565)
- **Class:** open-choice
- **Precedent:** [#3608](https://github.com/rigortype/rigor/pull/3608)
- **Decided:** 2026-12-03

## Background

Slice 2730-R1 implements local-variable and block-parameter rename under ADR-136. The ADR names the local table's
codes (`local.reflective`, `local.keyword-parameter`, `local.named-capture`, `local.implicit`, `local.new-name-*`,
`local.would-shadow-call`, `local.rebinds`) and gates 3 to 5, and leaves five things open: how a new name is found
to collide, what to answer for targets and states the table does not list, what to do for a client that cannot
apply a versioned edit, whether `it` may be a new name, and whether a computed `send(name)` refuses. The lane made
each call and the coordinator accepted all five on 2026-12-03. The red-team review of the PR then found that a
local can be reached by reflection the first rule did not see, and the coordinator ruled on three more (6 to 8).
This entry is for the maintainer.

## Options and trade-offs

1. **Collision.** A visibility rule (refuse when any local of the new name is visible at an occurrence, or the
   scope calls the new name) is simple to state and refuses harmless shadowing. It fails gate 5: a block
   parameter that shadows an outer local can be renamed away and not back. Deciding by the re-parse (the edited
   buffer parses to the original tree with the name substituted, every `depth` equal) refuses exactly the renames
   that change what a name resolves to. It offers `x = 1; puts x` renamed to `puts`, which reads oddly and prints
   the same.
2. **Codes.** Reusing a listed code for an unlisted case (an anonymous parameter as `local.implicit`, a syntax
   error as `local.rebinds`) keeps the list short and tells the user the wrong reason. Adding codes keeps each
   reason true and grows the table, which ADR-136 says it expects.
3. **A client without `workspace.workspaceEdit.documentChanges`.** Answering unversioned `changes` renames for
   every client and can land on a buffer that has moved. Refusing costs those clients the feature.
4. **`it` as a new name.** It is a legal local name. In a block without parameters it is the implicit parameter,
   so a local of that name changes what such a block reads.
5. **A computed `send(name)`.** Refusing every scope that holds one closes the path to `binding` and `eval`
   through a computed name, and refuses most renames in code that dispatches dynamically. Not refusing leaves
   that path open.

6. **Frame readers.** `TracePoint#binding`, `set_trace_func`, `binding_of_caller` and the debug inspector hand
   any frame's binding to code outside it. Finding which frames they reach is not possible from one buffer.
   Refusing every local of a file that names one is cheap and refuses renames in files that only trace calls.
   `NameError#local_variables` reads names only, and its reader is usually in another file.
7. **Literals naming a reflective method.** Matching only the first argument of `send` or `method` misses
   `&:binding`, `instance_method(:eval)`, `send(:send, :eval, …)` and `alias`. Refusing on any literal symbol or
   string of such a name in the scope also refuses a hash key `binding:` and a string `"eval"` that is only data.
   `ERB#result` evaluates in `TOPLEVEL_BINDING` unless given a binding.
8. **A rename that adds a `ruby -w` warning.** `_unused` to `unused`, for a local nothing reads, makes Ruby warn.
   Refusing it only in that direction leaves the opposite rename (the usual way to silence the warning) offered,
   and makes it the one rename that cannot be undone by renaming back, against ADR-136 gate 5's wording.
   Refusing both directions keeps gate 5 and takes the useful rename away.

## Decision

1. The re-parse decides. `local.new-name-taken` and `local.would-shadow-call` are reported when it differs and a
   local or a receiverless call of the new name is in reach; `local.rebinds` otherwise. The `puts` case is a
   fixture that Ruby runs before and after.
2. Five codes are added to the internal spec's local table: `local.anonymous-parameter`, `local.unparsed`,
   `local.unclassified`, `local.buffer-unsynced` and `target.method`. `client.cannot-apply` is reused from
   ADR-136's method table. ADR-136 is not edited.
3. Such a client is refused with `client.cannot-apply`, as the suppression code actions already require
   `documentChanges` (#2728).
4. `it` is refused with `local.new-name-invalid`.
5. A computed `send(name)` does not refuse. It is a stated limit in the internal spec, with a block's
   `Proc#binding` read by a callee and readers of parameter names.

6. Every local of a file that names `TracePoint`, `DebugInspector`, `set_trace_func`, `binding_of_caller` or
   `of_caller`, or that aliases a reflective method, is refused with `local.reflective`.
   `NameError#local_variables` is a stated limit.
7. Any literal symbol or string naming a reflective method refuses the locals of the scope it stands in. A file
   that names `ERB` refuses the program scope's locals, as `TOPLEVEL_BINDING` does.
8. A sixth code, `local.warning-change`, refuses only the rename that drops the underscore of an unread local.
   The opposite direction is offered; the internal spec states the gate 5 exception.

## To undo

1. Add the visibility rule in `LocalRename#rename` before the plan is built, and drop the fixtures that rename
   back into a shadowing name and the `puts` fixture.
2. Map the five codes onto listed ones in `LocalRename` and `RenameProvider`, and shorten the spec table.
3. Answer `changes` in `RenameProvider#rename` when `versioned_edits` is false.
4. Remove `it` from `LocalRename::RESERVED_NEW_NAMES`; the re-parse then refuses only where an implicit `it`
   would be captured.
5. Mark a scope reflective in `LocalBinding` on a dispatcher whose first argument is not a literal. Go to
   definition does not read the flag; rename does.
6. Drop the `:file` reach from `LocalBinding::ReflectiveSpelling`.
7. Restore the first-argument test for literals in `ReflectiveSpelling.literal`, and drop `ERB` from its
   program-scope constants.
8. Remove `LocalRename#warning_reason`; or refuse both directions to restore gate 5 without exception.
