# Which pull requests still test both Rubies, and the coverage check runs on Blacksmith

- **PR:** [#4473](https://github.com/rigortype/rigor/pull/4473)
- **Issue:** none
- **Class:** process
- **Precedent:** none — sets one
- **Decided:** 2026-12-31

## Background

The maintainer asked for each pull request's CI to run on one of Ruby 4.0 and 4.1, with the other covered nightly or before a release. The request left open which version stays, which pull requests still run both, and how to shorten the queue for the small jobs that others wait on.

## Options and trade-offs

- **Keep 4.0 or 4.1.** 4.0 is the Flake's Ruby, so a failure reproduces locally. 4.1 would find new-version breakage first, on a Ruby no contributor has installed by default.
- **Run both on some pull requests, or on none.** A change to the version file, the gemspec, `Gemfile`, `Gemfile.lock` or `ci.yml` can break one Ruby alone, so those run both at the old cost. Any other change that breaks only 4.1 reaches `master` and is found by the daily run.
- **`shard-coverage` on a GitHub-hosted runner or on Blacksmith.** The hosted runner costs nothing and waited behind the other jobs. Blacksmith starts sooner and adds a short paid job, and makes this required check depend on that service, as Lint and `CI required` already do.

## Decision

4.0 on pull requests and in the merge queue; both on the daily run, on release pull requests and on the paths above. `shard-coverage` runs on Blacksmith.

## To undo

In `.github/workflows/ci.yml`, make the "Choose the Ruby versions" step always emit the whole `series`, and set `shard-coverage`'s `runs-on` back to `ubuntu-latest`. The Ruby bump skill and `contribution-flow.md` describe the current rule and would change with it.
