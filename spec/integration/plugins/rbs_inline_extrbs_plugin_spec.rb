# frozen_string_literal: true

# Issue #1073 / ADR-112 WD1–WD2 — `# @extrbs` comment lines read as a type source by the bundled `rigor-rbs-inline`
# plugin. Each fact attaches to the synthesized member as the `%a{rigor:v1:…}` annotation that says the same thing,
# so the call site and the method body read it as they read one written in `.rbs`.
#
# ADR-141 WD6 — the synthesis examples run on both readers (`gem`, `builtin`), so the built-in reader is held to the
# gem reader's rulings line by line. Where the two render the same fact differently, {#skeleton} says how.

require "spec_helper"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"

RSpec.describe "plugins/rigor-rbs-inline: `# @extrbs` comments (#1073)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RbsInline }
  let(:reader) { :gem }

  def synthesize(source)
    Dir.mktmpdir("rigor-rbs-inline-extrbs-") do |dir|
      path = File.join(dir, "subject.rb")
      File.write(path, source)
      Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: false, reader: reader).call(path)
    end
  end

  # The parameter list a member renders with when no slot of it is declared: the gem writes each parameter
  # `untyped`, the built-in reader the untyped `(?)`. The engine reads either off the `def` itself.
  def skeleton(params)
    reader == :gem ? "(#{params})" : "(?)"
  end

  def self.on_both_readers(&)
    %i[gem builtin].each do |each_reader|
      context "with the #{each_reader} reader" do
        let(:reader) { each_reader }

        class_exec(&)
      end
    end
  end

  # The synthesized RBS without the comment lines the gem's writer echoes above each member.
  def rbs_of(outcome)
    text = outcome.is_a?(Array) ? outcome[1] : outcome
    text.lines.grep_v(/\A\s*#/).join
  end

  def notices_of(outcome)
    outcome.is_a?(Array) ? outcome[2] : []
  end

  def messages(result, rule)
    result.diagnostics.select { |d| d.qualified_rule == rule }.map(&:message)
  end

  # The probe rows X and Y of docs/notes/20260912-inline-refinement-carrier-probe.md, plus the standalone form.
  describe "the return position" do
    {
      "standalone" => ["# @extrbs return: non-empty-string"],
      "row X: above `# @rbs return: String`" => ["# @extrbs return: non-empty-string", "# @rbs return: String"],
      "row X: above `#: () -> String`" => ["# @extrbs return: non-empty-string", "#: () -> String"],
      "row Y: below `#: () -> String`" => ["#: () -> String", "# @extrbs return: non-empty-string"]
    }.each do |label, comment_lines|
      it "types the call site as the refinement (#{label})" do
        comments = comment_lines.map { |line| "  #{line}\n" }.join
        result = run_plugin(source: <<~RUBY)
          require "rigor/testing"

          class Probe
          #{comments}  def name = "x"
          end

          Rigor.assert_type("non-empty-string", Probe.new.name)
        RUBY

        expect(result.diagnostics.map(&:message)).to be_empty
      end

      on_both_readers do
        it "keeps the plain `() -> String` beside the annotation (#{label})" do
          comments = comment_lines.map { |line| "  #{line}\n" }.join
          outcome = synthesize("class Probe\n#{comments}  def name = \"x\"\nend\n")

          expect(rbs_of(outcome)).to match(/%a\{rigor:v1:return: non-empty-string\}\n  def name: \(\) -> String/)
          expect(notices_of(outcome)).to be_empty
        end
      end
    end

    it "types the call site and narrows a parameter on the built-in reader too (ADR-141)" do
      result = run_plugin(
        source: <<~RUBY,
          require "rigor/testing"

          class Probe
            # @extrbs return: non-empty-string
            def name = "x"

            # @extrbs f: finite-float
            def g(f)
              Rigor.assert_type("finite-float", f)
              f
            end
          end

          Rigor.assert_type("non-empty-string", Probe.new.name)
          Probe.new.g(Float::NAN)
        RUBY
        plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => "builtin" } }
      )

      expect(messages(result, "assert.type-mismatch")).to be_empty
      expect(messages(result, "call.argument-type-mismatch").join).to include("finite-float")
    end

    it "checks the body against the refinement" do
      result = run_plugin(source: <<~RUBY)
        class Probe
          # @extrbs return: non-empty-string
          # @rbs return: String
          def name = 1
        end
      RUBY

      expect(messages(result, "def.return-type-mismatch").join).to include("declared non-empty-string")
    end

    it "lets the neighbouring `@rbs` still bind the slots the `@extrbs` line does not state" do
      result = run_plugin(source: <<~RUBY)
        class Probe
          # @extrbs f: finite-float
          # @rbs return: String
          def g(f) = 1
        end
      RUBY

      expect(messages(result, "def.return-type-mismatch").join).to include("declared String")
    end
  end

  describe "a parameter position" do
    ["# @extrbs f: finite-float", "# @extrbs f: finite-float\n  # @rbs f: Float"].each do |comments|
      it "narrows the parameter in the body and at the call site (#{comments.lines.size} line(s))" do
        result = run_plugin(source: <<~RUBY)
          require "rigor/testing"

          class Probe
            #{comments}
            def g(f)
              Rigor.assert_type("finite-float", f)
              f
            end
          end

          Probe.new.g(Float::NAN)
        RUBY

        expect(messages(result, "assert.type-mismatch")).to be_empty
        expect(messages(result, "call.argument-type-mismatch").join).to include("finite-float")
      end
    end

    on_both_readers do
      it "declares a plain-RBS `@extrbs` as `@rbs` would, with no diagnostic" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs order: :asc | :desc
            def h(order) = order
          end
        RUBY

        expect(rbs_of(outcome)).to include("def h: (:asc | :desc order) -> untyped")
        expect(rbs_of(outcome)).not_to include("rigor:v1:param")
        expect(notices_of(outcome)).to be_empty
      end
    end

    it "declares a plain relative class name through RBS, which resolves it in the member's nesting" do
      result = run_plugin(source: <<~RUBY)
        module Outer
          class Inner; end

          class User
            # @extrbs value: Inner
            def take(value) = value
          end
        end

        Outer::User.new.take(Outer::Inner.new)
      RUBY

      expect(result.diagnostics.map(&:message)).to be_empty
    end
  end

  # Review round 1, S1: a plain payload beside a neighbour for the same slot is not read by either route. Attached
  # as the annotation its names resolved from the top level, a type variable read as a class, and a wider type
  # overrode a narrower one, each an error on correct code.
  describe "a plain payload beside an `@rbs` / `#:` for the same slot" do
    {
      "a relative class name" => <<~RUBY,
        module Outer
          class Inner; end

          class User
            # @extrbs value: Inner
            # @rbs value: Inner
            def take(value) = value
          end
        end

        Outer::User.new.take(Outer::Inner.new)
      RUBY
      "a type variable" => <<~RUBY,
        # @rbs generic T
        class Box
          # @extrbs value: T
          #: (T value) -> T
          def put(value) = value
        end

        Box.new.put(1)
      RUBY
      "a type wider than the neighbour" => <<~RUBY
        class Counter
          # @extrbs n: Numeric
          # @rbs n: Integer
          def half(n) = n.even?
        end

        Counter.new.half(2)
      RUBY
    }.each do |label, source|
      it "is not read, and the neighbour binds (#{label})" do
        # `@rbs generic` stands the file down on the built-in reader, the default (ADR-141 WD3 guard 5).
        entry = { "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } } if label == "a type variable"
        result = run_plugin(source: source, plugin_entry: entry)

        rows = result.diagnostics.reject { |d| d.qualified_rule == "source-rbs-annotation-not-honoured" }
        expect(rows.map(&:message)).to be_empty
        notices = messages(result, "source-rbs-annotation-not-honoured")
        expect(notices.size).to eq(1)
        expect(notices.first).to include("plain RBS beside an `@rbs` / `#:` line", "the neighbour binds", "#1075")
      end
    end

    on_both_readers do
      it "is not read beside a trailing `#:` return either" do
        outcome = synthesize("class Probe\n  # @extrbs return: Symbol\n  def name = :a #: Symbol\nend\n")

        # The built-in reader does not read an endless `def`'s trailing `#:` (ADR-141 WD3 guard 4), so nothing binds.
        neighbour = reader == :gem ? "the neighbour binds" : "which the built-in inline-RBS reader does not read either"
        expect(notices_of(outcome).join).to include(neighbour)
      end

      it "is not read beside a trailing `#:` return on a `def … end` either" do
        outcome = synthesize("class Probe\n  # @extrbs return: Integer\n  def name #: Symbol\n    :a\n  end\nend\n")

        expect(rbs_of(outcome)).to include("def name: () -> Symbol")
        expect(notices_of(outcome).join).to include("the neighbour binds")
      end
    end

    # The built-in parser does not read a trailing `#:` on an endless `def` (ADR-141 WD3 guard 4), so the return is
    # left to inference rather than declared from the refinement over the line the author wrote.
    context "with the builtin reader" do
      let(:reader) { :builtin }

      it "attaches a refinement beside an endless `def`'s trailing `#:`, and declares no return over it" do
        outcome = synthesize("class Probe\n  # @extrbs return: non-empty-string\n  def name = \"x\" #: Integer\nend\n")

        expect(rbs_of(outcome)).to include("%a{rigor:v1:return: non-empty-string}", "def name: (?) -> untyped")
        expect(rbs_of(outcome)).to include("%a{rigor:v1:inferred-return}")
        expect(notices_of(outcome).join).to include("annotates an endless `def`")
      end
    end

    it "still attaches a refinement beside a trailing `#:` return, and declares no erasure over it" do
      outcome = synthesize("class Probe\n  # @extrbs return: non-empty-string\n  def name = \"x\" #: String\nend\n")

      expect(rbs_of(outcome)).to include("%a{rigor:v1:return: non-empty-string}\n  def name: () -> String")
      expect(notices_of(outcome)).to be_empty
    end
  end

  # Review rounds 1 and 2, M1: an alias or interface RBS cannot resolve fails the whole class's definition build, so a
  # payload naming one attaches as the annotation only. A capitalised class name is RBS's to resolve, as in `@rbs`.
  describe "a payload whose alias names do not resolve at synthesis" do
    ["positive_int", "key_of[{ a: ::Integer }]"].each do |payload|
      it "attaches `#{payload}` as the annotation only, and the class still builds" do
        source = <<~RUBY
          class Probe
            # @extrbs n: #{payload}
            def take(n) = n

            # @rbs return: Integer
            def other = 1
          end
        RUBY
        outcome = synthesize(source)
        result = run_plugin(source: source)

        expect(rbs_of(outcome)).to include("rigor:v1:param: n is #{payload}")
        expect(rbs_of(outcome)).to include("def take: (untyped n)")
        expect(result.diagnostics.map(&:qualified_rule)).not_to include("rbs.coverage.definition-build-failed")
        expect(result.diagnostics.map(&:qualified_rule)).to include("dynamic.rbs-extended.unresolved")
      end
    end

    on_both_readers do
      # #3795 — the engine reads the annotation's class names where the member is declared, so a relative name no
      # longer keeps such a payload from attaching.
      it "attaches such a payload when it names a class by a relative name" do
        outcome = synthesize("class Probe\n  # @extrbs n: key_of[{ a: Integer }]\n  def take(n) = n\nend\n")

        expect(rbs_of(outcome)).to include("rigor:v1:param: n is key_of[{ a: Integer }]")
        expect(notices_of(outcome)).to be_empty
      end

      it "declares an absolute alias RBS core has, and attaches an absolute one it does not" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs n: ::int
            def take(n) = n

            # @extrbs m: ::nope_alias
            def give(m) = m
          end
        RUBY

        expect(rbs_of(outcome)).to include("def take: (::int n)")
        expect(rbs_of(outcome)).to include("rigor:v1:param: m is ::nope_alias", "def give: #{skeleton('untyped m')}")
      end

      it "declares no erasure naming a class nothing resolves" do
        outcome = synthesize("class Probe\n  # @extrbs xs: non-empty-array[Nope]\n  def take(xs) = xs\nend\n")

        expect(rbs_of(outcome)).to include("def take: #{skeleton('untyped xs')}")
        expect(rbs_of(outcome)).not_to include("Array[Nope]")
      end

      it "resolves a relative class name in a refinement's erasure through the member's nesting" do
        outcome = synthesize(<<~RUBY)
          module Outer
            class Inner; end

            class User
              # @extrbs xs: non-empty-array[Inner]
              def take(xs) = xs
            end
          end
        RUBY

        expect(rbs_of(outcome)).to include("def take: (Array[Inner] xs)")
      end
    end

    it "declares no erasure naming a class nothing resolves, so the class still builds" do
      source = <<~RUBY
        class Probe
          # @extrbs xs: non-empty-array[Nope]
          def take(xs) = xs

          # @rbs return: Integer
          def other = 1
        end
      RUBY
      outcome = synthesize(source)
      result = run_plugin(source: source)

      expect(rbs_of(outcome)).to include("def take: (untyped xs)")
      expect(rbs_of(outcome)).not_to include("Array[Nope]")
      expect(result.diagnostics.map(&:qualified_rule)).not_to include("rbs.coverage.definition-build-failed")
    end
  end

  # Review round 2, S1'/M1': a class another file declares is declared through RBS exactly as `@rbs` would declare
  # it, so the relative name resolves in the member's namespace and the type is not lost.
  describe "a class name declared in another file" do
    let(:account_file) do
      { "lib/account.rb" => "module App\n  class Account\n    # @rbs return: Integer\n    def id = 1\n  end\nend\n" }
    end

    {
      "a method type" => ["# @extrbs (Account) -> non-empty-string", "# @rbs (Account) -> String",
                          'def label(a) = "x"', "label(App::Account.new)", "label(1)"],
      "a parameter" => ["# @extrbs a: Account", "# @rbs a: Account", "def take(a) = a",
                        "take(App::Account.new)", "take(1)"],
      "an optional" => ["# @extrbs a: Account?", "# @rbs a: Account?", "def take(a) = a", "take(nil)", "take(1)"],
      "a union" => ["# @extrbs a: Account | Symbol", "# @rbs a: Account | Symbol", "def take(a) = a",
                    "take(:x)", "take(1)"]
    }.each do |label, (extrbs, control, definition, good_call, bad_call)|
      it "reads #{label} as the `@rbs` line does" do
        outcomes = [extrbs, control].map do |comment|
          result = run_plugin(files: account_file, paths: ["demo.rb", *account_file.keys], source: <<~RUBY)
            module App
              class User
                #{comment}
                #{definition}
              end
            end

            App::User.new.#{good_call}
            App::User.new.#{bad_call}
          RUBY
          result.diagnostics.map(&:qualified_rule)
        end

        expect(outcomes.first).to eq(outcomes.last)
        expect(outcomes.first).to include("call.argument-type-mismatch")
        expect(outcomes.first).not_to include("dynamic.rbs-extended.unresolved", "rbs.coverage.definition-build-failed")
      end
    end
  end

  describe "the method-type and `%a{…}` forms" do
    on_both_readers do
      it "splits a method type into its parameter and return slots, by the `def`'s own parameters" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs (non-empty-string s, ?Integer[1..10], k: :a | :b) -> positive-int
            def m(s, n = 1, k:) = 1
          end
        RUBY

        rbs = rbs_of(outcome)
        expect(rbs).to include("%a{rigor:v1:param: s is non-empty-string}")
        expect(rbs).to include("%a{rigor:v1:param: n is Integer[1..10]}")
        expect(rbs).to include("%a{rigor:v1:return: positive-int}")
        expect(rbs).to include("def m: (String s, ?Integer n, k: :a | :b) -> Integer")
        expect(notices_of(outcome)).to be_empty
      end

      it "carries an `%a{…}` line onto the member" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs %a{pure}
            # @rbs return: Integer
            def pp = 1
          end
        RUBY

        expect(rbs_of(outcome)).to include("%a{pure}\n  def pp: () -> Integer")
      end

      it "carries every `%a{…}` of a line onto the member" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs %a{pure} %a(memo)
            # @rbs return: Integer
            def pp = 1
          end
        RUBY

        expect(rbs_of(outcome)).to match(/%a\{pure\}\n  %a\{memo\}\n  def pp: \(\) -> Integer/)
        expect(notices_of(outcome)).to be_empty
      end

      it "drops an rbs-inline `-- comment` from the payload, but not a ` -- ` inside a string literal" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs return: non-empty-string -- the display name
            def name = "x"

            # @extrbs return: "a -- b" -- the separator
            def sep = "a -- b"
          end
        RUBY

        expect(rbs_of(outcome)).to include("%a{rigor:v1:return: non-empty-string}\n  def name: () -> String")
        expect(rbs_of(outcome)).to include('def sep: () -> "a -- b"')
      end

      it "picks an annotation delimiter the payload does not close" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs return: { a: non-empty-string }
            def rec = { a: "x" }
          end
        RUBY

        expect(rbs_of(outcome)).to include("%a(rigor:v1:return: { a: non-empty-string })")
      end
    end
  end

  # ADR-112 WD2 and ADR-32 WD12: a line Rigor does not read is reported, never swallowed, and never becomes a type.
  describe "lines that are not read" do
    # On the gem reader the `@rbs` line still binds; the built-in reader, the default, also reports it dropped.
    it "surfaces the absorbed line as `source-rbs-annotation-not-honoured` through a real run" do
      gem_reader = { "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } }
      result = run_plugin(plugin_entry: gem_reader, source: <<~RUBY)
        class Probe
          # @rbs return: String
          #  @extrbs return: non-empty-string
          def name = "x"
        end
      RUBY

      rows = result.diagnostics.select { |d| d.qualified_rule == "source-rbs-annotation-not-honoured" }
      expect(rows.map(&:severity)).to eq([:info])
      expect(rows.first.message).to include("@extrbs")
    end

    on_both_readers do
      it "reports a mis-indented `# @extrbs` absorbed into the `@rbs` paragraph above it" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @rbs return: String
            #  @extrbs return: non-empty-string
            def name = "x"
          end
        RUBY

        # The built-in parser reads the absorbed line as part of the `@rbs` type, which then fails, and says so too.
        extrbs_notices = notices_of(outcome).grep(/@extrbs/)
        expect(rbs_of(outcome)).not_to include("rigor:v1:return")
        expect(notices_of(outcome).size).to eq(reader == :gem ? 1 : 2)
        expect(extrbs_notices.size).to eq(1)
        expect(extrbs_notices.first).to include("line 3", "continuation of the annotation above it")
      end

      {
        "a slot the method does not have" => ["# @extrbs nope: String\n  def bad(a) = 1", "`nope` names no parameter"],
        "a post-required parameter" => ["# @extrbs b: String\n  def bad(a, *r, b) = 1",
                                        "`b` names a parameter `@extrbs` does not type"],
        "a rest parameter" => ["# @extrbs r: String\n  def bad(*r) = 1",
                               "`r` names a parameter `@extrbs` does not type"],
        "a block parameter" => ["# @extrbs blk: String\n  def bad(&blk) = 1",
                                "`blk` names a parameter `@extrbs` does not type"],
        "a splat in a method type" => ["# @extrbs (*Integer) -> String\n  def bad(*a) = 1", "does not read exactly"],
        "a proc type in a method type" => ["# @extrbs (^() -> void) -> String\n  def bad(a) = 1",
                                           "does not read exactly"],
        "an untyped `(?)` method type" => ["# @extrbs (?) -> String\n  def bad(a) = 1", "does not read exactly"],
        "a forwarding `(...)` method type" => ["# @extrbs (...) -> String\n  def bad(...) = 1",
                                               "does not read exactly"],
        "an overload" => ["# @extrbs (Integer) -> String | (String) -> String\n  def bad(a) = 1",
                          "does not read exactly"],
        "a method type of another arity" => ["# @extrbs (Integer, Integer) -> String\n  def bad(a) = 1",
                                             "does not match the method's parameters"],
        "a keyword the method does not have" => ["# @extrbs (k2: String) -> String\n  def bad(k:) = 1",
                                                 "does not match the method's parameters"],
        "a method type over a post-required parameter" => ["# @extrbs (Integer) -> String\n  def bad(a, *r, b) = 1",
                                                           "does not match the method's parameters"],
        "a tag form `@extrbs` does not take" => ["# @extrbs skip\n  # @rbs return: Integer\n  def bad = 1",
                                                 "is not one of the forms"],
        "a form the gem's parser raises on" => ["# @extrbs self: Integer\n  # @rbs return: Integer\n  def bad = 1",
                                                "is not one of the forms"],
        "a line above a non-method" => ["# @extrbs return: String\n  attr_reader :bad", "not a method definition"]
      }.each do |label, (body, reason)|
        it "reports #{label} and applies nothing" do
          # The `@rbs` method opts the file in whether or not the line under test would.
          outcome = synthesize("class Probe\n  #{body}\n\n  # @rbs return: Integer\n  def ok = 1\nend\n")

          expect(outcome).not_to include(:error)
          expect(rbs_of(outcome)).not_to match(/rigor:v1:(?:return|param):/)
          expect(notices_of(outcome).join)
            .to include(reason).and match(/was not applied|nothing (?:on it )?was applied/)
        end
      end

      it "says the `%a{…}` was applied when only the method type after it was not" do
        outcome = synthesize("class Probe\n  # @extrbs %a{pure} (*Integer) -> String\n  def bad(*a) = 1\nend\n")

        expect(rbs_of(outcome)).to include("%a{pure}")
        expect(notices_of(outcome).join).to include("its `%a{…}` was")
        expect(notices_of(outcome).join).not_to include("nothing on it was applied")
      end

      it "reports a line in a block with `@rbs skip`" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @rbs skip
            # @extrbs return: String
            def skipped = 1

            # @rbs return: Integer
            def ok = 1
          end
        RUBY

        expect(notices_of(outcome).join).to include("line 3", "`@rbs skip`")
      end

      it "reports a line above a top-level `def`" do
        outcome = synthesize(<<~RUBY)
          # @extrbs return: String
          def top = 1

          class Probe
            # @rbs return: Integer
            def ok = 1
          end
        RUBY

        expect(notices_of(outcome).join).to include("line 1", "top-level `def`")
      end

      it "reads the first of two lines for one slot and reports the second" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs return: non-empty-string
            # @extrbs return: positive-int
            def name = "x"
          end
        RUBY

        expect(rbs_of(outcome)).to include("%a{rigor:v1:return: non-empty-string}")
        expect(rbs_of(outcome)).not_to include("positive-int")
        expect(notices_of(outcome).join).to include("line 3", "a second time")
      end

      it "reports an `@extrbs` line attached to no declaration" do
        outcome = synthesize("class Probe\n  # @rbs return: Integer\n  def ok = 1\nend\n\n# @extrbs return: String\n")

        expect(notices_of(outcome).join).to include("line 6", "not in the comment block of a method definition")
      end

      it "opts a file whose only annotation is an `@extrbs` line into synthesis" do
        outcome = synthesize("class Probe\n  # @extrbs return: non-empty-string\n  def name = \"x\"\nend\n")

        expect(outcome).not_to be_nil
      end

      {
        "prose that is no form the tag takes" => "# @extrbs is the tag Rigor reads",
        "prose shaped like `name: T` that names no parameter" => "# @extrbs note: this is prose",
        "a `name: T` line that names no parameter" => "# @extrbs note: String",
        "a `name:` line with no type" => "# @extrbs a:",
        "a line whose block a code line ends before the `def`" =>
          "# @extrbs return: non-empty-string\n  attr_reader :x # the reader",
        "a line above no `def`" => "# @extrbs return: non-empty-string\n  attr_reader :x"
      }.each do |label, line|
        it "leaves a file alone whose only `@extrbs` line is #{label}" do
          expect(synthesize("class Probe\n  #{line}\n  def name(a) = \"x\"\nend\n")).to be_nil
        end
      end

      it "opts a file in through a `name: T` line that names a parameter" do
        expect(synthesize("class Probe\n  # @extrbs a: non-empty-string\n  def name(a) = a\nend\n")).not_to be_nil
      end

      it "opts a file in through a line further up a comment block above a `def`" do
        outcome = synthesize(<<~RUBY)
          class Probe
            # @extrbs return: non-empty-string
            # The name.
            def name = "x"
          end
        RUBY

        expect(outcome).not_to be_nil
      end
    end
  end
end
