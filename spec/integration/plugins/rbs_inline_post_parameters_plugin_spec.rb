# frozen_string_literal: true

# #3796 — the `rbs-inline` gem's synthesized parameter list dropped parameters Ruby still takes: a required parameter
# after an optional or a splat one (`posts`), a destructuring one, and a `(...)` forwarding def. A correct call then
# reported `call.wrong-arity`. These examples pin the Rigor-side repair (`Readers::SynthesizedParameters`) on the
# gem reader: the synthesized signature of each shape, the engine's verdict on correct and incorrect calls, and an
# author's own method type left whole. Every example that pins a fix names the line it pins in the mutation table
# in the pull request.

require "spec_helper"
require "tmpdir"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"

RSpec.describe "plugins/rigor-rbs-inline: post-required parameters on the gem reader (#3796)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RbsInline }

  def gem_reader_entry
    { "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } }
  end

  # The gem reader's synthesized RBS text for `source`, with the `[:ok, text, notices]` wrapper unwrapped.
  def synthesize(source)
    Dir.mktmpdir("rigor-rbs-inline-post-") do |dir|
      path = File.join(dir, "subject.rb")
      File.binwrite(path, source)
      outcome = Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: false, reader: :gem).call(path)
      outcome.is_a?(Array) ? outcome[1] : outcome
    end
  end

  # The synthesized `def NAME: …` line, stripped of its indentation.
  def signature_of(text, name)
    text.lines.map(&:strip).find { |line| line.start_with?("def #{name}:") }
  end

  def rules_for(source)
    run_plugin(plugin_entry: gem_reader_entry, source: source).diagnostics.map(&:qualified_rule)
  end

  describe "the synthesized signature" do
    # Each row: the `def` lines (every one carries `@rbs return: String`, so the return is stated and only the
    # parameter list is under test), and the signature the repair must give. The guard row is a shape upstream
    # already reads right: a required keyword after positionals, with no post-required positional.
    shapes = {
      "a post-required positional" => [
        ["def post(x, y = 1, z) = 1"], "(untyped x, ?untyped y, untyped z) -> String"
      ],
      "a rest then a post-required positional" => [
        ["def rest_post(x, *r, z) = 1"], "(untyped x, *untyped r, untyped z) -> String"
      ],
      "a rest, a post-required positional and a keyword" => [
        ["def rest_post_kw(x, *r, z, k:) = 1"], "(untyped x, *untyped r, untyped z, k: untyped) -> String"
      ],
      "a post-required positional with a `@rbs` type" => [
        ["# @rbs z: Integer", "def typed_post(x, y = 1, z) = 1"], "(untyped x, ?untyped y, Integer z) -> String"
      ],
      "no parameters (guard)" => [
        ["def bare = 1"], "() -> String"
      ],
      "a destructuring positional" => [
        ["def destructure(x, (a, b)) = 1"], "(?) -> String"
      ],
      "a destructuring post-required positional" => [
        ["def post_destructure((a, b), z) = 1"], "(?) -> String"
      ],
      "a destructured parameter placed in posts, after a splat" => [
        ["def post_destructure_splat(x, *r, (a, b)) = 1"], "(?) -> String"
      ],
      "(...) forwarding" => [
        ["def fwd(...) = 1"], "(?) -> String"
      ],
      "a required keyword after the positionals (guard)" => [
        ["def post_kw(x, z, k: 1) = 1"], "(untyped x, untyped z, ?k: untyped) -> String"
      ]
    }

    shapes.each do |shape, (def_lines, expected)|
      it "gives #{shape} the signature its parameter list implies" do
        name = def_lines.last[/def (\w+)/, 1]
        source = ["class Shapes", "  # @rbs return: String", *def_lines.map { |line| "  #{line}" }, "end", ""]
        text = synthesize(source.join("\n"))

        expect(signature_of(text, name)).to eq("def #{name}: #{expected}")
      end
    end

    # A method type the author wrote is the author's claim; the repair does not complete it, even when it leaves out
    # the post-required parameter the `def` has.
    it "leaves a method type the author wrote whole" do
      text = synthesize(<<~RUBY)
        class Shapes
          #: (Integer, ?Integer) -> String
          def annotated(a, b = 1, c) = "x"
        end
      RUBY

      expect(signature_of(text, "annotated")).to eq("def annotated: (Integer, ?Integer) -> String")
    end
  end

  describe "the engine's verdict on the issue's call" do
    # The repro from the issue, verbatim: a correct call reports nothing, and an incorrect one still reports.
    it "does not report a correct call to a method with a post-required parameter" do
      rules = rules_for(<<~RUBY)
        class User
          # @rbs return: String
          def post(x, y = 1, z) = "x"
        end
        User.new.post("a", 2, 3)
      RUBY

      expect(rules).not_to include("call.wrong-arity")
    end

    # Known limit (PR "Known limits"): `Rigor::Analysis::CheckRules::WrongArity#arity_eligible?` skips any function
    # with trailing positionals, so the engine no longer checks arity on a post-required method at all. The
    # completed signature above is what keeps correct calls silent; a too-many or too-few call is not reported. This
    # example pins the current verdict and flips when `wrong_arity` learns trailing positionals.
    it "does not arity-check a post-required method yet (known limit: wrong_arity skips trailing positionals)" do
      rules = rules_for(<<~RUBY)
        class User
          # @rbs return: String
          def post(x, y = 1, z) = "x"
        end
        User.new.post("a")
        User.new.post("a", 2, 3, 4)
      RUBY

      expect(rules).not_to include("call.wrong-arity")
    end

    it "does not report a correct call to a splat method with a post-required parameter" do
      rules = rules_for(<<~RUBY)
        class Shapes
          # @rbs return: String
          def rest_post(x, *r, z) = "x"
        end
        Shapes.new.rest_post(1, 2)
      RUBY

      expect(rules).not_to include("call.wrong-arity")
    end

    it "does not report a correct call to a destructuring or (...) method" do
      rules = rules_for(<<~RUBY)
        class Shapes
          # @rbs return: String
          def destructure(x, (a, b)) = "x"

          # @rbs return: String
          def fwd(...) = "x"
        end
        Shapes.new.destructure(1, [2, 3])
        Shapes.new.fwd(1, 2, k: 3)
      RUBY

      expect(rules).not_to include("call.wrong-arity")
    end
  end

  # #3842 (the built-in reader had the same defect, and both are fixed here): a `(?)` degrade kept the method's
  # block, and RBS rejects an untyped parameter list with a block ("A method type with untyped method parameter
  # cannot have block"), so the whole file's inline RBS was dropped. Each shape runs through both readers. Each
  # example pins the file's own neighbour (`Holder#size`, typed `Integer`), so a dropped file shows as a lost
  # `call.undefined-method` on `upcase`, and a cross-file example pins that no class another file names fails.
  describe "a degraded method's block, through both readers (#3842)" do
    block_shapes = {
      "a destructured parameter and a block" => ["def m((a, b), &blk) = 1"],
      "a rest, a destructured post-required parameter and a block" => ["def m(x, *r, (a, b), &blk) = 1"],
      "a destructured parameter and an anonymous block" => ["def m((a, b), &) = 1"],
      "a destructured parameter, a block typed by `@rbs &blk:`" => [
        "# @rbs &blk: (Integer) -> void", "def m((a, b), &blk) = 1"
      ],
      "a destructured parameter, a block typed by `@rbs &block:`" => [
        "# @rbs &block: (Integer) -> void", "def m((a, b)) = 1"
      ],
      "a `(...)` forward, a block typed by `@rbs &block:`" => [
        "# @rbs &block: (Integer) -> void", "def m(...) = 1"
      ],
      "a destructured parameter after a splat, and a block" => ["def m(x, *r, (a, b), &blk) = 1"]
    }

    readers = {
      "the gem reader" => { "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } },
      "the built-in reader" => { "gem" => "rigor-rbs-inline", "config" => { "reader" => "builtin" } }
    }

    # A `Holder` whose `size` is typed `Integer`, followed by the method under test; a call on the typed neighbour
    # is the probe. Dropped RBS for the file loses the neighbour too.
    def holder_source(def_lines)
      ["class Holder", "  # @rbs return: Integer", "  def size = 1", *def_lines.map { |line| "  #{line}" },
       "end", "Holder.new.size.upcase", ""].join("\n")
    end

    readers.each do |reader, entry|
      context "with #{reader}" do
        block_shapes.each do |shape, def_lines|
          it "keeps the file's inline RBS for #{shape}" do
            result = run_plugin(plugin_entry: entry, source: holder_source(def_lines))
            undefined = result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }

            expect(undefined.map(&:message).join).to include("upcase' for Integer")
            expect(result.diagnostics.map(&:qualified_rule)).not_to include("rbs.coverage.definition-build-failed")
          end
        end

        it "does not fail the definition of a class another file names, when its method's block degrades" do
          result = run_plugin(
            plugin_entry: entry,
            paths: ["demo.rb", "lib/a.rb", "lib/b.rb"],
            files: {
              "lib/a.rb" => "class Pairs\n  # @rbs return: Integer\n  def m((a, b), &blk) = 1\nend\n",
              "lib/b.rb" => "class Use\n  # @rbs pr: Pairs\n  # @rbs return: Integer\n  def go(pr) = 1\nend\n"
            },
            source: "Pairs.new.m(1)\n"
          )

          expect(result.diagnostics.map(&:qualified_rule)).not_to include("rbs.coverage.definition-build-failed")
        end
      end
    end
  end
end
