# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

# The `call.argument-type-mismatch` family's *unobserved* half — `CheckRules::ArgumentType`. Two per-topic
# specs already cover the two firing channels through core-library signatures: `nil_argument_mismatch_spec`
# (a pure-`nil` argument no overload admits) and `non_nil_argument_mismatch_spec` (ADR-64's single-concrete-
# class channel, driven through `Array#fetch`'s `int` interface-alias). Neither drives the **provenance gate**,
# the **`rigor:v1:param` override arms**, or the interface / eligibility branches, because none of those are
# reachable through the core signatures those two specs use. This spec supplies its own `sig/sink.rbs`, which
# is what makes them reachable.
#
# #135 checkbox-1 wave 2. Mutation recon measured 8 de-noised survivors in this family; the dense cluster
# (three of them) sits in `declaration_sourced_nil_only_mismatch?`, the ADR-58 ivar-provenance gate — entirely
# unexecuted before this file, since suppressing it needs a class-ivar-index-seeded `T | nil` ivar read passed
# as an argument to a param that rejects the union but accepts `T`. `build_arity_diagnostic` (the 8th) is
# deliberately not covered here: it belongs to `call.wrong-arity` and is already observed by
# `wrong_arity_spec.rb`'s "build_arity_diagnostic message shape" block (PR #311).
RSpec.describe Rigor::Analysis::CheckRules::ArgumentType do
  describe "argument-type mismatch (provenance gate, param overrides, acceptance walk)" do
    # One signature file for every example. `Sink`'s methods are deliberately hand-shaped: the core library has
    # no single-overload method with a plain `ClassInstance` param that a nilable ivar can be threaded into, and
    # no `rigor:v1:param`-annotated method at all.
    def sink_rbs
      <<~RBS
        interface _Stringish
          def to_s: () -> String
        end

        interface _Caller
          def call: (*untyped) -> untyped
        end

        type callable = _Caller | Proc

        class Sink
          def take_int: (Integer value) -> void
          def take_string: (String value) -> void
          def take_nilable: (Integer? value) -> void
          def take_name_plain: (String? value) -> void
          %a{rigor:v1:param: value is non-empty-string}
          def take_name: (String? value) -> void
          def take_tos: (_Stringish value) -> void
          def take_method: (Method value) -> void
          def take_method_or_proc: (Method | Proc value) -> void
          def take_method_or_nil: (Method? value) -> void
          def take_array_or_method: (Array[Integer] | Method value) -> void
          def take_object: (Object value) -> void
          def take_unbound: (UnboundMethod value) -> void
          def take_methods: (Array[Method] values) -> void
          def take_method_kw: (f: Method) -> void
          def pick_method: (String value) -> :string
                         | (Method value) -> :method
          def method_first: (Method value) -> :method
                          | (untyped value) -> :untyped
          def untyped_first: (untyped value) -> :untyped
                           | (Method value) -> :method
          def two_args: (untyped value, string name) -> :untyped
                      | [T] (T value, Integer n) -> :generic
          def by_keyword: (f: untyped) -> :untyped
                        | (f: Method) -> :method
          def by_alias: (callable value) -> :alias
                      | (Method value) -> :method
          def either: (Proc | Method value) -> :either
                    | (untyped value) -> :untyped
          def take_tostr: (_ToStr value) -> void
          def take_opt_kw: (Integer value, ?name: String) -> void
          def take_kwsplat: (Integer value, **untyped opts) -> void
          def take_req_kw: (Integer value, name: String) -> void
          def take_rest: (Integer value, *Integer more) -> void
          def plain_pick: (String value) -> void
                        | (Integer value) -> void
          %a{rigor:v1:param: value is non-empty-string}
          def pick: (String value) -> void
                  | (Integer value) -> void
          %a{rigor:v1:param: value is non-empty-array[Integer]}
          def take_ids: (Array[Integer] value) -> void
          %a{rigor:v1:param: value is non-empty-hash[Symbol, Integer]}
          def take_attrs: (Hash[Symbol, Integer] value) -> void
        end

        class Nums
          def label: (Integer i) -> String
        end
      RBS
    end

    def configuration
      Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => %w[app.rb], "signature_paths" => %w[sig])
      )
    end

    def diagnostics_for(source)
      Dir.mktmpdir("check-rules-argument-type-") do |dir|
        Dir.chdir(dir) do
          FileUtils.mkdir_p("sig")
          File.write(File.join("sig", "sink.rbs"), sink_rbs)
          File.write("app.rb", source)
          runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
          guarded_run(runner, %w[app.rb]).diagnostics
        end
      end
    end

    def arg_mismatches(source)
      diagnostics_for(source).select { |d| d.rule == "call.argument-type-mismatch" }
    end

    # A class whose `@count` is seeded `nil` by the ctor and written `1` by another method, so the class-ivar
    # pre-pass unions the two into `1 | nil` and the method-entry seed marks the read declaration-sourced
    # (ADR-58 WD1). `body` is spliced into `flush`, always starting at line 11.
    def holder(body)
      <<~RUBY
        class Holder
          def initialize
            @count = nil
          end

          def bump
            @count = 1
          end

          def flush
            #{body}
          end
        end
      RUBY
    end

    describe "a `method(:sym)` argument (#4424)" do
      def calls(*names)
        "m = \"x\".method(:upcase)\n#{names.map { |name| "Sink.new.#{name}(m)\n" }.join}"
      end

      it "is silent where Method or a supertype of it is declared" do
        source = calls(:take_method, :take_method_or_proc, :take_method_or_nil, :take_array_or_method, :take_object)

        expect(arg_mismatches(source)).to be_empty
      end

      it "still reports where a Method is not admitted" do
        expect(arg_mismatches(calls(:take_string, :take_unbound)).map(&:line)).to eq([2, 3])
      end

      it "reports an UnboundMethod where Method is declared" do
        source = "Sink.new.take_method(String.instance_method(:upcase))\n"

        expect(arg_mismatches(source).map(&:line)).to eq([1])
      end

      def selected(call)
        source = "require \"rigor/testing\"\ninclude Rigor::Testing\n" \
                 "m = \"x\".method(:upcase)\nassert_type(\"?\", Sink.new.#{call})\n"
        diagnostics_for(source).find { |d| d.rule == "assert.type-mismatch" }.message[/got "(.*)"/, 1]
      end

      # Selection judges the value as it did before #4424, so the chosen overload does not move.
      it "selects the overload it selected when selection did not know the value was a Method" do
        calls = ["pick_method(m)", "method_first(m)", "untyped_first(m)", "two_args(m, 1)", "by_keyword(f: m)",
                 "by_alias(m)", "either(m)"]

        expect(calls.map { |call| selected(call) })
          .to eq([":string", ":untyped", ":untyped", ":generic", ":untyped", ":alias", ":untyped"])
      end

      it "stays silent for a keyword or a container holding the value where Method is declared" do
        source = "m = \"x\".method(:upcase)\nSink.new.take_methods([m])\nSink.new.take_method_kw(f: m)\n"

        expect(arg_mismatches(source)).to be_empty
      end
    end

    describe "a JSON element pushed into an Array[String] (#4432)" do
      it "keeps the element type unknown" do
        source = "require \"json\"\nrequire \"rigor/testing\"\ninclude Rigor::Testing\n" \
                 "x = JSON.parse(File.read(\"a.json\"))\nexit unless x.is_a?(Array)\n" \
                 "rows = File.read(\"w.txt\").lines.map(&:chomp)\nrows << x.first\nassert_type(\"?\", rows)\n"
        message = diagnostics_for(source).find { |d| d.rule == "assert.type-mismatch" }.message

        expect(message[/got "(.*)"/, 1]).to eq("Array[Dynamic[top] | String]")
      end
    end

    describe "declaration_sourced_nil_only_mismatch? (the ADR-58 ivar-provenance gate)" do
      it "suppresses when stripping the declaration-sourced nil yields a type the param accepts" do
        # The prize. `@count` reads `1 | nil` here and the mark is intact (no method-local write in `flush`), so
        # `Integer` rejects the union but accepts the nil-stripped `1` — ADR-58's "declaration-sourced nil is
        # real type information but not diagnostic fuel". A mutant that drops the `Combinator.union` /
        # `Union#members` strip (survivor L2466) or inverts the final `accepts(...).yes?` (L2469) makes this
        # example fire.
        expect(arg_mismatches(holder("Sink.new.take_int(@count)"))).to be_empty
      end

      it "still fires when the nil-stripped type is rejected too (the gate's negative verdict)" do
        # Same declaration-sourced `1 | nil` ivar, `String` param: stripping nil leaves `1`, which `String`
        # still rejects, so `accepts(...).yes?` is false and the mismatch survives the gate. Paired with the
        # decline above — identical provenance, opposite verdict — this is what keeps the gate from degrading
        # into "any declaration-sourced ivar argument is excused".
        diagnostics = arg_mismatches(holder("Sink.new.take_string(@count)"))
        expect(diagnostics.size).to eq(1)

        diagnostic = diagnostics.first
        expect(diagnostic.rule).to eq("call.argument-type-mismatch")
        expect(diagnostic.severity).to eq(:error)
        expect(diagnostic.error?).to be(true)
        expect(diagnostic.receiver_type).to eq("Sink")
        expect(diagnostic.method_name).to eq("take_string")
        expect(diagnostic.line).to eq(11)
        expect(diagnostic.column).to eq(26) # the `@count` ARGUMENT, not the `Sink.new` receiver at column 5
        expect(diagnostic.message).to eq(
          "argument type mismatch at parameter `value' of `take_string' on Sink: expected String, got 1?"
        )
      end

      it "still fires once a method-local conditional write makes the nil flow-live" do
        # `@count = nil if flag` inside the reading method drops the declaration-sourced mark upstream
        # (`Scope#with_ivar`), so the gate's `DeclarationSourcedGuard.marked?` lookup returns false and the SAME
        # `1 | nil` argument that is excused above now fires. A mutant that skipped the mark lookup and gated on
        # "is an ivar read" alone would silently excuse this.
        source = holder("@count = nil if flag\n    Sink.new.take_int(@count)").sub("def flush", "def flush(flag)")
        diagnostics = arg_mismatches(source)
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got 1?")
      end

      it "suppresses a LOCAL COPY of the same declaration-sourced ivar (issue #324)" do
        # `c = @count` inherits the `:local` provenance mark (`Scope#with_declaration_sourced_local`), so the
        # copy carries exactly the provenance the direct read above carries. Before #324 the gate opened with
        # `arg.is_a?(Prism::InstanceVariableReadNode)` and this fired, disagreeing with `possible-nil-receiver`
        # — which has honoured the `:local` mark since ADR-58 WD1 — about the copied-into-a-local shape the
        # ADR's own survey names as the motivating case (`r = @right; r.key`). Both rules now ask one predicate,
        # `DeclarationSourcedGuard.marked?`, so they cannot drift apart again.
        expect(arg_mismatches(holder("c = @count\n    Sink.new.take_int(c)"))).to be_empty
      end

      it "still fires on a local copy whose nil-stripped type the param rejects anyway" do
        # The #324 widening moves the copy INTO the gate; it does not make the gate say yes. Same
        # declaration-sourced local, `String` param: stripping nil leaves `1`, which `String` still rejects.
        # Paired with the decline above exactly as the ivar pair is — identical provenance, opposite verdict.
        diagnostics = arg_mismatches(holder("c = @count\n    Sink.new.take_string(c)"))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected String, got 1?")
      end

      it "still fires on a local copy taken after a method-local write made the nil flow-live" do
        # The ADR-58 boundary, restated on the copy path: `@count = nil if flag` drops the ivar's mark, so
        # `c = @count` lands on the plain `with_local` path and carries NO `:local` mark. Losing this would be
        # a soundness regression, not a parity fix.
        source = holder("@count = nil if flag\n    c = @count\n    Sink.new.take_int(c)")
                 .sub("def flush", "def flush(flag)")
        diagnostics = arg_mismatches(source)
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got 1?")
      end

      it "still fires on a SECOND-hop copy, which the scope does not mark" do
        # The mark is deliberately not transitive: `eval_local_write` stamps `:local` only when the RHS is a
        # pure read of a declaration-sourced IVAR, so `d = c` is an ordinary local write. #324 widened the gate
        # to the shapes the scope actually models and invented no propagation of its own — this pins that
        # boundary, so a later "make it transitive" change has to be a deliberate decision rather than a slip.
        diagnostics = arg_mismatches(holder("c = @count\n    d = c\n    Sink.new.take_int(d)"))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got 1?")
      end

      it "still fires on a copy joined out of a conditional" do
        # `c = nil; c = @count if flag` joins a declaration-sourced arm with a flow-live one; the join carries
        # no mark, so the union is flow-observed nil and fires. The other half of the not-transitive boundary.
        source = holder("c = nil\n    if flag\n      c = @count\n    end\n    Sink.new.take_int(c)")
                 .sub("def flush", "def flush(flag)")
        diagnostics = arg_mismatches(source)
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got 1?")
      end

      it "still fires on a plainly wrong local with no declaration-sourced provenance at all" do
        # The floor. Nothing about #324 touches an argument whose rejection has no provenance story — a mutant
        # that made `DeclarationSourcedGuard.marked?` unconditionally true would keep every decline above and
        # lose exactly this.
        diagnostics = arg_mismatches("c = \"x\"\nSink.new.take_int(c)\n")
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got \"x\"")
      end

      it "never reaches the gate when the param admits nil outright" do
        # `Integer?` accepts `1 | nil` whole, so the rejection the gate exists to re-examine never happens.
        # Adjacent to the firing cases above: same argument, a param that simply takes it.
        expect(arg_mismatches(holder("Sink.new.take_nilable(@count)"))).to be_empty
      end
    end

    describe "declaration_sourced_nil_argument? (a PURE-nil declaration-sourced ivar argument)" do
      # `@label` is only ever written `nil`, so the read types exactly `nil` — the pure-nil channel, which is
      # gated by `declaration_sourced_nil_argument?` (survivor L2392) rather than by the union gate above.
      def nil_only_holder(body)
        <<~RUBY
          class Holder
            def initialize
              @label = nil
            end

            def flush
              #{body}
            end
          end
        RUBY
      end

      it "suppresses a pure-nil declaration-sourced ivar on the single-overload path" do
        expect(arg_mismatches(nil_only_holder("Sink.new.take_int(@label)"))).to be_empty
      end

      it "fires on a literal nil in the same position (adjacent to the decline above)" do
        # Identical param, identical argument TYPE — only the provenance differs. A mutant that made
        # `declaration_sourced_nil_argument?` unconditionally true would keep the decline and lose this.
        diagnostics = arg_mismatches("Sink.new.take_int(nil)\n")
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.line).to eq(1)
        expect(diagnostics.first.column).to eq(19) # the `nil` argument
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at parameter `value' of `take_int' on Sink: expected Integer, got nil"
        )
      end

      it "fires once a method-local write makes the pure nil flow-live" do
        # The `arg.name` half of the survivor: re-writing `@label = nil` inside `flush` drops the mark for that
        # exact name, so the read is flow-live nil and fires.
        diagnostics = arg_mismatches(nil_only_holder("@label = nil\n    Sink.new.take_int(@label)"))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got nil")
      end

      it "suppresses a pure-nil declaration-sourced ivar on the MULTI-overload path too" do
        # `nil_arg_overload_mismatch` consults the same predicate before the per-overload admission scan, so
        # the ADR-58 parity holds across both channels.
        expect(arg_mismatches(nil_only_holder("Sink.new.plain_pick(@label)"))).to be_empty
      end

      it "fires on a literal nil against the same multi-overload method (adjacent to the decline above)" do
        diagnostics = arg_mismatches("Sink.new.plain_pick(nil)\n")
        expect(diagnostics.size).to eq(1)
        # No `name:` in a multi-overload mismatch, so the label is the bare method — and `expected` is the
        # per-overload RBS types joined, not a translated Rigor type.
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at `plain_pick' on Sink: expected String | Integer, got nil"
        )
      end

      it "suppresses a LOCAL COPY of the pure-nil ivar on BOTH channels (issue #324)" do
        # The pure-nil channel had the same parity hole as the union gate above, on both the single-overload
        # and the multi-overload path, because both consult `declaration_sourced_nil_argument?`. Routing that
        # predicate through `DeclarationSourcedGuard.marked?` closes all three call sites at once.
        expect(arg_mismatches(nil_only_holder("c = @label\n    Sink.new.take_int(c)"))).to be_empty
        expect(arg_mismatches(nil_only_holder("c = @label\n    Sink.new.plain_pick(c)"))).to be_empty
      end

      it "still fires on a local holding a flow-observed nil" do
        # `@label = nil` inside `flush` drops the ivar mark, so the copy taken after it is an ordinary local
        # binding a flow-observed nil. The must-still-fire sibling of the decline above.
        diagnostics = arg_mismatches(nil_only_holder("@label = nil\n    c = @label\n    Sink.new.take_int(c)"))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got nil")
      end

      it "still fires on a local bound to a literal nil" do
        # No ivar anywhere in the story, so no provenance to inherit. The floor for the pure-nil channel.
        diagnostics = arg_mismatches("c = nil\nSink.new.take_int(c)\n")
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to include("expected Integer, got nil")
      end
    end

    describe "param_admits_nil? / rigor_type_admits_nil? (the rigor:v1:param override arm)" do
      it "fires when a refinement override rejects nil that the RBS param type would have admitted" do
        # `take_name`'s RBS param is `String?` — it admits nil — but the `non-empty-string` override takes
        # precedence, and a refinement is neither Dynamic/Top nor nil-bearing, so `rigor_type_admits_nil?`
        # returns false. Pairs with the control below, which is the SAME `String?` param without the
        # annotation.
        diagnostics = arg_mismatches(%(Sink.new.take_name(nil)\n))
        expect(diagnostics.size).to eq(1)
        # OBSERVATION: `expected` renders the RBS-declared `String?`, not the override that actually refuted —
        # `overload_param_expected_label` reads `param.type`, which the override never replaces. The message is
        # therefore self-contradictory ("expected String?, got nil"). Recorded, not endorsed.
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at parameter `value' of `take_name' on Sink: expected String?, got nil"
        )
      end

      it "stays clean on the same param shape WITHOUT the override (non-vacuity control)" do
        expect(arg_mismatches(%(Sink.new.take_name_plain(nil)\n))).to be_empty
      end

      it "stays clean when the argument satisfies the override" do
        expect(arg_mismatches(%(Sink.new.take_name("abc")\n))).to be_empty
      end
    end

    # A `non-empty-array[T]` / `non-empty-hash[K, V]` override is a `Difference` whose removed value is itself a
    # shape (`Tuple[]`, the closed `{}`), so a literal argument proves it absent through its arity or a required
    # key. The empty literal is the removed value and still fires on the same parameter.
    describe "empty-witness collection overrides (a shape argument proves the witness absent)" do
      it "stays clean on a non-empty array literal and a hash literal with a key" do
        expect(arg_mismatches(%(Sink.new.take_ids([1, 2])\nSink.new.take_attrs({ a: 1 })\n))).to be_empty
      end

      it "fires on the empty literal each override removes" do
        diagnostics = arg_mismatches(%(Sink.new.take_ids([])\nSink.new.take_attrs({})\n))
        expect(diagnostics.map(&:message)).to contain_exactly(
          "argument type mismatch at parameter `value' of `take_ids' on Sink: " \
          "expected non-empty-array[Integer], got []",
          "argument type mismatch at parameter `value' of `take_attrs' on Sink: " \
          "expected non-empty-hash[Symbol, Integer], got {}"
        )
      end
    end

    # `Integer#to_s` on the `Nums#label` parameter infers `decimal-int-string`, a predicate refinement
    # that can never hold `""` — the disjointness proof the `non-empty-string` param override reads off
    # the carrier (#1264). An argument that may still be `""` keeps firing on the same parameter.
    describe "empty-witness string override (a predicate refinement proves the witness absent)" do
      it "stays clean on Integer#to_s" do
        expect(arg_mismatches(<<~RUBY)).to be_empty
          class Nums
            def label(i)
              Sink.new.take_name(i.to_s)
              i.to_s
            end
          end
        RUBY
      end

      it "still fires on an argument that may be empty" do
        diagnostics = arg_mismatches(<<~RUBY)
          class Nums
            def label(i)
              Sink.new.take_name(i.even? ? i.to_s : "")
            end
          end
        RUBY
        expect(diagnostics.size).to eq(1)
      end

      # The refinement is a proof only until the buffer changes: `clear` empties it, so it widens to `String`.
      it "fires once a mutator may have emptied the refined buffer" do
        diagnostics = arg_mismatches(<<~RUBY)
          class Nums
            def label(i)
              s = i.to_s
              s.clear
              Sink.new.take_name(s)
              s
            end
          end
        RUBY
        expect(diagnostics.size).to eq(1)
      end
    end

    describe "interface_admits_nil? (an interface parameter on the nil channel)" do
      it "admits nil for an interface every one of whose methods NilClass implements" do
        # `_Stringish` requires only `to_s`, and `NilClass#to_s` exists — so `nil` genuinely satisfies it and
        # the rule must stay silent. The conservative half of the pair below.
        expect(arg_mismatches(%(Sink.new.take_tos(nil)\n))).to be_empty
      end

      it "fires for an interface NilClass does not satisfy (adjacent to the decline above)" do
        # `_ToStr` requires `to_str`, which NilClass lacks. Same syntactic shape as `_Stringish`, opposite
        # verdict — a mutant that returned a constant from `interface_admits_nil?` loses one of the two.
        diagnostics = arg_mismatches(%(Sink.new.take_tostr(nil)\n))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at parameter `value' of `take_tostr' on Sink: expected _ToStr, got nil"
        )
      end
    end

    describe "rigor_type_accepts_arg? (the override arm of the multi-overload NON-nil channel)" do
      it "fires when the override refutes an argument the RBS param type would have accepted" do
        # Survivor L2318 — the `Inference::Acceptance.accepts(param_type, arg_type, mode: :gradual)` call
        # reached only through a `rigor:v1:param` override. `""` is a String, so `pick`'s declared `String`
        # overload accepts it; the `non-empty-string` refinement does not. The control below runs the same
        # argument against the un-annotated `plain_pick` and stays clean, which is what proves the override —
        # not the RBS type — is doing the refuting.
        diagnostics = arg_mismatches(%(Sink.new.pick("")\n))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.column).to eq(15) # the `""` argument
        expect(diagnostics.first.message).to eq(
          %(argument type mismatch at `pick' on Sink: expected String | Integer, got "")
        )
      end

      it "stays clean on the same argument against the un-annotated overload set (non-vacuity control)" do
        expect(arg_mismatches(%(Sink.new.plain_pick("")\n))).to be_empty
      end

      it "fires on an Integer argument once the override replaces BOTH overloads' param type" do
        # `param_type_override_map` is keyed by param NAME, and both overloads name their positional `value`,
        # so the `non-empty-string` override applies to the `(Integer value)` overload too and `42` is refuted
        # by every arm. The un-annotated `plain_pick(42)` control below accepts it.
        expect(arg_mismatches(%(Sink.new.pick(42)\n)).map(&:message))
          .to contain_exactly("argument type mismatch at `pick' on Sink: expected String | Integer, got 42")
      end

      it "stays clean on the Integer argument against the un-annotated overload set" do
        expect(arg_mismatches(%(Sink.new.plain_pick(42)\n))).to be_empty
      end

      it "stays clean when the argument satisfies the override on one overload" do
        expect(arg_mismatches(%(Sink.new.pick("abc")\n))).to be_empty
      end
    end

    describe "class_instance_accepts_arg? / single_concrete_arg_class?" do
      it "fires on a plain ClassInstance overload set no arm accepts" do
        # The existing `non_nil_argument_mismatch_spec` drives this channel through `Array#fetch`'s `int`
        # ALIAS, so acceptance is decided by `interface_accepts_arg?`. Here both overload params are plain
        # `ClassInstance`s, translated faithfully and handed to `class_instance_accepts_arg?` instead — the
        # sibling branch of `rbs_type_accepts_arg?`, unobserved until now.
        diagnostics = arg_mismatches(%(Sink.new.plain_pick(:sym)\n))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at `plain_pick' on Sink: expected String | Integer, got :sym"
        )
      end

      it "skips a class-object argument on the multi-overload channel (single_concrete_arg_class?)" do
        # `String` types as `Singleton[String]`, which the WD3 guard excludes outright — a class object has its
        # own acceptance surface. Same overload set as the firing example above.
        expect(arg_mismatches(%(Sink.new.plain_pick(String)\n))).to be_empty
      end

      it "still fires on the SINGLE-overload path for the same class-object argument" do
        # The Singleton exclusion lives in `single_concrete_arg_class?`, which only the multi-overload channel
        # consults; `single_argument_mismatch` runs the translated-acceptance check directly and refutes it.
        # This asymmetry is what the decline above would otherwise be mistaken for.
        diagnostics = arg_mismatches(%(Sink.new.take_int(String)\n))
        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at parameter `value' of `take_int' on Sink: expected Integer, got singleton(String)"
        )
      end
    end

    # Issue #673 rewrote this envelope. A keyword parameter used to make the WHOLE signature ineligible, so
    # the positional arguments of every keyword-bearing signature in the bundle went unchecked:
    # `time.beginning_of_week("monday")` fired while `time.next_week("monday")` — `(?Symbol, ?same_time:
    # bool)`, the same runtime error — did not. Keywords cannot shift a positional argument's index, and a
    # call that PASSES keywords never reaches the signature at all (`WrongArity.plain_positional_call?` rejects a
    # `KeywordHashNode` first), so the class-refutation half is now checked. The nullability half stays
    # behind the old envelope: see `keyword_bearing?`'s note in argument_type.rb for the two corpus witnesses.
    describe "argument_check_eligible? (#673)" do
      it "checks the positional arguments of an optional-keyword signature" do
        diagnostics = arg_mismatches(%(Sink.new.take_opt_kw("x")\n))

        expect(diagnostics.size).to eq(1)
        expect(diagnostics.first.message).to eq(
          "argument type mismatch at parameter `value' of `take_opt_kw' on Sink: expected Integer, got \"x\""
        )
      end

      it "checks them for a keyword-splat signature too" do
        expect(arg_mismatches(%(Sink.new.take_kwsplat("x")\n)).size).to eq(1)
      end

      it "checks them for a required-keyword signature too" do
        expect(arg_mismatches(%(Sink.new.take_req_kw("x")\n)).size).to eq(1)
      end

      # The staged half. A `nil` positional against a keyword-bearing signature stays silent, because the two
      # verdicts the widening produced on correct corpus code both rested on nullability rather than class.
      it "still declines a nil positional on a keyword-bearing signature" do
        expect(arg_mismatches(%(Sink.new.take_opt_kw(nil)\n))).to be_empty
      end

      # ...and the carve-out is scoped to keyword-bearing signatures, not applied to the rule at large:
      # `take_int` has no keywords and its `nil` verdict is unchanged.
      it "keeps firing on a nil positional when the signature carries no keyword" do
        expect(arg_mismatches(%(Sink.new.take_int(nil)\n)).size).to eq(1)
      end

      # A rest positional is still a disqualifier, and for a reason keywords never had: arguments past it do
      # not bind to a later positional parameter, so `params[index]` would read the wrong contract.
      it "still declines a signature with a rest positional" do
        expect(arg_mismatches(%(Sink.new.take_rest("x")\n))).to be_empty
      end
    end

    describe "translate_param_type" do
      # The `rescue StandardError` arm (survivor L2488) is a defensive fallback with no fixture that reaches
      # it — every RBS type the analyzer hands it is translatable — so this one method is observed by a direct
      # call rather than through the rule.
      it "translates a well-formed RBS type" do
        translated = described_class.send(:translate_param_type,
                                          RBS::Parser.parse_type("Integer"), nil)
        expect(translated.describe(:short)).to eq("Integer")
      end

      it "falls back to untyped when the translator raises" do
        # A non-RBS object makes `RbsTypeTranslator.translate` raise; the rescue must yield gradual `untyped`,
        # which every caller reads as "admits everything" and declines on. A mutant that let the exception
        # escape would crash the whole run.
        translated = described_class.send(:translate_param_type, Object.new, nil)
        expect(translated).to be_a(Rigor::Type::Dynamic)
      end
    end

    it "leaves a correct program using every signature above clean" do
      source = <<~RUBY
        sink = Sink.new
        sink.take_int(1)
        sink.take_string("a")
        sink.take_nilable(nil)
        sink.take_name("abc")
        sink.take_tos(nil)
        sink.take_tostr("s")
        sink.plain_pick("a")
        sink.plain_pick(2)
        sink.pick("a")
      RUBY
      expect(diagnostics_for(source).select(&:error?)).to be_empty
    end
  end

  describe "without the runner (ADR-116 WD1 / C4)" do
    # ADR-116 WD1 / C4 — {CheckRules::ArgumentType.diagnostic} on a parsed snippet and its scope index, with no
    # runner: the examples above pin the rule through the whole run at 200-400 ms an example, these at a millisecond
    # or two. The snippet is indexed against an empty scope whose environment loads the core RBS and a project
    # signature, so a call is judged against those signatures and what the snippet itself records.
    #
    # Mutation-proved: each guard line (a `return` / `next` modifier) of `diagnostic` and of the helpers it calls was
    # blanked in turn and an example in this file failed, except these, which no input here distinguishes (one line on
    # what was tried each):
    #
    # - `return nil if call_node.receiver.nil?` and `return nil if class_name.nil?`: an implicit-self
    #   call has a nil receiver type, so each is backed by the other; `return nil if scope.nil?`: every
    #   call of an indexed snippet has a scope.
    # - `rbs_class_known?`, `definition_available?` (and, with `receiver.nil?` / `class_name.nil?` above, each
    #   other) in `diagnostic`: a project class no signature declares has no signature, which the
    #   `method_def.nil?` guard declines (pinned). Blanking each of the four in turn changed no row for
    #   `Module.new.const_get(1)`, `Class.new.new(1, 2)`, `BasicObject.new.instance_eval(1)`, `__id__(1)`,
    #   `Object.new.instance_variable_get(1)`, `singleton_class.const_get(1)`, `Module.new.module_eval(1)`,
    #   `Kernel.puts(1)`, `Comparable.instance_method(1)`, `proc { }.call(1, 2)` (an untyped `(?)`
    #   signature), `Object.new.equal?(1)`, `String.new(1)` or a receiver-less call.
    # - `inferred_param_mismatch_verdict?`: true only for a parameter whose type the whole-project run
    #   infers from its call sites; a one-file snippet leaves the parameter `Dynamic`, which the earlier
    #   `Dynamic` test declines.
    # - `next false unless function.respond_to?(:required_keywords)` in `keyword_bearing?`: reached only
    #   after a mismatch, and an `untyped` `(?)` signature (`take_any`, `pick_untyped`, as `Proc#call`
    #   has) never mismatches.
    # - `rbs_class_known?(arg_type.class_name)` in `class_object_refused?`: an unknown project class object
    #   (`Foo`) is refused to fire by `class_singleton_refuses?` itself (`Acceptance` answers `maybe`).
    # - `return param if bounded.empty?` in `resolve_param_bounds`: with no bounded type parameter the
    #   substitution it builds maps every type to itself.
    # - `return true if type.is_a?(Type::Dynamic) || ...Top` and the `union_contains_nil?` arm of
    #   `rigor_type_admits_nil?`, and `rigor_type_accepts_arg?`'s `Dynamic` / `Top` test: a `rigor:v1:param`
    #   override carries only a refinement carrier or a class name (`NilClass` reaches the `nil_member?` arm and is
    #   pinned); `untyped` and `non-empty-string | nil` were tried and the parameter kept its RBS type.
    # - `return true if loader.nil?` and `return true if methods.nil? || methods.empty?` in the two
    #   interface helpers: the environment of an indexed snippet always has a loader, and an interface
    #   with no methods (`_Empty`, tried) makes `all?` true exactly as the guard does.
    # - `return false if arg_type.is_a?(Type::Union)`, `...Singleton)` and `return false if
    #   class_name.nil?` in `single_concrete_arg_class?`: a union (two classes, tried), a `Dynamic`
    #   argument and a class object each reach one of the others, or the class-object channel that
    #   precedes it.
    # - the `Dynamic` / `Top` short circuits of `class_instance_accepts_arg?`, `read_argument_mismatch`
    #   (both) and `plain_argument_rejects?` (both): `Acceptance.accepts` answers yes for either side,
    #   so the line after answers as they do (tried `untyped`, `top` and `Object` parameters and
    #   arguments).
    # - the `nil_member?` line of `plain_argument_rejects?`: a written nil reaches the same verdict through the
    #   translated parameter (`$VERBOSE = nil` read against `Integer`, `Integer?` and an overload set, tried).
    # - `return false unless DeclarationSourcedGuard.gradual_narrowed?`, `return true if rest.empty?`
    #   and `return true if rest.size == members.size`: widening a parameter keeps its classes, so an
    #   argument that is not a narrowed `Dynamic` is rejected before and after; an empty `rest` is the
    #   empty union, which every parameter accepts.
    # - `return false unless arg_type.is_a?(Type::Union)`, `... union_contains_nil?` and `return false
    #   if non_nil.is_a?(Type::Bot)` in `declaration_sourced_nil_only_mismatch?`: a read marked
    #   declaration-sourced is a union of nil and something else, never a bare nil, a nil-free union or
    #   a nil-only remainder.
    def calls_in(node, found = [])
      found << node if node.is_a?(Prism::CallNode)
      node.compact_child_nodes.each { |child| calls_in(child, found) }
      found
    end

    def indexed(program, sig)
      environment = Rigor::Environment.for_project(
        signature_paths: [RunnerHelpers.materialise_sig("sink.rbs" => sig || no_runner_sig)]
      )
      Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty(environment: environment))
    end

    # `[line, message]` for each call of `source` the rule reports; `lexical: false` gives the rule no file to ask.
    def fired(source, sig = nil, lexical: true)
      program = Prism.parse(source).value
      scope_index = indexed(program, sig)
      sites = lexical ? Rigor::Analysis::CheckRules::LexicalMethodSites.new(program) : nil
      calls_in(program).filter_map do |call|
        facts = Rigor::Analysis::CheckRules::CallFacts.new(call, scope_index)
        row = described_class.diagnostic("mem.rb", call, facts, sites)
        [call.location.start_line, row.message] if row
      end
    end

    def no_runner_sig
      <<~RBS
        interface _Stringish
          def to_s: () -> String
        end
        type name_or_id = String | Integer
        class Sink
          def take_int: (Integer value) -> void
          def take_string: (String value) -> void
          def take_nilable: (Integer? value) -> void
          def take_union: (String | Integer value) -> void
          def take_opt: (Integer first, ?Integer second) -> void
          def take_alias: (name_or_id value) -> void
          def take_untyped: (untyped value) -> void
          def take_tos: (_Stringish value) -> void
          def take_tostr: (_ToStr value) -> void
          def take_gen: (Array[Integer] value) -> void
          def take_kw: (Integer value, ?name: String) -> void
          def take_rest: (Integer value, *Integer more) -> void
          def take_tuple: ([Integer, String] value) -> void
          def take_record: ({ a: Integer } value) -> void
          def take_cls: (singleton(String) value) -> void
          def take_missing: (Missing::Thing value) -> void
          def take_mode: ("r" | "w" value) -> void
          def take_num: (1 | 2 value) -> void
          def two: (Integer a, String b) -> void
          %a{rigor:v1:param: value is non-empty-string}
          def take_name: (String? value) -> void
          def pick: (String value) -> void
                  | (Integer value) -> void
          def pick_cls: (singleton(String) value) -> void
                      | (singleton(Symbol) value) -> void
          def take_any: (?) -> void
          %a{rigor:v1:param: value is non-empty-string}
          def take_stub_override: (Missing::Thing value) -> void
          def mix: (Integer a) -> void
                 | (Integer a, String b) -> void
          def pick_rest: (String v) -> void
                       | (Integer v, *Integer more) -> void
          def pick_untyped: (String v) -> void
                          | (?) -> void
          def pick_missing: (Missing::Thing v) -> void
                          | (Integer v) -> void
          def pick_nilable: (String? v) -> void
                          | (Integer v) -> void
          def pick_cls_mix: (singleton(String) v) -> void
                          | (Integer v) -> void
          %a{rigor:v1:param: value is non-empty-string}
          def pick_ov: (String value) -> void
                     | (Integer value) -> void
          %a{rigor:v1:param: value is NilClass}
          def pk_nc: (String value) -> void
                   | (Integer value) -> void
          def ==: (Sink other) -> bool
          def +: (Sink other) -> Sink
          def self.build: (Integer n) -> Sink
        end
      RBS
    end

    def msg(line, parameter, expected, got, method: "take_int", on: "Sink")
      label = parameter ? "parameter `#{parameter}' of `#{method}' on #{on}" : "`#{method}' on #{on}"
      [line, "argument type mismatch at #{label}: expected #{expected}, got #{got}"]
    end

    let(:sink) { "s = Sink.new\n" }

    describe "the single-overload channel" do
      it "reports a class the parameter rejects, at the argument, with the parameter's name" do
        expect(fired(%(#{sink}s.take_int("a")\n))).to eq([msg(2, "value", "Integer", '"a"')])
      end

      it "carries the rule id, the error severity, the receiver class, the method name and the argument's position" do
        program = Prism.parse(%(#{sink}s.take_int("a")\n)).value
        call = calls_in(program).find { |c| c.name == :take_int }
        row = described_class.diagnostic(
          "mem.rb", call, Rigor::Analysis::CheckRules::CallFacts.new(call, indexed(program, nil))
        )

        expect([row.rule, row.severity, row.receiver_type, row.method_name, row.path, row.line, row.column]).to eq(
          [Rigor::Analysis::CheckRules::RULE_ARGUMENT_TYPE, :error, "Sink", "take_int", "mem.rb", 2, 12]
        )
      end

      it "is silent for an accepted argument" do
        expect(fired("#{sink}s.take_int(1)\n")).to eq([])
      end

      it "reports a pure nil the parameter does not admit" do
        expect(fired("#{sink}s.take_int(nil)\n")).to eq([msg(2, "value", "Integer", "nil")])
      end

      it "is silent for a nil the parameter admits" do
        expect([fired("#{sink}s.take_nilable(nil)\n"), fired("#{sink}s.take_untyped(nil)\n")]).to eq([[], []])
      end

      it "reports a nil against a union parameter that has no nil arm, labelled as the RBS wrote it" do
        expect(fired("#{sink}s.take_union(nil)\n")).to eq([msg(2, "value", "String | ::Integer", "nil",
                                                               method: "take_union")])
      end

      it "reports a class outside a union parameter" do
        expect(fired("#{sink}s.take_union(:a)\n")).to eq([msg(2, "value", "Integer | String", ":a",
                                                              method: "take_union")])
      end

      it "checks an optional parameter at its own position" do
        expect([fired(%(#{sink}s.take_opt(1, "x")\n)), fired("#{sink}s.take_opt(1, 2)\n")]).to eq(
          [[msg(2, "second", "Integer", '"x"', method: "take_opt")], []]
        )
      end

      it "reports a nil against a type alias parameter, and a class outside it" do
        expect([fired("#{sink}s.take_alias(nil)\n"), fired("#{sink}s.take_alias(:a)\n")]).to eq(
          [[msg(2, "value", "name_or_id", "nil", method: "take_alias")],
           [msg(2, "value", "Integer | String", ":a", method: "take_alias")]]
        )
      end

      it "reports a nil against an interface the nil class does not implement, and not one it does" do
        expect([fired("#{sink}s.take_tostr(nil)\n"), fired("#{sink}s.take_tos(nil)\n")]).to eq(
          [[msg(2, "value", "_ToStr", "nil", method: "take_tostr")], []]
        )
      end

      it "reports a class against a generic parameter, and a nil, and not a matching argument" do
        expect([fired(%(#{sink}s.take_gen("a")\n)), fired("#{sink}s.take_gen(nil)\n"),
                fired("#{sink}s.take_gen([1])\n")])
          .to eq([[msg(2, "value", "Array[Integer]", '"a"', method: "take_gen")],
                  [msg(2, "value", "Array[::Integer]", "nil", method: "take_gen")], []])
      end

      it "reports a Tuple argument and a HashShape argument the parameter's shape rejects" do
        expect([fired("#{sink}s.take_tuple([1, 2])\n"), fired(%(#{sink}s.take_record({ a: "x" })\n))]).to eq(
          [[msg(2, "value", "[Integer, String]", "[1, 2]", method: "take_tuple")],
           [msg(2, "value", "{ a: Integer }", '{ a: "x" }', method: "take_record")]]
        )
      end

      it "reports a class object the singleton parameter refuses, and not the class it names" do
        expect([fired("#{sink}s.take_cls(Integer)\n"), fired("#{sink}s.take_cls(String)\n")]).to eq(
          [[msg(2, "value", "singleton(String)", "singleton(Integer)", method: "take_cls")], []]
        )
      end

      it "reports one member of a union argument, with the whole union as the actual" do
        source = "def t(c)\n  s = Sink.new\n  v = c ? \"a\" : 1\n  s.take_int(v)\nend\n"

        expect(fired(source)).to eq([msg(4, "value", "Integer", '"a" | 1')])
      end

      it "reports a nilable argument to a non-nil parameter" do
        source = "def t(c)\n  s = Sink.new\n  v = c ? 1 : nil\n  s.take_int(v)\nend\n"

        expect(fired(source)).to eq([msg(4, "value", "Integer", "1?")])
      end

      it "reports a call on a singleton receiver" do
        expect(fired(%(Sink.build("a")\n))).to eq([msg(1, "n", "Integer", '"a"', method: "build", on: "Sink")])
      end

      it "reports through safe navigation, and a block-pass beside the argument" do
        expect([fired(%(#{sink}s&.take_int("a")\n)).size, fired(%(#{sink}b = proc {}\ns.take_int("a", &b)\n)).size])
          .to eq([1, 1])
      end

      it "judges a refinement-typed parameter by its refinement, not its RBS class" do
        expect([fired("#{sink}s.take_name(nil)\n"), fired(%(#{sink}s.take_name("")\n))]).to eq(
          [[msg(2, "value", "String?", "nil", method: "take_name")],
           [msg(2, "value", "non-empty-string", '""', method: "take_name")]]
        )
      end
    end

    describe "the shapes the rule declines" do
      it "is silent for an implicit-self call" do
        expect(fired(%(class Sink\n  def go = take_int("a")\nend\n))).to eq([])
      end

      it "is silent for a call with a splat" do
        expect(fired(%(#{sink}a = ["x"]\ns.take_int(*a)\n))).to eq([])
      end

      it "is silent for a call passing keywords" do
        expect(fired(%(#{sink}s.take_kw("a", name: "n")\n))).to eq([])
      end

      it "is silent for a call forwarding `...`" do
        expect(fired(%(def t(...) = Sink.new.take_int(...)\n))).to eq([])
      end

      it "is silent for a signature with a rest positional" do
        expect(fired(%(#{sink}s.take_rest("a")\n))).to eq([])
      end

      it "is silent for the universal-equality methods, whatever their signature says" do
        expect(fired("#{sink}s == 1\n")).to eq([])
      end

      it "is silent for an argument or a parameter that is `Dynamic`" do
        expect([fired("#{sink}s.take_untyped(1)\n"), fired("def t(x)\n  Sink.new.take_int(x)\nend\n")]).to eq([[], []])
      end

      it "is silent for a parameter naming a class nothing declares" do
        expect(fired("#{sink}s.take_missing(1)\n")).to eq([])
      end

      it "is silent for an `untyped` signature, which has no per-arity accessors" do
        expect([fired(%(#{sink}s.take_any("a")\n)), fired("#{sink}s.pick_untyped(:a)\n")]).to eq([[], []])
      end

      it "is silent for an argument beyond the signature's last positional, which `call.wrong-arity` owns" do
        expect(fired("#{sink}s.take_int(1, 2)\n")).to eq([])
      end

      it "is silent for a receiver whose class the project declares but no signature does" do
        expect(fired(%(class Foo\n  def f(a) = a\nend\nFoo.new.f(1)\n))).to eq([])
      end

      it "is silent for a method the signature does not declare" do
        expect(fired(%(#{sink}s.nothing("a")\n))).to eq([])
      end

      it "judges a parameter naming an undeclared class by its `rigor:v1:param` override" do
        expect(fired(%(#{sink}s.take_stub_override("")\n))).to eq(
          [msg(2, "value", "non-empty-string", '""', method: "take_stub_override")]
        )
      end

      it "reports a `Class` whose identity inference lost against a parameter that is not a class object" do
        source = "def t(n)\n  c = Object.const_get(n)\n  Sink.new.take_int(c) if c.is_a?(Class)\nend\n"

        expect(fired(source)).to eq([msg(3, "value", "Integer", "Class")])
      end

      it "is silent for a global the file writes a nil to when the parameter admits nil" do
        expect(fired("$VERBOSE = nil\n#{sink}s.take_nilable($VERBOSE)\n")).to eq([])
      end

      it "is silent for a nil against overloads whose `rigor:v1:param` override is `NilClass`" do
        expect(fired("#{sink}s.pk_nc(nil)\n")).to eq([])
      end

      it "judges a read of a builtin global by what the file wrote to it, in the message too" do
        source = %($PROGRAM_NAME = "x"\nclass Q\n  def f\n    Sink.new.take_int($PROGRAM_NAME)\n  end\nend\n)

        expect(fired(source)).to eq([msg(4, "value", "Integer", '"x"')])
      end

      it "is silent for a builtin global the file wrote a value the parameter accepts" do
        source = %($PROGRAM_NAME = "x"\nclass Q\n  def f\n    Sink.new.take_string($PROGRAM_NAME)\n  end\nend\n)

        expect(fired(source)).to eq([])
      end

      it "withholds the members of a joined global the file never writes" do
        source = %($PROGRAM_NAME = "r"\ndef f\n  Sink.new.take_mode(rand > 0.5 ? $PROGRAM_NAME : "w")\nend\n)

        expect(fired(source)).to eq([])
      end

      it "is silent for a nil read from a constructor-seeded ivar that no method writes" do
        holder = "class Holder\n  def initialize\n    @c = nil\n  end\n\n  def f\n    BODY\n  end\nend\n"

        expect([fired(holder.sub("BODY", "Sink.new.take_int(@c)")), fired(holder.sub("BODY", "Sink.new.pick(@c)")),
                fired(holder.sub("BODY", "c = @c\n    Sink.new.pick(c)"))]).to eq([[], [], []])
      end

      it "judges a builtin global by the file's writes to it: a written value reports, a bare seed does not" do
        expect([fired("#{sink}s.take_int($VERBOSE)\n"),
                fired("$VERBOSE = true\n#{sink}s.take_int($VERBOSE)\n"),
                fired("$VERBOSE = true\nv = $VERBOSE\n#{sink}s.take_int(v)\n"),
                fired("$VERBOSE = nil\n#{sink}s.pick($VERBOSE)\n"),
                fired("$VERBOSE = true\n#{sink}s.pick($VERBOSE)\n")]).to eq(
                  [[], [msg(3, "value", "Integer", "true")], [msg(4, "value", "Integer", "true")],
                   [msg(3, nil, "String | Integer", "nil", method: "pick")],
                   [msg(3, nil, "String | Integer", "true", method: "pick")]]
                )
      end

      it "is silent for a receiver whose class the environment does not know" do
        expect(fired(%(Nowhere.new.take_int("a")\n))).to eq([])
      end

      it "is silent under a refinement of the receiver's class that redefines the method" do
        source = "module R\n  refine Sink do\n    def take_int(a) = a\n  end\nend\nusing R\nSink.new.take_int(\"a\")\n"

        expect(fired(source)).to eq([])
      end

      it "reports under a refinement of the class that does not touch the method" do
        source = "module R\n  refine Sink do\n    def other = 1\n  end\nend\nusing R\nSink.new.take_int(\"a\")\n"

        expect(fired(source).map(&:first)).to eq([7])
      end

      it "is silent for a nil argument beside a keyword-bearing signature, and still reports a wrong class" do
        source = "def t(c)\n  s = Sink.new\n  v = c ? 1 : nil\n  s.take_kw(v)\nend\n"

        expect([fired("#{sink}s.take_kw(nil)\n"), fired(source), fired(%(#{sink}s.take_kw("a")\n)).size]).to eq(
          [[], [], 1]
        )
      end

      it "is silent for a nil read from a class's constructor-seeded ivar, and reports one the method wrote itself" do
        holder = "class Holder\n  def initialize\n    @count = nil\n  end\n\n  def bump\n    @count = 1\n  end\n\n  " \
                 "def flush\n    BODY\n  end\nend\n"

        expect([fired(holder.sub("BODY", "Sink.new.take_int(@count)")),
                fired(holder.sub("BODY", "@count = nil\n    Sink.new.take_int(@count)")).map(&:first)]).to eq(
                  [[], [12]]
                )
      end

      it "judges a class-guarded local by its class, not by the literals the parameter names" do
        guarded = "def t(x)\n  Sink.new.%s(x) if x.is_a?(String)\nend\n"

        expect([fired(guarded % "take_mode"), fired(guarded % "take_num").size]).to eq([[], 1])
      end

      # Issue #4239 — `spec/rigor/analysis/check_rules/class_object_flow_spec.rb` holds the rule; this pins its mark
      # on this channel: a direct flow, the same value once the flow has read it, and a refusal that is total.
      it "reports a class-object union refused in part on a direct flow alone, and a total refusal anywhere" do
        program = "def t(flag)\n  c = flag ? %s : Integer\n  Sink.new.take_cls(c)%s\nend\n"
        read = ' if c.name == "String"'

        expect([fired(format(program, "String", "")), fired(format(program, "String", read)),
                fired(format(program, "Symbol", read))]).to eq(
                  [[msg(3, "value", "singleton(String)", "singleton(Integer) | singleton(String)", method: "take_cls")],
                   [],
                   [msg(3, "value", "singleton(String)", "singleton(Integer) | singleton(Symbol)", method: "take_cls")]]
                )
      end

      it "with no file to ask, takes only an argument that is not a variable read as a direct flow" do
        local = "def t(flag)\n  c = flag ? String : Integer\n  Sink.new.take_cls(c)\nend\n"
        inline = "def t(flag)\n  Sink.new.take_cls(flag ? String : Integer)\nend\n"

        expect([fired(local, lexical: false), fired(inline, lexical: false)]).to eq(
          [[], [msg(2, "value", "singleton(String)", "singleton(Integer) | singleton(String)", method: "take_cls")]]
        )
      end
    end

    describe "the multi-overload channels" do
      it "reports a nil no overload admits, and a single class no overload admits" do
        expect([fired("#{sink}s.pick(nil)\n"), fired("#{sink}s.pick(:a)\n"), fired("#{sink}s.pick(1.5)\n")]).to eq(
          [[msg(2, nil, "String | Integer", "nil", method: "pick")],
           [msg(2, nil, "String | Integer", ":a", method: "pick")],
           [msg(2, nil, "String | Integer", "1.5", method: "pick")]]
        )
      end

      it "is silent when one overload accepts the argument" do
        expect([fired(%(#{sink}s.pick("a")\n)), fired("#{sink}s.pick(1)\n")]).to eq([[], []])
      end

      it "reports a class object every singleton overload refuses, and not one an overload names" do
        expect([fired("#{sink}s.pick_cls(Integer)\n"), fired("#{sink}s.pick_cls(Symbol)\n"),
                fired(%(#{sink}s.pick_cls("x")\n))])
          .to eq([[msg(2, nil, "singleton(String) | singleton(Symbol)", "singleton(Integer)", method: "pick_cls")], [],
                  []])
      end

      # Issue #4239 — the mark on this channel: `Object` is above `String`, so its refusal is partial.
      it "reports a class object refused in part on a direct flow alone, and a total refusal anywhere" do
        program = "#{sink}c = %s\ns.pick_cls(c)%s\n"
        read = ' if c.name == "String"'
        expected = "singleton(String) | singleton(Symbol)"

        expect([fired(format(program, "Object", "")), fired(format(program, "Object", read)),
                fired(format(program, "Integer", read))]).to eq(
                  [[msg(3, nil, expected, "singleton(Object)", method: "pick_cls")], [],
                   [msg(3, nil, expected, "singleton(Integer)", method: "pick_cls")]]
                )
      end

      # Issue #2851 — `flag` and `x` are untyped parameters. The generated programs of the pull request ran each
      # silent source below under Ruby: the call succeeds where the source gives the name another class.
      describe "a union of class objects (issue #2851)" do
        let(:union_sig) do
          <<~RBS
            type int_class = singleton(Integer)
            module Lib
              class Base
                class String < IO
                end
              end
              class Child < Base
              end
            end
            class Known
            end
            class Sinks
              def q: (singleton(IO) v) -> void | (singleton(Integer) v) -> void
              def fp: (singleton(FloatDomainError) v) -> void | (singleton(Integer) v) -> void
              def rnd: (singleton(Random) v) -> void | (singleton(Integer) v) -> void
              def eno: (singleton(Errno::ENOTSUP) v) -> void | (singleton(Integer) v) -> void
              def log: (singleton(Logger) v) -> void | (singleton(Integer) v) -> void
              def own: (singleton(Known) v) -> void | (singleton(Integer) v) -> void
              def mods: (singleton(Math) v) -> void | (singleton(Integer) v) -> void
              def al: (int_class v) -> void | (singleton(IO) v) -> void
              def mix: (singleton(IO) v) -> void | (Integer v) -> void
              %a{rigor:v1:param: v is NilClass}
              def ov: (singleton(IO) v) -> void | (singleton(Integer) v) -> void
              def two: () -> (singleton(String) | singleton(Symbol))
            end
          RBS
        end

        def union(expression, before: "", method: "q")
          fired("#{before}def t(flag, x) = Sinks.new.#{method}(#{expression})\n", union_sig).map(&:last)
        end

        def refused(got, method: "q", expected: "singleton(IO) | singleton(Integer)")
          ["argument type mismatch at `#{method}' on Sinks: expected #{expected}, got #{got}"]
        end

        it "reports classes Ruby defines at boot that every overload refuses, written in the argument" do
          rows = ["flag ? String : Symbol", "(flag ? ::String : Symbol)", "if flag then String else Symbol end",
                  "case x when 1 then String else Symbol end", "flag ? String : (x ? Symbol : String)"]
          expect(rows.map { |row| union(row) }).to eq([refused("singleton(String) | singleton(Symbol)")] * rows.size)
          expect(union("flag ? Errno::ENOENT : (x ? Symbol : Hash)"))
            .to eq(refused("singleton(Errno::ENOENT) | singleton(Hash) | singleton(Symbol)"))
        end

        it "is silent for a union with one member some overload names" do
          # flip this when #2851's remaining half is fixed: one arm of each call raises.
          rows = ["flag ? Integer : String", "flag ? String : (x ? Symbol : Integer)"]
          expect(rows.map { |row| union(row) }).to eq([[]] * rows.size)
        end

        it "is silent for a union holding anything but class objects" do
          rows = ["flag ? String : nil", "flag ? String : 1", "flag ? String : x"]
          expect(rows.map { |row| union(row) }).to eq([[]] * rows.size)
        end

        # A subclass may override the method, a guard may have tested the local, and code may rebind the constant.
        it "is silent for a union the argument does not write itself" do
          guarded = "def t(flag)\n  c = flag ? String : Symbol\n  Sinks.new.q(c) if c == IO\nend\n"

          expect([fired(guarded, union_sig), union("Sinks.new.two"),
                  union("flag ? String : (x ? Symbol : Sinks.new.two)"),
                  union("flag ? K : Symbol", before: "K = String\n")]).to eq([[]] * 4)
        end

        it "is silent for a class that may be related to an overload's" do
          expect([union("flag ? StandardError : String", method: "fp"),
                  union("flag ? Random::Base : String", method: "rnd"),
                  union("flag ? Errno::EOPNOTSUPP : String", method: "eno")]).to eq([[], [], []])
        end

        it "is silent for a standard library, gem or project class or a module, on either side" do
          expect([union("flag ? Logger : String"), union("flag ? Lib::Child : String"), union("flag ? Known : String"),
                  union("flag ? Math : String"), union("flag ? String : Symbol", method: "log"),
                  union("flag ? String : Symbol", method: "own"),
                  union("flag ? String : Symbol", method: "mods")]).to eq([[]] * 7)
        end

        it "is silent against a parameter that is no plain `singleton(...)`" do
          expect(%w[al mix ov].map { |method| union("flag ? String : Symbol", method: method) }).to eq([[]] * 3)
        end

        # The first row is a union's member, the last two a parameter's class and a namespace of a member.
        {
          "a class" => "module App; class String < IO; end; end",
          "a class in `Object`" => "class Object; class String; def shout = upcase; end; end",
          "a class under a path no table names" => "x = Lib\nclass x::String < IO; end",
          "a class in a singleton class body" => "class C; class << self; class String < IO; end; end; end",
          "a write in a body under such a path" => "module App; x = Lib; module x::In; String = IO; end; end",
          "a module" => "module App; module String; end; end",
          "a write" => "module App; String = IO; end",
          "a path write" => "Object::String = IO",
          "a memo write" => "module App; String ||= Class.new(IO); end",
          "a multiple assignment" => "module App; String, Z = IO, 1; end",
          "a conditional definition" => "module App; class String < IO; end if ENV['X']; end",
          "a `const_set`" => "Object.const_set(:String, IO)",
          "a `const_set` through `send`" => "Object.send(:const_set, 'String', IO)",
          "a `const_set` of a computed name" => "Object.const_set(ENV['X'], IO)",
          "a `const_set` through a Method object" => "m = Object.method(:const_set)\nm.call(:String, IO)",
          "a `const_set` under another name" => "class Module; alias bind const_set; end\nObject.bind(:String, IO)",
          "a `remove_const` of a computed name" => "class Object; remove_const(ENV['X']); end\ninclude Gone",
          "an `autoload`" => "module App; autoload :String, 'app/string'; end",
          "a `remove_const`" => "Object.send(:remove_const, :String)\ninclude Gone"
        }.each do |form, source|
          it "is silent where the project binds a member's name by #{form}" do
            expect(union("flag ? String : Symbol", before: "#{source}\n")).to eq([])
          end
        end

        it "is silent where the project binds a parameter's class, or a namespace of a member" do
          expect([union("flag ? String : Symbol", before: "module App; IO = String; end\n"),
                  union("flag ? Errno::ENOENT : Symbol", before: "module App; Errno = Lib; end\n")]).to eq([[], []])
        end

        it "still reports beside a binding of another name" do
          expect(union("flag ? String : Symbol", before: "Text = String\nmodule App; class Strings; end; end\n").size)
            .to eq(1)
        end

        it "reads a file whose class header does not parse" do
          expect(union("flag ? ::String : ::Symbol", before: "class <%= name %> < Base\nend\n").size).to eq(1)
        end

        # A constant in such a body may be an ancestor's: a gem's superclass, or a module mixed in from anywhere.
        it "is silent for a bare constant in a class, module or singleton class body, and reports a rooted one" do
          bodies = ["class C\n  %s\nend", "module M\n  %s\nend", "o = Object.new\nclass << o\n  %s\nend",
                    "class C < Lib::Base\n  %s\nend"]
          calls = ["Symbol", "::Symbol"].map do |other|
            "def t(flag) = Sinks.new.q(flag ? ::String : #{other})"
          end

          expect(calls.map { |call| bodies.map { |body| fired("#{format(body, call)}\n", union_sig).size } })
            .to eq([[0] * 4, [1] * 4])
        end

        it "is silent for a bare constant with no file to ask where it is written" do
          source = "def t(flag) = Sinks.new.q(flag ? %s : ::Symbol)\n"

          expect(%w[String ::String].map { |name| fired(format(source, name), union_sig, lexical: false).size })
            .to eq([0, 1])
        end
      end

      it "decides an interface-alias parameter on what the argument's class implements" do
        expect([fired("a = [1]\na.fetch(nil)\n"), fired("a = [1]\na.fetch(:a)\n"),
                fired("a = [1]\na.fetch(1.5)\n")]).to eq(
                  [[[2, "argument type mismatch at `fetch' on Array: expected int | _ToInt, got nil"]],
                   [[2, "argument type mismatch at `fetch' on Array: expected int | _ToInt, got :a"]], []]
                )
      end

      it "is silent for a union argument, which the non-nil channel defers" do
        expect(fired("def t(c)\n  a = [1]\n  a.fetch(c ? :a : \"s\")\nend\n")).to eq([])
      end

      it "judges every overload's parameter by the `rigor:v1:param` override, whatever its RBS class says" do
        expect([fired(%(#{sink}s.pick_ov("")\n)), fired(%(#{sink}s.pick_ov("abc")\n))]).to eq(
          [[msg(2, nil, "String | Integer", '""', method: "pick_ov")], []]
        )
      end

      it "is silent for a method whose overloads disagree on the arity at the argument's position" do
        expect([fired("#{sink}s.mix(1, 2)\n"), fired(%(#{sink}s.mix("a")\n))]).to eq(
          [[], [msg(2, nil, "Integer", '"a"', method: "mix")]]
        )
      end

      it "is silent when an overload takes a rest positional or names an undeclared class" do
        expect([fired("#{sink}s.pick_rest(:a)\n"), fired("#{sink}s.pick_missing(:a)\n"),
                fired("#{sink}s.pick_missing(nil)\n")]).to eq([[], [], []])
      end

      it "is silent for a nil an overload admits, and reports a class the optional parameter's type refuses" do
        expect([fired("#{sink}s.pick_nilable(nil)\n"), fired("#{sink}s.pick_nilable(:a)\n")]).to eq(
          [[], [msg(2, nil, "String? | Integer", ":a", method: "pick_nilable")]]
        )
      end

      # Issue #4209 — `T?` is `T | nil`, so a non-`nil` argument is judged against `T`.
      describe "an optional parameter (issue #4209)" do
        let(:optional_sig) do
          <<~RBS
            class Two
              def opt: (Integer?) -> void | (Integer) -> void
              def nested: (Integer? | Float) -> void | (Integer) -> void
              def ov: (Integer?) -> void | (String?) -> void
              def ali: (int?) -> void | (Integer) -> void
              def ali_plain: (int) -> void | (Integer) -> void
              def str: (string?) -> void | (Integer) -> void
              def un_opt: (_ToS?) -> void | (Integer) -> void
              def nl: (nil) -> void | (Integer) -> void
              def nl_opt: (?nil) -> void | (?Integer) -> void
              def bounded: [X < Numeric] (X?) -> void | (Integer) -> void
            end
          RBS
        end

        def two(call)
          fired("def t(flag, x)\n  s = Two.new\n  #{call}\nend\n", optional_sig)
        end

        def two_msg(method, expected, got)
          [msg(3, nil, expected, got, method: method, on: "Two")]
        end

        it "reports a class every overload's optional or union parameter refuses" do
          expect([two(%(s.opt("x"))), two(%(s.nested("x"))), two("s.ov(:s)"), two(%(s.bounded("x")))]).to eq(
            [two_msg("opt", "Integer? | Integer", '"x"'),
             two_msg("nested", "Integer? | ::Float | Integer", '"x"'),
             two_msg("ov", "Integer? | String?", ":s"),
             two_msg("bounded", "Numeric? | Integer", '"x"')]
          )
        end

        it "judges an optional alias as it judges the alias" do
          expect([two(%(s.ali("x"))), two(%(s.ali_plain("x"))), two("s.str(1.5)")]).to eq(
            [two_msg("ali", "int? | Integer", '"x"'),
             two_msg("ali_plain", "int | Integer", '"x"'),
             two_msg("str", "string? | Integer", "1.5")]
          )
          expect([two("s.ali(1.5)"), two("s.ali_plain(1.5)")]).to eq([[], []])
        end

        it "is silent for an argument the optional parameter's type accepts" do
          expect([two("s.opt(1)"), two(%(s.un_opt("x"))), two(%(s.str("x")))]).to eq([[], [], []])
        end

        it "is silent for a nil, a maybe-nil and an untyped argument" do
          expect([two("s.opt(nil)"), two(%(s.opt(flag ? "x" : nil))), two("s.opt(x)")]).to eq([[], [], []])
        end

        # The boundary: only a method the project declares is judged by its optional parameter's type. Each silent call
        # runs in CRuby: `Addrinfo.foreach` takes a Symbol family.
        # The vendored twin, `Prime.each`, is in non_nil_argument_mismatch_spec.rb: this harness does not load `prime`.
        it "is silent for a stdlib signature that CRuby is wider than" do
          calls = "require \"socket\"\nAddrinfo.foreach(\"127.0.0.1\", 80, :INET) { |a| a }\n"

          expect(fired(calls)).to eq([])
        end

        it "reports the same optional parameter where the project declares it" do
          sig = <<~RBS
            class Addresses
              def self.foreach: (String? nodename, String | Integer service, ?Integer? family) -> void
                              | (String nodename, String service, Integer family) -> void
            end
          RBS

          expect(fired(%(Addresses.foreach("127.0.0.1", 80, :INET)\n), sig))
            .to eq([msg(1, nil, "Integer? | Integer", ":INET", method: "foreach", on: "Addresses")])
        end

        it "is silent where the project adds an overload to a library method" do
          sig = "class Addrinfo\n  def self.foreach: (Float, Float, Float) -> void\n                  | ...\nend\n"

          expect(fired("require \"socket\"\nAddrinfo.foreach(\"127.0.0.1\", 80, :INET) { |a| a }\n", sig)).to eq([])
        end

        it "still admits any argument for a bare `nil` parameter" do
          expect([two(%(s.nl("x"))), two(%(s.nl_opt("x")))]).to eq([[], []])
          expect(fired("[3, 1, 2].max_by(2.0) { |x| x }\n")).to eq([])
        end
      end

      it "is silent for a union argument of two classes and for an argument typed `Dynamic`" do
        union = "def t(c)\n  Sink.new.pick(c ? :a : 1.5)\nend\n"

        expect([fired(union), fired("def t(x)\n  Sink.new.pick(x)\nend\n")]).to eq([[], []])
      end

      it "is silent for a class object when any overload takes something else, or the class is not RBS-known" do
        expect([fired("#{sink}s.pick_cls_mix(Integer)\n"), fired("class Foo; end\nSink.new.pick_cls_mix(Foo)\n")])
          .to eq([[], []])
      end

      it "reports a nil on a coerce-dispatched operator, and no other argument" do
        expect([fired("x = 5\nx * nil\n").size, fired(%(x = 5\nx * "y"\n)), fired(%(x = 5\nx + :a\n))]).to eq(
          [1, [], []]
        )
      end
    end

    # Issue #3597 — an argument whose class lacks a method an interface parameter requires. The rule reports it only
    # where `call.undefined-method` reports that method called on the argument at the same point
    # ({UndefinedMethod.reports_call?}); the examples under "agrees with" hold the two rules to each other. Each
    # comment gives what CRuby 4.0 does with the line.
    describe "an interface parameter (issue #3597)" do
      def pond_rbs
        <<~RBS
          interface _Quacker
            def quack: () -> String
          end
          interface _Closable
            def close: () -> void
          end
          interface _Describable
            def to_s: () -> String
            def inspect: () -> String
            def hash: () -> Integer
          end
          interface _Walkable[T]
            def each: () { (T) -> void } -> void
          end
          interface _LoudQuacker
            include _Quacker
            def shout: () -> String
          end
          type quacker = _Quacker
          class Pond
            def talk: (_Quacker q) -> String
            def talk_or_shut: (_Quacker q) -> String
                            | (_Closable c) -> String
            def talk_or_name: (_Quacker q) -> String
                            | (Symbol s) -> String
            def shut: (_Closable x) -> void
            def describe: (_Describable d) -> String
            def walk: (_Walkable[Integer] e) -> void
            def loud: (_LoudQuacker q) -> String
            def aliased: (quacker q) -> String
            def either: (_Quacker | Missing::Thing q) -> String
            def talk_or_close: (_Quacker | _Closable q) -> String
            def talk_opt: (_Quacker? q) -> String
            def talk_nilable: (_Quacker | nil q) -> String
            def stringish: (_ToStr s) -> String
            def talk_or_str: (_Quacker | _ToStr q) -> String
            def pair: (Integer n, _Quacker q) -> String
            %a{rigor:v1:param: q is String}
            def overridden: (_Quacker q) -> String
            def +: (_Quacker q) -> String
          end
          class Shutter
            def shut: (_Closable x) -> void
          end
          class Duck
          end
          class Dog
            def bark: () -> String
          end
          class Goose
            def quack: () -> String
            def shout: () -> String
          end
          class Ghost
          end
          class GhostChild < Ghost
          end
          class Responder
          end
          class Definer
          end
          class AttrC
          end
          class AliasC
            def bark: () -> String
          end
          module QuackMixin
          end
          class IncC
          end
          class PrepC
          end
          module HookMixin
          end
          class HookC
          end
          class MacroC
          end
          class Outsider
          end
          class Stranger
          end
          class Loud
          end
        RBS
      end

      # The classes above as the project's source writes them. `Goose` has no source: its methods are RBS's alone.
      let(:classes) do
        <<~RUBY
          class Duck
            def quack = "Quack!"
          end
          class Dog
            def bark = "Woof!"
          end
          class Ghost
            def method_missing(name, *args) = name == :quack ? "Boo" : super
            def respond_to_missing?(name, include_private = false) = name == :quack || super
          end
          class GhostChild < Ghost
          end
          class Responder
            def respond_to_missing?(name, include_private = false) = name == :quack || super
          end
          class Definer
            define_method(:quack) { "defined" }
          end
          class AttrC
            attr_reader :quack
          end
          class AliasC
            def bark = "Woof!"
            alias quack bark
          end
          module QuackMixin
            def quack = "mixin"
          end
          class IncC
            include QuackMixin
          end
          class PrepC
            prepend QuackMixin
          end
          module HookMixin
            def self.included(base)
              base.define_method(:quack) { "hook" }
            end
          end
          class HookC
            include HookMixin
          end
          class MacroC
            def self.quacks! = define_method(:quack) { "macro" }
            quacks!
          end
          class Outsider < Some::Gem::Base
          end
          class Stranger
            include Some::Gem::Quacking
          end
          class Loud
            def quack(volume, pitch) = "\#{volume}\#{pitch}"
          end
          pond = Pond.new
        RUBY
      end

      # The lines `source` writes after {#classes}, numbered from 1.
      def lines_of(rows)
        offset = classes.lines.size
        rows.map { |line, _message| line - offset }
      end

      def reported(body) = lines_of(fired(classes + body, pond_rbs))

      def undefined_reported(body)
        program = Prism.parse(classes + body).value
        scope_index = indexed(program, pond_rbs)
        sites = Rigor::Analysis::CheckRules::LexicalMethodSites.new(program)
        rows = calls_in(program).filter_map do |call|
          facts = Rigor::Analysis::CheckRules::CallFacts.new(call, scope_index)
          [call.location.start_line, nil] if Rigor::Analysis::CheckRules::UndefinedMethod.diagnostic(
            "mem.rb", call, facts, sites
          )
        end
        lines_of(rows)
      end

      def messages(body) = fired(classes + body, pond_rbs).map(&:last)

      describe "a method with one overload" do
        it "reports a class that lacks the interface's method, and not one that defines it" do
          # `pond.talk(Dog.new)`: NoMethodError (undefined method 'quack' for an instance of Dog). `Duck.new`: ok.
          expect(messages("pond.talk(Duck.new)\npond.talk(Dog.new)\n")).to eq(
            ["argument type mismatch at parameter `q' of `talk' on Pond: expected _Quacker, got Dog"]
          )
        end

        it "reports a core class's literal, as the issue's `Shutter.new.shut(1)`" do
          # NoMethodError (undefined method 'close' for an instance of Integer). `File.open(File::NULL)`: ok.
          expect(messages("Shutter.new.shut(File.open(File::NULL))\nShutter.new.shut(1)\n")).to eq(
            ["argument type mismatch at parameter `x' of `shut' on Shutter: expected _Closable, got 1"]
          )
        end

        it "reports each core class that lacks the method" do
          # Each: NoMethodError (undefined method 'quack').
          expect(reported(%(pond.talk("s")\npond.talk(:sym)\npond.talk([1])\npond.talk(1.5)\n))).to eq([1, 2, 3, 4])
        end

        it "reports a nil once, through the nil channel" do
          # NoMethodError (undefined method 'quack' for nil).
          expect(messages("pond.talk(nil)\n")).to eq(
            ["argument type mismatch at parameter `q' of `talk' on Pond: expected _Quacker, got nil"]
          )
        end

        it "leaves a nil the nil channel excuses (ADR-58) excused" do
          holder = "class Holder\n  def initialize = @q = nil\n  def go = Pond.new.talk(@q)\nend\n"

          expect(reported(holder)).to eq([])
        end

        it "leaves a `rigor:v1:param` override to decide alone" do
          # The override replaces the interface: a String is accepted, an Integer is refused as a String.
          expect(messages(%(pond.overridden("s")\npond.overridden(1)\n))).to eq(
            ["argument type mismatch at parameter `q' of `overridden' on Pond: expected String, got 1"]
          )
        end

        it "reports a class every member of a union of interfaces refuses" do
          # `Dog.new`: NoMethodError for `quack` and for `close`. `Duck.new` answers `quack`.
          expect(reported("pond.talk_or_close(Duck.new)\npond.talk_or_close(Dog.new)\n")).to eq([2])
        end

        it "checks an optional interface and a union with nil against a non-nil argument, and admits nil" do
          # `Dog.new`: NoMethodError. `Duck.new` answers; a method written to take nil takes it.
          body = "pond.talk_opt(Dog.new)\npond.talk_opt(Duck.new)\npond.talk_opt(nil)\n" \
                 "pond.talk_nilable(Dog.new)\npond.talk_nilable(Duck.new)\npond.talk_nilable(nil)\n"

          expect(messages(body)).to eq(
            ["argument type mismatch at parameter `q' of `talk_opt' on Pond: expected _Quacker?, got Dog",
             "argument type mismatch at parameter `q' of `talk_nilable' on Pond: expected _Quacker | nil, got Dog"]
          )
        end

        it "is silent for an interface the project does not declare, alone or beside one it declares" do
          # `1.to_str` raises NoMethodError, but the bundled signatures omit methods their classes have
          # (`URI::Generic#to_str`), so a core interface is left to the translated acceptance (issue #3591).
          expect(reported("pond.stringish(1)\npond.talk_or_str(1)\npond.talk(1)\n")).to eq([3])
        end

        it "types each argument from its own scope" do
          # `d` is bound by the first argument: NoMethodError for `quack` on the `Dog` it holds.
          expect(reported("pond.pair((d = Dog.new; 1), d)\npond.pair((k = Duck.new; 1), k)\n")).to eq([1])
        end

        it "is silent where a union member names a class nothing declares" do
          expect(reported("pond.either(1)\n")).to eq([])
        end

        it "is silent on a coerce-dispatched operator (ADR-64 WD1)" do
          # NoMethodError at runtime; the operator set is excluded whatever the parameter.
          expect(reported("pond + Dog.new\npond + 1\n")).to eq([])
        end
      end

      describe "agrees with `call.undefined-method`" do
        # One class per way a method may come to exist. `pond.talk(C.new)` is reported exactly where `C.new.quack`
        # is, so a shape that rule declines is declined here, and one it reports is reported here. CRuby answers
        # `quack` for every class but `Dog` and `Responder` (`Outsider` and `Stranger` name constants this snippet
        # does not define). `HookC` and `MacroC` are in the list for the agreement alone: no example names their
        # verdict.
        let(:shapes) do
          %w[Duck Dog Goose Ghost GhostChild Responder Definer AttrC AliasC IncC PrepC HookC MacroC Outsider Stranger]
        end

        it "reports an argument exactly where the method called on it is reported" do
          as_argument = reported(shapes.map { |name| "pond.talk(#{name}.new)\n" }.join)
          as_receiver = undefined_reported(shapes.map { |name| "#{name}.new.quack\n" }.join)

          expect(as_argument).to eq(as_receiver)
          expect(as_argument).to include(shapes.index("Dog") + 1)
        end

        it "is silent for a method only RBS declares, `method_missing`, and each way source adds the method" do
          silent = %w[Goose Ghost GhostChild Definer AttrC AliasC IncC PrepC Outsider Stranger]

          expect(reported(silent.map { |name| "pond.talk(#{name}.new)\n" }.join)).to eq([])
        end

        it "reports a class with `respond_to_missing?` and no `method_missing`" do
          # NoMethodError: `respond_to_missing?` answers `respond_to?`, not the call.
          expect([reported("pond.talk(Responder.new)\n"), undefined_reported("Responder.new.quack\n")])
            .to eq([[1], [1]])
        end

        it "is silent for a class no RBS declares, with one overload and with two" do
          # NoMethodError at runtime. `call.undefined-method` does not report `Stray.new.quack` either: no RBS
          # declares `Stray`, so neither rule reads its method set.
          stray = "class Stray\n  def bark = 1\nend\n"
          body = "#{stray}pond.talk(Stray.new)\npond.talk_or_shut(Stray.new)\n"

          expect([reported(body), undefined_reported("#{stray}Stray.new.quack\n")]).to eq([[], []])
        end

        it "is silent for a singleton method or an `extend` on the argument's local" do
          # `d.quack` and `e.quack` answer; a fresh `Dog.new` raises NoMethodError.
          body = "d = Dog.new\ndef d.quack = 1\npond.talk(d)\ne = Dog.new\ne.extend(QuackMixin)\npond.talk(e)\n" \
                 "pond.talk(Dog.new)\n"

          expect(reported(body)).to eq([7])
        end

        # Issue #3847 — `extend` answers its receiver with the module's methods on its singleton, and `tap` answers
        # its receiver after the block ran. Each line below answers `quack` under CRuby but the last.
        context "with an object an expression extends (issue #3847)" do
          let(:extended) do
            "def made = Dog.new.extend(QuackMixin)\n" \
              "d = Dog.new.extend(QuackMixin)\n" \
              "e = Dog.new.send(:extend, QuackMixin)\n"
          end

          it "is silent for the result of `extend`, `send(:extend)` and a `tap` block that extends" do
            body = "#{extended}pond.talk(Dog.new.extend(QuackMixin))\npond.talk(d)\npond.talk(e)\n" \
                   "pond.talk(Dog.new.tap { |x| x.extend(QuackMixin) })\npond.talk(made)\npond.talk(Dog.new)\n"

            expect(reported(body)).to eq([9])
          end

          it "keeps call.undefined-method silent on the same receivers" do
            body = "#{extended}Dog.new.extend(QuackMixin).quack\nd.quack\ne.quack\n" \
                   "Dog.new.tap { |x| x.extend(QuackMixin) }.quack\nmade.quack\nDog.new.tap { |x| x.bark }.quack\n" \
                   "Dog.new.quack\n"

            expect(undefined_reported(body)).to eq([9, 10])
          end
        end
      end

      describe "a method with two overloads" do
        it "reports a class every overload's interface refuses" do
          # NoMethodError: `Dog` has neither `quack` nor `close`.
          expect(messages("pond.talk_or_shut(Dog.new)\npond.talk_or_shut(Duck.new)\n")).to eq(
            ["argument type mismatch at `talk_or_shut' on Pond: expected _Quacker | _Closable, got Dog"]
          )
        end

        it "is silent for a singleton method on the argument's local" do
          # `d.quack` answers, so the `_Quacker` overload takes `d`; a fresh `Dog.new` raises NoMethodError.
          body = "d = Dog.new\ndef d.quack = 1\npond.talk_or_shut(d)\npond.talk_or_shut(Dog.new)\n"

          expect(reported(body)).to eq([4])
        end

        it "reports a core class, and is silent for a project class beside a class overload" do
          # Both raise NoMethodError. `Symbol` against `Dog` is a `maybe`: acceptance reads the analyzer's own
          # class hierarchy, which does not hold a project class.
          expect(reported("pond.talk_or_name(1)\npond.talk_or_name(Dog.new)\n")).to eq([1])
        end
      end

      describe "what the interface requires" do
        it "checks that the method exists, not its arity" do
          # ArgumentError at runtime, which is `quack`'s own contract, not the argument's.
          expect(reported("pond.talk(Loud.new)\n")).to eq([])
        end

        it "is silent for methods every object has" do
          expect(reported("pond.describe(Dog.new)\npond.describe(1)\npond.describe(nil)\n")).to eq([])
        end

        it "reads a generic interface's methods" do
          # `[1, 2].each` answers; `1.each` raises NoMethodError.
          expect(reported("pond.walk([1, 2])\npond.walk(1)\n")).to eq([2])
        end

        it "reads the methods of an interface the interface includes" do
          # `Duck` has `quack` and no `shout`: NoMethodError. `Goose` has both.
          expect(reported("pond.loud(Goose.new)\npond.loud(Duck.new)\npond.loud(Dog.new)\n")).to eq([2, 3])
        end

        it "is silent for a parameter written as an alias of an interface (issue #3591)" do
          expect(reported("pond.aliased(Dog.new)\n")).to eq([])
        end
      end

      describe "the arguments it declines (ADR-64 WD3)" do
        it "is silent for a union, a `Dynamic` value and a class object" do
          # `pond.talk(Dog)` raises NoMethodError (undefined method 'quack' for class Dog); the class object's
          # method set is not asked.
          body = "def t(c, x)\n  Pond.new.talk(c ? Dog.new : 1)\n  Pond.new.talk(x)\nend\npond.talk(Dog)\n"

          expect(reported(body)).to eq([])
        end
      end

      it "is silent for a library class passed to a core method's interface parameter", type: :runner do
        # Each call works: `URI::Generic#to_str` exists in CRuby and is missing from the bundled RBS. The last line
        # is the control, a project interface.
        source = <<~RUBY
          require "uri"
          require "pathname"
          u = URI("http://example.com/a")
          URI.parse(u)
          URI.split(u)
          Pathname("a").basename(u)
          Pathname("a").basename(URI("http://example.com/b"))
          Pond.new.talk(u)
        RUBY
        result = analyze(files: { "a.rb" => source }, sig: { "pond.rbs" => pond_rbs })

        expect(result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map(&:line)).to eq([8])
      end

      describe "a method a plugin answers" do
        # As `spec/integration/composite_receiver_plugin_typed_suppression_spec.rb`: the plugin answers
        # `Ledger#settle`, which no RBS and no source declares. `Ledger.new.settle` is exempt from
        # `call.undefined-method` by the call node's plugin-typed record. An interface method has no call node, and
        # the rule body here declines anything else, as the bundled plugins' bodies do. So the body is not asked:
        # the rule's gate admits `settle` on `Ledger`, and that is "cannot tell".
        let(:plugin_class) do
          klass = Class.new(Rigor::Plugin::Base) do
            manifest(id: "settlesink", version: "0.1.0")

            dynamic_return receivers: ["Ledger"], methods: [:settle] do |call_node, _scope|
              next nil unless call_node.is_a?(Prism::CallNode)

              Rigor::Type::Combinator.nominal_of("Receipt") if call_node.message_loc
            end
          end
          stub_const("FakeSettleSinkPlugin", klass)
          klass
        end

        # A gate that cannot be evaluated: its `methods:` callable raises once the rule is asked about a call.
        let(:raising_plugin_class) do
          klass = Class.new(Rigor::Plugin::Base) do
            manifest(id: "settlesink", version: "0.1.0")

            dynamic_return receivers: ["Ledger"], methods: -> { raise "no index" } do |_call_node, _scope|
              nil
            end
          end
          stub_const("FakeRaisingSinkPlugin", klass)
          klass
        end

        let(:bank_rbs) do
          <<~RBS
            interface _Settleable
              def settle: () -> untyped
            end
            interface _Auditable
              def audit: () -> untyped
            end
            class Ledger
              def balance: () -> Integer
            end
            class Invoice
              def balance: () -> Integer
            end
            class Bank
              def close: (_Settleable s) -> void
              def close2: (_Settleable s) -> void
                        | (_Auditable a) -> void
            end
          RBS
        end

        let(:bank_source) do
          "Bank.new.close(Ledger.new)\nBank.new.close2(Ledger.new)\nBank.new.close(Invoice.new)\n" \
            "Bank.new.close2(Invoice.new)\n"
        end

        def mismatch_lines(plugins:, klass: plugin_class)
          Rigor::Plugin.unregister!
          Dir.mktmpdir do |dir|
            FileUtils.mkdir_p(File.join(dir, "sig"))
            File.write(File.join(dir, "sig", "bank.rbs"), bank_rbs)
            File.write(File.join(dir, "demo.rb"), bank_source)
            configuration = Rigor::Configuration.new(
              Rigor::Configuration::DEFAULTS.merge(
                "paths" => [File.join(dir, "demo.rb")], "signature_paths" => [File.join(dir, "sig")],
                "plugins" => plugins
              )
            )
            requirer = lambda do |_name|
              Rigor::Plugin.register(klass)
              true
            end
            result = Dir.chdir(dir) do
              guarded_run(
                Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, plugin_requirer: requirer)
              )
            end
            result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map(&:line)
          end
        ensure
          Rigor::Plugin.unregister!
        end

        it "is silent for the class the plugin answers, with one overload and with two" do
          # `Invoice` is not the plugin's: lines 3 and 4 are the control.
          expect(mismatch_lines(plugins: ["settlesink"])).to eq([3, 4])
        end

        it "reports all four without the plugin" do
          expect(mismatch_lines(plugins: [])).to eq([1, 2, 3, 4])
        end

        it "is silent for every class where the plugin's gate raises" do
          # The receiver gate is not reached, so `Invoice` is undecided too.
          expect(mismatch_lines(plugins: ["settlesink"], klass: raising_plugin_class)).to eq([])
        end
      end

      it "is silent for a method another file of the project adds to the class", type: :runner do
        files = { "a.rb" => "class Dog\n  def bark = 1\nend\nPond.new.talk(Dog.new)\n",
                  "b.rb" => "class Dog\n  def quack = 2\nend\n" }
        rows = ->(result) { result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map(&:line) }

        expect([rows.call(analyze(files: files, sig: { "pond.rbs" => pond_rbs })),
                rows.call(analyze(files: files.slice("a.rb"), sig: { "pond.rbs" => pond_rbs }))]).to eq([[], [4]])
      end
    end
  end
end
