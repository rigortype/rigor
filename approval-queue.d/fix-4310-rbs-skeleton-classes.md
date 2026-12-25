# A class upstream RBS declares as a skeleton is listed by name, and what it leaves out is unknown

- **PR:** [#4332](https://github.com/rigortype/rigor/pull/4332)
- **Issue:** [#4310](https://github.com/rigortype/rigor/issues/4310)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

rbs 4.3.0 declares `Gem::Package`, `TarHeader`, `TarReader` and `TarReader::Entry` with a constructor each, so correct calls on them were reported as `call.undefined-method` and `Gem::Package.open` read as `Kernel#open`. #4310 named two shapes, a stand-down of the classes or an overlay declaring their real surface, and left the choice open.

## Options and trade-offs

- **An overlay declaring the public methods** (`data/core_overlay/`). Keeps return types and catches typos. It is a closed list of method names, so the next method RubyGems adds is reported again. Rejected.
- **List the classes and leave what their RBS omits unknown** (taken), driven by `data/builtins/skeleton_classes.yml`. Fails open for any method. It costs true reports on these four classes and on their sig subclasses: `Rd.new(io).typo` on `class Rd < Gem::Package::TarReader` goes unreported, inherited signatures no longer check arity or argument types (`Rd.new(io).frozen?(1)`), and the value of an implicit or `self` `Kernel` call inside them is unknown (`binding.typo`). A project that declares one of them in full is read as partial too.

## Decision

Take the list. It follows ADR-5 and the shape of the `OpenStruct` entry in `CORE_OVERLAY_OPEN_RECEIVERS`, and extends it: the list reaches subclasses a signature declares, and the dispatcher also declines a private method such a class only inherits, on an implicit or `self` receiver too unless it is a `bot` `Kernel` method or not a `Kernel` one.

## To undo

Either of two routes. Empty `data/builtins/skeleton_classes.yml`. Or delete `Environment::SkeletonClasses` with its data file and spec, and everything that names it: the three `require_relative`s, the two `unreachable_inherited?` calls (`rbs_dispatch.rb`, `block_probe.rb`), `ReceiverPredicates.skeleton_receiver?` / `skeleton_ancestor?` / `skeleton_shadowable?` / `ABOVE_EVERY_CLASS` with their calls in `unbounded_receiver_surface?`, `unauthoritative_inherited_signature?` and `undefined_method.rb` (two), and the `SkeletonClasses::Ancestry` include in `RbsLoader`. Either way `spec/rigor/environment/skeleton_classes_spec.rb`'s silent examples fail as #4310's reports return.
