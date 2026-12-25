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
- **List the classes and leave what their RBS omits unknown** (taken), driven by `data/builtins/skeleton_classes.yml`. Fails open for any method. It costs typos on these four classes and their sig subclasses, and an inherited signature no longer checks arity or argument types there. A project that declares one of them in full is read as partial too.

## Decision

Take the list. It follows ADR-5 and the shape of the `OpenStruct` entry in `CORE_OVERLAY_OPEN_RECEIVERS`, and extends it: the dispatcher also declines a private method such a class only inherits, on a receiver other than `self`.

## To undo

Empty `data/builtins/skeleton_classes.yml`, or remove `Environment::SkeletonClasses`, `MethodDispatcher::SkeletonSurface`, `ReceiverPredicates.skeleton_receiver?` / `skeleton_ancestor?` and the two `unreachable_inherited?` calls. `spec/rigor/environment/skeleton_classes_spec.rb` then fails as #4310's reports return.
