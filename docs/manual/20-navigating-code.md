# Finding definitions and references

Before you rename, remove or change the signature of a method, you want to
know what defines it and who calls it. Three commands answer that from a
shell, with no editor: `rigor symbols`, `rigor definition` and
`rigor references`. They are **experimental**: the flags and the
`navigation/v0` JSON document may still change.

The answers are lists of places to read. **None of them, an empty one
included, proves that a method is unused.** See
[What an answer does not see](#what-an-answer-does-not-see).

The examples come from a small project with `paths: [lib]`. `definition` and
`symbols` take declarations from the `paths:` files; `references` reads every
project file git does not ignore. A `references` answer ends with a `not seen:`
line and a `symbols` answer with `not listed:` (both left out below unless
shown); `definition` prints no such statement.

## Find the name

`rigor symbols` lists the classes, modules, methods and constants your
project declares whose full name contains a query:

```sh
rigor symbols total
```

```text
2 declarations matching "total"
method Demo::Invoice#total  lib/demo/invoice.rb:15
method Demo::Invoice#total_label  lib/demo/invoice.rb:19
```

A printed name is a target for the two commands below, although either may
refuse it (`references` takes methods only, and `definition` refuses a method
that no `def` writes, such as an `attr_reader`). A target is `Foo`, `Foo#bar`,
`Foo.baz` or `FILE:LINE:COL`, 1-based with the column counted in bytes. A
name that matches only the end of a project name lists the candidates and
exits `2`:

```text
$ rigor definition 'Invoice#total'
rigor definition: ambiguous symbol; ask again with one of the candidates
Demo::Invoice#total
```

## Where is it defined?

```sh
rigor definition 'Demo::Invoice#total'
```

```text
lib/demo/invoice.rb:15:9
        def total
            ^
```

`--overrides` adds the definitions that project subclasses and includers put
ahead of this one; only the files in `paths:` are read for them. It does not
list the ancestor definitions this one overrides, and a class reopened outside
`paths:` (in `spec/`, say) is silently missing. A refusal is
all or nothing and exits `1`: `rigor definition 'Demo::Invoice#number'` on an
`attr_reader` prints `rigor definition: site_unrecoverable`.

## Who calls it?

```sh
rigor references 'Demo::Invoice#total'
```

```text
references to `total` of Demo::Invoice#total
3 bound (definitions: 1, calls: 2), 2 unresolved, 0 foreign, 2 inert, 0 other_name: 7 rows
bound definitions: 1 (2 unresolved)
lib/demo/invoice.rb
  15:9 def total
bound calls: 2 (2 unresolved)
lib/demo/checkout.rb
  11:23 "paid #{invoice.total}"
lib/demo/invoice.rb
  20:17 "total: #{total}"
unresolved site.untyped-receiver: 1
lib/demo/checkout.rb
  19:14 [entry.total, entry.reference_code]
unresolved mention.symbol: 1
lib/demo/invoice.rb
  5:27 SORT_KEYS = %i[number total].freeze
foreign: 0 (--verdict foreign lists them)
inert: 2 (--verdict inert lists them)
other_name: 0 (--verdict other_name lists them)
not seen: names built at run time (send, public_send, define_method with a computed name); callers outside the corpus (a gem, the framework, a vendored directory, a submodule); git-ignored files; calls that do not spell the name (Foo.new for initialize, x.(), interpolation, for, &x, pattern matching)
```

Every row where the name is spelled is printed or counted. The first line names
the **family** the rows belong to. It can be wider than the class you asked
about: where `Coupon < Discount` both define `label`, asking about
`Coupon#label` answers ``references to `label` of Demo::Coupon#label,
Demo::Discount#label``. A rename covers the whole family or none of it.

- **`bound`**: a definition or call Rigor attributes to that family.
- **unresolved**: a row it could not decide, under a reason code. Here
  `entry` has no known type, so `entry.total` may or may not be this method.
  An unresolved row is **not** a non-caller.
- **mentions** (`mention.*`, among the unresolved): the name as a symbol, a
  string, a template word, a code-like comment. A `before_action :name` or a
  view can be the only caller. Each group shows its first 5 rows unless you pass
  `--mentions`, or no call row is `bound` or unresolved.
- **`foreign`, `inert`, `other_name`**: decided to be something else (another
  class's method, a word that is not a call, prose comments and strings
  included, a variable with the same name). `--verdict NAME` lists them.

An attribute is two methods. Ask about `Foo#bar` and about `Foo#bar=`: neither
binds the other's calls, the `attr_*` line is not a `bound` definition, and
`@bar` is under `other_name`. A parameter or keyword that only shares the name
is listed there as well and is not part of the attribute.

Unlike the editor, the command puts no time limit on typing the files that
spell the name. The [CLI reference](02-cli-reference.md#rigor-references) lists
the flags and exit codes.

## What an answer does not see

A name built at run time leaves no row. Take this class:

```ruby
module Demo
  class ReportExporter
    def initialize(rows)
      @rows = rows
    end

    def export_csv
      @rows.map { |row| row.join(",") }.join("\n")
    end

    def export_tsv
      @rows.map { |row| row.join("\t") }.join("\n")
    end
  end
end
```

Another file calls it through a computed name, as
`@exporter.public_send("export_#{format}")` with `:tsv`. The answer for
`export_tsv` holds its own `def` and nothing else:

```text
$ rigor references 'Demo::ReportExporter#export_tsv'
references to `export_tsv` of Demo::ReportExporter#export_tsv
1 bound (definitions: 1, calls: 0), 0 unresolved, 0 foreign, 0 inert, 0 other_name: 1 rows
bound definitions: 1 (0 unresolved)
lib/demo/report_exporter.rb
  13:9 def export_tsv
bound calls: 0 (0 unresolved)
...
```

The method is live. Search past every answer, for a fragment of the name
(`git grep --untracked -n 'export_'`) and for `send`, `public_send` and
`define_method`. Other things no answer sees are callers outside your
project's files (a gem, the framework, a vendored directory, a submodule),
git-ignored files, and calls that do not spell the name (`Foo.new` for
`initialize`, `x.()`, interpolation, `for`, `&x`, pattern matching).

For a class or module there is no `references` answer: `definition` lists the
places that declare it, and you find its uses with a text search.

## From an agent

The bundled [`rigor-navigate`](08-skills.md) skill walks an AI agent through
this before it renames or removes something. With the
[MCP server](10-mcp-server.md), the same documents come from
`rigor_symbols`, `rigor_definition` and `rigor_references`. The binding
behaviour is the
[navigation specification](../internal-spec/navigation.md).
