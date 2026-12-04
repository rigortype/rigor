# frozen_string_literal: true

require "tmpdir"
require_relative "ruby_run"
require_relative "definition_position_witness"
require_relative "definition_witness_fixtures"

# The typed lane's witness (#143 S4, issue #3564): a fixture is a small project and one call in it, asked through
# `LanguageServer::DefinitionProvider` with the cursor on the call's name, beside the methods a child Ruby enters
# from that call while it runs the fixture's `drive` expression under a `TracePoint`.
module DefinitionTypedWitness
  # `files` is the project, `{name => source}`; the call is the `nth` occurrence of `needle` in the first file (the
  # last by default), the cursor `offset` bytes into it. `drive` is the Ruby expression that runs the call. `expect`
  # is `:holds` (the answer holds every location Ruby enters from the call) or the refusal reason. `prelude` is Ruby
  # the child loads first and Rigor never sees.
  Fixture = Data.define(:id, :files, :needle, :nth, :offset, :drive, :expect, :prelude)

  module_function

  # A fixture of one file, `a.rb`; `options` are `nth`, `offset` and `prelude`.
  def fixture(id, needle, drive, expect, source, **)
    Fixture.new(id: id, files: { "a.rb" => source }, needle: needle, drive: drive, expect: expect, nth: -1,
                offset: 0, prelude: nil, **)
  end

  # What the provider answers: `["a.rb:line", ...]` or the refusal reason.
  def answer(fixture)
    DefinitionPositionWitness.ask(fixture.files, fixture.needle, nth: fixture.nth, offset: fixture.offset)
  end

  # Where Ruby goes from the call, per world (`ENV["Q"]` unset and set where a file reads it): `"a.rb:line"` for a
  # Ruby method entered, `:c` for a C method, `:outside` for a Ruby method outside the fixture's files. A method
  # entered counts when its name is the call's, `method_missing`, or `initialize` for `new`.
  def ruby_callees(fixture)
    worlds(fixture).flat_map do |world|
      Dir.mktmpdir("rigor-definition-typed-truth-") do |dir|
        dir = File.realpath(dir)
        fixture.files.each { |name, source| File.write(File.join(dir, name), source) }
        RubyRun.stdout(program(fixture, dir, world), prelude: fixture.prelude).lines.map(&:chomp).map do |callee|
          next callee.to_sym if %w[c outside].include?(callee)

          callee
        end
      end
    end.uniq
  end

  def program(fixture, dir, world)
    name, source = fixture.files.first
    before = source[0, source.enum_for(:scan, fixture.needle).map { Regexp.last_match.begin(0) }.fetch(fixture.nth)]
    line = before.count("\n") + 1
    called = source[(before.size + fixture.offset)..][/\A\w+[?!=]?/]
    loads = fixture.files.keys.grep(/\.rb\z/).map { |file| "load #{File.join(dir, file).dump}" }.join("\n")
    <<~RUBY
      #{'ENV["Q"] = "1"' if world}
      #{loads}
      seen = []
      names = [:#{called}, :method_missing#{', :initialize' if called == 'new'}]
      trace = TracePoint.new(:call, :c_call) do |tp|
        site = tp.event == :call ? caller_locations(2, 1)&.first : caller_locations(1, 1)&.first
        next unless site && site.path == #{File.join(dir, name).dump} && site.lineno == #{line}
        next unless names.include?(tp.callee_id)

        seen << if tp.event == :c_call then "c"
                elsif File.dirname(tp.path) == #{dir.dump} then "\#{File.basename(tp.path)}:\#{tp.lineno}"
                else "outside"
                end
      end
      trace.enable { #{fixture.drive} }
      puts seen.uniq
    RUBY
  end

  def worlds(fixture) = fixture.files.values.any? { |source| source.include?('ENV["Q"]') } ? [false, true] : [false]

  # How an answer stands against Ruby's callees: `:refused`, `:holds` (a list or a location holding every callee
  # Ruby entered, which are all in the fixture's files) or `:wrong`.
  def verdict(answer, callees)
    return :refused if answer.is_a?(Symbol)

    callees.all? { |callee| callee.is_a?(String) && answer.include?(callee) } ? :holds : :wrong
  end

  CONCERN = DefinitionWitnessFixtures::CONCERN_PRELUDE
  DELEGATE = DefinitionWitnessFixtures::DELEGATE

  # The fixtures, each with the methods Ruby enters from its call as the truth.
  FIXTURES = [
    fixture("typed_local", "greet", "R.new.run", :holds, <<~RUBY),
      class C; def greet = :c; end
      class R
        def run
          c = C.new
          c.greet
        end
      end
    RUBY
    fixture("inherited_receiver", "greet", "R.new.run", :holds, <<~RUBY),
      class Base; def greet = :base; end
      class Sub < Base; end
      class R
        def run = Sub.new.greet
      end
    RUBY
    fixture("union_members", "greet", "R.new.run", :holds, <<~RUBY),
      class C; def greet = :c; end
      class D; def greet = :d; end
      class R
        def run = (ENV["Q"] ? C.new : D.new).greet
      end
    RUBY
    # `ty` — the union's other member has no definer of the name, so Ruby calls its `method_missing`.
    fixture("ty", "greet", "R.new.run", :holds, <<~RUBY),
      class Real; def greet = :real; end
      class Ghost
        def method_missing(name, *) = name == :greet ? :ghost : super
        def respond_to_missing?(name, include_all = false) = name == :greet || super
      end
      class R
        def run = (ENV["Q"] ? Real.new : Ghost.new).greet
      end
    RUBY
    fixture("safe_navigation", "greet", "R.new.run", :holds, <<~RUBY),
      class C; def greet = :c; end
      class R
        def run
          c = C.new if ENV["Q"]
          c&.greet
        end
      end
    RUBY
    fixture("constructor_initialize", "new", "R.new.run", :holds, <<~RUBY),
      class C
        def initialize = nil
      end
      class R
        def run = C.new
      end
    RUBY
    fixture("constructor_self_new", "new", "R.new.run", :holds, <<~RUBY),
      class C
        def self.new = super
      end
      class R
        def run = C.new
      end
    RUBY
    fixture("preserved_block", "greet", "C.new.run", :holds, <<~RUBY),
      class C
        def greet = :c
        def run = [1, 2].map { greet }
      end
    RUBY
    fixture("module_function_block", "helper", "U.run; Class.new { include U }.new.send(:run)", :holds, <<~RUBY),
      module U
        module_function

        def helper = :u
        def run = [1].map { helper }
      end
    RUBY
    # `self` in a superclass's `def` is an instance of whichever subclass ran it: Ruby calls the subclass's override.
    fixture("subclass_override", "greet", "Base.new.run; Sub.new.run", :holds, <<~RUBY, nth: 1),
      class Base
        def greet = :base
        def run = self.greet
      end
      class Sub < Base
        def greet = :sub
      end
    RUBY
    # A class macro names the method on the receiver's class, ahead of the superclass's `def` (`alias_attribute`
    # on a Rails model, here a `delegate` stand-in).
    fixture("macro_ahead", "name", "R.new.run", :site_unrecoverable, <<~RUBY, prelude: DELEGATE),
      class Base; def name = :base; end
      class Group < Base
        delegate :name, to: :inner
        def inner = Struct.new(:name).new(:inner)
      end
      class R
        def run = Group.new.name
      end
    RUBY
    # `ty2` — the local's own scope mixes a module into its singleton class, and Ruby calls the module's method.
    fixture("ty2_extend_local", "x.greet", "R.new.run", :opaque_receiver, <<~RUBY, offset: 2),
      module Loud; def greet = :loud; end
      class C; def greet = :c; end
      class R
        def run
          x = C.new
          x.extend(Loud)
          x.greet
        end
      end
    RUBY
    # `ty2` — the local's own scope defines a singleton method on it.
    fixture("ty2_singleton_def_local", "y.greet", "R.new.run", :opaque_receiver, <<~RUBY, offset: 2),
      class C; def greet = :c; end
      class R
        def run
          y = C.new
          def y.greet = :own
          y.greet
        end
      end
    RUBY
    # `ty2` — the extension happens in another method, which returns the object: the typer reads it as a `C`, and
    # the object-extension taint lists the extending module beside `C#greet`.
    fixture("ty2_extend", "greet", "R.new.go", :holds, <<~RUBY),
      module Loud; def greet = :loud; end
      class C; def greet = :c; end
      class Runner; def run(x) = x.extend(Loud); end
      class R
        def go = Runner.new.run(C.new).greet
      end
    RUBY
    # A block the typer cannot prove runs under its caller's `self`: here it runs on another object.
    fixture("rebinding_block", "greet", "C.new.run", :unknown_self, <<~RUBY),
      class Other; def greet = :other; end
      class C
        def greet = :c
        def on_other(&block) = Other.new.instance_exec(&block)
        def run = on_other { greet }
      end
    RUBY
    # A `def` in a concern's `included` block lands on the includer, whose own `greet` Ruby calls.
    fixture("included_block_def", "greet", "C.new.from_block", :unknown_self, <<~RUBY, prelude: CONCERN, nth: 0)
      module M
        extend ActiveSupport::Concern
        included do
          def from_block = greet
        end
        def greet = :m
      end
      class C
        include M
        def greet = :c
      end
    RUBY
  ].freeze
end
