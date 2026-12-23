# The `rbs-compat` job runs the two Ruby 4.1 integration specs beside the environment specs

- **PR:** [#4194](https://github.com/rigortype/rigor/pull/4194)
- **Issue:** [#4189](https://github.com/rigortype/rigor/issues/4189)
- **Class:** process
- **Precedent:** none — sets one
- **Decided:** 2026-12-24

## Background

The job ran only `spec/rigor/environment`. The false positives of #4189 show in analysis results on
rbs 4.4, which the lock does not carry, so no job would see them come back.

## Options and trade-offs

- Run `proc_refined_spec.rb` and `ruby41_core_methods_spec.rb` in the job: about 6 s locally per leg.
- Pin only the loaded declarations in the environment specs: no added time, but a change in overload
  selection on rbs 4.4 would pass unseen.

## Decision

Run both specs, on both legs of the matrix, since they pass on 3.x too and one command serves both.

## To undo

Remove the two paths from the job's `rspec` command in `.github/workflows/ci.yml`.
