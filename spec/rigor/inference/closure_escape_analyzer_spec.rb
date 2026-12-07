# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Inference::ClosureEscapeAnalyzer do
  def array_nominal = Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Top.instance])
  def hash_nominal = Rigor::Type::Combinator.nominal_of("Hash")
  def range_nominal = Rigor::Type::Combinator.nominal_of("Range")
  def integer_nominal = Rigor::Type::Combinator.nominal_of("Integer")
  def string_nominal = Rigor::Type::Combinator.nominal_of("String")
  def module_singleton = Rigor::Type::Combinator.singleton_of("Module")
  def thread_singleton = Rigor::Type::Combinator.singleton_of("Thread")

  def classify(type, method) = described_class.classify(receiver_type: type, method_name: method)

  describe ".classify" do
    context "with non-escaping core iteration" do
      it "recognises Array#each / map / select / inject / reverse_each / rfind / index / rindex" do
        %i[each reverse_each map select inject reduce flat_map filter_map any? all? rfind index rindex].each do |m|
          expect(classify(array_nominal, m)).to eq(:non_escaping), "expected Array##{m} to be non_escaping"
        end
      end

      it "recognises Hash#each_pair / transform_values" do
        %i[each_pair each_key each_value transform_values transform_keys].each do |m|
          expect(classify(hash_nominal, m)).to eq(:non_escaping)
        end
      end

      it "recognises Range#each, Range#step, Range#map" do
        %i[each step map].each do |m|
          expect(classify(range_nominal, m)).to eq(:non_escaping)
        end
      end

      it "recognises Integer#times / upto / downto" do
        %i[times upto downto].each { |m| expect(classify(integer_nominal, m)).to eq(:non_escaping) }
      end

      it "recognises IO / File line iteration, singleton foreach and instance each_line/each_char" do
        # File.foreach's receiver is singleton(File); io.each_line's is a File / IO instance. Both must be
        # non_escaping so the loop-body re-narrowing applies (a local written in one `when` arm is visible in
        # a sibling arm across iterations) — otherwise a guarding condition folds to a spurious constant and a
        # block-level `return` is dropped from the method's return summary.
        expect(classify(Rigor::Type::Combinator.singleton_of("File"), :foreach)).to eq(:non_escaping)
        expect(classify(Rigor::Type::Combinator.singleton_of("IO"), :foreach)).to eq(:non_escaping)
        %i[each_line each each_byte each_char each_codepoint].each do |m|
          expect(classify(Rigor::Type::Combinator.nominal_of("File"), m)).to eq(:non_escaping)
          expect(classify(Rigor::Type::Combinator.nominal_of("IO"), m)).to eq(:non_escaping)
        end
      end

      # IO, File and StringIO are Enumerable over lines, and an eager Enumerable method runs its block from inside
      # the call, through `each`. Without these entries `io.each_with_index { ... }` classified `:unknown` where
      # `io.each_line { ... }` did not, and missed the same loop-body re-narrowing. Spelled out rather than read
      # back from the catalogue's own constant, so a wrong entry cannot pass.
      it "recognises eager Enumerable methods on IO / File / StringIO instances" do
        eager = %i[each_with_index each_with_object map select reject detect find inject reduce count sum
                   partition group_by min_by zip filter_map]
        %w[IO File StringIO].each do |name|
          stream = Rigor::Type::Combinator.nominal_of(name)
          eager.each { |m| expect(classify(stream, m)).to eq(:non_escaping), "expected #{name}##{m} non_escaping" }
        end
      end

      # `chunk` / `chunk_while` / `slice_*` return an Enumerator that keeps the block and runs it only when the
      # Enumerator is consumed, so the block is not invoked during the call. #1311: the collection entries listed them
      # until 135-S2 (#3719) took them out of `ENUMERABLE_NON_ESCAPING`.
      it "leaves the Enumerator-returning Enumerable methods unknown on every catalogued receiver" do
        deferred = %i[chunk chunk_while slice_when slice_before slice_after]
        receivers = %w[IO File StringIO Hash Set Range Enumerator].map { |name| Rigor::Type::Combinator.nominal_of(name) }
        receivers << array_nominal << Rigor::Type::Tuple.new([Rigor::Type::Combinator.constant_of("a")])
        receivers.each do |receiver|
          deferred.each { |m| expect(classify(receiver, m)).to eq(:unknown), "expected #{receiver.describe}##{m}" }
        end
      end

      # A lazy enumerator's chaining methods keep the block in the enumerator they answer and run it when that is
      # forced (#3752). Spelled out rather than read back from the catalogue's own constant.
      it "leaves the chaining methods of Enumerator::Lazy unknown" do
        lazy = Rigor::Type::Combinator.nominal_of("Enumerator::Lazy")
        %i[map collect flat_map collect_concat select filter find_all reject filter_map take_while
           drop_while].each { |m| expect(classify(lazy, m)).to eq(:unknown), "expected Enumerator::Lazy##{m}" }
      end

      it "recognises the eager methods of Enumerator::Lazy, which run the block in the call" do
        lazy = Rigor::Type::Combinator.nominal_of("Enumerator::Lazy")
        %i[each reverse_each find detect find_index any? all? none? one? count sum inject reduce each_with_index
           each_with_object min_by max_by sort_by minmax_by partition group_by zip tap then yield_self].each do |m|
          expect(classify(lazy, m)).to eq(:non_escaping), "expected Enumerator::Lazy##{m}"
        end
      end

      # `tally` takes no block, so the catalogue rows none for it (135-S2, #3719): one given to it reads as unknown.
      it "leaves tally unknown" do
        expect(classify(array_nominal, :tally)).to eq(:unknown)
      end

      it "recognises Object#tap / then / yield_self on any receiver" do
        %i[tap then yield_self].each do |m|
          expect(classify(string_nominal, m)).to eq(:non_escaping)
          expect(classify(integer_nominal, m)).to eq(:non_escaping)
        end
      end
    end

    context "with carriers projecting to a class" do
      it "treats a Tuple receiver as Array" do
        tuple = Rigor::Type::Tuple.new([Rigor::Type::Combinator.constant_of(1)])
        expect(classify(tuple, :each)).to eq(:non_escaping)
      end

      it "treats a HashShape receiver as Hash" do
        shape = Rigor::Type::HashShape.new(entries: { name: Rigor::Type::Combinator.constant_of("Alice") })
        expect(classify(shape, :each_pair)).to eq(:non_escaping)
      end

      it "treats Constant[scalar] receivers via their value class" do
        expect(classify(Rigor::Type::Combinator.constant_of(3), :times)).to eq(:non_escaping)
        expect(classify(Rigor::Type::Combinator.constant_of("hi"), :tap)).to eq(:non_escaping)
      end
    end

    context "with proven escaping methods" do
      it "flags Module#define_method as escaping" do
        expect(classify(module_singleton, :define_method)).to eq(:escaping)
      end

      it "flags Thread.new / start / fork as escaping" do
        %i[new start fork].each { |m| expect(classify(thread_singleton, m)).to eq(:escaping) }
      end

      it "flags Proc.new as escaping" do
        expect(classify(Rigor::Type::Combinator.singleton_of("Proc"), :new)).to eq(:escaping)
      end
    end

    context "when receiver or method is outside the catalogue" do
      it "returns :unknown for nil receiver" do
        expect(classify(nil, :each)).to eq(:unknown)
      end

      it "returns :unknown for Top / Dynamic / Union receivers" do
        expect(classify(Rigor::Type::Top.instance, :each)).to eq(:unknown)
        expect(classify(Rigor::Type::Dynamic.new(Rigor::Type::Top.instance), :each)).to eq(:unknown)
        union = Rigor::Type::Combinator.union(array_nominal, hash_nominal)
        expect(classify(union, :each)).to eq(:unknown)
      end

      it "returns :unknown for catalogued classes on uncatalogued methods" do
        expect(classify(array_nominal, :unknown_method)).to eq(:unknown)
      end

      it "returns :unknown for receivers outside the catalogue" do
        expect(classify(string_nominal, :each_char)).to eq(:unknown)
      end

      it "is deterministic across calls" do
        2.times { expect(classify(array_nominal, :map)).to eq(:non_escaping) }
      end
    end

    it "ignores the environment kwarg in sub-phase 3a" do
      env = Rigor::Environment.new
      result = described_class.classify(receiver_type: array_nominal, method_name: :each, environment: env)
      expect(result).to eq(:non_escaping)
    end

    it "leaves a class outside the catalogue :unknown without a scope to follow its ancestry" do
      shelf = Rigor::Type::Combinator.nominal_of("Shelf")
      expect(classify(shelf, :find)).to eq(:unknown)
    end
  end

  # Issue #1234 — the name reading, carrier by carrier. Without a project defining anything, a carrier the
  # audit resolves reads the name as repetition; one it cannot resolve does not.
  describe ".repeats_by_name?" do
    let(:scope) { Rigor::Scope.empty(environment: Rigor::Environment.default) }

    def repeats?(type, method = :find)
      described_class.repeats_by_name?(receiver_type: type, method_name: method, scope: scope)
    end

    it "reads the name on a receiver Rigor cannot see" do
      expect(repeats?(Rigor::Type::Dynamic.new(Rigor::Type::Top.instance))).to be(true)
      expect(repeats?(Rigor::Type::Top.instance)).to be(true)
    end

    it "reads it on a class the project does not define the method on" do
      expect(repeats?(Rigor::Type::Combinator.nominal_of("Shelf"))).to be(true)
      expect(repeats?(Rigor::Type::Combinator.singleton_of("Shelf"))).to be(true)
      expect(repeats?(Rigor::Type::Combinator.constant_of("s"), :each_char)).to be(true)
    end

    it "does not read it on an anonymous struct value, whose class it cannot name" do
      expect(repeats?(Rigor::Type::StructInstance.new({ a: Rigor::Type::Top.instance }))).to be(false)
    end

    it "does not read it on a union with a member it cannot resolve" do
      anonymous = Rigor::Type::StructInstance.new({ a: Rigor::Type::Top.instance })
      union = Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Shelf"), anonymous)
      expect(repeats?(union)).to be(false)
    end

    it "does not read a name no catalogue entry lists" do
      expect(repeats?(Rigor::Type::Dynamic.new(Rigor::Type::Top.instance), :frobnicate)).to be(false)
      expect(repeats?(Rigor::Type::Dynamic.new(Rigor::Type::Top.instance), :then)).to be(false)
    end
  end

  # Issue #1234 — the name-only reading the captured-binding pass takes of an `:unknown` receiver.
  describe ".iterator_name?" do
    it "accepts a name some catalogue entry iterates with" do
      %i[each map find all? each_with_index times each_line foreach transform_values].each do |m|
        expect(described_class.iterator_name?(m)).to be(true), "expected #{m} to be an iterator name"
      end
    end

    it "rejects the run-once entries and names no entry lists" do
      %i[tap then yield_self synchronize frobnicate define_method].each do |m|
        expect(described_class.iterator_name?(m)).to be(false), "expected #{m} not to be an iterator name"
      end
    end
  end
end
