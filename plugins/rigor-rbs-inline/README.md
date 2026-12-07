# rigor-rbs-inline

Bundled Rigor plugin that ingests
[rbs-inline](https://github.com/soutaro/rbs-inline)-shaped comments in
Ruby source files and contributes the synthesised RBS to the analysis
environment — closing the "the `# @rbs` comment in my `.rb` looks like
it should just work" gap. An annotation Rigor previously ignored becomes
an enforced contract that flows through the same `MethodParameterBinder`
+ `argument-type-mismatch` pipeline as a hand-written `.rbs` file.

> **Using this plugin?** The user guide — supported annotation forms,
> the magic-comment opt-in, configuration, the top-level-`def` caveat,
> and the parse-failure diagnostic — lives in the manual at
> [docs/manual/plugins/rigor-rbs-inline.md](../../docs/manual/plugins/rigor-rbs-inline.md),
> with the worked walkthrough in handbook chapter 7 § "Inline RBS in
> Ruby source". This README covers the plugin's internals.

ADR-32 records the design — including the working decisions this README
references (WD2, WD5, WD6, WD9, WD10).

## Plugin authoring surface this exercises

| Surface | Used for |
| --- | --- |
| `manifest(... source_rbs_synthesizer:)` (ADR-32) | A callable receiving a source path and returning RBS source, `nil`, or `[:error, message]` for fail-soft. |
| `manifest(... config_schema:)` | The `require_magic_comment` boolean (default `false` since ADR-93) and the `reader` string (ADR-141). |
| `#prepare` + `disclose_once` | The run-level warning when the plugin resolves to no reader (ADR-141 WD1). |
| `Synthesizer#run_summary` | The one run-level `:info` line totalling the gem-only grammar the built-in reader dropped (ADR-141 WD5). |
| Per-instance `#manifest` override | Returns an instance-specific manifest with the synthesizer bound after `initialize`. |
| Fail-soft `Synthesizer` | Wraps upstream parser exceptions into `[:error, …]` tuples → the `source-rbs-synthesis-failed` `:info` diagnostic. |

## Caching

The synthesised RBS is cached per file. The cache key composes the
source file's content SHA, the plugin's id + version, and a config hash
that folds in the plugin's config, the `rbs` and `rbs-inline` versions,
and the reader the plugin resolved to (so flipping `require_magic_comment:`,
setting `reader:`, or a change of the default reader invalidates). A second
`rigor check` against unchanged sources skips the parse and Writer render.
See ADR-32 WD5, ADR-141 WD2 and ADR-6 for the cache backend.

## Dependencies

The default reader (ADR-141) is the `RBS::InlineParser` inside `rbs` 4.1
and newer, which `rigortype` already depends on. The gem reader
(`reader: rbs-inline`, and the fallback on an older `rbs`) needs the
upstream `rbs-inline` gem in the project's bundle; `rigortype` lists it
only as a development dependency, so the core analyzer stays
zero-runtime-dep per ADR-0.

## License

[MPL-2.0](../../LICENSE), same as the parent project.

## Gotchas for anyone changing this plugin

- Under `require_magic_comment: true` the `# rbs_inline: enabled` magic comment is **mandatory**
  (ADR-32 WD2): without it the plugin contributes *nothing*, so a test omitting it measures the plugin
  being absent, not failing. In the default mode (ADR-93 WD1) a file with no annotation contributes
  nothing for the same reason.
- Since ADR-141 WD7 an unset `reader:` runs the built-in reader on `rbs` 4.1 and newer. A spec that
  means the gem's reading sets `reader: rbs-inline`.
- Upstream emits **no declaration at all for a toplevel `def`** (ADR-32 WD9) — a "`#: void` does
  nothing" report that reproduces only at toplevel is this, not the annotation.
- `Prism::Location#start_offset` counts **bytes**; `String#insert` indexes **characters**. A source
  rewrite keyed on the former lands mid-word on any multi-byte file — use
  `start_character_offset`. ASCII-only fixtures stay green through this bug; mail's own `field.rb`
  is what caught it.
