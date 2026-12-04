# frozen_string_literal: true

require "spec_helper"
require "prism"

require "rigor/inference/unknown_store_widening"
require "rigor/type"

# Unit-level coverage for {Rigor::Inference::UnknownStoreWidening}. The consumer — the per-element block
# fold's entry bindings — is exercised end-to-end by `spec/rigor/inference/block_return_scope_threading_spec.rb`;
# this file pins the widening each site shape produces.
RSpec.describe Rigor::Inference::UnknownStoreWidening do
  describe ".widen" do
    # Every mutation site in the block on the fixture's last statement, in source order.
    def sites_of(source)
      block = Prism.parse(source).value.statements.body.last.block
      Rigor::Source::NodeWalker.each(block.body).select do |node|
        node.is_a?(Prism::IndexOperatorWriteNode) ||
          (node.is_a?(Prism::CallNode) && Rigor::Inference::MutationWidening::SHAPE_MUTATORS.include?(node.name))
      end
    end

    let(:one_pinned_tuple) { Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of(1)) }

    let(:zero_pinned_hash) do
      Rigor::Type::Combinator.hash_shape_of({ a: Rigor::Type::Combinator.constant_of(0) })
    end

    it "erases the value pin an index compound write falsifies and adds the gradual arm" do
      widened = described_class.widen(zero_pinned_hash, sites_of("h = {}\n[1].each { |k| h[k] += 1 }\n"))
      expect(widened.describe).to eq("Hash[Dynamic[top] | Symbol, Dynamic[top] | Integer]")
    end

    it "treats a `[]=` call exactly like the index compound write" do
      widened = described_class.widen(zero_pinned_hash, sites_of("h = {}\n[1].each { |k| h[k] = 1 }\n"))
      expect(widened.describe).to eq("Hash[Dynamic[top] | Symbol, Dynamic[top] | Integer]")
    end

    it "keeps the pins an adder leaves in place and adds the gradual element" do
      widened = described_class.widen(one_pinned_tuple, sites_of("a = []\n[1].each { |e| a << e }\n"))
      expect(widened.describe).to eq("Array[1 | Dynamic[top]]")
    end

    # A remover that CLOSES the literal cannot keep its content as it is: the nominal it widens to cannot say a
    # slot may be missing. `{ a: 0 }` under a lone `h.delete(:a)` read `Hash[Symbol, 0]`, whose `h[:b]` answered
    # `0` where Ruby answers `nil`.
    it "gives a literal a remover closes the gradual arm" do
      widened = described_class.widen(one_pinned_tuple, sites_of("a = []\n[1].each { |e| a.pop }\n"))
      expect(widened.describe).to eq("Array[1 | Dynamic[top]]")
    end

    # The exception is for the site that closes a literal only: a refinement is no literal, so a remover keeps
    # its element types exactly and adds no arm.
    it "keeps a remover's content when the carrier is no literal" do
      refined = Rigor::Type::Combinator.difference(
        Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("Integer")]),
        Rigor::Type::Tuple.new([])
      )
      widened = described_class.widen(refined, sites_of("a = []\n[1].each { |e| a.pop }\n"))
      expect(widened.describe).to eq("Array[Integer]")
    end

    # A remover written first closed the literal to `Array[1]`, which the adder after it then declined as a
    # precise nominal — the arm the adder stands for went missing, and `p == 2` after the loop folded.
    it "widens the same way whichever order a remover and an adder are written in" do
      remover_first = described_class.widen(one_pinned_tuple, sites_of("a = []\n[1].each { |e| a.pop; a.push(e) }\n"))
      adder_first = described_class.widen(one_pinned_tuple, sites_of("a = []\n[1].each { |e| a.push(e); a.pop }\n"))
      expect([remover_first.describe, adder_first.describe]).to eq(["Array[1 | Dynamic[top]]"] * 2)
    end

    it "gives a site whose arguments describe no stored value the gradual arm" do
      # The widening joins nothing for `map!`; the element it rewrites is gradual, as the straight-line seam answers.
      widened = described_class.widen(one_pinned_tuple, sites_of("a = []\n[1].each { |e| a.map!(&:to_s) }\n"))
      expect(widened.describe).to eq("Array[Dynamic[top]]")
    end

    it "gives every Array member of a union seed the gradual arm" do
      # `flag ? xs : [1]` under `map!`: the site rewrites whichever array the local holds, so each member takes the
      # arm. Since issue #2427 the precise member is rewritten by the widening itself and keeps no `String` arm.
      union = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")]),
        one_pinned_tuple
      )
      widened = described_class.widen(union, sites_of("a = []\n[1].each { |e| a.map!(&:to_s) }\n"))
      expect(widened.describe).to eq("Array[Dynamic[top]]")
    end

    it "keeps an empty-witness refinement while giving its base the gradual arm" do
      # An append cannot empty the receiver, so the rebuilt `Difference` must still remove the empty witness.
      seed = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String"))
      widened = described_class.widen(seed, sites_of("a = []\n[1].each { |e| a << e }\n"))
      expect(widened.describe).to eq("non-empty-array[Dynamic[top] | String]")
      expect(widened.removes_empty_witness?).to be(true)
    end

    # `map!` cannot empty the receiver but rewrites every element, so the straight-line widening keeps the witness
    # and replaces the base's element (`RewriteMutation`). It used to decline these, answering the pre-state, and a
    # declined site left the entry refinement's element standing over what the rewrite stored.
    describe "an empty-witness refinement under a rewrite" do
      let(:non_empty_strings) { Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("String")) }

      it "gives a class-changing site the gradual arm and keeps the witness" do
        widened = described_class.widen(non_empty_strings, sites_of("a = []\n[1].each { |e| a.map!(&:to_sym) }\n"))
        expect(widened.describe).to eq("non-empty-array[Dynamic[top]]")
        expect(widened.removes_empty_witness?).to be(true)
      end

      it "gives a Hash refinement a value-rewriting site the gradual arm" do
        seed = Rigor::Type::Combinator.non_empty_hash(
          Rigor::Type::Combinator.nominal_of("String"), Rigor::Type::Combinator.nominal_of("String")
        )
        widened = described_class.widen(seed, sites_of("h = {}\n[1].each { |e| h.transform_values!(&:to_sym) }\n"))
        expect(widened.describe).to eq("non-empty-hash[Dynamic[top] | String, Dynamic[top]]")
      end

      it "gives the refinement member of a union the arm and keeps the other members" do
        seed = Rigor::Type::Combinator.union(non_empty_strings, Rigor::Type::Combinator.constant_of(nil))
        widened = described_class.widen(seed, sites_of("a = []\n[1].each { |e| a.map!(&:to_sym) }\n"))
        expect(widened).to eq(
          Rigor::Type::Combinator.union(
            Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.untyped),
            Rigor::Type::Combinator.constant_of(nil)
          )
        )
      end

      # Since issue #2427 the precise member's `Integer` does not survive a total rewrite.
      it "gives a precise member of the same union the arm too, as when another member widens" do
        precise = Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("Integer")])
        seed = Rigor::Type::Combinator.union(precise, non_empty_strings)
        widened = described_class.widen(seed, sites_of("a = []\n[1].each { |e| a.map!(&:to_sym) }\n"))
        expect(widened.describe).to eq("Array[Dynamic[top]] | non-empty-array[Dynamic[top]]")
      end

      it "leaves the refinement unchanged under an adder called with no argument" do
        expect(described_class.widen(non_empty_strings, sites_of("a = []\n[1].each { |e| a.push }\n")))
          .to eq(non_empty_strings)
      end

      it "gives a Hash refinement a merging site with an argument the arm" do
        seed = Rigor::Type::Combinator.non_empty_hash(
          Rigor::Type::Combinator.nominal_of("String"), Rigor::Type::Combinator.nominal_of("String")
        )
        widened = described_class.widen(seed, sites_of("h = {}\n[1].each { |e| h.merge!(e) }\n"))
        expect(widened.describe).to eq("non-empty-hash[Dynamic[top] | String, Dynamic[top] | String]")
      end

      it "leaves the refinement unchanged under a site that only reorders" do
        expect(described_class.widen(non_empty_strings, sites_of("a = []\n[1].each { |e| a.sort! }\n")))
          .to eq(non_empty_strings)
      end

      it "leaves the refinement unchanged under a name its base's table does not list" do
        expect(described_class.widen(non_empty_strings, sites_of("a = []\n[1].each { |e| a.store(e, e) }\n")))
          .to eq(non_empty_strings)
      end

      # Issue #2427 — `a = ["x"]; [1].each { a.map!(&:to_sym) }` holds Symbols, so the precise `String` is not kept.
      it "gives a precise nominal on its own the arm under the same site" do
        precise = Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")])
        expect(described_class.widen(precise, sites_of("a = []\n[1].each { |e| a.map!(&:to_sym) }\n")))
          .to eq(Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.untyped]))
      end
    end

    # `Hash#shift` removes a pair as `delete` does; before it was listed as a Hash mutator the widening declined it
    # and the site left the literal as it was.
    it "gives a literal Hash a `shift` closes the gradual arm, as `delete` does" do
      shifted = described_class.widen(zero_pinned_hash, sites_of("h = {}\n[1].each { |k| h.shift }\n"))
      deleted = described_class.widen(zero_pinned_hash, sites_of("h = {}\n[1].each { |k| h.delete(k) }\n"))
      expect(shifted.describe).to eq("Hash[Dynamic[top] | Symbol, 0 | Dynamic[top]]")
      expect(shifted).to eq(deleted)
    end

    it "leaves the binding unchanged when the carrier's table does not list the mutator" do
      # `store` is a Hash mutator only, so an Array literal's table does not list it.
      widened = described_class.widen(one_pinned_tuple, sites_of("a = []\n[1].each { |e| a.store(e, e) }\n"))
      expect(widened).to eq(one_pinned_tuple)
    end

    it "leaves a binding no site's widening applies to unchanged" do
      declared = Rigor::Type::Combinator.nominal_of("Hash", type_args: [
                                                      Rigor::Type::Combinator.nominal_of("Symbol"),
                                                      Rigor::Type::Combinator.nominal_of("Integer")
                                                    ])
      expect(described_class.widen(declared, sites_of("h = {}\n[1].each { |k| h[k] += 1 }\n"))).to eq(declared)
    end

    it "leaves the binding unchanged when there is no site" do
      expect(described_class.widen(zero_pinned_hash, [])).to eq(zero_pinned_hash)
    end

    describe "a site on an element read" do
      let(:nested_tuple) do
        Rigor::Type::Combinator.tuple_of(
          Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of(1)),
          Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of(2))
        )
      end

      it "widens the element the path selects and keeps its siblings" do
        widened = described_class.widen(nested_tuple, sites_of("a = []\n[1].each { |e| a[0] << e }\n"))
        expect(widened.describe).to eq("[Array[1 | Dynamic[top]], [2]]")
      end

      it "gives the element the gradual arm a class-changing site needs" do
        widened = described_class.widen(nested_tuple, sites_of("a = []\n[1].each { |e| a.last.map!(&:to_s) }\n"))
        expect(widened.describe).to eq("[[1], Array[Dynamic[top]]]")
      end

      it "declines a path the straight-line widening cannot follow" do
        # A `HashShape` hop by position: `first` names a pair, not a value, so `ElementReadWidening` selects no key,
        # on straight-line code too.
        seed = Rigor::Type::Combinator.hash_shape_of({ a: Rigor::Type::Combinator.tuple_of })
        expect(described_class.widen(seed, sites_of("h = {}\n[1].each { |e| h.first << e }\n"))).to equal(seed)
      end

      it "widens a HashShape value the path selects by its literal key" do
        # Issue #2363: `ElementReadWidening` resolves a `HashShape` hop by key, as the straight-line site does.
        seed = Rigor::Type::Combinator.hash_shape_of({ a: Rigor::Type::Combinator.tuple_of })
        widened = described_class.widen(seed, sites_of("h = {}\n[1].each { |e| h[:a] << e }\n"))
        expect(widened.describe).to eq("{ a: Array[Dynamic[top]] }")
      end
    end

    describe "a callee store" do
      let(:store) do
        call = Prism.parse("add(a)").value.statements.body.first
        [described_class::CalleeStore.new(call, call.arguments.arguments)]
      end

      it "floors each collection member of a union and keeps the others" do
        seed = Rigor::Type::Combinator.union(one_pinned_tuple, Rigor::Type::Combinator.constant_of(nil))
        expect(described_class.widen(seed, store).describe).to eq("Array[Dynamic[top]]?")
      end

      it "floors a hash, a precise nominal, a refinement's collection base and a string to their bare carriers" do
        seeds = [
          zero_pinned_hash,
          Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")]),
          Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("Integer")),
          Rigor::Type::Combinator.constant_of("ab")
        ]
        expect(seeds.map { |seed| described_class.widen(seed, store).describe })
          .to eq(["Hash[Dynamic[top], Dynamic[top]]", "Array[Dynamic[top]]", "Array[Dynamic[top]]", "String"])
      end

      it "floors every refined form of a string to String" do
        seeds = [
          Rigor::Type::Combinator.non_empty_string,
          Rigor::Type::Combinator.decimal_int_string,
          Rigor::Type::Combinator.non_empty_uppercase_string
        ]
        expect(seeds.map { |seed| described_class.widen(seed, store).describe }).to eq(["String"] * 3)
      end

      it "leaves a binding that holds no collection unchanged" do
        non_zero = Rigor::Type::Combinator.difference(
          Rigor::Type::Combinator.nominal_of("Integer"), Rigor::Type::Combinator.constant_of(0)
        )
        seeds = [Rigor::Type::Combinator.constant_of(3), non_zero]
        expect(seeds.map { |seed| described_class.widen(seed, store) }).to eq(seeds)
      end
    end
  end

  # ADR-135 WD6 and I6 — the one floor a local takes once code the engine did not model has used it.
  describe ".mutable_value_floor" do
    def c(value) = Rigor::Type::Combinator.constant_of(value)
    def floor(type) = described_class.mutable_value_floor(type)

    let(:record) do
      Rigor::Type::HashShape.new({ name: c("x"), age: c(3) }, required_keys: [:name], optional_keys: [:age],
                                                              extra_keys: :closed)
    end

    it "keeps a closed hash shape's keys, each with its presence, and makes every value gradual" do
      floored = floor(record)
      expect(floored.describe).to eq("{ name: Dynamic[top], ?age: Dynamic[top] }")
      expect([floored.required_keys, floored.optional_keys, floored.closed?]).to eq([[:name], [:age], true])
    end

    def gradual(type) = Rigor::Type::Combinator.dynamic(described_class.callee_block_floor(type))

    it "floors an empty closed shape and an open shape to what the callee floor leaves, gradual at the top" do
      empty = Rigor::Type::Combinator.hash_shape_of({})
      open = Rigor::Type::HashShape.new({ a: c(1) }, extra_keys: :open)
      expect(floor(empty)).to eq(gradual(empty))
      expect(floor(open)).to eq(gradual(open))
      expect(floor(empty).describe).to eq("Dynamic[Hash[Dynamic[top], Dynamic[top]]]")
    end

    # ADR-135 WD13 — a nominal in place of a value, a size or an emptiness witness is a claim a declared literal or
    # refined type can refute on correct code; a gradual one can only lose a finding.
    it "floors a tuple, a literal String and an emptiness witness gradual at the top" do
      non_empty = Rigor::Type::Combinator.non_empty_array(Rigor::Type::Combinator.nominal_of("Integer"))
      expect(floor(Rigor::Type::Combinator.tuple_of(c(1))).describe).to eq("Dynamic[Array[Dynamic[Integer]]]")
      expect(floor(c("lit")).describe).to eq("Dynamic[String]")
      expect(floor(non_empty)).to be_a(Rigor::Type::Dynamic)
      expect(floor(Rigor::Type::Combinator.non_empty_string).describe).to eq("Dynamic[String]")
    end

    it "lets a nominal the union already holds absorb the floor of a literal of its class" do
      string = Rigor::Type::Combinator.nominal_of("String")
      expect(floor(Rigor::Type::Combinator.union(string, c("a")))).to eq(string)
      expect(floor(Rigor::Type::Combinator.union(c("a"), c(nil))).describe).to eq("Dynamic[String]?")
    end

    it "is member-wise on a union, the identity on a type that is no carrier, and idempotent" do
      nominal = Rigor::Type::Combinator.nominal_of("Integer")
      union = Rigor::Type::Combinator.union(record, c(nil))
      expect(floor(union)).to eq(Rigor::Type::Combinator.union(floor(record), c(nil)))
      [c(nil), c(1), c(:sym), nominal].each { |type| expect(floor(type)).to eq(type) }
      [record, union, Rigor::Type::Combinator.tuple_of(c(1)), c("lit")].each do |type|
        expect(floor(floor(type))).to eq(floor(type))
      end
    end
  end

  # ADR-135 WD6 and WD11 — what a container proven frozen keeps once code the engine did not model has held it.
  describe ".frozen_container_floor" do
    def c(value) = Rigor::Type::Combinator.constant_of(value)
    def floor(type) = described_class.frozen_container_floor(type)

    it "keeps a tuple's arity and floors each slot that carries a content fact" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.tuple_of(c(1)), c("a"), c(2))
      expect(floor(tuple).describe).to eq("[Dynamic[Array[Dynamic[Integer]]], Dynamic[String], 2]")
    end

    it "keeps a hash shape's keys and their presence and floors each value" do
      shape = Rigor::Type::HashShape.new({ k: Rigor::Type::Combinator.tuple_of(c(1)), l: c(2) },
                                         required_keys: [:k], optional_keys: [:l], extra_keys: :closed)
      floored = floor(shape)
      expect(floored.describe).to eq("{ k: Dynamic[Array[Dynamic[Integer]]], ?l: 2 }")
      expect([floored.required_keys, floored.optional_keys, floored.closed?]).to eq([[:k], [:l], true])
    end

    it "is the identity where no slot can change, member-wise on a union, and idempotent" do
      flat = Rigor::Type::Combinator.tuple_of(c(1), c(:a))
      nested = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.tuple_of(c(1)))
      expect(floor(flat)).to equal(flat)
      expect(floor(c("lit"))).to eq(c("lit"))
      union = Rigor::Type::Combinator.union(nested, c(nil))
      expect(floor(union)).to eq(Rigor::Type::Combinator.union(floor(nested), c(nil)))
      expect(floor(floor(nested))).to eq(floor(nested))
    end
  end
end
