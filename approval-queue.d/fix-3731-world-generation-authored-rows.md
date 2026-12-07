# ProjectContext's two world installs carry hand-authored parameter types, so `environment` and `project_scan` keep rendering their declared returns

- **PR:** [#3743](https://github.com/rigortype/rigor/pull/3743)
- **Issue:** [#3731](https://github.com/rigortype/rigor/issues/3731)
- **Class:** gate-row
- **Precedent:** [#2316](https://github.com/rigortype/rigor/pull/2316)
- **Decided:** 2026-12-05

## Background

#3731 builds each field of the language server's world through `WorldEpoch`, which installs a build only under the epoch it started under, and under its lock. A reflective first version (`instance_variable_get` / `_set` on the owner) moved `sig/rigor/language_server/project_context.rbs`'s provenance residue from 0 to 2: `rigor sig-gen` could no longer render `environment: () -> Rigor::Environment` or `project_scan: () -> Rigor::Analysis::ProjectScan`. It also left `@environment` looking always nil to `rigor check`. The owner ruled that the pin stays, with no `sig-gen gap` marker, and that both accessors end in a typed ivar read.

A reflection-free install still leaves the field untyped. The class ivar census credits no write made inside a block or lambda, nor one from a local (#3740). A guarded install is always one or the other: the lock is a block, and the value was built outside it.

## Options and trade-offs

- **Move the pin to 2, or mark the rows `sig-gen gap`.** Ruled out by the owner.
- **Declare the ivars in `sig/` (`@environment: Rigor::Environment?`).** Probed: a lambda write still makes the ivar untyped, so the reader stays unrendered.
- **Declare the parameter of the method that installs the field.** The census types an ivar assigned from a declared parameter (`DeclaredParamWrites`), so `@environment = environment` in `install_environment` is typed. `environment` loops until `@environment` is set and returns it, and renders `Rigor::Environment`. The cost is two private, hand-authored rows.

## Decision

Two private rows in `sig/rigor/language_server/project_context.rbs`, each with an `# authored:` marker:

- `install_environment: (Rigor::Environment environment, untyped features, untyped signatures) -> void`
- `install_project_scan: (Rigor::Analysis::ProjectScan scan) -> void`

Both are `-> void`, so the provenance gate counts them as `return_intent` and earned. The file's residue stays at 0, and `environment` and `project_scan` are generated-equivalent again.

Where the parameter types come from:

- `rigor type-of` reads `Rigor::Analysis::ProjectScan` at the `prepare_project_scan` call that builds the scan.
- For the environment, `rigor type-of` reads `Rigor::Environment` at the `Environment.for_project` call that `ProjectEnvironment.for_scan` answers, and `rigor sig-gen` proposes that return for `for_scan`. At the `ProjectContext` call site, `type-of` reads `Dynamic[top]`, because `for_scan` has no signature of its own.

#2316 is the precedent: it declared `Scope#initialize`'s keywords in `sig/`, typed as the readers they feed, so
those readers became generated or parameter intent and the file's residue pin fell, with `# authored:` notes where
sig-gen still proposed less. The fit is close: hand-authored parameter types that let sig-gen render the readers
built from them. Here the rows belong to two private installers rather than `initialize`.

## To undo

Fix #3740 so the census credits a write made inside a block or from a local, then delete both rows; `environment` and `project_scan` should still render. Reverting #3731's install path to `@x ||= build` also drops them, and brings #3731's race back.
