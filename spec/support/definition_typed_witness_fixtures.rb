# frozen_string_literal: true

require_relative "definition_typed_witness"
require_relative "definition_typed_review_fixtures"
require_relative "definition_typed_round_fixtures"
require_relative "definition_witness_fixtures"

# The fixtures of `spec/integration/definition_typed_witness_spec.rb` (#143 S4, issue #3564): one call each, with the
# methods a child Ruby enters from it as the truth ({DefinitionTypedWitness}).
module DefinitionTypedWitnessFixtures
  CONCERN = DefinitionWitnessFixtures::CONCERN_PRELUDE
  DELEGATE = DefinitionWitnessFixtures::DELEGATE

  def self.fixture(...) = DefinitionTypedWitness.fixture(...)

  # The fixtures, each with the methods Ruby enters from its call as the truth.
  CORE = [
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
    # `ty` — the union's other member has no definer of the name, so Ruby calls its `method_missing`. Fix round 1 of
    # #3701: the answer is no `method_missing` (a subclass's or a gem's may stand ahead), and the union drops no
    # member, so it refuses.
    fixture("ty", "greet", "R.new.run", :no_definer, <<~RUBY),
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
    # The implicit spelling of the same call, in a `def` and in a block.
    fixture("subclass_override_implicit", "greet", "Base.new.run; Sub.new.run", :holds, <<~RUBY, nth: 1),
      class Base
        def greet = :base
        def run = [greet, [1].map { greet }]
      end
      class Sub < Base
        def greet = :sub
      end
    RUBY
    # A module mixed in by a call the tables do not record: the class that runs the `def` is beyond them, and its
    # own module answers ahead.
    fixture("unrecorded_includer", "greet", "View.new.run", :unknown_self, <<~RUBY, nth: 1),
      module Helper
        def greet = :helper
        def run = greet
      end
      module Override; def greet = :override; end
      class View; end
      [View].each { |klass| klass.include(Helper) }
      class View; include Override; end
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
    # `f2` (#3697's review): the receiver is a call a subclass overrides with one that builds another class, and the
    # typer reads it from the static class's `def`.
    fixture("f2_call", "label", "Factory.new.show; SubFactory.new.show", :opaque_receiver, <<~RUBY, nth: 2),
      class Item; def label = "item"; end
      class Other; def label = "other"; end
      class Factory; def make = Item.new; def show = make.label; end
      class SubFactory < Factory; def make = Other.new; end
    RUBY
    # `f2`, the instance-variable form: a subclass writes the receiver's ivar with another class.
    fixture("f2_ivar", "label", "Box.new.show; SubBox.new.show", :opaque_receiver, <<~RUBY, nth: 2),
      class Item; def label = "item"; end
      class Other; def label = "other"; end
      class Box; def initialize = @item = Item.new; def show = @item.label; end
      class SubBox < Box; def initialize = @item = Other.new; end
    RUBY
    # `f2`, read through a local.
    fixture("f2_local", "label", "Factory.new.show; SubFactory.new.show", :opaque_receiver, <<~RUBY, nth: 2),
      class Item; def label = "item"; end
      class Other; def label = "other"; end
      class Factory
        def make = Item.new
        def show
          made = make
          made.label
        end
      end
      class SubFactory < Factory; def make = Other.new; end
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
    # `ty2` — the extension happens in another method, which returns the object: the receiver is that method's
    # value, which the typer reads from its `def` alone.
    fixture("ty2_extend", "greet", "R.new.go", :opaque_receiver, <<~RUBY),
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

  ALL = (CORE + DefinitionTypedReviewFixtures::F2 + DefinitionTypedReviewFixtures::REVIEW +
         DefinitionTypedRoundFixtures::ROUND2 + DefinitionTypedRoundFixtures::ROUND3).freeze
end
