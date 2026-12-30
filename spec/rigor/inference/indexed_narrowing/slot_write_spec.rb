# frozen_string_literal: true

require "spec_helper"

# Issue #4151 — a store or mutator on the receiver drops each `receiver[key]` narrowing. Where the write is not proven
# able to leave the slot empty or holding another element, the scope remembers that the slot was filled, and a local
# written from it takes the popped-element mark: its `nil` is withheld as diagnostic fuel and no type changes. Each
# example fills the slot, runs some code, reads the slot into a local and calls `succ` on it. The comment beside a row
# is what that last call does under Ruby.
RSpec.describe Rigor::Inference::IndexedNarrowing::SlotWrite, type: :runner do
  # The rows of the whole file, as `[line, rule]`.
  def rows(source, rbs = nil)
    sig = rbs ? { "s.rbs" => "class S\n#{rbs}end\n" } : {}
    analyze(source, sig: sig).diagnostics.reject { |d| d.severity == :info }.map { |d| [d.line, d.rule.to_s] }
  end

  # `:reported` (a `possible-nil-receiver` row) or `:withheld`, for a method that runs `body` and then, unless `body`
  # reads the slot itself, reads `slot` into `x` and calls `succ` on it.
  def outcome(body, slot: "h[:k]", read: true, **params)
    params = { h: "Hash[Symbol, Integer?]" }.merge(params)
    source = <<~RUBY
      class S
        def run(#{params.keys.join(', ')})
          #{body}
          #{"x = #{slot}\n    x.succ" if read}
        end

        def drop(o) = o.delete(:k)
        def work = nil
        def take(*) = nil
        def reset = @h = {}
        def wipe = @h.clear
      end
    RUBY
    signature = params.map { |name, type| "#{type} #{name}" }.join(", ")
    helpers = ["drop: (Hash[Symbol, Integer?])", "work: ()", "reset: ()", "wipe: ()", "take: (*untyped)"]
    rbs = ["run: (#{signature})", *helpers].map { |method| "  def #{method} -> void\n" }.join
    rows(source, rbs).any? { |_, rule| rule == "call.possible-nil-receiver" } ? :reported : :withheld
  end

  def dumped_after(write)
    source = "class S\n  def run(h)\n    h[:k] ||= 0\n    #{write}\n    x = h[:k]\n    Rigor.dump_type(x)\n  end\nend\n"
    signature = "class S\n  def run: (Hash[Symbol, Integer?] h) -> void\nend\n"
    diagnostics = analyze(source, sig: { "s.rbs" => signature }).diagnostics
    diagnostics.filter_map { |d| d.message[/\Adump_type: (.*)/, 1] }.fetch(0)
  end

  def after(write, **params) = outcome("h[:k] ||= 0\n    #{write}", **params)

  def after_on_array(write, **params)
    outcome("a[0] ||= 0\n    #{write}", slot: "a[0]", h: "Hash[Symbol, Integer?]", a: "Array[Integer?]", **params)
  end

  def self.title(expected) = expected == :reported ? "reports" : "withholds the `nil`"

  describe "a mutator on a Hash" do
    {
      "h.merge!({ z: 1 })" => :withheld, # 1
      "h.update(z: 1)" => :withheld, # 1
      "h.store(:z, 1)" => :withheld, # 1
      "h.default = 3" => :withheld, # 1
      "h.compare_by_identity" => :withheld, # 1
      "h.delete(:z)" => :withheld, # 1
      'h.delete("k")' => :withheld, # 1: the String is another key
      "h.delete(:k)" => :reported, # NoMethodError
      "h.compact!" => :withheld, # 1: `compact!` takes out `nil` values only
      "h.clear" => :reported, # NoMethodError
      "h.replace({})" => :reported, # NoMethodError
      "h.transform_values! { |v| v }" => :reported, # 1: `rewrites` alone, a kept false positive
      "h.transform_values! { nil }" => :reported, # NoMethodError
      "h.upcase!" => :reported, # NoMethodError: the table has no row, so the call floors the slot first
      # Known lost reports: a keyed or filling store is remembered whatever it writes (#4321).
      "h.merge!({ k: nil })" => :withheld, # NoMethodError
      "h.store(:k, nil)" => :withheld # NoMethodError
    }.each do |write, expected|
      it "#{title(expected)} after `#{write}`" do
        expect(after(write)).to eq(expected)
      end
    end

    # Under a writer no call spells, the slot reads the declared type again, not the value `||=` left.
    ["h.default ||= 3", "h.default, y = 3, 1"].each do |write|
      it "reads the declared type after `#{write}`" do
        expect(dumped_after(write)).to eq("Integer?")
      end
    end

    it "reports after a `delete` of a key that is not a literal" do
      expect(after("h.delete(z)", z: "Symbol")).to eq(:reported) # NoMethodError when z is :k
    end
  end

  # Issue #4356 — a plain store into a literal slot drops its narrowing; the slot is remembered as filled.
  describe "a store into a literal slot" do
    {
      "h[:k] = 1" => :withheld, # 2
      "h[:k] ||= 0\n    h[:k] = 1" => :withheld, # 2
      "h = h.dup\n    h[:k] = 1" => :withheld, # 2
      "h[:k], y = 1, 2" => :withheld, # 2
      "h[:k] = 1\n    h[:j] = nil" => :withheld, # 2
      "h[:k] = 1\n    h.merge!({ z: 1 })\n    h[:k] &&= 5" => :withheld, # 6
      "h[:k] &&= 5" => :reported, # NoMethodError
      "h[:k], y = nil, 2" => :reported, # NoMethodError
      "h[:k], y = v, 2" => :reported, # NoMethodError when v is nil
      "h[:k], y = (c ? 1 : nil), 1" => :reported, # NoMethodError when c is false
      "h[:k], y = s.index('q'), 1" => :reported, # NoMethodError when s has no q
      "h[:k], y = xs.pop, 1" => :reported, # NoMethodError when xs is empty
      "y, h[:k] = [1, v]" => :reported, # NoMethodError when v is nil
      "h[:k], h[:j] = h[:j], h[:k]" => :reported, # NoMethodError when :j is missing
      "for y, h[:k] in [[1]] do end" => :reported, # NoMethodError
      "h[:k] = nil" => :reported, # NoMethodError
      "h[:k] = v" => :reported, # NoMethodError when v is nil
      "h[:j] = 1" => :reported, # NoMethodError
      "h[:k] = 1\n    h[:k] = nil" => :reported, # NoMethodError
      "h[:k] = 1\n    h.delete(:k)" => :reported, # NoMethodError
      "h[:k] = 1\n    h[q] = nil" => :reported, # NoMethodError when q is :k
      "h[:k] = 1\n    [1].each { h.clear }" => :reported, # NoMethodError
      "h[:k] = 1\n    h = other" => :reported, # NoMethodError when `other` lacks the key
      "h[:k] = 1 if c" => :reported # NoMethodError when c is false
    }.each do |write, expected|
      it "#{title(expected)} after `#{write}`" do
        params = { q: "Symbol", v: "Integer?", c: "bool", s: "String", xs: "Array[Integer]",
                   other: "Hash[Symbol, Integer?]" }
        expect(outcome(write, **params)).to eq(expected)
      end
    end

    it "reports after a swap of Array slots, one of which may be `nil`" do
      body = "a[0] = 1\n    a[0], a[1] = a[1], a[0]"

      expect(outcome(body, slot: "a[0]", a: "Array[Integer?]")).to eq(:reported) # NoMethodError on a one-element `a`
    end

    it "withholds the `nil` of an Array slot stored to" do
      expect(outcome("a[0] = 1", slot: "a[0]", a: "Array[Integer?]")).to eq(:withheld) # 2
    end

    it "withholds the `nil` after a store to an instance variable, until a call may have emptied it" do
      body = "@h = h\n    @h[:k] = 1"

      expect(outcome(body, slot: "@h[:k]")).to eq(:withheld) # 2
      expect(outcome("#{body}\n    wipe", slot: "@h[:k]")).to eq(:reported) # NoMethodError
    end

    it "remembers nothing for a receiver whose `[]=` may keep something else" do
      combinator = Rigor::Type::Combinator
      element = combinator.union(combinator.nominal_of("Integer"), combinator.constant_of(nil))
      node = Prism.parse("h = nil\nh[:k] = 1\n").value.statements.body.last
      stored = lambda do |carrier|
        receiver = combinator.nominal_of(carrier, type_args: [combinator.nominal_of("Symbol"), element])
        scope = Rigor::Scope.empty.with_local(:h, receiver)
        described_class.stored_slot(scope, scope, %i[local h k], node, combinator.constant_of(1))
      end

      expect(stored.call("Hash").indexed_narrowing(:filled_local, :h, :k)).to eq(described_class::MARK)
      expect(stored.call("Box").indexed_narrowing(:filled_local, :h, :k)).to be_nil
    end

    it "reads the declared type, not the stored one" do
      source = "class S\n  def run(h)\n    h[:k] = 1\n    x = h[:k]\n    Rigor.dump_type(x)\n  end\nend\n"
      signature = "class S\n  def run: (Hash[Symbol, Integer?] h) -> void\nend\n"
      messages = analyze(source, sig: { "s.rbs" => signature }).diagnostics.map(&:message)

      expect(messages).to include("dump_type: Integer?")
    end
  end

  describe "a mutator on an Array" do
    {
      "a.push(1)" => :withheld, # 1
      "a << nil" => :withheld, # 1
      "a.concat([nil])" => :withheld, # 1
      "a.unshift(1)" => :reported, # 2: a kept false positive
      "a.prepend(nil)" => :reported, # NoMethodError
      "a.insert(0, nil)" => :reported, # NoMethodError
      "a.shift" => :reported, # NoMethodError
      "a.pop" => :reported, # NoMethodError
      "a.reverse!" => :reported, # 1 here; NoMethodError when a nil element lands on the slot
      "a.delete(5)" => :reported, # NoMethodError when the slot holds 5
      "a.compact!" => :reported, # 1 here; an earlier nil moves every later element down
      "a.push(1)\n    a.push(\"s\")\n    a.push(:t)" => :withheld, # 1: each widening rebinds `a`
      "a.fill(nil)" => :withheld # NoMethodError: a known lost report
    }.each do |write, expected|
      it "#{title(expected)} on an Array after `#{write}`" do
        expect(after_on_array(write)).to eq(expected)
      end
    end
  end

  describe "a store" do
    {
      "h[q] = 1" => :withheld, # 1
      "h[q] ||= 1" => :withheld, # 1
      "h[q] += 1" => :withheld, # 1
      "h[q] ||= v" => :reported, # 1: the stored type may be nil
      "h[q], y = 2, 1" => :withheld, # 1 or 3
      "h[q] = nil" => :reported, # NoMethodError when q is :k
      "h[q] = v" => :reported, # NoMethodError when q is :k and v is nil
      "h[q] &&= nil" => :reported, # NoMethodError when q is :k
      "h[q], y = nil, 1" => :reported # NoMethodError when q is :k
    }.each do |write, expected|
      it "#{title(expected)} after a store `#{write}`" do
        expect(after(write, q: "Symbol", v: "Integer?")).to eq(expected)
      end
    end

    it "withholds the `nil` after a store under a Range key on a Hash" do
      expect(outcome("h[:k] ||= 0\n    h[r] = 1", h: "Hash[untyped, Integer?]", r: "Range[Integer]"))
        .to eq(:withheld) # 1
    end

    {
      "a[i] = 1" => :withheld, # 1 or 2
      "a[-1] = 1" => :withheld, # 2
      "a[i] = nil" => :reported, # NoMethodError when i is 0
      "a[0, 2] = [1]" => :reported, # 2, but the splice moves every later element
      "a[r] = 1" => :reported, # as above
      "a[0..1] = 1" => :reported, # as above
      "a[*s] = 1" => :reported # as above
    }.each do |write, expected|
      it "#{title(expected)} after an Array store `#{write}`" do
        expect(after_on_array(write, i: "Integer", r: "Range[Integer]", s: "[Integer, Integer]")).to eq(expected)
      end
    end
  end

  # One example per way the module's documentation says a filled entry is kept or dropped.
  describe "the life of a filled entry" do
    let(:merged) { "h[:k] ||= 0\n    h.merge!({ z: 1 })" }

    it "is kept across a second write, a store under another key and a borrowing call" do
      body = "#{merged}\n    h.store(:y, 1)\n    h[:z] = 2\n    puts h\n    h.size"
      expect(outcome(body)).to eq(:withheld) # 1
    end

    it "is dropped by an emptying write" do
      expect(outcome("#{merged}\n    h.delete(:k)")).to eq(:reported) # NoMethodError
    end

    it "is dropped by a store into the slot" do
      expect(outcome("#{merged}\n    h[:k] = v", v: "Integer?")).to eq(:reported) # NoMethodError when v is nil
    end

    it "is dropped by a rebind of a local receiver" do
      expect(outcome("#{merged}\n    h = other", other: "Hash[Symbol, Integer?]")).to eq(:reported)
    end

    it "is dropped by a rebind of an instance-variable receiver" do
      body = "@h = h\n    @h[:k] ||= 0\n    @h.merge!({ z: 1 })\n    @h = other"
      expect(outcome(body, slot: "@h[:k]", other: "Hash[Symbol, Integer?]")).to eq(:reported)
    end

    # A call that receives a local receiver also floors the receiver's content, so the read below reports nothing
    # before and after this mark; the instance-variable and closure rows are where the entry's drop shows.
    it "is dropped by a call that may write an instance-variable receiver" do
      body = "@h = h\n    @h[:k] ||= 0\n    @h.merge!({ z: 1 })\n    reset"
      expect(outcome(body, slot: "@h[:k]")).to eq(:reported) # NoMethodError
    end

    ["[1].each { h.delete(:k) }", "[1].each { h.clear }", "[1].map { take(h.delete(:k)) }",
     "[1].each { h[:k] = nil }"].each do |block|
      it "is dropped by `#{block}`" do
        expect(outcome("#{merged}\n    #{block}")).to eq(:reported) # NoMethodError
      end
    end

    it "is kept across a block that only reads or fills the receiver" do
      expect(outcome("#{merged}\n    [1].each { puts h.size }\n    [1].each { h.merge!({ y: 1 }) }"))
        .to eq(:withheld) # 1
    end

    it "is dropped by a call of a closure that captures the receiver" do
      body = "f = -> { h.delete(:k) }\n    #{merged}\n    f.call"
      expect(outcome(body)).to eq(:reported) # NoMethodError
    end

    it "is kept across a block that empties another object" do
      body = "#{merged}\n    [1].each { g.clear }"
      expect(outcome(body, g: "Hash[Symbol, Integer?]")).to eq(:withheld) # 1
    end

    it "is kept across a `retry` whose arm does not name the receiver" do
      body = "#{merged}\n    begin\n      x = h[:k]\n      x.succ\n      work\n    rescue StandardError\n      " \
             "retry\n    end"
      expect(outcome(body, read: false)).to eq(:withheld) # 1
    end

    it "is kept by a join where only the `else` arm wrote the receiver" do
      body = "h[:k] ||= 0\n    if c\n    else\n      h.merge!({ z: 1 })\n    end"
      expect(outcome(body, c: "bool")).to eq(:withheld) # 1
    end

    it "is dropped by a join with an arm that fills the slot with a value that may be nil" do
      body = "if c\n      h[:k] ||= 0\n      h.merge!({ z: 1 })\n    else\n      h[:k] ||= v\n    end"
      expect(outcome(body, c: "bool", v: "Integer?")).to eq(:reported) # NoMethodError when v is nil
    end

    it "goes with the instance variables when a block rebinds `self`" do
      nominal = Rigor::Type::Combinator.nominal_of("Integer")
      scope = Rigor::Scope.empty.with_indexed_narrowing(:filled_ivar, :@h, :k, described_class::MARK)

      expect(scope.with_block_self_type(nominal).indexed_narrowing(:filled_ivar, :@h, :k)).to be_nil
    end

    it "is dropped by a write through an alias" do
      expect(outcome("g = h\n    #{merged}\n    g.delete(:k)")).to eq(:reported) # NoMethodError
    end

    it "is dropped by a loop back edge that may empty the slot" do
      body = "#{merged}\n    while c\n      x = h[:k]\n      x.succ\n      h.delete(:k)\n    end"
      expect(outcome(body, read: false, c: "bool")).to eq(:reported) # NoMethodError on the second pass
    end

    it "is dropped by a block's back edge that may empty the slot" do
      body = "#{merged}\n    3.times do\n      x = h[:k]\n      x.succ\n      h.delete(:k)\n    end"
      expect(outcome(body, read: false)).to eq(:reported) # NoMethodError on the second pass
    end

    it "is dropped at a loop's entry for an instance variable" do
      body = "@h = h\n    @h[:k] ||= 0\n    @h.merge!({ z: 1 })\n    while c\n      x = @h[:k]\n      x.succ\n      " \
             "reset\n    end"
      expect(outcome(body, read: false, c: "bool")).to eq(:reported) # NoMethodError on the second pass
    end

    it "is dropped at a repeating block's entry for an instance variable" do
      body = "@h = h\n    @h[:k] ||= 0\n    @h.merge!({ z: 1 })\n    " \
             "3.times do\n      x = @h[:k]\n      x.succ\n      reset\n    end"
      expect(outcome(body, read: false)).to eq(:reported) # NoMethodError on the second pass
    end

    it "is dropped at the entry of a repeating block that rebinds an outer local" do
      body = "@h = h\n    @h[:k] ||= 0\n    @h.merge!({ z: 1 })\n    x = 1\n    3.times do\n      x = @h[:k]\n      " \
             "x.succ\n      reset\n    end"
      expect(outcome(body, read: false)).to eq(:reported) # NoMethodError on the second pass
    end

    {
      "@h = {}" => "rebinds the instance variable",
      "@h[:k] = nil" => "stores into its slot",
      "@h[:k] &&= nil" => "compounds its slot"
    }.each do |write, what|
      it "is dropped past a block that #{what}" do
        source = <<~RUBY
          class S
            def initialize = @h = {}

            def run
              @h[:k] ||= 0
              @h.merge!({ z: 1 })
              [1].each { #{write} }
              x = @h[:k]
              x.succ # NoMethodError
            end
          end
        RUBY
        signature = "  @h: Hash[Symbol, Integer?]\n  def initialize: () -> void\n  def run: () -> void\n"

        expect(rows(source, signature)).to eq([[9, "call.possible-nil-receiver"]])
      end
    end

    it "is dropped at a repeating block's entry for a local the body names" do
      body = "#{merged}\n    2.times do\n      x = h[:k]\n      x.succ\n      h.tap { |o| o.clear }\n    end"
      expect(outcome(body, read: false)).to eq(:reported) # NoMethodError on the second pass
    end

    it "is not recorded for a slot a call has floored" do
      source = <<~RUBY
        class S
          def initialize = @h = {}
          def wipe = @h.clear

          def run
            @h[:k] ||= 0
            wipe
            @h.store(:z, 1)
            x = @h[:k]
            x.succ # NoMethodError
          end
        end
      RUBY
      signature = "  @h: Hash[Symbol, Integer?]\n  def initialize: () -> void\n  def wipe: () -> void\n  " \
                  "def run: () -> void\n"

      expect(rows(source, signature)).to eq([[10, "call.possible-nil-receiver"]])
    end

    it "takes with it a `key?` guard whose key is the written variable" do
      source = <<~RUBY
        MAP = { "a" => "x", "b" => "y" }.freeze

        class S
          def run(name)
            if MAP.key?(name)
              name[0, 1] += "z"
              v = MAP[name]
              v.upcase # NoMethodError: "z" names no key
            end
          end
        end
      RUBY

      expect(rows(source, "  def run: (String) -> void\n")).to eq([[8, "call.possible-nil-receiver"]])
    end

    it "is dropped by a raise edge that not every way into holds" do
      body = "#{merged}\n    begin\n      h.delete(:k)\n      work\n    rescue StandardError\n      " \
             "x = h[:k]\n      x.succ\n    end"
      expect(outcome(body, read: false)).to eq(:reported) # NoMethodError when `work` raises
    end

    it "is dropped by a `retry` edge that may empty the slot" do
      body = "#{merged}\n    begin\n      x = h[:k]\n      x.succ\n      work\n    rescue StandardError\n      " \
             "h.delete(:k)\n      retry\n    end"
      expect(outcome(body, read: false)).to eq(:reported) # NoMethodError after the retry
    end

    it "is dropped by a join with an arm that may empty the slot" do
      expect(outcome("#{merged}\n    h.delete(:k) if c", c: "bool")).to eq(:reported) # NoMethodError when c
    end

    it "is kept by a join with an arm that still narrows the slot" do
      expect(outcome("h[:k] ||= 0\n    h.merge!({ z: 1 }) if c", c: "bool")).to eq(:withheld) # 1
    end

    it "is dropped by a join with an arm that narrows the slot to a value that may be nil" do
      body = "h[:k] ||= 0\n    if c\n      h.merge!({ z: 1 })\n    else\n      h[:k] = v\n    end"
      expect(outcome(body, c: "bool", v: "Integer?")).to eq(:reported) # NoMethodError when v is nil
    end
  end

  describe "the slot is not recorded" do
    it "reports a slot filled with nil" do
      expect(outcome("h[:k] ||= nil\n    h.merge!({ z: 1 })")).to eq(:reported) # NoMethodError
    end

    it "reports a filling write on a union receiver one of whose classes may lose the slot" do
      union = "Hash[Integer, Integer?] | Array[Integer?]"
      expect(outcome("x[0] ||= 0\n    x.delete(1)", slot: "x[0]", x: union)).to eq(:reported)
    end

    # Asked of the invalidator directly: the evaluator forgets a union receiver's slots as it widens the receiver.
    { "Hash" => true, "Array" => false }.each do |second, filled|
      it "#{filled ? 'records' : 'drops'} the slot at a Range store on a `Hash` | `#{second}` receiver" do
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

        expect(post.indexed_narrowing(:local, :x, 0)).to be_nil
        expect(post.indexed_narrowing(:filled_local, :x, 0)).to eq(filled ? described_class::MARK : nil)
      end
    end
  end

  describe "what the mark leaves alone" do
    it "keeps the slot's type: a guard and a wrong method answer as on the declared element" do
      source = <<~RUBY
        class S
          def run(h)
            h[:k] ||= 0
            h.merge!({ z: 1 })
            x = h[:k]
            Rigor.dump_type(x)
          end
        end
      RUBY
      diagnostics = analyze(source, sig: { "s.rbs" => "class S\n  def run: (Hash[Symbol, Integer?] h) -> void\nend\n" })
                    .diagnostics
      expect(diagnostics.map(&:message)).to eq(["dump_type: Integer?"])
    end

    it "reports where the project defines `Hash#[]`, whose read is a call nothing models" do
      source = <<~RUBY
        class Hash
          alias_method :raw_get, :[]
          def [](key)
            return raw_get(key) unless key == :deep

            h = {}
            h[:k] ||= 0
            h.merge!({ z: 1 })
            return raw_get(key) if h.raw_get(:k) == 0

            h[:k]
          end
        end

        class S
          def run(h)
            h[:k] ||= 0
            h.merge!({ z: 1 })
            x = h[:k]
            x.succ
          end
        end
      RUBY
      expect(rows(source, "  def run: (Hash[Symbol, Integer?] h) -> void\n"))
        .to include([20, "call.possible-nil-receiver"])
    end

    it "reports under a `pre_eval:` reopen of `Hash#[]` (ADR-17)" do
      patches = Rigor::Inference::ProjectPatchedMethods
      entry = patches::Entry.new(class_name: "Hash", method_name: :[], kind: :instance,
                                 source_path: "patch.rb", source_line: 1)
      registry = patches.new(entries: [entry])
      nominal = Rigor::Type::Combinator.nominal_of("Hash")
      environment = Rigor::Environment.for_project(project_patched_methods: registry)
      scope = Rigor::Scope.empty(environment: environment).with_local(:h, nominal)
                          .with_indexed_narrowing(:filled_local, :h, :k, described_class::MARK)
      read = Prism.parse("h = nil\nh[:k]\n").value.statements.body.last

      unpatched = Rigor::Scope.empty.with_local(:h, nominal)
                              .with_indexed_narrowing(:filled_local, :h, :k, described_class::MARK)

      expect(described_class.filled_read?(read, scope)).to be(false)
      expect(described_class.filled_read?(read, unpatched)).to be(true)
    end

    it "remembers no stored slot under a `pre_eval:` reopen of `Hash#[]=` (ADR-17)" do
      patches = Rigor::Inference::ProjectPatchedMethods
      entry = patches::Entry.new(class_name: "Hash", method_name: :[]=, kind: :instance,
                                 source_path: "patch.rb", source_line: 1)
      environment = Rigor::Environment.for_project(project_patched_methods: patches.new(entries: [entry]))
      nominal = Rigor::Type::Combinator.nominal_of("Hash")
      patched = Rigor::Scope.empty(environment: environment).with_local(:h, nominal)
                            .with_indexed_narrowing(:filled_local, :h, :k, described_class::MARK)
      read = Prism.parse("h = nil\nh[:k]\n").value.statements.body.last

      expect(described_class.filled_read?(read, patched)).to be(false)
    end

    it "leaves another receiver's slots alone" do
      body = "h[:k] ||= 0\n    g[:z] ||= 0\n    h.merge!({ y: 1 })"
      # NoMethodError: only `g[:z]` was filled
      expect(outcome(body, slot: "h[:z]", g: "Hash[Symbol, Integer?]")).to eq(:reported)
    end
  end

  describe "the programs a floored slot reported" do
    # Every method here runs under Ruby without raising at the kind of call a floored slot reported.
    let(:programs) do
      <<~RUBY
        class S
            LW = { low: 1, high: 2 }.freeze

            def conv(v)
              case v
              when :low then 1
              when :high then 2
              end
            end

            def m0(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = h[:l]
              return unless x
              n = LW[x]
              n.succ
            end

            def m1(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = h[:l]
              return if x.nil?
              n = { low: 1, high: 2 }[x]
              n.succ
            end

            def m2(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = (h[:l] or :low)
              n = LW[x]
              n.succ
            end

            def m3(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = (h[:l] or raise)
              n = LW[x]
              n.succ
            end

            def m5(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              if (x = h[:l]) then n = LW[x]; n.succ end
            end

            def m6(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = h[:l]
              return unless x
              n = conv(x)
              n.succ
            end

            def m10(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = h[:l]
              n = { low: 1, high: 2, nil => 3 }[x]
              n.succ
            end

            def m14(h)
              h[:l] ||= 1
              h.merge!({ o: 1 })
              x = h[:l]
              x.foo if x.is_a?(String)
            end

            def m15(h)
              h[:l] ||= 1
              h.merge!({ o: 1 })
              x = h[:l]
              return unless x
              y = (1 if x)
              y.succ
            end

            def m32(h)
              h[:l] ||= 0
              h.merge!({ o: 1 })
              x = h[:l]
              return unless x
              n = { 0 => 1, 1 => 2 }[x]
              n.succ
            end

            def m33(a)
              a[0] ||= :low
              a << :high
              x = a[0]
              return unless x
              n = LW[x]
              n.succ
            end

            def m35(h)
              h[:l] ||= true
              h.merge!({ o: false })
              x = h[:l]
              return if x.nil?
              n = { true => 1, false => 2 }[x]
              n.succ
            end

            def n22(h)
              h[:l] ||= 1
              h.merge!({ o: 1 })
              x = h[:l]
              return unless x
              y = x.nil? ? nil : 2
              y.succ
            end

            def n24(h)
              h[:l] ||= 1
              h.merge!({ o: 1 })
              x = h[:l]
              return unless x
              y = 1
              y = nil unless x
              y.succ
            end

            def g1(h)
              h[:l] ||= :low
              h.merge!({ o: :high })
              x = h[:l]
              return 0 unless x

              LW[x]
            end
        end
      RUBY
    end

    let(:signatures) do
      <<~RBS.gsub(/^/, "  ")
        LW: { low: Integer, high: Integer }
        def m0: (Hash[Symbol, (:low | :high)?] h) -> void
        def m1: (Hash[Symbol, (:low | :high)?] h) -> void
        def m2: (Hash[Symbol, (:low | :high)?] h) -> void
        def m3: (Hash[Symbol, (:low | :high)?] h) -> void
        def m5: (Hash[Symbol, (:low | :high)?] h) -> void
        def m6: (Hash[Symbol, (:low | :high)?] h) -> void
        def m10: (Hash[Symbol, (:low | :high)?] h) -> void
        def m14: (Hash[Symbol, Integer?] h) -> void
        def m15: (Hash[Symbol, Integer?] h) -> void
        def m32: (Hash[Symbol, (0 | 1)?] h) -> void
        def m33: (Array[(:low | :high)?] a) -> void
        def m35: (Hash[Symbol, bool?] h) -> void
        def n22: (Hash[Symbol, Integer?] h) -> void
        def n24: (Hash[Symbol, Integer?] h) -> void
        def g1: (Hash[Symbol, (:low | :high)?] h) -> Integer
      RBS
    end

    it "adds no report to the programs a floored slot reported" do
      expect(rows(programs, signatures)).to be_empty
    end
  end

  describe "a `[]=` call with no argument" do
    ["h.[]=()", "h.[]=(&blk)"].each do |write|
      # The call raises `ArgumentError`, so the read below it never runs; it answers as it did before.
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
end
