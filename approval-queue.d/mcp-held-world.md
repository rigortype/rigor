# What the world `rigor mcp` holds is keyed by, when it is rebuilt, and what it does on whole-second timestamps

- **PR:** [#4223](https://github.com/rigortype/rigor/pull/4223)
- **Issue:** [#4183](https://github.com/rigortype/rigor/issues/4183)
- **Class:** open-choice
- **Precedent:** [ADR-142](../docs/adr/142-agent-navigation-commands.md)
- **Decided:** 2026-12-24

## Background

ADR-142 WD6 says `rigor mcp` holds a project world for the navigation tools, reloads the configuration and compares the language server's world key on every call, and keeps no daemon and no index on disk. `docs/internal-spec/mcp.md` already said a cross-call cache must invalidate on file changes and that each tool's document equals the command's on the same disk state. WD6 and #4183 left the key, the cases that fall outside the language server's per-request check, and the behaviour on a filesystem with whole-second timestamps to the implementation. The PR also records WD6 in ADR-33 as a dated amendment, which adds no decision of its own.

## Options and trade-offs

- **The key and how many worlds.** The server's working directory and the configuration file the call loads, one world at most; or one world per configuration file seen. Several worlds multiply the memory a held world costs (about a million live slots on Redmine) for a client that alternates configurations, which no known client does.
- **A changed configuration or world key.** Reset the one context in place, or build a second and swap. In place keeps one context alive at any time.
- **A target the command refuses as written** (no such file, a position outside it; exit 64). Keep the world, or drop it as an exit 70 does. The refusal says nothing about the world, and dropping makes a typo cost a full rebuild.
- **A plugin that synthesizes methods** (`heredoc_templates`, `trait_registries`, `nested_class_templates`). After an edit to a configured file, rebuild the whole world, or track which files each template read. The per-file tracking does not exist in the plugin contract; without it a reused world can answer with a method the edit removed.
- **`dependencies.source_inference:`.** Rebuild on every call, or watch the gem sources. Nothing watches them today, so reuse could serve a stale answer.
- **Whole-second timestamps.** A same-size rewrite in the second of the read leaves the stat tuple unmoved ([#1586](https://github.com/rigortype/rigor/issues/1586)). Options: relax the specification's MUST for such filesystems; treat every whole-second modification time as racy in `Cache::FileDigest`, which also re-hashes the Nix store's files (all at time 1) on every warm `rigor check`; or distrust such a tuple on the held path only and compare bytes. The last costs a read and a digest of each such file on every call: on a tree whose files all have whole-second times the per-call floor is the cost of hashing the configured files.
- **A plugin's `:stat` listing row**, which holds tuples and no bytes. Rebuild whenever it lists a whole-second file, which rebuilds on every call for an unpacked archive under a Rails plugin; or only while such a file's times are not a whole second older than the start of the build that read it. A modification time in the future never becomes older, so the last rule would rebuild on every call for one; the change time alone can decide there. Where the change time is in the future too (a file server whose clock runs ahead), nothing can settle and the world is still rebuilt.
- **`CorpusCache`'s key.** Add the change time, so a rewrite that restores the modification time is seen; or leave it for a separate change. The held world is what makes the cache outlive one command.

## Decision

- The key is the working directory and the loaded configuration file. One world is held; another key replaces it, and a changed configuration or world key resets the context in place.
- A target refused as written keeps the world. A raise or an exit 70 leaves none.
- An edit to a configured file rebuilds the world when a loaded plugin declares synthesized methods. A non-empty `dependencies.source_inference:` rebuilds on every call.
- The MUST stays. On the held path a tuple whose modification time is a whole second is not trusted: configured, signature and plugin-read files are compared by their bytes, the required-features scan reads such a file again, and `cache.validation: digest` is honoured. A `:stat` listing row is disbelieved only while a whole-second file it lists is not settled against the start of the build; for a modification time later than that start, the change time alone decides. `Cache::FileDigest.stat_fresh?` and the on-disk caches are unchanged, so #1586 stays open for `rigor check`.
- The per-file `WorldWatch::Records` rule, the plugin-row rule and the scan-memo rule also apply to `rigor lsp`, and the scan memo to `rigor check`.
- `CorpusCache` keys on the change time too.

## To undo

The key and the rebuild cases are `Rigor::Navigation::HeldWorld` and `LanguageServer::ProjectContext#catch_up`; the whole-second rules are `CorpusCache#trusted?`, `WorldWatch::Inputs#file_rows_fresh?` and `#tuples_trusted?`, `RequiredFeatures#stamp_trusted?` and the per-file rule in `position_index_cache.rb`. Each has its sentence in `docs/internal-spec/mcp.md` § "The held world" and its example in `spec/rigor/mcp/server_held_world_spec.rb` or the class's own spec. Returning `{}` from `Rigor::MCP::Server#navigation_options`, so no `navigation_world:` reaches the three navigation commands, puts them back on one world per call.
