# #4198 closes with `IO::Buffer#hexdump(0, 8, nil)` silent, and that row moves to #4319

- **PR:** [#4302](https://github.com/rigortype/rigor/pull/4302)
- **Issue:** [#4198](https://github.com/rigortype/rigor/issues/4198)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

#4198 asks for `nil` offsets and lengths on `IO::Buffer#get_string` and `#clear` and for `hexdump`'s three arguments to be accepted, and lists calls that must keep reporting, `hexdump(0, 8, nil)` among them. rbs declares `hexdump: ()`. A `| ...` overlay arm stands beside that empty arm, and the argument check over several arms skips a position that any one arm lacks, so no argument of `hexdump` is checked.

## Options and trade-offs

- **The `| ...` form.** The six calls of the issue are silent, and a project's own `| ...` overload and any arm a later rbs adds survive. `hexdump(0, 8, nil)` and other wrong-typed `hexdump` arguments are not reported, and `get_string` and `clear` report fewer wrong arguments than before.
- **A module `IO::Buffer` prepends.** It replaces the definition, so `hexdump` and `get_string` keep their argument reports and parameter names. It also hides an overload a project adds with `| ...`, which would then be reported as an error, and any arm a later rbs adds.
- **Waiting for #4319.** Nothing is lost, and every valid call stays reported until the argument check changes.

## Decision

The `| ...` form. A missed `TypeError` is cheaper than an error on a call the project declared. The unmet row is an acceptance row of #4319.

## To undo

Reopen #4198, or move the three arms to a prepended module. The example "keeps an overload a project adds to hexdump" in `spec/rigor/environment/io_buffer_nil_offsets_spec.rb` pins the reason for the current form.
