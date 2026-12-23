# The public plugin parse helper is `parse_source(source, path: nil)`, returning the program node or nil

- **PR:** [#4186](https://github.com/rigortype/rigor/pull/4186)
- **Issue:** [#4143](https://github.com/rigortype/rigor/issues/4143)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-23

## Background

The maintainer decided on the issue that a parse helper joins the public plugin API, and left its name
and return value to the implementation. Public API is hard to change later: a third-party plugin that
calls the method, or reads what it returns, breaks when either changes.

## Options and trade-offs

Name:

- `parse_source(source, path: nil)`: says what goes in, and matches the engine's own readers of a file.
  A plugin that already has a private method of this name shadows the helper in its own class.
- `parse_ruby`: says the language, which matters to a plugin that also reads YAML or ERB, but not
  whether it takes a path or the contents.
- `parse_file(path)`: shorter to call, but it would read the file itself and either bypass
  `io_boundary` or decide its error handling (denied, missing) for every plugin.

Return value:

- The `Prism::ProgramNode`: the smallest surface. A plugin cannot reach the unfiltered `errors`, which
  is the trap the helper removes. It also cannot read comments or warnings, or say where the syntax
  error is; a plugin that needs those parses with `Prism` itself, or a later method adds them.
- The `Prism::ParseResult`: comments and warnings come free, but `errors` holds errors the target Ruby
  does not raise, and more of Prism's surface becomes part of Rigor's contract.
- A Rigor result object (node, filtered errors, comments): no trap and no lost data, at the cost of a
  new public type whose shape would be guessed without a consumer.

A rejected source:

- `nil`: what every moved reader wants (skip the file). It does not say why.
- An exception: carries a reason, but every caller has to rescue it, and one that does not turns a
  user's syntax error into a plugin crash.
- The partial tree Prism recovers: keeps some facts, but a plugin would read declarations from code the
  project's Ruby never runs.

A `nil` source raises `TypeError` rather than answering nil, so a caller's mistake is not read as a
syntax error. Bytes invalid in the source's encoding (the magic comment's, or UTF-8, not the String's own)
answer nil in code; in a comment or after `__END__` they do not, as Ruby accepts such a file. A target the loaded Prism does not support parses with Prism's default version, as
`Source::ProjectParse.with_target` does, because the run already reports the configuration.

## Decision

`parse_source`, the program node, and `nil`. It is the narrowest contract that serves the two bundled
readers moved in this PR, and a narrow one can be widened by a second method without breaking callers.

## To undo

Renaming or changing the return means editing `Plugin::Base`, its signature, `public-api.md`,
`plugin.md`, the drift snapshot, both `rigor-plugin-author` skills, the handbook page and the
`rigor-rspec` and `rigor-sorbet` calls. After a release that ships the method, it also needs a
deprecation.
