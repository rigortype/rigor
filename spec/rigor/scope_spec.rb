# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Scope do
  let(:scope) { described_class.empty }

  describe ".empty" do
    it "uses the default environment" do
      expect(scope.environment).to equal(Rigor::Environment.default)
    end

    it "starts with no local bindings" do
      expect(scope.local(:x)).to be_nil
    end

    it "starts with an empty fact store" do
      expect(scope.fact_store).to be_empty
    end

    it "is frozen" do
      expect(scope).to be_frozen
    end
  end

  # Issue #1667 — a plugin-declared refined block's modules, stamped at block entry.
  describe "#with_declared_refinements" do
    it "appends each module once at its first position, survives derivation, and unions on a join" do
      declared = scope.with_declared_refinements(%w[A B]).with_declared_refinements(%w[B C])
      derived = declared.with_local(:x, Rigor::Type::Combinator.constant_of(1))

      expect(declared.declared_refinements).to eq(%w[A B C])
      expect(derived.declared_refinements).to eq(%w[A B C])
      expect(scope.with_declared_refinements([])).to equal(scope)
      expect(derived.join(scope).declared_refinements).to eq(%w[A B C])
      expect(scope.join(declared.with_declared_refinements(%w[D])).declared_refinements).to eq(%w[A B C D])
    end

    it "is what #in_effect_refinements appends by default" do
      root = Prism.parse(":probe").value
      indexed = scope.with_discovery(
        scope.discovery.with(in_effect_refinements: Rigor::Inference::InEffectRefinements.new(root))
      ).with_declared_refinements(%w[SymSyntax])

      expect(indexed.in_effect_refinements(root.statements.body.first)).to eq(%w[SymSyntax])
    end
  end

  describe "#with_local" do
    it "returns a new scope with the binding added" do
      type = Rigor::Type::Combinator.constant_of(1)
      next_scope = scope.with_local(:x, type)
      expect(next_scope).not_to equal(scope)
      expect(next_scope.local(:x)).to equal(type)
    end

    it "leaves the receiver unchanged" do
      type = Rigor::Type::Combinator.constant_of(1)
      scope.with_local(:x, type)
      expect(scope.local(:x)).to be_nil
    end

    it "freezes the new scope" do
      next_scope = scope.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      expect(next_scope).to be_frozen
    end

    it "invalidates facts attached to the rebound local" do
      fact = Rigor::Analysis::FactStore::Fact.new(
        bucket: :local_binding,
        target: Rigor::Analysis::FactStore::Target.local(:x),
        predicate: :==,
        payload: Rigor::Type::Combinator.constant_of(1)
      )
      with_fact = scope.with_fact(fact)

      next_scope = with_fact.with_local(:x, Rigor::Type::Combinator.constant_of(2))

      expect(next_scope.local_facts(:x)).to be_empty
    end
  end

  describe "propagated dynamic-origins (ADR-82 WD1)" do
    it "records and reads a local / ivar origin" do
      s = scope.with_local_origin(:x, :inferred_return_untyped).with_ivar_origin(:@y, :unsupported_syntax)
      expect(s.local_origin(:x)).to eq(:inferred_return_untyped)
      expect(s.ivar_origin(:@y)).to eq(:unsupported_syntax)
    end

    it "treats a nil cause as a no-op returning self" do
      s = scope.with_local_origin(:x, nil)
      expect(s).to equal(scope)
      expect(s.local_origin(:x)).to be_nil
    end

    it "drops a local's origin when the local is rebound (the new value sets its own)" do
      s = scope.with_local_origin(:x, :unsupported_syntax)
               .with_local(:x, Rigor::Type::Combinator.constant_of(1))
      expect(s.local_origin(:x)).to be_nil
    end

    it "is ignored by == and hash (advisory metadata, never varies a flow decision)" do
      base = scope.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      with_origin = base.with_local_origin(:x, :inferred_return_untyped)
      expect(with_origin).to eq(base)
      expect(with_origin.hash).to eq(base.hash)
    end
  end

  describe "void-value origins (ADR-100 WD3)" do
    let(:call_node) { Prism.parse("puts 1").value.statements.body.first }
    let(:origin) { Rigor::Inference::VoidOrigin.new(class_name: "VoidBox", method_name: :log, kind: :instance) }

    it "records and reads an origin keyed by the introduction-site node identity" do
      s = scope.record_void_origin(call_node, origin)
      expect(s.void_origins[call_node]).to eq(origin)
      expect(s).to equal(scope) # mutates the shared advisory table in place, like record_dynamic_origin
    end

    it "is identity-keyed (a value-equal but distinct node does not collide)" do
      twin = Prism.parse("puts 1").value.statements.body.first
      scope.record_void_origin(call_node, origin)
      expect(scope.void_origins[twin]).to be_nil
    end

    # Teeth for the `==` / `#hash` exclusion (ADR-100 WD3, mirroring dynamic_origins): recording a void
    # origin must NOT fork a flow-dedup or cache key. Two independent-but-equal scopes (each with its own
    # fresh advisory table, as fresh method-body entry scopes get) must stay `==` / hash-equal after one
    # records a void origin. Reverting the exclusion (adding void_origins to `==` / `#hash`) fails this pair.
    it "is ignored by == and hash (advisory metadata, never varies a flow decision)" do
      base = described_class.empty
      with_void = described_class.empty
      with_void.record_void_origin(call_node, origin)
      expect(with_void).to eq(base)
      expect(with_void.hash).to eq(base.hash)
    end

    it "threads the table by reference through #join (never joined / dropped)" do
      recorded = scope.record_void_origin(call_node, origin)
      joined = recorded.join(scope)
      expect(joined.void_origins[call_node]).to eq(origin)
    end
  end

  describe "declaration-sourced provenance (ADR-58 WD1)" do
    let(:type) { Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("P"), Rigor::Type::Combinator.constant_of(nil)) }

    it "marks a seeded ivar declaration-sourced" do
      seeded = scope.seed_declaration_sourced_ivar(:@right, type)
      expect(seeded.declaration_sourced?(:ivar, :@right)).to be(true)
    end

    it "drops the mark on a method-local ivar write" do
      seeded = scope.seed_declaration_sourced_ivar(:@right, type)
      written = seeded.with_ivar(:@right, type)
      expect(written.declaration_sourced?(:ivar, :@right)).to be(false)
    end

    it "propagates the mark to a local copy of a declaration-sourced ivar" do
      seeded = scope.seed_declaration_sourced_ivar(:@right, type)
      copied = seeded.with_declaration_sourced_local(:r, type)
      expect(copied.declaration_sourced?(:local, :r)).to be(true)
    end

    it "drops a local's mark when the local is rebound" do
      copied = scope.with_declaration_sourced_local(:r, type)
      rebound = copied.with_local(:r, Rigor::Type::Combinator.constant_of(nil))
      expect(rebound.declaration_sourced?(:local, :r)).to be(false)
    end

    it "keeps a local's marks across an in-place mutation's rebind" do
      cause = Object.new
      copied = scope.with_declaration_sourced_local(:r, type).with_optimistic_local(:r, cause)
      mutated = copied.with_mutated_local(:r, Rigor::Type::Combinator.nominal_of("P"))
      expect(mutated.declaration_sourced?(:local, :r)).to be(true)
      expect(mutated.optimistic_local(:r)).to be(cause)
    end

    # Issue #1302 — the miss answer lives in the mark's own entry, so it travels and drops with the mark.
    it "keeps a mark's recorded miss answer across a mutation's rebind and drops it at a write" do
      cause = Rigor::Inference::OptimisticOrigin::IMPLICITLY_RETURNS_NIL
      marked = scope.with_local(:r, type).with_optimistic_local(:r, cause, miss: nil)
      mutated = marked.with_mutated_local(:r, Rigor::Type::Combinator.nominal_of("P"))
      rebound = mutated.with_local(:r, type)
      expect([marked.optimistic_local(:r), marked.optimistic_local_miss(:r)]).to eq([cause, nil])
      expect([mutated.optimistic_local(:r), mutated.optimistic_local_miss(:r)]).to eq([cause, nil])
      expect(rebound.optimistic_local(:r)).to be_nil
      expect(rebound.optimistic_local_miss(:r)).to be(Rigor::Inference::OptimisticOrigin::UNKNOWN_MISS)
    end

    # Issue #2555 L3 — the construction-fact table follows the optimistic marks' transitions, except at a merge.
    it "keeps a construction fact across a mutation's rebind and drops it at a write" do
      stamped = scope.with_local(:a, type).with_construction_fact(:a, :synthesised)
      mutated = stamped.with_mutated_local(:a, Rigor::Type::Combinator.nominal_of("P"))
      expect([stamped.construction_fact?(:a), mutated.construction_fact?(:a)]).to eq([true, true])
      expect(mutated.with_local(:a, type).construction_fact?(:a)).to be(false)
      expect(scope.with_local(:a, type).construction_fact?(:a)).to be(false)
    end

    it "keeps a construction fact through a merge only when both arms hold it" do
      stamped = scope.with_local(:a, type).with_construction_fact(:a, :synthesised)
      unstamped = scope.with_local(:a, type)
      expect(stamped.join(unstamped).construction_fact?(:a)).to be(false)
      expect(unstamped.join(stamped).construction_fact?(:a)).to be(false)
      expect(stamped.join(stamped.with_local(:b, type)).construction_fact?(:a)).to be(true)
    end

    it "keeps only the facts both arms agree on, and a second fact joins the entry" do
      both = scope.with_local(:a, type).with_construction_fact(:a, :synthesised).with_construction_fact(:a, :defaulted)
      one = scope.with_local(:a, type).with_construction_fact(:a, :defaulted)
      joined = both.join(one)
      expect([both.construction_fact?(:a), both.construction_fact?(:a, :defaulted)]).to eq([true, true])
      expect([joined.construction_fact?(:a), joined.construction_fact?(:a, :defaulted)]).to eq([false, true])
    end

    it "unions :grown within an entry both arms keep" do
      grown = scope.with_local(:a, type).with_construction_fact(:a, :synthesised).with_construction_fact(:a, :grown)
      plain = scope.with_local(:a, type).with_construction_fact(:a, :synthesised)
      expect([grown.join(plain).construction_fact?(:a, :grown), plain.join(grown).construction_fact?(:a, :grown)])
        .to eq([true, true])
    end

    it "tells two scopes apart by their construction facts" do
      bound = scope.with_local(:a, type)
      expect(bound.with_construction_fact(:a, :synthesised)).not_to eq(bound)
    end

    it "adds no mark at an in-place mutation's rebind of an unmarked local" do
      mutated = scope.with_local(:r, type).with_mutated_local(:r, type)
      expect(mutated.declaration_sourced?(:local, :r)).to be(false)
      expect(mutated.optimistic_local(:r)).to be_nil
    end

    it "keeps the mark only when both join branches agree (intersection)" do
      live = scope # no mark
      seeded = scope.seed_declaration_sourced_ivar(:@right, type)
      joined = seeded.join(live)
      expect(joined.declaration_sourced?(:ivar, :@right)).to be(false)
    end

    it "keeps the mark when both branches carry it" do
      a = scope.seed_declaration_sourced_ivar(:@right, type)
      b = scope.seed_declaration_sourced_ivar(:@right, type)
      expect(a.join(b).declaration_sourced?(:ivar, :@right)).to be(true)
    end

    it "participates in structural equality" do
      a = scope.seed_declaration_sourced_ivar(:@right, type)
      b = scope.with_ivar(:@right, type)
      expect(a).not_to eq(b)
    end

    # Issue #1362 — a global still on its declared program-global seed, and a local copied from one.
    it "marks a seeded global, and drops the mark at a write or narrowing" do
      seeded = scope.seed_declaration_sourced_global(:$/, type)
      expect(seeded.global(:$/)).to eq(type)
      expect(seeded.declaration_sourced?(:global, :$/)).to be(true)
      expect(seeded.with_global(:$/, type).declaration_sourced?(:global, :$/)).to be(false)
    end

    it "records which globals a marked local copies, and drops the record with the local's mark" do
      copied = scope.seed_declaration_sourced_global(:$/, type).with_declaration_sourced_local(:sep, type)
                    .with_global_copy_marks(:sep, [:$/])
      expect(copied.declaration_sourced?(:local, :sep)).to be(true)
      expect(copied.declaration_sourced_global_copies(:sep)).to eq([:$/])
      expect(copied.with_mutated_local(:sep, type).declaration_sourced_global_copies(:sep)).to eq([:$/])

      rebound = copied.with_local(:sep, type)
      expect(rebound.declaration_sourced_global_copies(:sep)).to eq([])
      expect(rebound.with_declaration_sourced_local(:sep, type).declaration_sourced_global_copies(:sep)).to eq([])
      expect(copied.without_local_declaration_marks(:sep).declaration_sourced?(:local, :sep)).to be(false)
      expect(copied.without_local_declaration_marks(:sep).local(:sep)).to eq(type)
    end

    # A join of two copies keeps the mark with both branches' globals, so the consumers compare against the writes to
    # each; a copy of a global joined with an ivar copy, or with an unmarked binding, is flow-live.
    it "joins copy records by union, and drops the mark where only one branch copies a global" do
      copy = ->(global) { scope.with_declaration_sourced_local(:sep, type).with_global_copy_marks(:sep, [global]) }
      expect(copy.call(:$/).join(copy.call(:$/)).declaration_sourced_global_copies(:sep)).to eq([:$/])

      mixed = copy.call(:$/).join(copy.call(:$,))
      expect(mixed.declaration_sourced?(:local, :sep)).to be(true)
      expect(mixed.declaration_sourced_global_copies(:sep)).to contain_exactly(:$/, :$,)

      ivar_copy = scope.with_declaration_sourced_local(:sep, type)
      expect(copy.call(:$/).join(ivar_copy).declaration_sourced?(:local, :sep)).to be(false)
      expect(ivar_copy.join(copy.call(:$/)).declaration_sourced_global_copies(:sep)).to eq([])
      expect(copy.call(:$/).join(scope.with_local(:sep, type)).declaration_sourced?(:local, :sep)).to be(false)
    end
  end

  # A block-return pass marks the index `||=` sites whose slot an earlier run of a repeating body may have filled,
  # so the memoizing `||=` reading does not take such a slot for one it knows nothing about.
  describe "the repeated `||=` mark" do
    def or_write(source = "x[1] ||= 2") = Prism.parse(source).value.statements.body.first

    let(:site) { or_write }

    it "marks a site by identity, not by its text" do
      marked = scope.with_repeated_or_writes([site])
      expect([marked.repeated_or_write?(site), marked.repeated_or_write?(or_write)]).to eq([true, false])
    end

    it "survives a rebind of every kind of variable" do
      type = Rigor::Type::Combinator.untyped
      marked = scope.with_repeated_or_writes([site])
                    .with_local(:x, type).with_ivar(:@x, type).with_cvar(:@@x, type).with_global(:$x, type)
      expect(marked.repeated_or_write?(site)).to be(true)
    end

    it "keeps a site when either join branch marks it (union)" do
      marked = scope.with_repeated_or_writes([site])
      joined = [marked.join(scope), scope.join(marked)]
      expect(joined.map { |each| each.repeated_or_write?(site) }).to eq([true, true])
    end

    it "returns the same scope when every site is already marked" do
      marked = scope.with_repeated_or_writes([site])
      expect(marked.with_repeated_or_writes([site])).to equal(marked)
    end

    it "participates in structural equality" do
      expect(scope.with_repeated_or_writes([site])).not_to eq(scope)
    end
  end

  describe "#forget_match_globals" do
    it "drops narrowed regex match-data globals so reads fall back to the default" do
      md = Rigor::Type::Combinator.nominal_of("MatchData")
      str = Rigor::Type::Combinator.nominal_of("String")
      narrowed = scope.with_global(:$~, md).with_global(:$1, str).with_global(:$&, str)

      forgotten = narrowed.forget_match_globals

      expect(forgotten.global(:$~)).to be_nil
      expect(forgotten.global(:$1)).to be_nil
      expect(forgotten.global(:$&)).to be_nil
    end

    it "leaves non-match program globals untouched" do
      str = Rigor::Type::Combinator.nominal_of("String")
      seeded = scope.with_global(:$LOAD_PATH, str).with_global(:$1, str)

      forgotten = seeded.forget_match_globals

      expect(forgotten.global(:$LOAD_PATH)).to eq(str)
      expect(forgotten.global(:$1)).to be_nil
    end

    it "returns the same scope when no match globals are present" do
      str = Rigor::Type::Combinator.nominal_of("String")
      seeded = scope.with_global(:$stdout, str)

      expect(seeded.forget_match_globals).to equal(seeded)
    end

    # Issue #1384 — the numbered globals are cleared by name, so `$10` and above go with `$1`..`$9`.
    it "clears every numbered match-data global, not only `$1`..`$9`" do
      str = Rigor::Type::Combinator.nominal_of("String")
      narrowed = scope.with_global(:$9, str).with_global(:$10, str).with_global(:$12, str).with_global(:$+, str)

      forgotten = narrowed.forget_match_globals

      expect(forgotten.global(:$9)).to be_nil
      expect(forgotten.global(:$10)).to be_nil
      expect(forgotten.global(:$12)).to be_nil
      expect(forgotten.global(:$+)).to be_nil
      expect(forgotten.match_globals_bound?).to be(false)
    end

    it "leaves `$0` and other non-group globals alone" do
      str = Rigor::Type::Combinator.nominal_of("String")
      seeded = scope.with_global(:$0, str).with_global(:$10, str)

      forgotten = seeded.forget_match_globals

      expect(forgotten.global(:$0)).to eq(str)
      expect(forgotten.global(:$10)).to be_nil
    end
  end

  # Issue #1361 — a `define_method` body reads the definer's slot whenever the method is called.
  describe "#untyped_match_globals" do
    it "rebinds each bound match-data global to `Dynamic[top]` and leaves the rest alone" do
      str = Rigor::Type::Combinator.nominal_of("String")
      narrowed = scope.with_global(:$1, str).with_global(:$LOAD_PATH, str)

      untyped = narrowed.untyped_match_globals

      expect(untyped.global(:$1)).to eq(Rigor::Type::Combinator.untyped)
      expect(untyped.global(:$2)).to be_nil
      expect(untyped.global(:$LOAD_PATH)).to eq(str)
      expect(untyped.match_globals_bound?).to be(true)
    end

    it "returns the same scope when no match globals are present" do
      expect(scope.untyped_match_globals).to equal(scope)
    end
  end

  describe "#match_globals_bound?" do
    it "is true only while a match-data global holds a binding" do
      str = Rigor::Type::Combinator.nominal_of("String")

      expect(scope.with_global(:$stdout, str).match_globals_bound?).to be(false)
      expect(scope.with_global(:$2, str).match_globals_bound?).to be(true)
    end
  end

  # Issue #1359 — `$_` shares the match globals' frame slot, and is forgotten on the same terms.
  describe "#forget_last_line / #untyped_last_line / #last_line_bound?" do
    let(:str) { Rigor::Type::Combinator.nominal_of("String") }

    it "drops `$_` alone, and leaves the match globals and other globals bound" do
      narrowed = scope.with_global(:$_, str).with_global(:$1, str).with_global(:$stdout, str)
      forgotten = narrowed.forget_last_line

      expect(forgotten.global(:$_)).to be_nil
      expect(forgotten.global(:$1)).to eq(str)
      expect(forgotten.global(:$stdout)).to eq(str)
      expect(narrowed.forget_match_globals.global(:$_)).to eq(str)
    end

    it "rebinds a bound `$_` to `Dynamic[top]`, and leaves an unbound one unbound" do
      untyped = scope.with_global(:$_, str).untyped_last_line

      expect(untyped.global(:$_)).to eq(Rigor::Type::Combinator.untyped)
      expect(untyped.last_line_bound?).to be(true)
      expect(scope.untyped_last_line).to equal(scope)
    end

    it "is bound only while `$_` holds a binding, and answers the same scope when there is nothing to drop" do
      seeded = scope.with_global(:$stdout, str)

      expect(seeded.last_line_bound?).to be(false)
      expect(seeded.with_global(:$_, str).last_line_bound?).to be(true)
      expect(seeded.forget_last_line).to equal(seeded)
    end

    # A reader condition's arms bind `String` and `nil`: joined, `$_` is unbound rather than `String?`.
    it "joins arms that bind `$_` apart with it unbound, and keeps a `$_` both arms bind alike" do
      nil_t = Rigor::Type::Combinator.constant_of(nil)
      truthy = scope.with_global(:$_, str)

      expect(truthy.join(scope.with_global(:$_, nil_t)).last_line_bound?).to be(false)
      expect(truthy.join(truthy.with_local(:x, str)).global(:$_)).to eq(str)
      expect(truthy.with_global(:$1, str).join(scope.with_global(:$_, nil_t).with_global(:$1, nil_t)).global(:$1))
        .to eq(Rigor::Type::Combinator.union(str, nil_t))
    end

    it "answers whether the frame's body makes a closure that may set `$_`" do
      root = ->(source) { Prism.parse(source).value }

      expect(scope.with_match_frame(root.call("f = -> { gets }")).last_line_closure?).to be(true)
      expect(scope.with_match_frame(root.call("f = -> { puts }")).last_line_closure?).to be(false)
      expect(scope.last_line_closure?).to be(false)
    end
  end

  # Issue #1360 — `$!` / `$@` belong to the rescue clause running and `$?` to the thread; each pair of readers drops or
  # untypes its own names and nothing else.
  describe "#forget_error_info / #untyped_error_info / #forget_last_status / #untyped_last_status" do
    let(:error) { Rigor::Type::Combinator.nominal_of("StandardError") }
    let(:status) { Rigor::Type::Combinator.nominal_of("Process::Status") }
    let(:trace) { Rigor::Type::Combinator.nominal_of("Array") }
    let(:bound) do
      scope.with_global(:$!, error).with_global(:$@, trace).with_global(:$?, status).with_global(:$_, error)
    end

    it "drops `$!` and `$@` together, and leaves `$?` and the frame-local specials bound" do
      forgotten = bound.forget_error_info

      expect(forgotten.global(:$!)).to be_nil
      expect(forgotten.global(:$@)).to be_nil
      expect(forgotten.global(:$?)).to eq(status)
      expect(forgotten.global(:$_)).to eq(error)
    end

    it "drops `$?` alone" do
      forgotten = bound.forget_last_status

      expect(forgotten.global(:$?)).to be_nil
      expect(forgotten.global(:$!)).to eq(error)
      expect(forgotten.global(:$@)).to eq(trace)
    end

    it "rebinds a bound name to `Dynamic[top]` and leaves an unbound one unbound" do
      untyped = Rigor::Type::Combinator.untyped
      only_error = scope.with_global(:$!, error)

      expect(only_error.untyped_error_info.global(:$!)).to eq(untyped)
      expect(only_error.untyped_error_info.global(:$@)).to be_nil
      expect(bound.untyped_last_status.global(:$?)).to eq(untyped)
      expect(bound.untyped_last_status.global(:$!)).to eq(error)
    end

    it "answers the same scope when there is nothing to drop or untype" do
      seeded = scope.with_global(:$stdout, error)

      %i[forget_error_info untyped_error_info forget_last_status untyped_last_status].each do |reader|
        expect(seeded.public_send(reader)).to equal(seeded), reader.to_s
        expect(scope.public_send(reader)).to equal(scope), reader.to_s
      end
    end
  end

  # Issue #1358 — the frame a body runs in, which its blocks and closures share.
  describe "#with_match_frame / #match_rebinding_closure?" do
    def root(source) = Prism.parse(source).value

    it "answers whether the frame's body makes a closure that may run a match" do
      expect(scope.with_match_frame(root("f = proc { s =~ /(z)/ }")).match_rebinding_closure?).to be(true)
      expect(scope.with_match_frame(root("f = proc { s.upcase }")).match_rebinding_closure?).to be(false)
    end

    it "is false where no body stamped a frame" do
      expect(scope.match_rebinding_closure?).to be(false)
    end

    it "survives a rebuild and a join, even with an arm that has no frame" do
      framed = scope.with_match_frame(root("f = proc { s =~ /(z)/ }"))
      str = Rigor::Type::Combinator.nominal_of("String")

      expect(framed.with_local(:x, str).match_rebinding_closure?).to be(true)
      expect(framed.join(framed.with_local(:x, str)).match_rebinding_closure?).to be(true)
      expect(scope.join(framed).match_rebinding_closure?).to be(true)
    end
  end

  describe "#with_fact" do
    it "returns a new scope with the fact added" do
      fact = Rigor::Analysis::FactStore::Fact.new(
        bucket: :local_binding,
        target: Rigor::Analysis::FactStore::Target.local(:x),
        predicate: :==,
        payload: Rigor::Type::Combinator.constant_of(1)
      )
      next_scope = scope.with_fact(fact)

      expect(next_scope).not_to equal(scope)
      expect(next_scope.local_facts(:x)).to eq([fact])
      expect(scope.local_facts(:x)).to be_empty
    end
  end

  describe "structural equality" do
    it "is reflexive" do
      a = scope.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      b = scope.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
    end

    it "differs when bindings differ" do
      a = scope.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      b = scope.with_local(:x, Rigor::Type::Combinator.constant_of(2))
      expect(a).not_to eq(b)
    end

    it "differs when fact stores differ" do
      fact = Rigor::Analysis::FactStore::Fact.new(
        bucket: :local_binding,
        target: Rigor::Analysis::FactStore::Target.local(:x),
        predicate: :==,
        payload: Rigor::Type::Combinator.constant_of(1)
      )
      expect(scope.with_fact(fact)).not_to eq(scope)
    end
  end

  describe "#join" do
    let(:integer_one) { Rigor::Type::Combinator.constant_of(1) }
    let(:integer_two) { Rigor::Type::Combinator.constant_of(2) }
    let(:string_a) { Rigor::Type::Combinator.constant_of("a") }

    it "returns an empty scope when joining two empty scopes" do
      joined = scope.join(scope)

      expect(joined.locals).to eq({})
    end

    it "preserves a local that is bound to the same type in both branches" do
      a = scope.with_local(:x, integer_one)
      b = scope.with_local(:x, integer_one)

      joined = a.join(b)

      expect(joined.local(:x)).to eq(integer_one)
    end

    it "unions the types of locals bound in both branches" do
      a = scope.with_local(:x, integer_one)
      b = scope.with_local(:x, integer_two)

      joined = a.join(b)
      expected = Rigor::Type::Combinator.union(integer_one, integer_two)

      expect(joined.local(:x)).to eq(expected)
    end

    it "drops locals that are bound in only one branch" do
      a = scope.with_local(:x, integer_one)
      b = scope.with_local(:y, string_a)

      joined = a.join(b)

      expect(joined.local(:x)).to be_nil
      expect(joined.local(:y)).to be_nil
      expect(joined.locals).to eq({})
    end

    it "is symmetric" do
      a = scope.with_local(:x, integer_one)
      b = scope.with_local(:x, integer_two)

      expect(a.join(b)).to eq(b.join(a))
    end

    it "returns a new scope (immutability)" do
      a = scope.with_local(:x, integer_one)
      b = scope.with_local(:x, integer_two)

      joined = a.join(b)

      expect(joined).not_to equal(a)
      expect(joined).not_to equal(b)
      expect(a.local(:x)).to eq(integer_one)
      expect(b.local(:x)).to eq(integer_two)
    end

    it "raises ArgumentError when the other argument is not a Scope" do
      expect { scope.join(:nope) }.to raise_error(ArgumentError, /requires a Rigor::Scope/)
    end

    it "raises ArgumentError when the environments differ" do
      other_environment = Rigor::Environment.new
      other = described_class.empty(environment: other_environment)

      expect { scope.join(other) }.to raise_error(ArgumentError, /same Environment/)
    end

    it "joins fact stores conservatively" do
      fact = Rigor::Analysis::FactStore::Fact.new(
        bucket: :local_binding,
        target: Rigor::Analysis::FactStore::Target.local(:x),
        predicate: :==,
        payload: integer_one
      )
      a = scope.with_local(:x, integer_one).with_fact(fact)
      b = scope.with_local(:x, integer_one).with_fact(fact)

      expect(a.join(b).local_facts(:x)).to eq([fact])
    end
  end

  describe "self_type (Slice A-engine)" do
    let(:integer_one) { Rigor::Type::Combinator.constant_of(1) }
    let(:foo) { Rigor::Type::Combinator.nominal_of("Foo") }
    let(:bar) { Rigor::Type::Combinator.nominal_of("Bar") }

    it "defaults to nil for an empty scope" do
      expect(scope.self_type).to be_nil
    end

    it "with_self_type returns a fresh scope, preserving locals and facts" do
      bound = scope.with_local(:x, integer_one).with_self_type(foo)
      expect(bound.self_type).to eq(foo)
      expect(bound.local(:x)).to eq(integer_one)
    end

    it "does not mutate the receiver" do
      _ = scope.with_self_type(foo)
      expect(scope.self_type).to be_nil
    end

    it "with_local preserves self_type" do
      typed = scope.with_self_type(foo).with_local(:x, integer_one)
      expect(typed.self_type).to eq(foo)
    end

    it "join keeps self_type when both sides agree" do
      a = scope.with_local(:x, integer_one).with_self_type(foo)
      b = scope.with_local(:x, integer_one).with_self_type(foo)
      expect(a.join(b).self_type).to eq(foo)
    end

    it "join drops self_type to nil when sides disagree" do
      a = scope.with_local(:x, integer_one).with_self_type(foo)
      c = scope.with_local(:x, integer_one).with_self_type(bar)
      expect(a.join(c).self_type).to be_nil
    end

    it "==/hash include self_type" do
      a = scope.with_self_type(foo)
      b = scope.with_self_type(foo)
      c = scope.with_self_type(bar)
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
      expect(a).not_to eq(c)
    end
  end

  # Issue #589 — the fold-safe set is a property of the method BODY, stamped once by a static scan and
  # threaded by `rebuild`. `join` omitted it entirely, so every `if` / `while` merge reset it to empty and
  # revoked struct member folding for the rest of the body.
  describe "#join struct fold-safety" do
    it "keeps a grant both arms carry" do
      left = described_class.empty.with_struct_fold_safe(Set[:p])
      right = described_class.empty.with_struct_fold_safe(Set[:p])
      expect(left.join(right).struct_fold_safe?(:p)).to be(true)
    end

    # Intersection, not union: the grant licenses a FOLD, so retaining one an arm did not have could fold
    # a stale constant. Dropping one only costs precision.
    it "drops a grant only one arm carries" do
      left = described_class.empty.with_struct_fold_safe(Set[:p])
      expect(left.join(described_class.empty).struct_fold_safe?(:p)).to be(false)
    end

    it "keeps only the names both arms agree on" do
      left = described_class.empty.with_struct_fold_safe(Set[:p, :q])
      right = described_class.empty.with_struct_fold_safe(Set[:q, :r])
      joined = left.join(right)
      expect([joined.struct_fold_safe?(:p), joined.struct_fold_safe?(:q), joined.struct_fold_safe?(:r)])
        .to eq([false, true, false])
    end
  end

  # Issue #600 — the sibling omission of #589's, found one review apart and with the same shape: the flag was
  # simply absent from `build_joined_scope`, so it fell back to `false` and EVERY merge inside a block reset
  # the #316/#319 decline gate. The direction is what makes it urgent — opacity is the DECLINING state, so a
  # lost flag is a WRONG BIND (a cross-file top-level `def` captured by a DSL block again), not lost precision.
  describe "#join opaque block self" do
    it "keeps the flag when both arms carry it" do
      left = described_class.empty.entering_opaque_block
      right = described_class.empty.entering_opaque_block
      expect(left.join(right).opaque_block_self?).to be(true)
    end

    # `||`, where the fold-safe set intersects: that grant licenses a FOLD, so keeping one an arm lacked could
    # fold a stale constant. This flag licenses a DECLINE, so the conservative merge is the opposite one —
    # keeping it costs only precision, dropping it binds a call the gate exists to leave alone. Asserted in
    # both argument orders because the join reads one side through `@`-ivars and the other through a reader.
    it "keeps the flag when only one arm carries it" do
      opaque = described_class.empty.entering_opaque_block
      clear = described_class.empty
      expect([opaque.join(clear).opaque_block_self?, clear.join(opaque).opaque_block_self?]).to eq([true, true])
    end

    # The must-not-fire pairing: a join does not manufacture opacity, so a merge in ordinary top-level code
    # still binds. Without this, an `opaque_block_self: true` constant would satisfy the two above.
    it "stays clear when neither arm carries it" do
      expect(described_class.empty.join(described_class.empty).opaque_block_self?).to be(false)
    end
  end

  # Issue #600's systematic half. Two omissions of ONE class were found one review apart — #589's
  # `struct_fold_safe_locals` and #600's `opaque_block_self` — and both were the same mistake: a constructor
  # keyword missing from `build_joined_scope`, silently taking its default at every branch merge, surfacing far
  # from the join as a lost fold or a wrong bind. These examples end the class: a keyword added to the
  # constructor and forgotten in the join turns one of them red.
  describe "#join field coverage" do
    def constructor_keywords
      described_class.instance_method(:initialize).parameters
                     .filter_map { |kind, name| name if %i[key keyreq].include?(kind) }
    end

    # How `join` must treat each constructor keyword.
    #
    # - `:merged` — combined from both arms (union, intersection, agreement, or `||`). The exact rule differs
    #   per field and is pinned by the examples above and around; what this roster pins is that the field is
    #   REACHED at all.
    # - `:receiver` — deliberately taken from the receiver alone. `discovery`, `source_path` and
    #   `lexical_nesting` describe where the code IS, not what a branch did. The three `*_origins` node tables,
    #   `plugin_typed_calls` and `sequence_doubts` are advisory, compare-by-identity and shared by reference:
    #   passing only `mine` is the documented contract, not an omission.
    # - `:required` — no default exists for it to silently fall back to.
    def join_field_groups
      { merged: %i[
          locals fact_store self_type ivars cvars globals
          indexed_narrowings method_chain_narrowings declaration_sourced
          published_constant_sourced
          struct_fold_safe_locals opaque_block_self block_self_unknown singleton_class_body
          local_origins ivar_origins optimistic_locals optimistic_ivars construction_facts repeated_or_writes
          match_frame constant_narrowings guard_records bot_guard_classes declared_refinements report_doubts
        ],
        receiver: %i[
          discovery source_path lexical_nesting
          dynamic_origins void_origins optimistic_origins plugin_typed_calls sequence_doubts
        ],
        required: %i[environment] }
    end

    let(:type) { Rigor::Type::Combinator.constant_of(1) }
    let(:node) { Prism.parse("x").value.statements.body.first }
    let(:fact) do
      Rigor::Analysis::FactStore::Fact.new(
        bucket: :local_binding, target: Rigor::Analysis::FactStore::Target.local(:x),
        predicate: :==, payload: type
      )
    end

    # One arm, populated so that EVERY constructor keyword holds a non-default value. Both arms are built from
    # the same values, so the agreement / intersection rules keep them and any field the join forgets shows up
    # as the constructor default instead.
    def populated(fact, type, node) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength -- one keyword per field
      described_class.new(
        environment: Rigor::Environment.default,
        locals: { x: type }.freeze,
        fact_store: Rigor::Analysis::FactStore.empty.with_fact(fact),
        self_type: type,
        ivars: { :@i => type }.freeze,
        cvars: { :@@c => type }.freeze,
        globals: { :$g => type }.freeze,
        discovery: Rigor::Scope::DiscoveryIndex::EMPTY.with(discovered_classes: { "C" => :class }.freeze),
        indexed_narrowings: { described_class::IndexedKey.new(:local, :h, :k) => type }.freeze,
        method_chain_narrowings: { %i[local r m] => type }.freeze,
        declaration_sourced: Set[%i[local x]].freeze,
        published_constant_sourced: Set[%i[local x]].freeze,
        source_path: "lib/a.rb",
        struct_fold_safe_locals: Set[:s].freeze,
        opaque_block_self: true,
        block_self_unknown: true,
        singleton_class_body: true,
        lexical_nesting: ["A::B"].freeze,
        dynamic_origins: { node => :cause }.compare_by_identity,
        local_origins: { x: :cause }.freeze,
        ivar_origins: { :@i => :cause }.freeze,
        void_origins: { node => :cause }.compare_by_identity,
        plugin_typed_calls: { node => true }.compare_by_identity,
        optimistic_origins: { node => :cause }.compare_by_identity,
        sequence_doubts: { node => true }.compare_by_identity,
        optimistic_locals: { x: :cause }.freeze,
        optimistic_ivars: { :@i => :cause }.freeze,
        construction_facts: { x: Set[:synthesised].freeze }.freeze,
        repeated_or_writes: { node => true }.compare_by_identity.freeze,
        report_doubts: { %i[local x].freeze => Set[:redo].freeze }.freeze,
        match_frame: Rigor::Inference::MatchRebinding::Frame.new(node),
        constant_narrowings: { "C" => type }.freeze,
        guard_records: { %i[global $g] => type, [:constant, "C"] => type, %i[ivar @i] => type }.freeze,
        bot_guard_classes: { %i[ivar @i] => ["Proc"].freeze }.freeze,
        declared_refinements: %w[SymSyntax].freeze
      )
    end

    it "has a join rule recorded for every constructor keyword" do
      # A keyword added to the constructor without a row above fails here, which is the prompt to decide its
      # join semantics rather than discover them from a bug report a release later.
      expect(constructor_keywords).to match_array(join_field_groups.values.flatten)
    end

    # `environment` is excluded because it has no default to fall back TO — every scope here carries the same
    # one, so a difference could never be observed for it.
    def joinable_fields = join_field_groups.values.flatten - %i[environment]

    # The fields whose value on `candidate` is indistinguishable from a scope that was never populated at
    # all — i.e. exactly the ones a join silently dropped back to the constructor default.
    def fields_left_at_default(candidate)
      default = described_class.empty
      joinable_fields.select { |field| candidate.public_send(field) == default.public_send(field) }
    end

    it "leaves no field at its constructor default after joining two populated scopes" do
      joined = populated(fact, type, node).join(populated(fact, type, node))

      expect(fields_left_at_default(joined)).to eq([])
    end

    # Non-vacuity for the example above: the comparison really can see a default, so a green run there means
    # the fields were carried rather than that nothing was ever compared.
    it "reports every field of an unpopulated scope as defaulted" do
      expect(fields_left_at_default(described_class.empty)).to match_array(joinable_fields)
    end

    # The advisory node tables are shared by reference and only the RECEIVER's are passed — deliberate, and
    # documented on the join. Encoded here as the expected semantics so a future audit does not "fix" it.
    it "carries only the receiver's advisory origin tables" do
      mine = Prism.parse("x").value.statements.body.first
      theirs = Prism.parse("y").value.statements.body.first
      left = described_class.empty.record_dynamic_origin(mine, :cause)
      right = described_class.empty.record_dynamic_origin(theirs, :cause)

      joined = left.join(right)

      expect([joined.dynamic_origins.key?(mine), joined.dynamic_origins.key?(theirs)]).to eq([true, false])
    end

    it "drops a self type the two arms disagree about" do
      left = described_class.empty.with_self_type(Rigor::Type::Combinator.constant_of(1))
      right = described_class.empty.with_self_type(Rigor::Type::Combinator.constant_of(2))
      expect(left.join(right).self_type).to be_nil
    end
  end

  # #682 — the candidate order an ancestor NAME walks. It is decided by the `Module.nesting` the
  # SUBCLASS'S declaration header is written in, which the discovery pre-pass records per class, and
  # never by peeling the subclass's qualified name: the two spellings render the identical name.
  describe "#ancestor_name_candidates" do
    def unkeyed = Rigor::Scope::DiscoveryIndex::UNKEYED_HEADER_NESTING

    def scope_with(header_nestings)
      Rigor::Scope.empty.with_discovery(
        Rigor::Scope::DiscoveryIndex::EMPTY.with(discovered_header_nestings: header_nestings)
      )
    end

    # A class whose sites agree: every ancestor name it writes shares one chain.
    def scope_for(class_name, entries, names)
      bucket = { unkeyed => entries }
      names.each { |name| bucket[name] = entries }
      scope_with({ class_name => bucket })
    end

    it "offers only the bare name for a compact declaration written at the top level" do
      scope = scope_for("Admin::Widget", [], %w[Base])
      expect(scope.ancestor_name_candidates("Admin::Widget", "Base")).to eq(%w[Base])
    end

    it "offers the enclosing namespace first for the nested spelling of the same class" do
      scope = scope_for("Admin::Widget", %w[Admin], %w[Base])
      expect(scope.ancestor_name_candidates("Admin::Widget", "Base")).to eq(["Admin::Base", "Base"])
    end

    it "walks a multi-keyword nesting innermost first" do
      scope = scope_for("A::B::C", ["A::B", "A"], %w[R])
      expect(scope.ancestor_name_candidates("A::B::C", "R")).to eq(["A::B::R", "A::R", "R"])
    end

    # #728 — the two spellings of one class resolve their OWN ancestor names, in their own crefs. The
    # per-class chain this replaces gave `Base` the reopen's `["Outer"]` and answered `Outer::Base`.
    it "answers each ancestor name in the chain of the site that wrote it" do
      scope = scope_with({ "Foo" => { unkeyed => %w[Outer], "Base" => [], "Helper" => %w[Outer] } })
      expect(scope.ancestor_name_candidates("Foo", "Base")).to eq(%w[Base])
      expect(scope.ancestor_name_candidates("Foo", "Helper")).to eq(["Outer::Helper", "Helper"])
    end

    # A name no declaration site wrote — the mixin an outside `Recv.class_eval { include M }` attributes
    # here — keeps the per-class union, so it is unchanged rather than degraded.
    it "falls back to the unkeyed chain for an ancestor name no site recorded" do
      scope = scope_with({ "Foo" => { unkeyed => %w[Outer], "Base" => [] } })
      expect(scope.ancestor_name_candidates("Foo", "Helper")).to eq(["Outer::Helper", "Helper"])
    end

    # The fallback, and the reason an unrecorded class is unchanged rather than degraded: peeling the
    # qualified name IS the nested spelling's chain, so it reproduces the pre-#682 candidate list exactly.
    it "peels the qualified name when no header nesting was recorded, answering the nested spelling" do
      unrecorded = described_class.empty.ancestor_name_candidates("A::B::C", "R")
      expect(unrecorded).to eq(["A::B::R", "A::R", "R"])
      expect(unrecorded).to eq(scope_for("A::B::C", ["A::B", "A"], %w[R]).ancestor_name_candidates("A::B::C", "R"))
    end

    it "peels to the bare name alone for a single-segment class" do
      expect(described_class.empty.ancestor_name_candidates("Widget", "Base")).to eq(%w[Base])
    end
  end

  # #723 / #732 — the predicate that filters those candidates, and the reason it is owned HERE. Every
  # ancestor-name resolver asks it: `Scope::ResolutionChain`'s `:methods` flavor for dispatch and the override
  # rules, and `ExpressionTyper`'s gem-provenance probe. The override rules carried a copy of this body reading
  # only the first three tables until #732 replaced it with this call. Each table admits a class on its OWN, so
  # the fork was observable on exactly one shape.
  describe "#known_user_class?" do
    def scope_with_discovery(**tables)
      index_class = Rigor::Scope::DiscoveryIndex
      described_class.empty.with_discovery(index_class::EMPTY.with(**index_class.compact_pairs(tables)))
    end

    it "admits a class the project declares a superclass for" do
      scope = scope_with_discovery(discovered_superclasses: { "Base" => "Object" })
      expect(scope.known_user_class?("Base")).to be(true)
    end

    it "admits a class the project declares an instance def in" do
      expect(scope_with_discovery(discovered_def_nodes: { "Base" => {} }).known_user_class?("Base")).to be(true)
    end

    it "admits a class the project declares an include in" do
      expect(scope_with_discovery(discovered_includes: { "Base" => %w[Mixin] }).known_user_class?("Base")).to be(true)
    end

    # The divergent shape. `class Base; def self.build = :built; end` records no instance def node, no
    # superclass and no include, so this is the only table that says the project defines anything under the
    # name at all — and a resolver reading the other three ends its walk one hop early.
    it "admits a class whose only project content is a class method" do
      scope = scope_with_discovery(discovered_methods: { "Base" => { build: :singleton } })
      expect(scope.known_user_class?("Base")).to be(true)
    end

    it "refuses a name no discovery table mentions" do
      expect(described_class.empty.known_user_class?("String")).to be(false)
    end
  end

  # Issue #1429 — a guard's narrowing of a global or constant records the binding it narrowed, and code that may rebind
  # the name restores the union of the two.
  describe "guard narrowings of globals and constants" do
    let(:io) { Rigor::Type::Combinator.nominal_of("IO") }
    let(:string_io) { Rigor::Type::Combinator.nominal_of("StringIO") }
    let(:io_or_string_io) { Rigor::Type::Combinator.union(io, string_io) }

    it "restores a guarded global to the union of its pre-guard and narrowed types" do
      guarded = described_class.empty.with_global(:$out, io).with_guarded_global(:$out, string_io, io)
      expect(guarded.guard_narrowed?).to be(true)

      restored = guarded.forget_guard_narrowings
      expect(restored.global(:$out)).to eq(io_or_string_io)
      expect(restored.guard_narrowed?).to be(false)
    end

    it "keeps the earliest record, drops it on a write, and binds a frame-local special without one" do
      twice = described_class.empty.with_guarded_global(:$out, string_io, io).with_guarded_global(:$out, string_io,
                                                                                                  string_io)
      expect(twice.forget_guard_narrowings.global(:$out)).to eq(io_or_string_io)
      expect(twice.with_global(:$out, io).guard_narrowed?).to be(false)
      expect(described_class.empty.with_guarded_global(:$_, string_io, io, record: false).guard_narrowed?).to be(false)
    end

    it "narrows a constant reference by its key and restores it the same way" do
      guarded = described_class.empty.with_constant_narrowing("STDOUT", string_io, io)
      expect(guarded.constant_narrowing("STDOUT")).to eq(string_io)
      expect(guarded.constant_narrowing("::STDOUT")).to be_nil
      expect(guarded.forget_guard_narrowings.constant_narrowing("STDOUT")).to eq(io_or_string_io)
      expect(guarded.without_constant_narrowing("STDOUT").guard_narrowed?).to be(false)
    end

    it "keeps a record through a join only while the joined scope still narrows the name" do
      guarded = described_class.empty.with_global(:$out, io).with_guarded_global(:$out, string_io, io)
      joined = guarded.join(described_class.empty.with_global(:$out, io))
      expect(joined.guard_narrowed?).to be(true)
      expect(joined.forget_guard_narrowings.global(:$out)).to eq(io_or_string_io)

      constant = described_class.empty.with_constant_narrowing("STDOUT", string_io, io)
      expect(constant.join(described_class.empty).guard_narrowed?).to be(false)
      expect(constant.join(described_class.empty).constant_narrowing("STDOUT")).to be_nil
    end
  end

  # Issue #1446 — a class guard's narrowing of an instance variable is recorded and restored as a global's is. A
  # narrowing through `with_ivar` keeps the record, and a write drops it.
  describe "class guard narrowings of instance variables" do
    let(:io) { Rigor::Type::Combinator.nominal_of("IO") }
    let(:string_io) { Rigor::Type::Combinator.nominal_of("StringIO") }
    let(:io_or_string_io) { Rigor::Type::Combinator.union(io, string_io) }
    let(:guarded) { described_class.empty.with_ivar(:@io, io).with_guarded_ivar(:@io, string_io, io) }

    it "restores a guarded instance variable to the union of its pre-guard and narrowed types" do
      expect(guarded.ivar(:@io)).to eq(string_io)
      expect(guarded.guard_narrowed_ivar?(:@io)).to be(true)

      restored = guarded.forget_guard_narrowings
      expect(restored.ivar(:@io)).to eq(io_or_string_io)
      expect(restored.guard_narrowed?).to be(false)
    end

    it "keeps the record through a narrowing and drops it on a write" do
      expect(guarded.with_ivar(:@io, string_io).guard_narrowed_ivar?(:@io)).to be(true)
      expect(guarded.without_ivar_guard(:@io).guard_narrowed?).to be(false)
      expect(guarded.without_ivar_guard(:@other)).to equal(guarded)
    end

    it "keeps a record through a join only while both arms bind the instance variable" do
      joined = guarded.join(described_class.empty.with_ivar(:@io, io))
      expect(joined.guard_narrowed_ivar?(:@io)).to be(true)
      expect(joined.forget_guard_narrowings.ivar(:@io)).to eq(io_or_string_io)
      expect(guarded.join(described_class.empty).guard_narrowed?).to be(false)
    end

    # Issue #1596 — a self-call proven to write only some instance variables restores only theirs.
    it "restores one named instance variable, keeping every other record" do
      both = guarded.with_ivar(:@other, io).with_guarded_ivar(:@other, string_io, io)
                    .with_global(:$out, io).with_guarded_global(:$out, string_io, io)
      restored = both.forget_guard_narrowing_of(:ivar, :@io)
      expect(restored.ivar(:@io)).to eq(io_or_string_io)
      expect(restored.guard_narrowed_ivar?(:@io)).to be(false)
      expect(restored.ivar(:@other)).to eq(string_io)
      expect(restored.guard_narrowed_ivar?(:@other)).to be(true)
      expect(restored.global(:$out)).to eq(string_io)
      expect(both.forget_guard_narrowing_of(:ivar, :@missing)).to equal(both)
    end
  end

  # Issue #1446 — the classes a class guard named where it left a receiver `bot`, which a call on the receiver
  # dispatches on. A write or another narrowing of the name drops them, and a join keeps them only both arms hold.
  describe "bot guard classes" do
    let(:bot) { Rigor::Type::Combinator.bot }
    let(:recorded) do
      described_class.empty.with_local(:x, bot).with_bot_guard_classes(:local, :x, ["Proc"])
                     .with_ivar(:@cb, bot).with_bot_guard_classes(:ivar, :@cb, ["Proc"])
                     .with_constant_narrowing("CB", bot, Rigor::Type::Combinator.constant_of(:x))
                     .with_bot_guard_classes(:constant, "CB", ["Proc"])
    end

    it "drops an entry when its name is rebound" do
      expect(recorded.bot_guard_classes_for(:local, :x)).to eq(["Proc"])
      expect(recorded.with_local(:x, bot).bot_guard_classes_for(:local, :x)).to be_nil
      expect(recorded.with_ivar(:@cb, bot).bot_guard_classes_for(:ivar, :@cb)).to be_nil
      expect(recorded.without_constant_narrowings_named("CB").bot_guard_classes_for(:constant, "CB")).to be_nil
      expect(recorded.with_local(:y, bot).bot_guard_classes_for(:local, :x)).to eq(["Proc"])
    end

    it "keeps an entry through a join only when both arms hold it, with the classes of either" do
      other = described_class.empty.with_local(:x, bot).with_bot_guard_classes(:local, :x, ["Method"])
      expect(recorded.join(other).bot_guard_classes_for(:local, :x)).to eq(%w[Proc Method])
      expect(recorded.join(other).bot_guard_classes_for(:ivar, :@cb)).to be_nil
      expect(recorded.join(described_class.empty.with_local(:x, bot)).bot_guard_classes).to be_empty
    end
  end

  # ADR-119 WD1 — `def_node_slot` is the raw read the def-table consumers share. It returns the slot as stored, so a
  # `DefHandle` comes back as the handle (no resolution to a node) and a live node comes back as the same object.
  describe "#def_node_slot" do
    let(:handle) do
      Rigor::Inference::DefHandle.new(path: "lib/c.rb", node_id: 7, name: "bar", fingerprint: "fp", nesting: ["C"])
    end
    let(:singleton_handle) do
      Rigor::Inference::DefHandle.new(path: "lib/c.rb", node_id: 9, name: "make", fingerprint: "fp2", nesting: ["C"])
    end
    let(:live_node) { Prism.parse("def baz = 1\n").value.statements.body.first }
    let(:indexed) do
      index = Rigor::Scope::DiscoveryIndex::EMPTY.with(
        discovered_def_nodes: { "C" => { bar: handle, baz: live_node } }.freeze,
        discovered_singleton_def_nodes: { "C" => { make: singleton_handle } }.freeze,
        contested_discovered_def_nodes: Set.new.freeze,
        contested_discovered_singleton_def_nodes: Set.new.freeze
      )
      described_class.empty.with_discovery(index)
    end

    it "returns a stored DefHandle itself, not a resolved node" do
      expect(indexed.def_node_slot("C", :bar)).to equal(handle)
    end

    it "returns a stored live node as the same object" do
      expect(indexed.def_node_slot("C", :baz)).to equal(live_node)
    end

    it "reads the singleton side only for kind :singleton" do
      expect(indexed.def_node_slot("C", :make, :singleton)).to equal(singleton_handle)
      expect(indexed.def_node_slot("C", :make)).to be_nil
    end

    it "returns nil for an unknown class or method" do
      expect(indexed.def_node_slot("Missing", :bar)).to be_nil
      expect(indexed.def_node_slot("C", :missing)).to be_nil
    end
  end
end
