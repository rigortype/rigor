# Rigor accepts prism 2.x's answer where it follows parse.y and not Ruby 4.0's default parser

- **PR:** [#4122](https://github.com/rigortype/rigor/pull/4122)
- **Issue:** none
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-22

## Background

Ruby 3.4 and 4.0's default parser is prism 1.x. #4122 locks prism 2.3.0. On some code that Ruby's
two parsers read differently, it answers as the older one (`ruby --parser=parse.y`) does, whatever `version:` it is given. Issue #4113 covered one group of
such forms, and #4115 drops that error. The reviews of #4122 found more. **This list holds the examples found so far
and is not complete;** the decision covers the whole class.

| Form | Ruby 4.0, prism 1.9.0 | `--parser=parse.y`, prism 2.3.0 |
|---|---|---|
| `x = foo "a" or raise "b"`, `x += foo "a" or 1`, `x = foo "a" in Integer` | accept | syntax error |
| `x = not a`, `return not a`, `foo(not a)` | accept | syntax error |
| `def z = wrap "a" do \|x\| x end`, `def m = foo "a" and 1`, `def m = foo "a" in b` | accept | syntax error |
| a constant write in the exception list or reference expression of a def's `rescue`: `rescue E, X = 1` | accept | syntax error |
| a character class that opens with `]`: `/[]]/`, `/[]a]/` | syntax error | accept |

All but the last row are false syntax errors, which Rigor's false-positive rule weighs heavily. To see how often real
code meets them, 107,852 Ruby files from 50 open source projects were parsed at `version: "4.0"` with prism 1.9.0 and
with 2.3.0. No file was valid under one and invalid under the other. In 27,905 fuzzed snippets, every place where
2.3.0 was wrong and 1.9.0 right matched parse.y's answer.

## Options and trade-offs

- **Accept prism 2.x's answer.** A file that uses one of the rejected forms gets a syntax error and is not analysed,
  and `/[]]/` is no longer reported. It costs no code, and prism 2.x support ships.
- **Stay on prism 1.9.** No answer changes, but Rigor cannot be installed beside a gem that needs prism 2.x, and it
  cannot parse Ruby 4.1's new syntax.
- **Reparse a rejected file with a second parser.** `RubyVM::AbstractSyntaxTree` or a bundled prism 1.x could confirm
  that Ruby 4.0 runs the file. It adds a parser to maintain, and for the endless def the tree prism 2.x recovers is
  wrong, so dropping the error is not enough: the second parser's tree would have to be analysed.

## Decision

Accept prism 2.x's answer. No file of the 107,852 is affected, each false error found has a small workaround
(parentheses, or moving the assignment out of the `rescue` clause), and a bundle that keeps prism 1.x is unaffected, because the gemspec admits both. The changelog fragment and
`docs/type-specification/diagnostic-policy.md` describe the class and name the examples.

## To undo

Lock prism 1.9.0 again and narrow the gemspec and `nix/Gemfile` to `< 2.0`, which reverts #4122. To fix only the
`rescue` form, extend `Analysis::ParseErrorFilter`, which already drops the same error for a `rescue => X`. Nothing
else depends on this decision.
