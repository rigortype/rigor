# RBS for the analyzer's own libraries

`prism` and `rbs` are in `Rigor::Environment::DEFAULT_LIBRARIES`. The `prism` gem ships its RBS in `sig/`, but the
copy that comes with Ruby as a default gem has no `sig/`. That copy satisfies Rigor's gemspec, so a plain
`gem install rigortype` leaves the `prism` library without signatures. Calls on Prism objects then go unchecked, and
the `RBS::*` classes that name `Prism::Comment` fail to build
([#4166](https://github.com/rigortype/rigor/issues/4166)).

The copies here fill that hole. `Rigor::Environment::BundledLibrarySignatures` adds the one for the running `prism`'s
release line to the RBS repository that `prism` is looked up in. RBS asks the gem's own `sig/` first, so a `prism`
that ships one is read from there and the copy is not loaded. Nor is it loaded when the
project or a signature it loads declares `Prism` itself, in RBS, in inline RBS or in Ruby source: the copy then says nothing about the
project's `Prism`, and two declarations of one constant would cost the environment on `rbs` 3.x.

```
data/library_sigs/
  <library>-<release line>/      # one RBS repository root
    LICENSE.upstream             # source, version and license
    <library>/<version>/         # the `.rbs` files of the gem's `sig/`, unchanged
```

These files are upstream's, byte for byte. A declaration upstream omits goes to `data/vendored_gem_sigs/prism/`, which
loads on top of either source.

## Updating a copy

When `Gemfile.lock` moves `prism`, `spec/rigor/environment/bundled_library_signatures_spec.rb` fails until the copy of
that release line is the locked version's. Replace the version directory with the gem's `sig/`, and update the version
in `LICENSE.upstream`. A line whose surface differs, a new major or one that removes a public method, needs a
directory of its own and a row in `BundledLibrarySignatures::LINES`. `prism-1.8` is there for `Prism.lex_ripper`,
which 1.9 removed.
