# frozen_string_literal: true

require "spec_helper"

# Issue #3540 — a call whose result is its receiver (`b = a.to_ary`, `b = a.each { }`) or one of its arguments
# (`b = h.fetch(:k, a)`, `b = Array(a)`) makes `b` a second name for `a`'s object, so a later write through `b` must
# floor `a`'s literal. Only `tap itself freeze to_a to_h to_s` were read so; every other such call left `a`'s fold
# stale. The table is `CalleeWriteCensus::RECEIVER_RESULTS` / `ARGUMENT_RESULTS`, which the alias floor reads too,
# and `spec/rigor/inference/callee_write_census_receiver_results_spec.rb` pins it against Ruby. Every body below runs
# clean under Ruby 4.0.5 and prints the receiver's own element.
RSpec.describe "a call that answers its receiver or an argument aliases it (#3540)", type: :runner do
  def findings(source)
    analyze(source).diagnostics.reject { |d| d.severity == :info }.map(&:qualified_rule)
  end

  def dumped(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  it "reports a read of the literal itself (the control that the rule is live)" do
    expect(findings("def m; a = [1]; a.last.bytesize; end\n")).to eq(["call.undefined-method"])
  end

  # The issue's fixtures, and the receiver results the oracle adds on each class.
  {
    "to_ary" => "a = [1]; b = a.to_ary; b << 's'; a.last.bytesize",
    "each with a block" => "a = [1]; b = a.each { }; b << 's'; a.last.bytesize",
    "each with a block argument" => "a = [1]; pr = proc { }; b = a.each(&pr); b << 's'; a.last.bytesize",
    "product with a block" => "a = [1]; b = a.product([2]) { }; b << 's'; a.last.bytesize",
    "product without arguments, with a block" => "a = [1]; b = a.product { }; b << 's'; a.last.bytesize",
    "combination with a block" => "a = [1]; b = a.combination(1) { }; b << 's'; a.last.bytesize",
    "each_with_index with a block" => "a = [1]; b = a.each_with_index { }; b << 's'; a.last.bytesize",
    "each_slice with a block" => "a = [1]; b = a.each_slice(1) { }; b << 's'; a.last.bytesize",
    "each_cons with a block" => "a = [1]; b = a.each_cons(1) { }; b << 's'; a.last.bytesize",
    "reverse_each with a block" => "a = [1]; b = a.reverse_each { }; b << 's'; a.last.bytesize",
    "deconstruct" => "a = [1]; b = a.deconstruct; b << 's'; a.last.bytesize",
    "to_hash" => "h = { a: 1 }; g = h.to_hash; g[:a] = 's'; h[:a].bytesize",
    "Hash#each_pair with a block" => "h = { a: 1 }; g = h.each_pair { }; g[:a] = 's'; h[:a].bytesize",
    "Hash#deconstruct_keys" => "h = { a: 1 }; g = h.deconstruct_keys(nil); g[:a] = 's'; h[:a].bytesize",
    # Argument results.
    "Hash#fetch's default" => "a = [1]; b = {}.fetch(:k, a); b << 's'; a.last.bytesize",
    "Array#fetch's default" => "a = [1]; b = [].fetch(3, a); b << 's'; a.last.bytesize",
    "Kernel#Array" => "a = [1]; b = Array(a); b << 's'; a.last.bytesize",
    "Array.try_convert" => "a = [1]; b = Array.try_convert(a); b << 's'; a.last.bytesize",
    "sum's initial value on an empty receiver" => "a = [1]; b = [].sum(a); b << 's'; a.last.bytesize",
    "each_with_object's memo" => "a = [1]; b = [3].each_with_object(a) { }; b << 's'; a.last.bytesize",
    "tally's target hash" => "h = { a: 1 }; g = [].tally(h); g[:a] = 's'; h[:a].bytesize"
  }.each do |label, body|
    it "stays silent after a write through #{label}" do
      expect(findings("def m; #{body}; end\n")).to eq([])
    end
  end

  # A Set and a String fold a condition rather than report a method.
  describe "on a Set or a String" do
    {
      "Set#to_set" => "s = Set[1]; t = s.to_set; t << 's'; s.include?('s') ? 1 : 2",
      "Set#each with a block" => "s = Set[1]; t = s.each { }; t << 's'; s.include?('s') ? 1 : 2",
      "String#+@ on an unfrozen String" => "s = +'ab'; t = +s; t << 'c'; s.size == 3 ? 1 : 2",
      "String#to_str" => "s = +'ab'; t = s.to_str; t << 'c'; s.size == 3 ? 1 : 2",
      "String#each_char with a block" => "s = +'ab'; t = s.each_char { }; t << 'c'; s.size == 3 ? 1 : 2"
    }.each do |label, body|
      it "folds no condition after a write through #{label}" do
        expect(findings("def m; #{body}; end\n")).to eq([])
      end
    end
  end

  # A callee that writes its parameter through a receiver result: the census reads the parameter as written through
  # `x.to_ary`, as it did before #3540, since it counts a write to a part of the parameter too. Guards.
  {
    "a receiver result" => "def poke(x) = x.to_ary << 's'",
    "a block-form receiver result" => "def poke(x) = x.each { } << 's'"
  }.each do |label, callee|
    it "stays silent after a callee writes its parameter through #{label}" do
      expect(findings("#{callee}\ndef m; a = [1]; poke(a); a.last.bytesize; end\n")).to eq([])
    end
  end

  # Known limit. The callee write census reads no new receiver or argument result: a parameter it reads as written
  # takes the caller's precise floor, and through a may-alias that put a finding on correct code (the next example).
  # So a callee that hands a receiver result on to a writing helper, or writes an argument result, still reports where
  # Ruby's write reached the caller's object. Flip these when the census has a gradual channel for a may-alias.
  {
    "an argument result" => "def poke(x) = {}.fetch(:k, x) << 's'",
    "a receiver result it hands on" => "def helper(y) = y << 's'\ndef poke(x); other = x.to_ary; helper(other); end",
    "a block-form receiver result it hands on" => "def helper(y) = y << 's'\ndef poke(x) = helper(x.each { })"
  }.each do |label, callee|
    it "still reports after a callee writes its parameter through #{label}" do
      expect(findings("#{callee}\ndef m; a = [1]; poke(a); a.last.bytesize; end\n")).to eq(["call.undefined-method"])
    end
  end

  it "reports nothing when a callee hands a copy made by capitalize to a writing helper" do
    source = <<~RUBY
      def helper(y) = y << "!"
      def poke(x) = helper(x.capitalize)
      def m; name = +"world"; poke(name); f = name[0]; f.upcase; end
    RUBY
    expect(findings(source)).to eq([])
  end

  # A link the scan reads by a call's name alone is a may-alias: the call may answer a new object. Its target floors
  # only gradually, never to a precise answer a read can report on: no optional-key Hash shape after a remover, no
  # literal String floored to `String`. Each body runs to its end under Ruby. (Review round 1 of #3594.)
  describe "a may-alias" do
    {
      "a capitalized copy under the magic comment" =>
        "# frozen_string_literal: true\ndef m; name = 'world'; title = name.capitalize; title << '!'; " \
        "first = name[0]; first.upcase; end\n",
      "a capitalized copy of a chilled literal" =>
        "def m; name = 'world'; title = name.capitalize; title << '!'; first = name[0]; first.upcase; end\n",
      "+@ on a chilled literal, read by index" => "def m; s = 'ab'; t = +s; t << 'c'; c = s[0]; c.upcase; end\n",
      "+@ on a chilled literal, read by search" => "def m; s = 'ab'; t = +s; t << 'c'; i = s.index('b'); i + 1; end\n",
      "a project each under a project remover" =>
        "class Box; def each = { a: 'x' }; def delete(_) = nil; end\n" \
        "def m; box = Box.new; b = box.each { }; box.delete(:zz); v = b[:a]; v.upcase; end\n",
      "to_hash of a parameter under a remover" =>
        "def m(reg); snapshot = reg.to_hash; reg.delete(:port); host = snapshot[:host]; host.upcase; end\n" \
        "m({ host: 'h', port: 1 })\n",
      "to_set of a Hash under clear" => "def m; h = { a: 'x' }; s = h.to_set; s.clear; v = h[:a]; v.upcase; end\n",
      "a reduce memo under a remover" =>
        "def m(list); defaults = { host: 'h', password: 'p' }; merged = list.reduce(defaults) { |m, e| m.merge(e) }; " \
        "merged.delete(:password); host = defaults[:host]; host.upcase; end\n",
      "a fetch default under a remover" =>
        "def m(opts); defaults = { host: 'h', password: 'p' }; cfg = opts.fetch(:db, defaults); " \
        "cfg.delete(:password); host = defaults[:host]; host.upcase; end\n",
      "a true alias through each_pair, another key removed" =>
        "def m; h = { a: 'x', b: 'y' }; g = h.each_pair { }; g.delete(:b); v = h[:a]; v.upcase; end\n",
      "a capitalized copy held by an ivar" =>
        "def m; s = 'ab'; @k = s.capitalize; @k << '!'; c = s[0]; c.upcase; end\n",
      "+@ on a chilled literal handed to a writing callee" =>
        "def poke(x) = x << '!'\ndef m; s = 'ab'; t = +s; poke(t); c = s[0]; c.upcase; end\n",
      "a project to_h under a project clear" =>
        "class Box2; def to_h = { a: 'x' }; def clear = nil; end\n" \
        "def m; box = Box2.new; b = box.to_h; box.clear; v = b[:a]; v.upcase; end\n"
    }.each do |label, source|
      it "reports nothing after a write through #{label}" do
        expect(findings(source)).to eq([])
      end
    end

    # The control: a plain copy is a certain alias, which keeps the optional-key shape, so a read of the key the
    # remover took still reports, as Ruby raises.
    it "still reports a removed key read through a plain copy" do
      expect(findings("def m; h = { a: 'x' }; g = h; g.delete(:a); v = h[:a]; v.upcase; end\n"))
        .to eq(["call.possible-nil-receiver"])
    end

    # The holder-call path: `grow` mutates the ivar holding the may-alias, and `s` floors only gradually.
    it "reports nothing after a self call mutates the ivar holding +@ of a chilled literal" do
      source = <<~RUBY
        # frozen_string_literal: true
        class Me
          def initialize = @kept = nil
          def grow = @kept << "!"
          def run; s = "ab"; @kept = +s; grow; c = s[0]; c.upcase; end
          def run2; s = "ab"; t = +s; @kept = t; grow; c = s[0]; c.upcase; end
        end
      RUBY
      expect(findings(source)).to eq([])
    end

    it "still reports a removed key read through an ivar holding a plain copy" do
      expect(findings("def m; h = { a: 'x' }; @k = h; @k.delete(:a); v = h[:a]; v.upcase; end\n"))
        .to eq(["call.possible-nil-receiver"])
    end

    # Known limit, the precision the rule costs: `a.to_set` is a new Set, so Ruby raises on `a.last.bytesize`, but the
    # write through the may-alias floors `a` gradually and the finding is lost.
    it "loses a finding where the may-alias was a new object" do
      expect(findings("def m; a = [1]; s = a.to_set; s << 'x'; a.last.bytesize; end\n")).to eq([])
    end
  end

  # Ruby 4.0.5: `+s` answers `s` itself when `s` is not frozen, and a new String when it is (a chilled literal
  # included). The table reads `+@` as the receiver either way, so a frozen receiver is floored too: no finding, only
  # less precision (the PR's Known limits).
  {
    "a frozen literal under the magic comment" =>
      "# frozen_string_literal: true\ndef m; s = 'ab'; t = +s; t << 'c'; s.size == 3 ? 1 : 2; end\n",
    "an unfrozen copy under the magic comment" =>
      "# frozen_string_literal: true\ndef m; s = +'ab'; t = +s; t << 'c'; s.size == 3 ? 1 : 2; end\n",
    "a chilled literal" => "def m; s = 'ab'; t = +s; t << 'c'; s.size == 3 ? 1 : 2; end\n",
    "an explicitly frozen String" => "def m; s = 'ab'.freeze; t = +s; t << 'c'; s.size == 3 ? 1 : 2; end\n"
  }.each do |label, source|
    it "reports nothing for +@ on #{label}" do
      expect(findings(source)).to eq([])
    end
  end

  # Without a block each of these answers a new Enumerator, so `b` is no second name for `a`: the alias is recorded
  # only for the block form, and `a` keeps its literal. Guards: an Enumerator has no shape mutator for an alias to
  # floor through, so these hold either way; `.receiver_result?`'s unit spec pins the block check itself.
  describe "the blockless form" do
    %w[each product([2]) combination(1) each_with_index each_slice(1)].each do |call|
      it "keeps the receiver's literal after a write through a blockless #{call}" do
        expect(dumped("def m; a = [1]; b = a.#{call}; b.next; dump_type(a); end")).to eq(["[1]"])
      end
    end
  end

  # The scan reads a call's name, not its receiver's class: a project class's own `each` that answers something else
  # is read as answering its receiver too, as a project `to_a` always was. That records an alias where none exists,
  # which only floors more; it puts no finding on correct code.
  it "reports nothing when a project class's each answers another object" do
    source = <<~RUBY
      class Box
        def initialize = @items = [1]
        def each = [9]
        def push(_value) = self
      end

      def m
        box = Box.new
        b = box.each { }
        box.push(1)
        b.first.fdiv(2)
      end
    RUBY
    expect(findings(source)).to eq([])
  end

  # Known limit, pinned so a type-aware reading shows up here: Ruby's `b` stays `[9]`, and a receiver-class check would
  # keep it so. Flip to `["[9]"]` when the scan learns the receiver's class.
  it "floors a project class's each result after a mutator on the receiver" do
    source = <<~RUBY
      class Box
        def each = [9]
        def push(_value) = self
      end

      def m
        box = Box.new
        b = box.each { }
        box.push(1)
        dump_type(b)
      end
    RUBY
    expect(dumped(source)).to eq(["Array[9 | Dynamic[top]]"])
  end

  it "keeps a literal when the receiver result is only read" do
    expect(dumped("def m; a = [1]; b = a.to_ary; b.size; dump_type(a); end")).to eq(["[1]"])
  end
end
