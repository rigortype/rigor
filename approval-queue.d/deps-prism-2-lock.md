# Rigor accepts prism 2.x's answer for the few forms where it differs from Ruby 4.0's own parser

- **PR:** [#4122](https://github.com/rigortype/rigor/pull/4122)
- **Issue:** none
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-22

## Background

Ruby 4.0's default parser is prism 1.x. #4122 locks prism 2.3.0, which reads a few forms as Ruby's older grammar
(`ruby --parser=parse.y`) does, whatever `version:` it is given. Issue #4113 covered one group of them, and #4115
drops that error. The review of #4122 found three more:

| Form | Ruby 4.0 | `--parser=parse.y` | prism 1.9.0 | prism 2.3.0 |
|---|---|---|---|---|
| `def z = wrap "a" do \|x\| x end`, `def m = foo "a" and 1` | runs | syntax error | accepts | syntax error |
| `def m; foo; rescue E, X = 1; end` | runs | syntax error | accepts | syntax error |
| `/[]]/` | syntax error | accepts | syntax error | accepts |

The first two are false syntax errors, which Rigor's false-positive rule weighs heavily. To see how often real code
meets them, 107,852 Ruby files from 50 open source projects were parsed at `version: "4.0"` with prism 1.9.0 and with
2.3.0. No file was valid under one and invalid under the other.

## Options and trade-offs

- **Accept prism 2.x's answer.** A file that uses one of the first two forms gets a syntax error and is not analysed,
  and `/[]]/` is no longer reported. It costs no code, and prism 2.x support ships.
- **Stay on prism 1.9.** No answer changes, but Rigor cannot be installed beside a gem that needs prism 2.x, and it
  cannot parse Ruby 4.1's new syntax.
- **Reparse a rejected file with a second parser.** `RubyVM::AbstractSyntaxTree` or a bundled prism 1.x could confirm
  that Ruby 4.0 runs the file. It adds a parser to maintain, and for the endless def the tree prism 2.x recovers is
  wrong, so dropping the error is not enough: the second parser's tree would have to be analysed.

## Decision

Accept prism 2.x's answer. No file of the 107,852 is affected, each false error has a one-line workaround
(parenthesise the call's arguments, or move the assignment out of the `rescue` list), and a bundle that keeps prism
1.x is unaffected, because the gemspec admits both. The changelog fragment and
`docs/type-specification/diagnostic-policy.md` name the forms.

## To undo

Lock prism 1.9.0 again and narrow the gemspec and `nix/Gemfile` to `< 2.0`, which reverts #4122. To fix only the
`rescue` form, extend `Analysis::ParseErrorFilter`, which already drops the same error for a `rescue => X`. Nothing
else depends on this decision.
