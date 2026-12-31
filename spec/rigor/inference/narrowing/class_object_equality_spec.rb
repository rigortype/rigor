# frozen_string_literal: true

require "spec_helper"

# Issue #4360 — a local that holds a class or `nil`, compared with a class constant. The guard only takes away reports
# of that `nil`; the type of the local stays.
RSpec.describe Rigor::Inference::Narrowing::ClassObjectEquality, type: :runner do
  def sig
    <<~RBS
      class Pick
        def self.number: () -> singleton(Numeric)?
        def self.string: (singleton(String)) -> void
        def self.integer: (singleton(Integer)) -> void
        def self.pair: (singleton(String), Integer) -> void
      end

      MAYBE: singleton(String)?
    RBS
  end

  # `[line, rule]` for each `call.*` row of `source`.
  def reports(source, files: {}, sigs: {})
    result = analyze(source, files: files, sig: { "pick.rbs" => sig, **sigs })
    rows = result.diagnostics.select { |row| !files.key?(row.path) && row.rule.to_s.start_with?("call.") }
    rows.map { |row| [row.line, row.rule.delete_prefix("call.")] }.sort
  end

  describe "the report of a `nil` the guard rules out" do
    it "is gone where the guard holds, under each spelling and each place of the guard" do
      guards = ["k == String", "k.equal?(String)", "k.eql?(String)", "!(k != String)", "k == ::String",
                "k&.==(String)", "k == String && flag"]
      methods = guards.each_with_index.map do |guard, index|
        "def make#{index}(flag)\n  k = flag ? String : nil\n  k.new if #{guard}\n  if #{guard}\n    k.new\n  end\nend\n"
      end
      expect(reports("class Maker\n#{methods.join}end\n")).to eq([])
    end

    it "is gone after an early return, for a class of the project" do
      expect(reports(<<~RUBY)).to eq([])
        class Maker
          def go = 1

          def make(flag)
            k = flag ? Maker : nil
            return if k != Maker

            k.new.go
          end
        end
      RUBY
    end

    it "stays on the other edge and past the guard" do
      expect(reports(<<~RUBY)).to eq([[3, "possible-nil-receiver"], [4, "possible-nil-receiver"]])
        def make(flag)
          k = flag ? String : nil
          k.new unless k == String
          k.new
        end
      RUBY
    end

    it "is gone for a class below the one the type holds, and no report takes its place" do
      expect(reports("k = Pick.number\nk.new if k == Integer\nk.sqrt(4) if k == Integer\n")).to eq([])
    end

    it "is gone on an argument whose `nil` alone the parameter refuses" do
      rows = [[4, "argument-type-mismatch"], [5, "argument-type-mismatch"]]
      expect(reports(<<~RUBY)).to eq(rows)
        def pass(flag)
          k = flag ? String : nil
          Pick.string(k) if k == String
          Pick.integer(k) if k == String
          Pick.string(k) unless k == String
        end
      RUBY
    end

    it "stays on such an argument where the call is refused for a later one too" do
      source = <<~RUBY
        def pass(flag)
          k = flag ? String : nil
          return unless k == String
          Pick.pair(k, "3")
          Pick.pair(k, 3)
        end
      RUBY
      expect(reports(source)).to eq([[4, "argument-type-mismatch"]])
      # The row is the one about `k`, as without the guard, and none about `"3"` is added.
      messages = analyze(source, sig: { "pick.rbs" => sig }).diagnostics.map(&:message)
      expect(messages).to include(a_string_including("got singleton(String)?"))
    end

    it "stays in an `ensure` the failed guard runs, and goes under a guard of that clause" do
      expect(reports(<<~RUBY)).to eq([[7, "possible-nil-receiver"]])
        def make(flag)
          k = flag ? String : nil
          begin
            return unless k == String
            k.new
          ensure
            k.new
            k.new if k == String
          end
        end
      RUBY
    end

    it "is gone where each write runs before the guard, in a loop, a block or a retried `begin`" do
      expect(reports(<<~RUBY)).to eq([])
        def loops(flags)
          for flag in flags
            k = flag ? String : nil
            next unless k == String

            k.new
          end
          flags.each do |flag|
            kind = flag ? String : nil
            next unless kind == String

            kind.new
          end
          begin
            held = flags.first ? String : nil
            return unless held == String

            held.new
          rescue StandardError
            retry
          end
        end
      RUBY
    end

    # Each program writes the local, after the guard, a value of the type it already has.
    {
      "a later statement" => "k = flag ? String : nil\nk.new",
      "a block" => "flag.each { k.new; k = flag ? String : nil }",
      "a `&&=` in a block" => "flag.each { k.new; k &&= (flag ? String : nil) }",
      "a `||=` in a block" => "flag.each { k.new; k ||= (flag ? String : nil) }",
      "a nested block" => "flag.each { k.new; flag.each { k = flag ? String : nil } }",
      "a `for` body" => "for x in flag\nk.new\nk = x ? String : nil\nend",
      "a retried `begin`" => "begin\nk.new\nk = flag ? String : nil\nflag.go\nrescue\nretry\nend",
      "a lambda that calls itself" =>
        "l = -> { k = flag ? String : nil; next unless k == String; l.call; k.new }\nl.call",
      "a pattern" => "flag.each { k.new; flag.x => k }",
      "a repeated lambda" => "l = -> { k.new; k = flag ? String : nil }\nl.call\nl.call"
    }.each do |place, body|
      it "stays where #{place} writes the local again" do
        source = "def make(flag)\nk = flag ? String : nil\nreturn unless k == String\n#{body}\nend\n"
        expect(reports(source).map(&:last)).to eq(["possible-nil-receiver"])
      end
    end

    it "stays where a `+=` in a block writes the local again" do
      sums = <<~RBS
        class Oj
          def self.+: (untyped) -> singleton(Oj)?
        end
        class NilClass
          def +: (untyped) -> singleton(Oj)?
        end
      RBS
      expect(reports(<<~RUBY, sigs: { "oj.rbs" => sums })).to eq([[4, "possible-nil-receiver"]])
        def make(flag)
          k = flag ? Oj : nil
          return unless k == Oj
          flag.each { k.new; k += 1 }
        end
      RUBY
    end

    it "stays where the statement a modifier guards writes the local" do
      expect(reports(<<~RUBY)).to eq([[4, "possible-nil-receiver"]])
        def make(flags)
          k = flags ? String : nil
          (for flag in flags
            k.new
            k = flag ? String : nil
          end) if k == String
        end
      RUBY
    end

    it "is gone where the condition writes the local before it compares it" do
      expect(reports(<<~RUBY)).to eq([])
        def make(flag)
          if (k = flag ? String : nil; k == String)
            k.new
          end
        end
      RUBY
    end

    it "stays under a constant a signature lets be `nil`" do
      expect(reports("k = rand > 0.5 ? String : nil\nk.new if k == MAYBE\n")).to eq([[2, "possible-nil-receiver"]])
    end

    it "stays where a `binding` may write the local" do
      expect(reports(<<~RUBY)).to eq([[5, "possible-nil-receiver"]])
        def make(flag)
          k = flag ? String : nil
          return unless k == String
          binding.local_variable_set(:k, nil)
          k.new
        end
      RUBY
    end

    it "stays where the constant is the receiver, whose class may define `==`" do
      expect(reports(<<~RUBY)).to eq([[6, "possible-nil-receiver"]])
        class Maker
          def self.==(other) = other.nil? || super

          def make(flag)
            k = flag ? Maker : nil
            k.new if Maker == k
          end
        end
      RUBY
    end

    it "stays under a constant the project assigns, which may be `nil`" do
      rows = [4, 5, 6].map { |line| [line, "possible-nil-receiver"] }
      expect(reports(<<~RUBY)).to eq(rows)
        def make(flag)
          k = flag ? String : nil
          kind = nil
          k.new if k == EMPTY
          k.new if k == ALIAS
          k.new if k == kind
        end
        EMPTY = nil
        ALIAS = String
      RUBY
    end

    ["String ||= nil", "String &&= nil", "Object::String ||= nil"].each do |write|
      it "stays under a class name that another file writes by `#{write}`" do
        source = "def make(flag)\n  k = flag ? String : nil\n  k.new if k == String\nend\n"
        expect(reports(source, files: { "other.rb" => "#{write}\n" })).to eq([[3, "possible-nil-receiver"]])
      end
    end

    { "==" => "module Kernel", "eql?" => "module Kernel", "equal?" => "class BasicObject",
      "!=" => "class BasicObject" }.each do |name, owner|
      it "stays under `#{name}` where the project redefines it in `#{owner}`" do
        other = "#{owner}\n  def #{name}(other) = true\nend\n"
        guard = name == "!=" ? "unless k != String" : "if k.#{name}(String)"
        source = "def make(flag)\n  k = flag ? String : nil\n  k.new #{guard}\nend\n"
        expect(reports(source, files: { "other.rb" => other })).to eq([[3, "possible-nil-receiver"]])
      end
    end

    it "stays under a class name that another file also assigns" do
      expect(reports(<<~RUBY, files: { "other.rb" => "String = nil unless defined?(String)\n" }))
        def make(flag)
          k = flag ? String : nil
          k.new if k == String
        end
      RUBY
        .to eq([[3, "possible-nil-receiver"]])
    end

    it "stays under a call that is not the plain comparison" do
      expect(reports(<<~RUBY)).to eq([[3, "possible-nil-receiver"], [4, "possible-nil-receiver"]])
        def make(flag)
          k = flag ? String : nil
          k.new if k.equal?(String) { 1 }
          k.new unless k&.!=(String)
        end
      RUBY
    end

    {
      "`NilClass`" => "class NilClass\n  def ==(other) = true\nend\n",
      "`Object`" => "class Object\n  def ==(other) = true\nend\n",
      "a module `NilClass` includes" => "module Eq\n  def ==(other) = true\nend\nclass NilClass\n  prepend Eq\nend\n",
      "an unnamed module" => "class NilClass\n  prepend(Module.new { def ==(other) = true })\nend\n",
      "a module `Object` includes" => "module Eq\n  def ==(other) = true\nend\nclass Object\n  prepend Eq\nend\n",
      "a `class_eval`" => "NilClass.class_eval { def ==(other) = true }\n",
      "a `define_method`" => "NilClass.send(:define_method, :==) { |other| true }\n",
      "a computed name" => "class NilClass\n  define_method(ENV.fetch('OP')) { |other| true }\nend\n"
    }.each do |owner, source|
      it "stays where the project gives `nil` another `==` in #{owner}" do
        rows = [[3, "possible-nil-receiver"], [4, "possible-nil-receiver"]]
        expect(reports(<<~RUBY, files: { "other.rb" => source })).to eq(rows)
          def make(flag)
            k = flag ? String : nil
            k.new if k == String
            k.new unless k != String
          end
        RUBY
      end
    end

    it "stays where a signature gives `NilClass` its own `==`" do
      rbs = "class NilClass\n  def ==: (untyped) -> bool\nend\n"
      result = analyze("k = rand > 1 ? String : nil\nk.new if k == String\n", sig: { "nil.rbs" => rbs })
      expect(result.diagnostics.map(&:rule)).to include("call.possible-nil-receiver")
    end
  end

  # A binder no mark records may give `String` another class, whose `shout` and `sqrt` Ruby then runs. The guard must
  # not turn a silent union into a reported `singleton(String)`.
  {
    "no binder" => "",
    "a computed `const_set`" => %(Object.send("const" + "_set", :String, Class.new(IO))\n),
    "a `const_set` on an unnamed receiver" => %([Object].first.send("const" + "_set", :String, Class.new(IO))\n)
  }.each do |binder, source|
    it "adds no report on what the guard leaves, under #{binder}" do
      expect(reports(<<~RUBY, files: { "other.rb" => source })).to eq([])
        def make(flag)
          k = flag ? String : nil
          k.shout if k == String
          c = flag ? Integer : String
          c.sqrt(4) if c == String
        end
      RUBY
    end
  end
end
