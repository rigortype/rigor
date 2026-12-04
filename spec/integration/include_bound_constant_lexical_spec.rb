# frozen_string_literal: true

# #3698's review — a mixin argument a constant of its own body binds (#3582, #3583) is rewritten into the reference the
# binding names, and that reference is resolved as a written mixin name is: without its leading `::` (#2483) and
# without searching the include's own class (#3177). Each row below is a spelling those two would resolve to the wrong
# module, so the rewrite declines it and the read past the include stays `Dynamic[top]`: `call.undefined-method` must
# not fire on `greet.upcase`, whose `greet` Ruby answers with a String. Each decline sits beside a control the rewrite
# still resolves (`assert_type`); each binding has a name of its own, as the file census counts writes by last
# segment. A control binds `Calm`, a module declared once: a second `Polite` anywhere in the
# project already makes the plain `include Polite` decline, so a control on `Polite` would pin nothing. Every row's
# Ruby answer was witnessed on Ruby 4.0.5: each `run` returns the upcased String.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "a bound mixin argument whose reference the lexical scope redirects (#3698)" do
  let(:top) { "module Polite\n  def greet = 1\nend\n" }
  let(:testing) { "require 'rigor/testing'\ninclude Rigor::Testing\n" }
  let(:calm) { "module Calm\n  def greet = 2\nend\n" }

  def diagnostics(files)
    FileUtils.mkdir_p("lib")
    files.each { |name, source| File.write(File.join("lib", name), source) }
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
    result.diagnostics.select { |d| %w[call.undefined-method assert.type-mismatch].include?(d.qualified_rule) }
          .map { |d| "#{d.line}: #{d.message}" }
  end

  around do |example|
    Dir.mktmpdir("rigor-bound-lexical-") { |dir| Dir.chdir(dir) { example.run } }
  end

  it "declines a `::`-rooted reference, and still resolves a bare one" do
    source = <<~RUBY
      module Polite
        def greet = "top"
      end
      module N
        module Polite
          def greet = 1
        end
        class G
          HELPER = ::Polite
          include HELPER
          def run = greet.upcase
        end
        class L
          LIST = [::Polite].freeze
          include(*LIST)
          def run = greet.upcase
        end
      end
      #{calm}class Bare
        CH = Calm
        include CH
        def run = greet
      end
      #{testing}assert_type("2", Bare.new.run)
    RUBY
    expect(diagnostics("a.rb" => source)).to be_empty
  end

  it "declines a reference a module of the include's own body declares, and resolves one no body declares" do
    source = <<~RUBY
      #{top}class K
        module Polite
          def greet = "inner"
        end
        KH = Polite
        include KH
        def run = greet.upcase
      end
      #{calm}class Plain
        PH = Calm
        include PH
        def run = greet
      end
      #{testing}assert_type("2", Plain.new.run)
    RUBY
    expect(diagnostics("a.rb" => source)).to be_empty
  end

  it "declines a reference an enclosing module of this file declares anywhere in its body" do
    source = <<~RUBY
      #{top}module Outer
        class Inner
          IH = Polite
          include IH
          def run = greet.upcase
        end
        module Polite
          def greet = "outer"
        end
      end
    RUBY
    expect(diagnostics("a.rb" => source)).to be_empty
  end

  it "declines a reference another file declares in the include's class, and resolves one it does not" do
    files = {
      "a.rb" => "#{top}class E\n  HELPER = Polite\n  include HELPER\n  def run = greet.upcase\nend\n" \
                "#{calm}class F\n  FH = Calm\n  include FH\n  def run = greet\nend\n" \
                "#{testing}assert_type('2', F.new.run)\n",
      "b.rb" => "class E\n  module Polite\n    def greet = \"inner\"\n  end\nend\n" \
                "class F\n  module Other\n  end\nend\n"
    }
    expect(diagnostics(files)).to be_empty
  end

  it "declines a reference another file writes as a constant of the include's class" do
    files = {
      "a.rb" => "#{top}class E\n  HELPER = Polite\n  include HELPER\n  def run = greet.upcase\nend\n",
      "b.rb" => "module Shout\n  def greet = \"shout\"\nend\nclass E\n  Polite = Shout\nend\n"
    }
    expect(diagnostics(files)).to be_empty
  end

  # Round 2 of the review: Ruby's lookup searches the ancestors of the include's class before the top level.
  it "declines a reference a module the superclass includes holds, and resolves one it does not" do
    source = <<~RUBY
      #{top}module Other
        module Polite
          def greet = "other"
        end
      end
      class Base5
        include Other
      end
      class Sub5 < Base5
        HELPER = Polite
        include HELPER
        def run = greet.upcase
      end
      #{calm}class Sub6 < Base5
        CH = Calm
        include CH
        def run = greet
      end
      #{testing}assert_type("2", Sub6.new.run)
    RUBY
    expect(diagnostics("a.rb" => source)).to be_empty
  end

  it "declines a reference a grandparent declares, and resolves one it does not" do
    source = <<~RUBY
      #{top}class G0
        module Polite
          def greet = "grand"
        end
      end
      class G1 < G0
      end
      class G2 < G1
        HELPER = Polite
        include HELPER
        def run = greet.upcase
      end
      #{calm}class G3 < G1
        CH = Calm
        include CH
        def run = greet
      end
      #{testing}assert_type("2", G3.new.run)
    RUBY
    expect(diagnostics("a.rb" => source)).to be_empty
  end

  it "declines a reference a module a grand-superclass includes holds, and resolves one it does not" do
    source = <<~RUBY
      #{top}module Other
        module Polite
          def greet = "other"
        end
      end
      class S0
        include Other
      end
      class S1 < S0
      end
      class S2 < S1
        H2 = Polite
        include H2
        def run = greet.upcase
      end
      #{calm}class S3 < S1
        CH = Calm
        include CH
        def run = greet
      end
      #{testing}assert_type("2", S3.new.run)
    RUBY
    expect(diagnostics("a.rb" => source)).to be_empty
  end
end
