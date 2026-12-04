# The occurrence scan lists files with `git ls-files`, skips binary files and symlinks, and reads every file as bytes

- **PR:** [#3659](https://github.com/rigortype/rigor/pull/3659)
- **Issue:** [#3566](https://github.com/rigortype/rigor/issues/3566)
- **Class:** open-choice
- **Precedent:** [#3616](https://github.com/rigortype/rigor/pull/3616)
- **Decided:** 2026-12-04

## Background

Slice 2730-R2 builds `References::OccurrenceScan`, ADR-136 WD1's corpus and tiers 0 and 1. WD1 says the corpus is
every text file under the project root, dotfiles included, outside `VENDOR_DIRS` and outside git-ignored paths,
and that each file has one kind: Ruby (by extension, basename or a `ruby` shebang), RBS, template, or other text.
It does not say how "git-ignored" is computed, what counts as a text file, what to do with a symlink, or how a
file's encoding is handled. Rigor had no `.gitignore` reader before this slice.

## Options and trade-offs

1. **Git-ignored paths.** Asking git (`git ls-files --cached --others --exclude-standard`) applies `.gitignore`,
   `.git/info/exclude` and the user's global excludes exactly as git does, and costs one child process per scan.
   A Ruby `.gitignore` parser costs no process and would drift from git on negation, nested files and global
   excludes. Outside a work tree there is nothing to ask; reading `.gitignore` files there anyway would apply
   rules git itself does not.
2. **A root that its surrounding work tree ignores** (a checkout copied under another repository's `tmp/`): asking
   that outer git lists nothing, so the scan would see an empty project. Walking the directory instead reads it.
3. **Binary files.** git's heuristic (a NUL byte in the first 8000 bytes) is cheap and the one users already see
   in `git diff`. A UTF-16 text file is binary by that rule.
4. **Symlinks.** Following them can read a file twice or one outside the root (WD1's stated limit). Skipping them
   misses a symlinked Ruby file.
5. **Encodings.** Decoding each file in its declared encoding needs the magic comment for Ruby and a guess for the
   rest. Reading bytes needs neither: WD6 already defines identifier bytes as `[A-Za-z0-9_]` and every byte of
   0x80 or above, which keeps a stem inside a UTF-8 or Shift_JIS identifier from matching, and Prism reads the
   Ruby file's own magic comment.

## Decision

Ask git inside a work tree whose root is not itself ignored, and walk the directory otherwise (vendor trees and
submodules are left out either way, by the existing `ProjectFiles.own`). Treat a NUL in the first 8000 bytes as
binary and leave the file out. Skip symlinks. Read every file as bytes, and let Prism decode Ruby. The git child
runs with `GIT_OPTIONAL_LOCKS=0`, so the scan writes nothing, not even an index refresh. Each choice errs toward
reading what git would show a user; the misses (a UTF-16 file, a symlinked Ruby file, ignore rules outside git)
are listed as known limits in the PR.

The kind tables follow the design record's lists: Ruby extensions `.rb .rake .ru .gemspec .thor .jbuilder
.builder .rabl`, the `*file` DSL basenames and `.irbrc`/`.pryrc`, templates `.erb .rhtml .haml .slim .liquid`, and
`.rigor.yml`, `.rigor.dist.yml` and `.rigor-effects.yml` as their own kind for `mention.rigor-config`.

## To undo

The listing is `Corpus#git_paths` and `Corpus#walked_paths`, the kinds are `Corpus#kind`, all in
`lib/rigor/references/corpus.rb`, pinned by `spec/rigor/references/corpus_spec.rb`. Nothing consumes the scan yet;
R3 (#3567) will.
