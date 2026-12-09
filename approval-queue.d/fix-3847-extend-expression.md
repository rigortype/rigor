# Type the result of an extend, or of a tap block that opens its parameter's singleton, as Dynamic over its receiver

- **PR:** [#3882](https://github.com/rigortype/rigor/pull/3882)
- **Issue:** [#3847](https://github.com/rigortype/rigor/issues/3847)
- **Class:** open-choice
- **Precedent:** [#1722](https://github.com/rigortype/rigor/issues/1722)
- **Decided:** 2026-12-09

## Background

`Dog.new.extend(QuackMixin).quack` reported `call.undefined-method`, and so did a local, a method return or an interface argument holding that value, and `Dog.new.tap { |x| x.extend(QuackMixin) }.quack`. CRuby answers each. Only the statement form `e.extend(M)` on a local was exempt, through the lexical exemption of `LexicalMethodSites` (#1722). The issue allowed either typing the result as carrying the module's methods or staying silent, and the choice was left to the lane.

## Options and trade-offs

- Type `o.extend(M)` as the receiver plus `M`'s instance methods (an intersection). This keeps arity and argument checks on `M`'s methods, but it needs `M` resolved to a module the dispatcher can read, an intersection that dispatch handles on every tier, and a fallback for a module set Rigor cannot name. It is the larger change and the one most likely to report something false on a shape nobody tested.
- Extend the lexical exemption to more syntax. That covers the call written right on the `extend` but not a local, a method return or an argument, since the value leaves the syntax the exemption reads.
- Answer `Dynamic[T]` over the receiver's type `T`. The value carries "unknown members may exist" wherever it flows, so `call.undefined-method` and the interface-argument check (`UndefinedMethod.reports_call?`) withhold on it, as they do on any `Dynamic` receiver. The cost is that a call on that value is checked less: a misspelt method or a wrong argument count on an extended object goes unreported.

## Decision

`Dynamic[T]`, in `Inference::SingletonOpenedResult`, applied to every call's dispatched type in `ExpressionTyper#call_type_for`. It covers `o.extend(...)`, a `send` / `public_send` / `__send__` that may name `extend` (`Source::ReflectiveCall.may_name?`), and `o.tap { |x| ... }` whose block opens `x` by a spelling the #1722 exemption reads (any `x.instance_eval` / `x.instance_exec` and any call on `x.singleton_class` count, whatever their block holds). False positives outrank precision here, and the brief offered this as the cheap, sound option.

## To undo

Remove the `SingletonOpenedResult.apply` call in `ExpressionTyper#call_type_for` and delete `lib/rigor/inference/singleton_opened_result.rb`. The #3847 examples in `spec/rigor/analysis/check_rules/argument_type_spec.rb` then fail, and the issue's forms report again.
