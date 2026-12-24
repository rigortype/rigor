# Reading the answer, and searching past it

## A ledger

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
not seen: names built at run time (send, public_send, define_method with a computed name); ...
```

(The `not seen:` line is cut here; the command prints it in full.) A rename of
`total` edits the three `bound` rows, and has to decide `entry.total` (what is
`entry`?) and `:total` in `SORT_KEYS` (who sends those keys?).

## An empty-looking ledger

```text
references to `export_tsv` of Demo::ReportExporter#export_tsv
1 bound (definitions: 1, calls: 0), 0 unresolved, 0 foreign, 0 inert, 0 other_name: 1 rows
bound definitions: 1 (0 unresolved)
lib/demo/report_exporter.rb
  13:9 def export_tsv
bound calls: 0 (0 unresolved)
...
```

The method is live. A whole-word search finds only the `def` too; the fragment
finds a dispatcher in another file:

```sh
git grep --untracked -n 'export_'
# lib/demo/download_job.rb:10:      @exporter.public_send("export_#{format}")
# lib/demo/report_exporter.rb:9:    def export_csv
# lib/demo/report_exporter.rb:13:    def export_tsv
```

Then follow the computed name: who calls `DownloadJob#run`, and with what
argument? (`lib/demo/checkout.rb` passes `:tsv`.)

## A family wider than the class you asked about

`Coupon < Discount`, and both define `label`:

```text
references to `label` of Demo::Coupon#label, Demo::Discount#label
4 bound (definitions: 2, calls: 2), 0 unresolved, 0 foreign, 0 inert, 0 other_name: 4 rows
bound definitions: 2 (0 unresolved)
lib/demo/coupon.rb
  7:9 def label
lib/demo/discount.rb
  11:9 def label
bound calls: 2 (0 unresolved)
lib/demo/coupon.rb
  14:7 label
lib/demo/price_tag.rb
  8:23 Discount.new(5).label
...
```

`rigor definition --overrides 'Demo::Coupon#label'` prints only `Coupon`'s
`def`. Renaming that one and every `bound` call breaks `Discount.new(5).label`:
rename both definitions and both calls, or nothing.

## An attribute

`attr_accessor :rate` on `Discount` needs two questions. `references
'Demo::Discount#rate' --verdict=other_name`:

```text
1 bound (definitions: 0, calls: 1), 1 unresolved, 0 foreign, 0 inert, 5 other_name: 7 rows
  coupon.rb   13:20 order.rate = rate      (bound call: the reader)
  discount.rb  5:20 attr_accessor :rate    (mention.symbol: the declaration)
  coupon.rb   12:12 self.rate = 10         (other_name from here on)
  coupon.rb   13:13 order.rate = rate
  discount.rb  7:20 def initialize(rate)
  discount.rb  8:7  @rate = rate
  discount.rb  8:15 @rate = rate
```

and `references 'Demo::Discount#rate='`:

```text
1 bound (definitions: 0, calls: 1), 1 unresolved, 0 foreign, 0 inert, 5 other_name: 7 rows
  coupon.rb   12:12 self.rate = 10         (bound call: the writer)
  coupon.rb   13:13 order.rate = rate      (site.untyped-receiver)
```

(Both are condensed: headers left out, paths shortened, notes added, and the
five `other_name` rows of the writer's answer omitted.) In the writer's answer
the declaration is one of those five. An `attr_writer` alone can answer
`0 bound, 0 unresolved, 1 other_name`, and that one row is the declaration.

The parameter `rate` of `initialize` is listed too and is a different thing:
only the `rate` of `@rate` follows the attribute. Had it been
`initialize(rate:)`, renaming that keyword would change every `new(rate: 5)`.

## Reason codes of unresolved rows

| Code family | What it says |
| --- | --- |
| `site.*` | A call whose receiver or lookup Rigor could not settle (`untyped-receiver`, `unknown-self`, `split-receiver`, ...). |
| `surface.*` | The set of methods the receiver can reach is not closed (an open or unplaceable mixin, an incomplete hierarchy). |
| `definer.*` | A `def` with no settled owner, or (`definer.outside-analysis`) one in a file outside `paths:`, often a real override. |
| `mention.*` | The name written without a call: a symbol, a string, a template, a comment, a `&:name`, a signature, a file Rigor could not classify. |
| `pattern.*` | A spelling that can assemble the name. Its absence proves nothing. |
| `world.*` | Not typed (a `--deadline`). Run again without it. |

## Searching past the ledger

| The answer does not see | Search with |
| --- | --- |
| Names built at run time | The fragment, then the reflective calls (below) |
| A gem or Ruby calling your override | No command shows the library's callers. Check the library's documentation |
| Git-ignored or vendored files | `grep -rnw name .` over the directories in question (`git grep` skips ignored files, and untracked ones without `--untracked`) |
| Calls that do not spell the name | `Foo.new` for `initialize`; `x.()` for `call`; `"#{x}"` for `to_s`; `for` for `each`; `&x` for `to_proc`; `case ... in` for `deconstruct` |
| Callers outside the repository (a gem's public API, a framework) | No search here finds them. Say so, and ask. |
| A class or module's uses | `git grep --untracked -nw Invoice`, plus the string forms a framework derives (`"invoice"`, `invoices`) |

```sh
git grep --untracked -n 'export_'
git grep --untracked -nwE 'send|__send__|public_send|define_method|method|instance_method|alias_method|eval|instance_eval|class_eval|module_eval'
```

A search that finds nothing is not proof either. Report what was searched.
