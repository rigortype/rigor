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
  10:23 "paid #{invoice.total}"
lib/demo/invoice.rb
  20:17 "total: #{total}"
unresolved site.untyped-receiver: 1
lib/demo/checkout.rb
  18:14 [entry.total, entry.reference_code]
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
  17:9 def export_tsv
bound calls: 0 (0 unresolved)
...
```

The method is live: the same class has `public_send("export_#{format}")`, and a
caller passes `:tsv`. Neither spells `export_tsv`. A whole-word search finds
only the `def` too; the fragment finds the caller:

```sh
git grep --untracked -n 'export_'
```

Then follow the computed name: who calls `export`, and with what argument?
`rigor references 'Demo::ReportExporter#export'` answers the first half.

## Reason codes of unresolved rows

| Code family | What it says |
| --- | --- |
| `site.*` | A call whose receiver or lookup Rigor could not settle (`untyped-receiver`, `unknown-self`, `split-receiver`, ...). |
| `surface.*` | The set of methods the receiver can reach is not closed (an open or unplaceable mixin, an incomplete hierarchy). |
| `definer.*` | A `def` whose owner is not settled. |
| `mention.*` | The name written without a call: a symbol, a string, a template, a comment, a `&:name`, a signature, a file Rigor could not classify. |
| `pattern.*` | A spelling that can assemble the name. Its absence proves nothing. |
| `world.*` | Not typed (a `--deadline`). Run again without it. |

Renaming an `attr_*` accessor: `definition` refuses it, `references` answers,
and the instance variable of the same stem is under `other_name`
(`--verdict other_name`). `attr_reader :number` and `@number` change together or
not at all.

## Searching past the ledger

| The answer does not see | Search with |
| --- | --- |
| Names built at run time | The fragment, then the reflective calls (below) |
| Git-ignored or vendored files | `grep -rnw name .` over the directories in question (`git grep` skips ignored files, and untracked ones without `--untracked`) |
| Calls that do not spell the name | `Foo.new` for `initialize`; `x.()` for `call`; `"#{x}"` for `to_s`; `for` for `each`; `&x` for `to_proc`; `case ... in` for `deconstruct` |
| Callers outside the repository (a gem's public API, a framework) | No search here finds them. Say so, and ask. |
| A class or module's uses | `git grep --untracked -nw Invoice`, plus the string forms a framework derives (`"invoice"`, `invoices`) |

```sh
git grep --untracked -n 'export_'
git grep --untracked -nwE 'send|public_send|define_method|method'
```

A search that finds nothing is not proof either. Report what was searched.
