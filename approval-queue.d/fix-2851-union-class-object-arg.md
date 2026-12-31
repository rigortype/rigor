# A union of class objects is reported only when it is written in the argument and holds only classes Ruby defines at boot

- **PR:** [#4238](https://github.com/rigortype/rigor/pull/4238)
- **Issue:** [#2851](https://github.com/rigortype/rigor/issues/2851)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-31

## Background

#2851 asks for a report when some member of a union of class objects is refused by every overload, and calls it free of
false positives. Five reviews of earlier versions each found programs that Ruby runs and the rule reported: a guard that
narrowing does not read, a value below the member's class, a superclass the signatures leave out, and a project class
with a standard library class's name, in more spellings than a lookup could list.

## Options and trade-offs

- Report any union whose members are all refused, standard library and project classes included. It covers the issue's
  own call, and it stays wrong for a program that gives such a name another class.
- Report core classes wherever the union comes from. A local may have been tested, a subclass may override the method
  that returns the union, and inside a class body `String` may be the constant of a gem's superclass or of a module
  mixed in through a variable.
- Report core classes that the argument itself writes, where Ruby reads `Object`'s own constants. Little is reported,
  and only a file Rigor does not read, or an evaluated String, can make a report wrong.

## Decision

The third. The classes, on both sides, are those Ruby defines before it loads a file, proven unrelated by the relation
#3994 added, and the project binds none of their names under any owner. A missed report is cheaper than a report on a
correct program.

What it gives up, all of it silent before this change too:

- a union that holds a standard library, gem or project class, or is passed to overloads that take one, which includes
  #2851's own `getresources` call;
- a bare `String` written in a class or module body (`::String` is reported there);
- a union that reaches the call through a local, a method or another constant;
- a union that names a class the project reopens, or whose name it uses for another constant;
- a union with only some members refused.

## To undo

Remove `lib/rigor/analysis/check_rules/class_object_union.rb`. In `argument_type.rb`, make `class_object_argument?`
true for a `Type::Singleton` alone and drop the union branch of `class_object_refused?`. Keep the rest of
`class_object_overload_mismatch`: it is the report for a single class object (#2828). The `<declared:K>` marks and
`ClassObjectFlow#object_constants` then have no reader. `ParamOverlap.apart?` stays, since overload selection uses it.
