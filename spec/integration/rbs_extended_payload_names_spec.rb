# frozen_string_literal: true

# Issue #3795, review round 1 of #3809 — a class name in a `sig/` `rigor:v1:` payload, end to end. Each project
# carries one control call that must still be reported, so an example cannot pass by reporting nothing.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "class names in a `sig/` `rigor:v1:` payload (#3795)" do
  around do |example|
    Dir.mktmpdir("rigor-payload-names-") { |dir| Dir.chdir(dir) { example.run } }
  end

  def diagnostics(files)
    files.each do |path, text|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "signature_paths" => %w[sig], "workers" => 0)
    )
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
    result.diagnostics.map { |d| "#{d.qualified_rule}: #{d.message}" }
  end

  # Under `module App`, so a reading without the project's source classes (the name as written, `::Widget`) names no
  # class and every site that loses the scope goes red. Narrowing to a class no signature declares reads
  # `Dynamic[top]` whichever name it gets, so the narrowing sites are pinned by `Nope`, which no candidate holds: with
  # the scope the directive is dropped and `q` stays `Object`; without it `q` narrows to the name as written.
  def checker_rbs
    <<~RBS
      module App
        class Checker
          %a{rigor:v1:assert value is Widget}
          def check!: (Object value) -> void
          %a{rigor:v1:predicate-if-true value is Widget}
          def widget?: (Object value) -> bool
          %a{rigor:v1:assert value is Nope}
          def nope!: (Object value) -> void
          %a{rigor:v1:predicate-if-true value is Nope}
          def nope?: (Object value) -> bool
          %a{rigor:v1:return: non-empty-array[Widget]}
          def all: () -> Array[untyped]
          %a{rigor:v1:return: non-empty-array[Widget]}
          def self.all_of: () -> Array[untyped]
          %a{rigor:v1:param: ws is non-empty-array[Widget]}
          def take: (Array[untyped] ws) -> Integer
          def fetch: () -> Object
        end
        class Factory
          %a{rigor:v1:return: non-empty-array[Widget]}
          def self.new: () -> Array[untyped]
        end
      end
    RBS
  end

  def checker_source
    <<~RUBY
      require "rigor/testing"
      module App
        class Widget; def spin = 1; end
        class Checker
          def check!(value) = raise unless value.is_a?(Widget)
          def widget?(value) = value.is_a?(Widget)
          def nope!(value) = nil
          def nope?(value) = false
          def all = [Widget.new]

          def take(ws)
            Rigor.assert_type("non-empty-array[App::Widget]", ws)
            ws.first.spin
          end

          def fetch = Widget.new
          def self.all_of = [Widget.new]
        end

        class Factory
          def self.new = [Widget.new]
        end
      end
      c = App::Checker.new
      o = c.fetch
      c.check!(o)
      o.spin
      p = c.fetch
      p.spin if c.widget?(p)
      q = c.fetch
      c.nope!(q)
      Rigor.assert_type("Object", q)
      Rigor.assert_type("Object", q) if c.nope?(q)
      Rigor.assert_type("non-empty-array[App::Widget]", c.all)
      Rigor.assert_type("non-empty-array[App::Widget]", App::Checker.all_of)
      Rigor.assert_type("non-empty-array[App::Widget]", App::Factory.new)
      c.take([App::Widget.new])
      c.take([])
      c.fetch.spin_control
    RUBY
  end

  # Finding 1: a class only the project's Ruby source declares is a class, not an unresolved name.
  it "narrows and types through a class only the project's source declares" do
    found = diagnostics("sig/checker.rbs" => checker_rbs, "lib/demo.rb" => checker_source)

    expect(found).to contain_exactly(
      a_string_starting_with("dynamic.rbs-extended.unresolved: ").and(including("assert value is Nope")),
      a_string_starting_with("dynamic.rbs-extended.unresolved: ").and(including("predicate-if-true value is Nope")),
      a_string_starting_with("call.argument-type-mismatch: ").and(including("non-empty-array[App::Widget]")),
      "call.undefined-method: undefined method `spin_control' for Object"
    )
  end

  # Finding 2: the file's `use` clause binds the payload's name as it binds the signature's.
  it "reads a payload's name through the declaration file's `use` clause" do
    found = diagnostics(
      "sig/use.rbs" => <<~RBS,
        use Lib::Item
        class Item
          def top_only: () -> Integer
        end
        module Lib
          class Item
            def hi: () -> String
          end
        end
        class UseUser
          %a{rigor:v1:return: non-empty-array[Item]}
          def items: () -> Array[Item]
          def plain: () -> Array[Item]
        end
      RBS
      "lib/demo.rb" => <<~RUBY
        u = UseUser.new
        u.plain.first&.hi
        u.items.first.hi
        u.plain.first&.control_nope
      RUBY
    )

    expect(found).to eq(["call.undefined-method: undefined method `control_nope' for Lib::Item"])
  end

  # Finding 3: an annotation on an `alias` member resolves in the alias's declaration.
  it "applies an annotation written on an `alias` member" do
    found = diagnostics(
      "sig/al.rbs" => <<~RBS,
        class Thing
          def hi: () -> String
        end
        class Al
          def list: () -> Array[Thing]
          %a{rigor:v1:return: non-empty-array[Thing]}
          alias list3 list
        end
      RBS
      "lib/demo.rb" => <<~RUBY
        require "rigor/testing"
        Rigor.assert_type("non-empty-array[Thing]", Al.new.list3)
        Rigor.assert_type("Array[Thing]", Al.new.list3)
      RUBY
    )

    expect(found).to eq(['assert.type-mismatch: assert_type mismatch: expected "Array[Thing]", got ' \
                         '"non-empty-array[Thing]"'])
  end
end
