# A save round's reload moves the language server's world epoch only when the configuration's content moved

- **PR:** [#3743](https://github.com/rigortype/rigor/pull/3743)
- **Issue:** [#3731](https://github.com/rigortype/rigor/issues/3731)
- **Class:** open-choice
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-05

## Background

#3731's fix gives `ProjectContext` a world epoch: a build that started under an earlier epoch installs nothing. The brief asked that the epoch move on `reset_world`, on `invalidate!` and on the save round's configuration reload. Every save round reloads `.rigor.yml` and gets a new `Configuration` object, so "the reload moves the epoch" needed a reading: on every reload, or only on one that changed something.

## Options and trade-offs

- **Every reload.** Simple, but every save drops the whole world: the environment, the project scan, the discovery bundles and every position index, and discards any build in flight. A save of an unrelated file would cost the next hover a cold rebuild (seconds on a large project).
- **A reload whose content moved.** The content is what the world token already compares of a configuration (ADR-134 WD7): `Configuration#to_h`, the `effects:` identity and the effects mode, now `WorldWatch.configuration_content`. A reload that changes none of them keeps the world; one that changes any drops it and moves the epoch, whether or not a world key was held yet. Before this, a change was noticed only through the save round's world key, which a world holds only once its environment or project scan began; a cache store or discovery listing built before that survived a `.rigor.yml` change.
- **Only through the world key, as before.** Leaves that gap open, and a build that had not taken the key yet could install fields read from the old configuration.

## Decision

A reload whose content moved. It is the configuration comparison the token already makes, so the two cannot disagree about whether the configuration changed, and a save that changes nothing costs nothing. `lsp:` keys (`Configuration#to_h` leaves them out) do not move the epoch, as they did not move the token or the world key.

## To undo

Drop the `else` clause of `ProjectContext#reload_configuration`; the world key comparison in `#project_diagnostics` then decides alone, as before. `spec/rigor/language_server/project_context_spec.rb` § "world builds racing a reset", "discards a cache store built from the old .rigor.yml after a save round moved the cache path", depends on it (without it the round waits on the stale build and the example fails).
