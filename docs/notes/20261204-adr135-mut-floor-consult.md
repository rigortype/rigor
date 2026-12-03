# ADR-135 after slice M1: the dual consult on the mutable-value floor

Status: research note behind a ratified decision. The maintainer accepted
[ADR-135](../adr/135-mutable-value-floor.md) on 2026-12-04, amended to the consult's option 1b; the ADR's
§ Amendment 2026-12-04 holds the decision. Everything here is the evidence the
ruling read, written 2026-12-04. The figures were measured on slice M1's branch (PR #3644, engine commit
`6dd612a01`, a prototype of ADR-135 S3's rule over `origin/master` `f140f4265`). Local paths are replaced by
placeholders.

Related: [the design record ADR-135 was written from](20261202-v050-design-mut.md); slice M1's report is the body
of PR #3644 and its comment on #3557.

`[V]` marks what a consultant verified by a command or a `file:line`, `[I]` what it inferred.

## What the two consultants were asked

M1 measured the floor as first drafted (a hash shape to the nominal): 21 soundness-matrix rows turn from `stale`
to `sound`, and 5 of 375 seeded detections survive a hand-off nothing in the project answers. Each consultant read
that report blind to the other and was asked whether to accept the ADR, amend it or narrow it, re-running M1's
instruments as needed.

## Synthesis (the coordinator's, read by the maintainer)

The full reports are fable.md and opus.md in this directory.

#### Points both consultants reached independently (high confidence)
- Do not accept ADR-135 as drafted.
- Strike "then S3 lands with those argument rows first": rows win back only 17 detections.
- Rewrite the Consequences with M1's per-kind numbers.
- The receiver-call and frame-access part (the #3541 D3 and #3578 D4 flips, 7 of 21) costs about 1 seeded detection. It is
  cheap and safe, and ships under any option.
- The real trade sits at argument hand-offs to an untyped receiver, `X.new` or implicit self.
- M1's numbers are biased or lower bounds:
  - most lost seeds sit on dead locals (297 of 370; 73 have a later read);
  - GitLab supplies about two thirds of the seeds;
  - the seeds are synthetic;
  - the matrix cannot price the difference between the floor variants.

#### Where they differ
- **Fable.** Accept the ADR with WD1 and WD6 amended, under option 1b: the floor keeps a hash shape's key set (closed,
  required keys, gradual values). This is measured:
  - all 21 flips kept;
  - 225 of 375 rowless detections kept, including all 222 typo'd-key detections;
  - F-1 clean on Redmine and Mastodon (0 / 0);
  - shaped −49.

  The 150 element-class detections stay lost until callee summaries arrive (S5).

  Residue: key-set folds (`size`, `key?`, `if h[:k]`) survive a callee that adds or removes a key. That is the same as
  base today. Its exposure is 8 sites out of 213. Fable wants it pinned as `stale` matrix rows first.
- **Opus.** Amend the rule to an evidence-keyed floor (A): floor only where the program shows code the engine cannot
  read. v0.5.0 ships only the measured part (the D3 and D4 fixes); the ADR stays Draft. Decide untyped receivers later
  (D-f), triggered by a prototype of B, which reports at an assumption tier under `strict` only. Option C, Opus's nearest
  to Fable's 1b, was judged riskier: it predicts a new false positive when a callee adds a key.

#### Found by only one consultant
- **Fable.** The prototype misses nested hand-offs (statement_evaluator.rb:5354 handles only the statement's own call;
  about 24% of calls are nested), so M1's numbers are lower bounds. The ruling being revisited is #3331's, not #3351's.
- **Opus.** A kept argument to a resolved project callee is a borrow in the prototype, so M1 is a lower bound for the
  full ADR. B is an assumption-tier finding.

#### Coordinator's read
Fable's 1b is the one option measured end to end. It keeps every false-positive fix and 60% of the rowless detections.
Its residue is not new: base folds the key set already. Opus's C concern (a callee adds a key, giving a new false
positive) applies to optional keys; 1b uses required keys and measured 0 rows added. Recommendation:
- v0.5.0: accept ADR-135 amended to 1b.
- Ship the D3 and D4 fixes.
- Add the key-add and key-remove matrix rows as `stale`.
- Fix the prototype's nested-hand-off gap and re-run M1 before S3 lands.
- Prototype B for v0.6.

One correction to the synthesis, made in the ADR: Opus's concern about a callee that adds a key is not confined to
optional keys. Under required keys `if h[:added]` still folds on a key outside the literal (Fable § 2, option 1b).
That is the residue #3646 tracks.

## The Fable 5.2 report

`[V]` = verified here by a command or a `file:line`; `[I]` = inferred. Everything ran through `nix develop` on the
measurement worktree `W = <the M1 worktree>` (`6dd612a01`). Floor
variants were loaded with `RUBYOPT=-r…/vocab_patch2.rb`; no checkout was edited. Controls [V]: the patch with no
variant reproduces `tmp/cells-proto2.json` on all 185 rows, base on this tree gives 1,855 and 2,752 rows, and the
prototype gives the report's −53 shaped expressions. Scripts and outputs are in
`FW = <the consult scratch directory>`.

#### 1. Verdict: amend the rule, then accept

The measured trade is two trades. The 21 flips and 220 of the 370 lost detections rest on different facts, and the
drafted floor erases one, a hash literal's key set, that no flip reads [V]. Amend WD6 so an unproven use floors a
hash shape's values and keeps its keys, rewrite Consequences with the figures below, and delete "then S3 lands with
those argument rows first", which wins back 17.

The ruling this revisits is #3331's (2026-11-18; its "Revisit when" weighs this floor against #2670). It is not
###3351's: that one is a guard fact, was decided to remove a false `call.possible-nil-receiver`, and belongs to S8
[V: issue bodies, the note's slice table].

##### Where the 21 flips sit [V: log arm on each row, `FW/flips-log.json`]

| Hand-off kind | Flips | Detections lost there (370) |
|---|---|---|
| Receiver call the class does not answer, or the project redefines | 4 | 1 |
| Frame access | 3 | 0 (no seed) |
| Argument, untyped receiver | 6 | 160 |
| Argument, typed receiver, call not followed | 4 | 32 |
| Argument, `X.new` | 1 | 69 |
| Argument, implicit self | 1 | 56 |
| Argument, signature only | 2 | 30 |
| Argument a core container keeps | 0 | 22 |

By fact [V]: 11 flips quiet an always-truthy finding that read the value at a key the literal has, a String's
value, or a size. 10 quiet an `undefined method` that read an Array element's class. None reads a key the literal
lacks. All 222 typo'd-key detections are `undefined method 'to_str' for nil`, which needs only that the key is
outside the literal.

#### 2. Options

| | Flips kept (21) | Rowless detections kept (375) | With a later read (73) | Rows added, Redmine / Mastodon | `lib` shaped |
|---|---|---|---|---|---|
| Draft (prototype) | 21 | 5 | 0 | 0 / 0 | −53 |
| Draft + 45 stdlib rows | not run | 22 | 5 | not run | not run |
| 1a. Keys kept, optional | 21 [V] | 225 [V] | 40 [V] | **+1** / 0 [V] | −49 [V] |
| 1b. Keys kept, required | 21 [V] | 225 [V] | 40 [V] | 0 / 0 [V] | −49 [V] |
| 2. S3 at receiver and frame events only | 7 [V] | 374 [I] | 73 [I] | not run | not run |
| 3. Key set beside the type | 21 [I] | 225 [I] | 40 [I] | 0 / 0 [I] | −53 [I] |

**Option 1: the floor keeps a hash's keys.** A hash shape floors to the same keys, closed, with every value
gradual; tuples and Strings floor as drafted. It is WD6's frozen-container floor ("keeps its arity and keys")
applied to hashes at every unproven use, about fifteen lines in `callee_block_floor`
(`lib/rigor/inference/unknown_store_widening.rb:125`) [I].

- Measured [V]: the matrix equals the prototype's in kind, findings and dumps on all 185 rows. All 222 typo'd-key
  detections stay; the 150 element detections stay lost (E10's ruling). No row is added off the seeded lines.
- 1a fails F-1: `redmine/lib/redmine/wiki_formatting.rb:33` draws `def.return-type-mismatch`, a sig-gen record pin
  against the optional keys, on correct code.
- 1b passes F-1 but keeps what base has today: `h.size == 2`, `h.key?(:name)` and `if h[:added]` still fold after
  the hand-off (`FW/p4`). The matrix has no row for a callee that adds or removes a key, which is why both read 21.
- Exposure of that residue [V: `FW/later_keys2.rb`, with a control that finds 213 seed lines]: at 213 rowless hash
  sites the frame later reads a literal key at 7 (8 reads, all inside the literal) and calls a size or presence
  method at 1.
- Failure mode removed: the single bit. Disbelief in values, sizes and element classes stops erasing the names the
  program wrote.

**Option 2: S3 only where unknown code is called on the object or on the frame.** Floor as drafted at receiver
calls nothing models and at frame access; argument hand-offs stay as today.

- Measured [V]: 7 flips (#3541 ×4, #3578 ×3) and one `sound → withheld`. One detection lost [I: each lost seed has
  exactly one escaping kind].
- Cost: #3331, #2494, #601 and #2700 stay known limitations.
- It removes nothing of the failure mode; it stops at the seam where the trade is empty. That seam is thinly
  measured: 76 of 1,944 logged hand-offs, 3 seeded sites.

**Option 3: the key set beside the type.** The binding floors as drafted, so WD1 stays whole. The floor records the
literal's keys as a per-local side fact (ADR-101 WD1's shape), and a literal-key read outside them answers `nil`
under ADR-101's optimistic mark: `h[:nmae].upcase` reports, while `if h[:nmae]`, sizes and `key?` certify nothing.

- Estimate [I]: option 1's detections (same fact, another carrier) with the prototype's type tier.
- Cost: a fact with a payload, one dispatch hook, and the shape-tier stamp WD12 already asks for.
- It removes the coupling between what the type certifies and what dispatch may use as evidence.

Rejected: a lower-severity report on element methods re-fires 10 of the 21 flips [I].

#### 3. Recommendation

- **v0.5.0:** accept ADR-135 with WD1 and WD6 amended to say that an unproven use withdraws certainty (values,
  sizes, element classes) and not the literal's key vocabulary. Ship S3 with option 1b. Before that, add matrix
  rows for a callee that adds a key and one that removes a key, pinned `stale`, so the residue is on the record.
- **If the maintainer will not hold an unproven key set:** ship option 2 and leave argument hand-offs to the ruling.
- **Wait:** option 3, which closes 1b's residue, alongside S4a's cause-taking `Dynamic`. The 150 element
  detections wait for callee summaries (S5), starting with `X.new` → `initialize`. Stdlib rows are not worth a
  slice: 17 detections.
- Neither side has a rate. Base → prototype removes no row on `lib`, Redmine, Mastodon or any seeded file. The code
  in question is build-then-pass, so this is a policy call, and option 1b makes it cheap in both directions.

#### 4. Measurements that would settle the rest

Run from `W`, load below 10.

1. **Blind-spot rows.** Add the rows to `spec/fixtures/oracle_rows/mut_soundness_matrix.yml`, then per arm:
   `RUBYOPT=-r$FW/vocab_patch2.rb RIGOR_MUT_ARM=proto RIGOR_MUT_VOCAB=hashreq MUT_M1_OUT=$FW/cells.json nix develop --command bundle exec rspec tool/mut_m1/matrix_cells.rb </dev/null`
2. **`lib` check and O12 under 1b** (I ran coverage and the seeded `lib` files only): the same environment with
   `bundle exec exe/rigor check --no-cache --no-baseline --workers=0 --format json --config .rigor.gates.yml lib </dev/null`,
   against the variables unset; then `sig-gen --print` both ways.
3. **Option 2 on seeds, measured:** `RIGOR_MUT_KINDS=receiver_rowless,receiver_voided,frame_access` in
   `$FW/run_vocab.sh`, then `nix develop --command ruby $FW/vtally.rb tmp/m1 <out>`.
4. **Nested hand-offs** (§ 5): after the hook walks nested calls, `$FW/p3/prog.rb` must go silent on lines 10, 13
   and 19 under `RIGOR_MUT_ARM=proto`; then rerun `tool/mut_m1/run_target.sh` and `run_f1.sh`.
5. **Realistic seeds:** a transposed key and a method another class answers (`tool/mut_m1/inject.rb:87`), then
   rerun 3's tally.

#### 5. What makes M1's numbers untrustworthy

- **The prototype misses nested hand-offs.** `statement_evaluator.rb:5354` calls `MutFloorPrototype.after_call`
  for the statement's call only, while the engine's own floor four lines above walks the receiver chain. In
  `FW/p3`, `o.record(c).done`, `puts(o.record(d))` and `[o.record(f)]` log nothing and keep their detection [V].
  About 24% of calls passing a literal-bound local sit in such positions (297 of 1,262, syntactic, `FW/nested.rb`)
  [I]. The 1,944 hand-offs, "0 rows added" and −53 are lower bounds.
- **80% of the 375 sit on dead locals.** Only 73 are at sites where the frame reads the local again (`tmp/tally.txt`).
- **"Rowless" includes readable project constructors.** `Reader.new(a)` with a read-only `initialize` in the same
  file logs `unresolved … escapes=true`; `Reader.total(c)` logs `resolved` (`FW/p2`) [V]. 69 detections sit at
  `.new`, so "no row can reach them" describes the census, not the code.
- **One target, without its framework.** GitLab holds 250 of 375, analysed with no Rails signatures:
  `content_tag`, `link_to`, `*_path`, `perform_async`, logger and metrics calls count as "nothing answers" [V].
- **The seeds are not typos.** `KEY_zz_typo` is far from any key and `zz_mut_seed` is a name no class answers, so
  the run cannot separate a typo from a wrong-class method, which is the only kind that collides with #601 and #2700.
- **The matrix cannot price what separates the floors.** Three floors give identical cells [V].

## The Opus report

I ran the prototype's log arm (`RIGOR_MUT_ARM=log`, worktree `6dd612a01`) over each flipped matrix program alone, and recomputed M1's tallies from `tmp/m1/*`. Each lost seed has exactly one escaping kind, so the last column partitions the 370.

| Hand-off kind | Flips (matrix rows) | Detections lost there |
|---|---|---|
| frame access | 3: the three `d4-*` rows | 0 (13 hand-offs, 0 seeds) |
| receiver the core class does not answer, or a project definer voids | 4: d3-project-def-on-core, d3-reopen-reader, d3-method-missing, i7-include | 1 (55 hand-offs, 3 seeds) |
| typed project receiver, method unresolved | 5: open-2633, open-2673, rt-h2, rt-j2 (`list=`), rt-h1-zsuper (`Sub.new`) | 41, plus 44 at constructors |
| implicit self | 1: open-2401 (inside `R.class_eval`) | 65 |
| signature-only | 2: open-2667 (`Kernel#print`, voided by a hook definer), open-2612 (`bind_call`) | 13 |
| untyped receiver | 6: open-601-sink, open-2494, open-2609, open-2700, open-3331 ×2 | 167 |
| core keeper, stdlib | 0 | 22, 17 |

#### 1. Verdict: amend the rule; do not accept it as drafted for v0.5.0

The acceptance criteria can now be met. But the drafted trigger floors at every rowless hand-off, and on real code it removed nothing: 0 rows on `lib`, Redmine and Mastodon, and 0 off-seed rows in 30 targets' seeded files. It hides 370 of 375 seeded detections, and the ADR's fallback, argument rows, is capped at the 17 stdlib ones. Yet 7 of the 21 flips cost 1 detection, so narrow S3 to evidence rather than drop it.

#### 2. Options

**A. Evidence-keyed S3.**
- **Mechanism.** Floor where the analysed program shows code the engine failed to read:
  - frame access, `yield` and `super`;
  - a receiver use that a project definer voids, or that the core class does not answer (D3, D4);
  - a typed project receiver, or implicit `self`, whose ancestry holds a definer the census cannot read (a generated writer or delegator, a computed or hook `define_method`, `method_missing`, zero-argument `super`, a rebound `self`);
  - a signature-only callee such a definer voids, and `bind_call`.

  Untyped receivers, gem and stdlib signatures and core keepers keep today's reading. #2700's scan already counts an in-place mutator (`out << a`) as a holder.
- **False positives fixed.** 15 of 21: 7 proven by the prototype, 8 needing the definer evidence wired. open-2625 stays `sound`. The six untyped rows stay `stale` as named deviations.
- **Detections kept.**
  - At least 224: the 5 kept today, plus 167 untyped, 22 keeper, 17 stdlib and 13 signature.
  - Of the other 151, reading the roughly 60 callee names: project helpers would floor (`check_rate_limit!`, rubocop-ast's `def_callback`). Rails helpers, `perform_async`, `create!` and `upsert`, and constructors whose `initialize` only keeps its argument would not.
  - I estimate 325–345 kept in all. This is unmeasured.
- **Cost and risk.**
  - It needs ADR-119 definer facts per (class, selector).
  - Testing by selector name alone fails: 267 of the 331 losses outside keepers and stdlib have a definer of that name somewhere in the paths.
  - At untyped receivers A goes back to the refutation stance. State that as a WD4 axiom ("a callee the program does not show borrows its arguments").
- **What it removes.** The line is drawn by evidence, not by site kind. The trade at untyped receivers is postponed, not removed.

**B. An assumption-tier finding.**
- **Mechanism.**
  - Floor as drafted. Keep the type from before the floor in a per-local slot until the local is reassigned; drop the slot at a merge where the branches disagree.
  - Recheck only `call.undefined-method` on a receiver chain rooted at that local (`x.m`, `x[k].m`, `x.first.m`) against the slot.
  - Report it under a separate rule, off below `strict`, that names the call it assumes did nothing.
  - No certainty judgment, elision, return type or callee typing reads the slot.
- **False positives fixed.** All 21 leave the primary rules. Under `strict` the 10 element-method ones return, labelled; the 11 always-truthy ones never do.
- **Detections kept.** None under `balanced`. All 370 under `strict`: every seed is such a chain.
- **Cost and risk.**
  - One Scope slot, a bounded re-typing step at one diagnostic site, and one rule ID.
  - ADR-135 rejected an optimistic mark because a stale type flows into what is derived from it; here the stale type never enters the type.
  - It is not prototyped. A derived local (`x = a.first`) gets no assumption finding, which costs only precision.
- **What it removes.** Today one bit, keep or floor, answers both "what is the type?" and "what is worth reporting?". B gives each its own answer. The trade becomes a severity-profile setting instead of a line re-drawn per site kind.

**C. WD12's split at hand-offs with no evidence.**
- **Mechanism.** Where A keeps the fact, drop what certainty judgments read: value pins, String values, emptiness, size and key presence. Keep a closed key set only so a missing key still reads `nil`.
- **False positives fixed.** 19: A's 15, plus the always-truthy open-2494, open-2609 and open-3331 ×2. open-601-sink and open-2700 stay.
- **Detections kept.** A's, plus the typo'd-key seeds at those kinds (104 of the 167 untyped losses). The 63 element seeds there stay lost.
- **Cost and risk.** A callee that adds a key (`opts[:x] ||= v`, `parse!(into: opts)`) turns that `nil` into a new false positive, and no matrix row covers it. It also needs WD12's unbuilt machinery.

#### 3. Recommendation

- **v0.5.0.** Ship A's measured part as the D3 (#3541) and D4 (#3578) defect fixes, which decision #7 lets proceed without the ADR: frame access and receiver voiding, 7 flips for 1 seeded detection. Add no floor at keepers or stdlib callees, and no argument-row table.
- **ADR-135 stays Draft.**
  - Consequences gets the per-kind M1 numbers and says three things plainly: the rowless floor hides about 99% of the seeded bugs at those sites; rows win back at most 17; the 21 flips are repros, and no corpus row moved.
  - Strike "then S3 lands with those argument rows first".
  - S3's scope becomes A.
  - Add a deferred decision, D-f, for untyped receivers and gem signatures: the floor, B or C. Its trigger is B prototyped on the seeded corpus.
- **v0.6.** A's definer evidence, with its cost measured; then D-f.

#### 4. Measurements that would settle it

1. **A's exact cost.** Make the prototype's `ESCAPES` read `RIGOR_MUT_ESCAPES`, then run into a fresh `tmp/m1`:
   ```sh
   RIGOR_MUT_ESCAPES=frame_access,receiver_rowless,receiver_voided,yield,super \
     tool/mut_m1/run_target.sh NAME TARGET tmp/scan/NAME.txt
   ruby tool/mut_m1/tally.rb tmp/m1 --callees
   ```
2. **The thinly sampled kinds.** Seed:
   - frame access: 13 hand-offs, 0 seeds;
   - `yield` and `super`: 8 hand-offs, 0 seeds;
   - rowless receivers: 55 hand-offs, 3 seeds;
   - union locals: 753 hand-offs, 0 seeds (open-3331-union is a flip). This one means extending `seeds_for` in `tool/mut_m1/inject.rb` to union members.
3. **Definer certainty.** Log ADR-119's certainty per (receiver class, selector) in `MutFloorPrototype.log`, then run `RIGOR_MUT_ARM=log` over the 30 targets.
4. **Real staleness at untyped receivers.** For each of the 445 untyped hand-offs, run `CalleeWriteCensus` over every project definition of that selector, and count how many write, keep and borrow.
5. **Gem-callee rows.** Add `ruby_prelude` matrix rows for a gem method that writes an argument on an untyped receiver and for a callee that adds a key. Then run `bundle exec rspec spec/integration/mut_soundness_matrix_spec.rb </dev/null`.

#### 5. Instrument caveats

1. **"21 against 370" compares unlike things.** A matrix row must run under plain Ruby, so every flip's mutating callee is project code. The one gem-like row (`d3-undefined-method`, through `ruby_prelude`) stays `stale`. On real code the arm removed 0 rows. Neither side is a rate.
2. **GitLab supplies 248 of the 370**, and 648 of its gems lack RBS, which feeds the untyped kind. The ratio holds without GitLab (122 of 125); the count does not.
3. **297 of the 370 follow a hand-off after which the frame never reads the local.** The realistic exposure is 73 detections at 54 sites.
4. **"Resolved" means today's write census.** A kept argument to a resolved project callee is a borrow in the prototype (`resolved` is not in `ESCAPES`; `mut_floor_prototype.rb:49-51, 139-140`). WD2 item 3 and WD8 make it an escape. "284 of 289" therefore measures S3 only, and M1 is a lower bound for the ADR.
5. **"Cost 0" at frame access, `yield`, `super` and rowless receivers is unsampled**, not measured.
6. **Minor.** `lib`'s seeded copy holds the `baseline.rb` seeds twice (lines 275–278). That is the "lib: removed 2" line in `tmp/tally.txt`.

## The measured variant of the floor

Fable's variants were loaded over the M1 prototype with `RUBYOPT=-r<this file>`, so no checkout was edited.
`RIGOR_MUT_VOCAB=hashreq` is option 1b as measured; `hash` is 1a. Two things in it differ from what ADR-135 WD6
now says, both from the review of 2026-12-04:

- it rebuilds every kept key as required (`HashShape.new(pairs, extra_keys: :closed)`), which turns an optional
  key required. No seeded site has an optional key, so the figures do not see it. WD6 keeps each key's presence;
- it leaves an empty or open shape to the drafted floor, as WD6 does.

```ruby
# frozen_string_literal: true
# Scratch probe (consult): variants of the 135-M1 prototype arm, loaded with RUBYOPT=-r. Edits nothing in a checkout.
#   RIGOR_MUT_VOCAB=hash   a hash shape floors to the same keys, all optional, values Dynamic[top] (closed vocabulary)
#   RIGOR_MUT_KINDS=a,b    only these (pseudo-)kinds escape. `unresolved` splits into unresolved_untyped,
#                          unresolved_self, unresolved_typed; any callee ending `.new` is `constructor`.
tp = TracePoint.new(:end) do |t|
  next unless t.self.name == "Rigor::Inference::MutFloorPrototype"

  tp.disable
  t.self.singleton_class.class_eval do
    define_method(:probe_kinds) do
      @probe_kinds ||= (raw = ENV.fetch("RIGOR_MUT_KINDS", nil)) ? raw.split(",").to_set : :all
    end

    define_method(:pseudo_kind) do |kind, callee|
      return "constructor" if callee.to_s.end_with?(".new") && %i[unresolved signature_only].include?(kind)
      return kind.to_s unless kind == :unresolved
      return "unresolved_untyped" if callee.start_with?("(untyped).")
      return "unresolved_self" if callee.start_with?("self.")

      "unresolved_typed"
    end

    define_method(:probe_floor) do |type|
      base = Rigor::Inference::UnknownStoreWidening.callee_block_floor(type)
      next base unless %w[hash hashreq].include?(ENV["RIGOR_MUT_VOCAB"])

      case type
      when Rigor::Type::HashShape
        next base if type.pairs.empty? || !type.closed?

        floor = Rigor::Inference::UnknownStoreWidening::FLOOR
        pairs = type.pairs.transform_values { Rigor::Inference::DynamicOrigin.untyped(floor) }
        (ENV["RIGOR_MUT_VOCAB"] == "hashreq" ? Rigor::Type::HashShape.new(pairs, extra_keys: :closed) : Rigor::Type::HashShape.new(pairs, optional_keys: pairs.keys, extra_keys: :closed))
      when Rigor::Type::Union then Rigor::Type::Combinator.union(*type.members.map { |m| probe_floor(m) })
      else base
      end
    end

    define_method(:apply) do |evaluator, node, scope, name, kind, callee|
      next scope unless scope.locals.key?(name)

      type = scope.local(name)
      next scope unless carrier?(type)

      frozen = scope.construction_fact?(name, Rigor::Inference::MutFloorPrototype::FROZEN)
      row = Rigor::Inference::MutFloorPrototype::ROWS.include?(callee)
      escapes = Rigor::Inference::MutFloorPrototype::ESCAPES.include?(kind) && !row && !frozen
      escapes &&= probe_kinds == :all || probe_kinds.include?(pseudo_kind(kind, callee))
      log(evaluator, node, type, local: name, kind: kind, callee: callee, escapes: escapes, row: row, frozen: frozen)
      next scope unless flooring? && escapes

      floored = probe_floor(type)
      next scope if floored == type

      pending << [name, type, floored]
      scope.with_mutated_local(name, floored)
    end

    define_method(:after_statement) do |evaluator, stmt, current, mark|
      acc = current
      yield_super_nodes(stmt).each do |node|
        kind = node.is_a?(Prism::YieldNode) ? :yield : :super
        argument_locals(node).uniq.each do |name|
          next unless acc.locals.key?(name) && carrier?(acc.local(name))

          acc = apply(evaluator, node, acc, name, kind, kind.to_s)
        end
      end
      queue = pending
      index = mark
      while index < queue.size
        name, type, floored = queue[index]
        index += 1
        next unless acc.locals.key?(name)

        bound = acc.local(name)
        next unless bound == type || (bound.is_a?(Rigor::Type::Union) && bound.members.include?(type))

        acc = acc.with_mutated_local(name, bound == type ? floored : probe_floor(bound))
      end
      acc
    end
  end
  warn "[probe] MutFloorPrototype patched" if ENV["RIGOR_MUT_PROBE_DEBUG"]
end
tp.enable
```

## Figures per hand-off kind

The per-kind split of the 375 rowless detections is not in either report. It was recomputed from M1's saved
outputs and Fable's 1b run with the consult's `bykind.rb`:

```ruby
require "json"
require "set"
root, vdir = ARGV
def pk(e)
  k, c = e["kind"], e["callee"].to_s
  return "constructor" if c.end_with?(".new") && %w[unresolved signature_only].include?(k)
  return k unless k == "unresolved"
  return "unresolved_untyped" if c.start_with?("(untyped).")
  return "unresolved_self" if c.start_with?("self.")
  "unresolved_typed"
end
def idx(path)
  return nil unless File.size?(path)
  JSON.parse(File.read(path, encoding: "UTF-8")).fetch("diagnostics").reject { |d| d["severity"] == "info" }.to_set { |d| [d["path"], d["line"]] }
end
t = Hash.new { |h, k| h[k] = Hash.new(0) }
Dir.glob(File.join(root, "*", "seeds.json")).sort.each do |f|
  name = File.basename(File.dirname(f)); next if name == "probe"
  b = idx(File.join(File.dirname(f), "base.json")); p = idx(File.join(File.dirname(f), "proto.json")); v = idx(File.join(vdir, "#{name}.json"))
  next unless b && p && v
  JSON.parse(File.read(f))["seeds"].each do |s|
    esc = s["events"].select { |e| e["escapes"] }
    next if esc.empty?
    key = [s["path"], s["line"]]
    next unless b.include?(key)
    kinds = esc.map { |e| pk(e) }.uniq
    kinds.each do |k|
      t[k][:base] += 1; t[k][:proto] += 1 if p.include?(key); t[k][:vocab] += 1 if v.include?(key)
      t[k][:typo] += 1 if s["seed"] == "typo_key"
    end
    t["ALL"][:base] += 1; t["ALL"][:proto] += 1 if p.include?(key); t["ALL"][:vocab] += 1 if v.include?(key); t["ALL"][:typo] += 1 if s["seed"] == "typo_key"
  end
end
t.sort_by { |_, h| -h[:base] }.each { |k, h| puts "#{k}: base #{h[:base]} (typo #{h[:typo]}), proto keeps #{h[:proto]}, vocab keeps #{h[:vocab]}" }
```

`ruby bykind.rb <the M1 worktree>/tmp/m1 <the 1b run's output directory>` printed (`proto` is the drafted floor,
`vocab` is 1b):

```
ALL: base 375 (typo 222), proto keeps 5, vocab keeps 225
unresolved_untyped: base 163 (typo 100), proto keeps 3, vocab keeps 102
constructor: base 69 (typo 40), proto keeps 0, vocab keeps 40
unresolved_self: base 58 (typo 32), proto keeps 2, vocab keeps 33
unresolved_typed: base 32 (typo 24), proto keeps 0, vocab keeps 24
signature_only: base 30 (typo 15), proto keeps 0, vocab keeps 15
core_kept: base 22 (typo 11), proto keeps 0, vocab keeps 11
receiver_rowless: base 1 (typo 0), proto keeps 0, vocab keeps 0
```

The consult's `vtally.rb` over the same directories gives the totals ADR-135 quotes: rowless typo'd key 222 → 2
(draft) → 222 (1b); rowless element 153 → 3 → 3; rowless with a later read 73 → 0 → 40; every other site 300 → 295
→ 299; off the seeded lines, 0 rows added. GitLab holds 403 of the 586 rowless seeds and 250 of the 375 rowless
detections.

## Later uses of the handed-off hash (the review's scan)

The review of the amended ADR (2026-12-04) asked what the frame does with the hash after the hand-off, since that
is where a stale key set can matter. Its syntactic scan over M1's rowless typo'd-key sites: 236 sites, 48 with any
later read of the local. By use, a site counted once per category:

| Later use | Sites |
|---|---|
| passed on as an argument | 32 |
| receiver of `[]` (10 reads; Fable's scan found every literal-key read inside the literal) | 10 |
| `**h` | 6 |
| value in a hash literal | 3 |
| `h[k] op= v` | 2 |
| a bare statement | 2 |
| condition of an `if` | 1 |
| last expression | 1 |

Receiver selectors: `[]` 10, `[]=` 1, `keys` 1. So one site bears a fold on the key set (`keys`), six pass the
hash as `**h`, and no read is of a key outside the literal. Fable's earlier scan (213 sites, another site filter)
counted 8 sites: 7 with a literal-key read and 1 with a size or presence method. Neither scan counts what the 32
re-hand-offs, the 6 `**h` or the derived values do with the key set downstream.
