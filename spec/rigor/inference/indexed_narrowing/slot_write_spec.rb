# frozen_string_literal: true

require "spec_helper"

# Issue #4151 — a store or mutator on the receiver drops each `receiver[key]` narrowing, and floors it to `Dynamic[top]`
# instead where the fact cannot be `nil`, the element read may be, and the write is not proven able to leave the slot
# empty or holding another element. Each table row fills the slot with `||= 0`, runs the write, reads the slot back and
# calls `succ` on it. The comment beside a row is what that last call does under Ruby.
RSpec.describe Rigor::Inference::IndexedNarrowing::SlotWrite, type: :runner do
  # `:dropped` (the slot reads its declared type and the nil receiver is reported), `:floored` (`Dynamic[top]`, no
  # report), or the type the narrowing still answers.
  def outcome(write, slot, params)
    source = <<~RUBY
      class Slots
        def run(#{params.keys.join(', ')})
          #{slot} ||= 0
          #{write}
          x = #{slot}
          Rigor.dump_type(x)
          x.succ
        end
      end
    RUBY
    signature = params.map { |name, type| "#{type} #{name}" }.join(", ")
    rbs = "class Slots\n  def run: (#{signature}) -> void\nend\n"
    diagnostics = analyze(source, sig: { "slots.rbs" => rbs }).diagnostics
    dumped = diagnostics.filter_map { |d| d.message[/\Adump_type: (.*)/, 1] }.fetch(0)
    return :dropped if diagnostics.any? { |d| d.rule.to_s == "call.possible-nil-receiver" }

    dumped == "Dynamic[top]" ? :floored : dumped
  end

  def hash_outcome(write, **params)
    outcome(write, "h[:k]", { "h" => "Hash[Symbol, Integer?]" }.merge(params.transform_keys(&:to_s)))
  end

  def array_outcome(write, **params)
    outcome(write, "a[0]", { "a" => "Array[Integer?]" }.merge(params.transform_keys(&:to_s)))
  end

  describe "a mutator on a Hash" do
    {
      "h.merge!({ z: 1 })" => :floored, # 1
      "h.update(z: 1)" => :floored, # 1
      "h.store(:z, 1)" => :floored, # 1
      "h.default = 3" => :floored, # 1
      "h.compare_by_identity" => :floored, # 1
      "h.delete(:z)" => :floored, # 1
      'h.delete("k")' => :floored, # 1: the String is another key
      "h.delete(:k)" => :dropped, # NoMethodError
      "h.compact!" => :floored, # 1: `compact!` takes out `nil` values only
      "h.upcase!" => :floored, # NoMethodError at the call itself: the table has no row for it
      "h.clear" => :dropped, # NoMethodError
      "h.replace({})" => :dropped, # NoMethodError
      "h.transform_values! { |v| v }" => :dropped, # 1: `rewrites` alone drops, a kept false positive
      "h.transform_values! { nil }" => :dropped # NoMethodError
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(hash_outcome(write)).to eq(expected)
      end
    end

    it "drops the slot after a `delete` of a key that is not a literal" do
      expect(hash_outcome("h.delete(z)", z: "Symbol")).to eq(:dropped) # NoMethodError when z is :k
    end

    # Known lost reports: a keyed or filling store floors whatever it writes. A follow-up reads a literal-keyed `store`
    # / `merge!` argument as `[]=` is read.
    ["h.merge!({ k: nil })", "h.update(k: nil)", "h.store(:k, nil)"].each do |write|
      it "floors the slot after `#{write}`, where Ruby raises" do
        expect(hash_outcome(write)).to eq(:floored) # NoMethodError
      end
    end

    # Known lost report: `compare_by_identity` floors. Without frozen string literals the second `"k"` is another
    # object, so the read misses and Ruby raises NoMethodError.
    it "floors a String-keyed slot after `compare_by_identity`" do
      expect(outcome("h.compare_by_identity", 'h["k"]', { "h" => "Hash[String, Integer?]" })).to eq(:floored)
    end

    it "drops a floored slot at a later `clear`" do
      expect(hash_outcome("h.merge!({ z: 1 })\n    h.clear")).to eq(:dropped) # NoMethodError
    end

    it "floors the slot after a writer no call spells (`h.default ||= 3`)" do
      expect(hash_outcome("h.default ||= 3")).to eq(:floored) # 1
    end

    it "floors the slot after an attribute target (`h.default, y = 3, 1`)" do
      expect(hash_outcome("h.default, y = 3, 1")).to eq(:floored) # 1
    end
  end

  describe "a mutator on an Array" do
    {
      "a.push(1)" => :floored, # 1
      "a << nil" => :floored, # 1
      "a.append(nil)" => :floored, # 1
      "a.concat([nil])" => :floored, # 1
      "a.unshift(nil)" => :dropped, # NoMethodError
      "a.unshift(1)" => :dropped, # 2: reports as on the base
      "a.prepend(nil)" => :dropped, # NoMethodError
      "a.insert(0, nil)" => :dropped, # NoMethodError
      "a.insert(0, 1)" => :dropped, # 2: reports as on the base
      "a.insert(-1, 1)" => :dropped, # 1: any `insert` drops, as on the base
      "a.shift" => :dropped, # NoMethodError
      "a.pop" => :dropped, # NoMethodError
      "a.reverse!" => :dropped, # 1 here; NoMethodError when a nil element lands on the slot
      "a.replace([nil])" => :dropped, # NoMethodError
      "a.delete(5)" => :dropped, # NoMethodError when the slot holds 5
      "a.compact!" => :dropped, # 1 here; an earlier nil moves every later element down
      "a.map! { |v| v }" => :dropped # 1: `rewrites` alone drops, a kept false positive
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(array_outcome(write)).to eq(expected)
      end
    end

    # Known lost report: `fill` adds and rewrites, so it floors.
    it "floors the slot after `a.fill(nil)`, where Ruby raises" do
      expect(array_outcome("a.fill(nil)")).to eq(:floored) # NoMethodError
    end
  end

  describe "a store on a Hash" do
    it "keeps the slot after a store under another literal key" do
      expect(hash_outcome("h[:z] = 1")).to start_with("0") # 1
    end

    it "drops the slot after a store of nil under the same key" do
      expect(hash_outcome("h[:k] = nil")).to eq(:dropped) # NoMethodError
    end

    {
      "h[q] = 1" => :floored, # 1
      "h[q] ||= 1" => :floored, # 1
      "h[q] += 1" => :floored, # 1
      "h[q], y = 2, 1" => :floored, # 1 or 3
      "h[q] = nil" => :dropped, # NoMethodError when q is :k
      "h[q] = v" => :dropped, # NoMethodError when q is :k and v is nil
      "h[q] &&= nil" => :dropped, # NoMethodError when q is :k
      "h[q] ||= v" => :dropped, # 1: the stored type may be nil, so it reports as on the base
      "h[q], y = nil, 1" => :dropped # NoMethodError when q is :k
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(hash_outcome(write, q: "Symbol", v: "Integer?")).to eq(expected)
      end
    end
  end

  describe "a store on an Array" do
    {
      "a[i] = 1" => :floored, # 1 or 2
      "a[-1] = 1" => :floored, # 2
      "a[i] = nil" => :dropped, # NoMethodError when i is 0
      "a[-1] = nil" => :dropped, # NoMethodError
      "a[0, 2] = [1]" => :dropped, # 2, but the splice moves every later element
      "a[r] = 1" => :dropped, # as above
      "a[0..1] = 1" => :dropped, # as above
      "a[*s] = 1" => :dropped # as above
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(array_outcome(write, i: "Integer", r: "Range[Integer]", s: "[Integer, Integer]")).to eq(expected)
      end
    end
  end

  describe "the facts and receivers it floors" do
    it "leaves another receiver's slots alone" do
      source = <<~RUBY
        class S
          def run(h, g)
            h[:k] ||= 0
            g[:z] ||= 0
            h.merge!({ y: 1 })
            x = h[:z]
            x.succ # NoMethodError: only `g[:z]` was filled
          end
        end
      RUBY
      rbs = "  def run: (Hash[Symbol, Integer?] h, Hash[Symbol, Integer?] g) -> void\n"
      expect(rows(source, rbs)).to eq([[7, "call.possible-nil-receiver"]])
    end

    it "drops the slot where one carrier of a union may lose it" do
      # NoMethodError when x is [1]
      expect(outcome("x.delete(1)", "x[0]", { "x" => "Hash[Integer, Integer?] | Array[Integer?]" })).to eq(:dropped)
    end

    it "floors the slot where one member of a union may read nil" do
      union = "Hash[Symbol, Integer] | Hash[Symbol, Integer?]"
      expect(outcome("h.merge!({ z: 1 })", "h[:k]", { "h" => union })).to eq(:floored) # 1
    end

    # `Array` sorts first and its element read is never nil, so the second member decides.
    it "floors the slot where only the second member of a union may read nil" do
      union = "Array[Integer] | Hash[Integer, Integer?]"
      expect(outcome("x.push(1)", "x[0]", { "x" => union })).to eq(:floored) # 1
    end

    # Asked of the invalidator directly: the evaluator forgets a union receiver's slots as it widens the receiver.
    { "Hash" => :floored, "Array" => :dropped }.each do |second, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot at a Range store on a `Hash` | `#{second}` receiver" do
        combinator = Rigor::Type::Combinator
        integer = combinator.nominal_of("Integer")
        element = combinator.union(integer, combinator.constant_of(nil))
        hash = combinator.nominal_of("Hash", type_args: [combinator.nominal_of("Range"), element])
        other = second == "Hash" ? combinator.nominal_of("Hash", type_args: [integer, element]) : nil
        other ||= combinator.nominal_of("Array", type_args: [element])
        scope = Rigor::Scope.empty.with_local(:x, combinator.union(hash, other))
                            .with_local(:r, combinator.nominal_of("Range", type_args: [integer]))
                            .with_indexed_narrowing(:local, :x, 0, combinator.constant_of(0))
        call = Prism.parse("x = nil\nr = nil\nx[r] = 1\n").value.statements.body.last

        post = Rigor::Inference::IndexedNarrowing.invalidate_after_call(call_node: call, current_scope: scope)

        floor = Rigor::Inference::SlotNarrowingEscape.floor
        expect(post.indexed_narrowing(:local, :x, 0)).to eq(expected == :floored ? floor : nil)
      end
    end
  end

  # The rows of the whole file, as `[line, rule]`.
  def rows(source, rbs = nil)
    sig = rbs ? { "s.rbs" => "class S\n#{rbs}end\n" } : {}
    analyze(source, sig: sig).diagnostics.reject { |d| d.severity == :info }.map { |d| [d.line, d.rule.to_s] }
  end

  describe "a read the program guards or declares never nil" do
    # Every program here prints what the comment says under Ruby and draws no row, as without the floor.
    {
      "a `Symbol`-literal union element (prints 2)" => [
        "n = { low: 1, high: 2 }[h[:level]]", "Hash[Symbol, :low | :high]", ":low", ":high"
      ],
      "a `bool` element (prints 2)" => [
        "n = { true => 1, false => 2 }[h[:level]]", "Hash[Symbol, bool]", "true", "false"
      ],
      "a constant table (prints 2)" => [
        "n = TABLE[h[:level]]", "Hash[Symbol, :low | :high]", ":low", ":high"
      ],
      "`dig` (prints 2)" => [
        "n = { low: 1, high: 2 }.dig(h[:level])", "Hash[Symbol, :low | :high]", ":low", ":high"
      ],
      "a `case` helper (prints 2)" => [
        "n = conv(h[:level])", "Hash[Symbol, :low | :high]", ":low", ":high"
      ]
    }.each do |title, (lookup, type, first, other)|
      it "reports nothing for #{title}" do
        source = <<~RUBY
          class S
            TABLE = { low: 1, high: 2 }

            def run(h)
              h[:level] ||= #{first}
              h.merge!({ other: #{other} })
              #{lookup}
              puts n.succ
            end

            def conv(level)
              case level
              when :low then 1
              when :high then 2
              end
            end
          end
          S.new.run({})
        RUBY
        rbs = "  def run: (#{type} h) -> void\n  def conv: (:low | :high) -> Integer\n"
        expect(rows(source, rbs)).to be_empty
      end
    end

    it "reports nothing after `&&=` stores a value that may be nil" do
      source = <<~RUBY
        class S
          def look(v) = v > 5 ? v : nil

          def run(h)
            h[:k] ||= 7
            h.merge!({ z: 1 })
            h[:k] &&= look(9)
            x = h[:k]
            puts x.succ # 10
          end
        end
        S.new.run({})
      RUBY
      rbs = "  def look: (Integer) -> Integer?\n  def run: (Hash[Symbol, Integer] h) -> void\n"
      expect(rows(source, rbs)).to be_empty
    end

    it "reports no return-type mismatch for a declared return" do
      source = <<~RUBY
        class S
          def run(h)
            h[:k] ||= 1
            h.merge!({ z: 2 })
            h[:k] # 1
          end
        end
        S.new.run({})
      RUBY
      expect(rows(source, "  def run: (Hash[Symbol, Integer] h) -> Integer\n")).to be_empty
    end
  end

  describe "a conditional store on a slot that may be nil" do
    let(:spellings) do
      <<~RUBY
        class S
          def run(opts)
            opts[:port] ||= ENV["NO_SUCH_PORT"]
            opts.merge!({ port: "80" }) unless opts[:port]
            port = opts[:port]
            puts port.upcase
          end

          def run2(opts, defaults)
            opts[:port] ||= ENV["NO_SUCH_PORT"]
            opts.update(defaults) if opts[:port].nil?
            port = opts[:port]
            puts port.upcase
          end

          def run3(opts)
            opts[:port] ||= ENV["NO_SUCH_PORT"]
            opts.store(:port, "80") unless opts[:port]
            port = opts[:port]
            puts port.upcase
          end

          def run4(opts, q)
            opts[:port] ||= ENV["NO_SUCH_PORT"]
            unless opts[:port]
              opts[q] = "80"
            end
            port = opts[:port]
            puts port.upcase
          end
        end
        s = S.new
        s.run({}); s.run2({}, { port: "80" }); s.run3({}); s.run4({}, :port)
      RUBY
    end

    it "reports nothing on a shape without RBS" do
      source = <<~RUBY
        def run
          opts = { host: "a" }
          opts[:port] ||= ENV["NO_SUCH_PORT"]
          opts.store(:port, "80") unless opts[:port]
          port = opts[:port]
          puts port.upcase # 80
        end
        run
      RUBY
      expect(rows(source)).to be_empty
    end

    # Each method prints "80". The rows left are the ones the engine already drew before the floor.
    it "adds no report to the four conditional spellings" do
      rbs = <<~RBS.gsub(/^/, "  ")
        def run: (Hash[Symbol, untyped] opts) -> void
        def run2: (Hash[Symbol, untyped] opts, Hash[Symbol, untyped] defaults) -> void
        def run3: (Hash[Symbol, String] opts) -> void
        def run4: (Hash[Symbol, untyped] opts, Symbol q) -> void
      RBS
      expect(rows(spellings, rbs)).to eq([6, 13, 29].map { |line| [line, "call.possible-nil-receiver"] })
    end
  end

  describe "the true reports the write keeps" do
    it "reports a wrong method on a slot whose element is never nil" do
      source = <<~RUBY
        class S
          def run(h)
            h[:k] ||= 0
            h.merge!({ z: 1 })
            h[:k].upcase # NoMethodError
          end
        end
      RUBY
      expect(rows(source, "  def run: (Hash[Symbol, Integer] h) -> void\n"))
        .to eq([[5, "call.undefined-method"]])
    end

    ["h.merge!({ z: 1 })", "h.default = 3", "h.delete(:z)"].each do |write|
      it "reports a slot filled with nil after `#{write}`" do
        source = <<~RUBY
          class S
            def run(h)
              h[:k] ||= nil
              #{write}
              x = h[:k]
              x.succ # NoMethodError
            end
          end
        RUBY
        expect(rows(source, "  def run: (Hash[Symbol, Integer?] h) -> void\n").map(&:first)).to eq([6])
      end
    end
  end

  describe "a `[]=` call with no argument" do
    ["h.[]=()", "h.[]=(&blk)"].each do |write|
      # The call raises `ArgumentError`, so the read below it never runs; it answers as it did before the floor.
      it "drops the slot at `#{write}` and keeps the file's other reports" do
        source = <<~RUBY
          class S
            def run(h, &blk)
              h[:k] ||= 0
              #{write}
              x = h[:k]
              x.succ
            end

            def bad
              nil.succ # NoMethodError
            end
          end
        RUBY
        expect(rows(source, "  def run: (Hash[Symbol, Integer?] h) ?{ () -> void } -> void\n  def bad: () -> void\n"))
          .to eq([[4, "call.wrong-arity"], [6, "call.possible-nil-receiver"], [10, "call.undefined-method"]])
      end
    end
  end

  describe "a store on a Hash under a Range key" do
    it "floors the slot, since a Hash store moves no other element" do
      expect(outcome("h[r] = 1", "h[:k]", { "h" => "Hash[untyped, Integer?]", "r" => "Range[Integer]" }))
        .to eq(:floored) # 1
    end
  end
end
