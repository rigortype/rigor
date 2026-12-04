# A removed `rigor plugin` verb reports an unknown plugin rather than a did-you-mean suggestion

- **PR:** [#3693](https://github.com/rigortype/rigor/pull/3693)
- **Issue:** [#3501](https://github.com/rigortype/rigor/issues/3501)
- **Class:** open-choice
- **Precedent:** [#94](https://github.com/rigortype/rigor/pull/94)
- **Decided:** 2026-12-04

## Background

#3501 removes the `rigor plugin list`, `path`, `print` and `root` verbs that ADR-126 WD4 deprecated in
v0.4.7. Its done-when says an unknown verb "falls through to the nearest-command suggestion", but
`rigor plugin` has no did-you-mean over its argument: the top-level `DidYouMean` suggestion in
`CLI#run` covers command names only, and the positional slot of `rigor plugin` is a plugin name.

## Options and trade-offs

- Read the removed verb as a plugin name and let the existing unknown-name path answer: `Unknown
  plugin: list` and `Run rigor plugin --list to see the bundled plugins.`, exit 1. No new code; the
  pointer names the `--list` spelling, which is the replacement for `list` and the way to find the
  name the other three take.
- Add a did-you-mean over plugin names. New behaviour the issue did not ask for, and it would
  suggest a plugin, not the flag that replaced the verb.
- Keep a table of the removed verbs to print their replacements. That is the deprecation shim WD4
  says goes away.

## Decision

The first option. It is what #94 did when `rigor docs` and `rigor skill` dropped the same verbs in
v0.3.0: a removed verb resolves as an unknown name (exit 1). The spec pins the exact stderr.

## To undo

Adding a suggestion over plugin names, or a verb-to-flag hint in `name_error`, is a change to
`lib/rigor/cli/plugin_command.rb` and the "the removed verbs" examples in
`spec/rigor/cli/plugin_command_spec.rb`; nothing depends on the current message.
