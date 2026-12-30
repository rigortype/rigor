---
name: rigor-add-reference
description: >-
  Move the pinned CRuby commit under `references/`, repair that checkout, or add another pinned upstream
  tree. Use when bumping `tool/ruby_reference.pin` or when `bin/sync-references` fails; not for product
  code, gem updates, or unpinned reference material.
metadata:
  internal: true
---

# Maintain the pinned reference checkout

`references/ruby` is upstream CRuby source, read offline to derive the builtin-method catalogs in `data/builtins/ruby_core/`: argument and return types plus per-method effect facets. It is **read-only reference material, not Rigor code**. Never require, import or copy upstream implementation into product code; read the behaviour, then implement the smallest Rigor-side equivalent.

| Piece | Role |
| --- | --- |
| `tool/ruby_reference.pin` | The upstream URL, the branch commits are taken from, and the one commit in use. |
| `bin/sync-references` (`make sync-references`) | Checks that commit out at `references/ruby`, holding only the files `tool/extract_builtin_catalog.rb` names. `--help` lists the options. |
| `references/` | Git-ignored. Each clone and worktree has its own. |

RBS signatures and the RBS implementation come from the locked `rbs` gem (`nix develop --command bundle show rbs`), not from here.

## Read CRuby source

The root `.ignore` keeps `rg` out of `references/`, so name the path and pass `--no-ignore`:

```sh
rg PATTERN --no-ignore references/ruby/array.c
```

For a file the extractor does not name, `git -C references/ruby show HEAD:vm_eval.c` prints it without checking it out. `bin/sync-references <path>...` adds paths to the checkout and `bin/sync-references --full` takes the whole tree; the next plain run goes back to the default set.

## Move the pin

The catalogs cite C source by line number (`defined_at: references/ruby/array.c:8870`), so the pin and the catalogs move in **one commit**.

1. Run `bin/sync-references`, and copy `data/builtins/ruby_core/` aside, under `tmp/`.
2. With the pin unchanged, run `nix develop --command make extract-builtin-catalogs` and save `git diff data/builtins/ruby_core` to `tmp/corrections.diff`. What it removes are hand corrections the extractor does not derive (`raises` in `c_effects`, [#756](https://github.com/rigortype/rigor/issues/756)). Restore the files with `git checkout -- data/builtins/ruby_core`.
3. Read the new commit with `git ls-remote https://github.com/ruby/ruby.git refs/heads/<branch>`, taking `<branch>` from the pin file, and write it to `commit`. For a new Ruby minor, change `branch` too.
4. Run `bin/sync-references`, then the extraction again.
5. Reapply each correction from step 2, unless the C body no longer raises.
6. For each changed file, run `nix develop --command make catalog-diff BEFORE=<copy> AFTER=<file>` and explain every purity or arity change.
7. Run `nix develop --command bundle exec rspec spec/docs/c_effects_raises_gate_spec.rb </dev/null` and check that nothing is pending. A pending example means the checkout was not read.

## Repair the checkout

Run `bin/sync-references`. It changes nothing when the checkout is right, and otherwise fixes it or says what is wrong. When it cannot, delete `references/ruby` and run it again: nothing there is Rigor's.

A clone from before the submodules were dropped has a `.git` *file* in `references/ruby`. The script refuses it and changes nothing; delete `references/ruby` (and `references/rbs`) and run it again. That leaves the submodule's data in the `.git` directory every worktree of the clone shares, which is harmless. A worktree whose own `references/*/.git` is still a file reads that data, and deleting it makes `git status` fail there. To reclaim the space, first list those worktrees:

```sh
git worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r w; do find "$w/references" -maxdepth 2 -name .git -type f 2>/dev/null; done
```

Only when it prints nothing, and with the user's agreement:

```sh
rm -rf "$(git rev-parse --path-format=absolute --git-common-dir)/modules/references"
git config --remove-section submodule.references/ruby
git config --remove-section submodule.references/rbs
```

`git config` exits non-zero for a section that is already gone.

## Add another tree

Unpinned reference material (docs sites, other type checkers) does **not** go here: it belongs in the separate `rigor-references` repository, which follows each upstream's tip. Add a tree here only when a Rigor gate must read it at a fixed revision. Give it its own pin file and extend `bin/sync-references` and `spec/tool/sync_references_spec.rb` to cover it. Do not add a git submodule.
