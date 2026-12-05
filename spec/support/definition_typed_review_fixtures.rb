# frozen_string_literal: true

require_relative "definition_typed_witness"

# Fix round 1 of #3701 (#143 S4, issue #3564): the review's shapes for
# `spec/integration/definition_typed_witness_spec.rb`, each a call where the receiver's type, the static `self` or
# the tables name a method Ruby does not run, so the typed lane refuses ({DefinitionTypedWitnessFixtures} lists them
# after its own).
module DefinitionTypedReviewFixtures
  def self.fixture(...) = DefinitionTypedWitness.fixture(...)

  # Fix round 1 of #3701 (`batch6` of the review): the `f2` receiver read through each spelling that passes a value on,
  # and through a helper, an instance variable and a block parameter. The typer reads each from `Factory#make`.
  F2_BASE = <<~RUBY
    class Item; def label = "item"; end
    class Other; def label = "other"; end
    class Factory
      def make = Item.new
      BODY
    end
    class SubFactory < Factory; def make = Other.new; end
  RUBY
  F2_SHOW = {
    "f2_parenthesised" => "def show = (make).label",
    "f2_parenthesised_local" => "def show\n    x = (make)\n    x.label\n  end",
    "f2_ternary_safe_navigation" => "def show\n    x = ENV['Q'] ? nil : make\n    x&.label\n  end",
    "f2_rescue_modifier" => "def show\n    x = (make rescue nil)\n    x.label\n  end",
    "f2_memoised_ivar" => "def show\n    @cache ||= make\n    @cache.label\n  end",
    "f2_memoising_helper" => "def item = (@item ||= make)\n  def show = item.label",
    "f2_helper" => "def item = make\n  def show = item.label",
    "f2_multiple_assignment" => "def show\n    x, = make\n    x.label\n  end",
    "f2_begin" => "def show\n    x = begin\n      make\n    end\n    x.label\n  end",
    "f2_initialize_ivar" => "def initialize = @it = make\n  def show = @it.label",
    "f2_block_parameter" => "def show = make.tap { |x| x.label }"
  }.freeze
  F2 = F2_SHOW.map do |id, body|
    fixture(id, "label", "Factory.new.show; SubFactory.new.show", :opaque_receiver, F2_BASE.sub("BODY", body))
  end.freeze

  # Fix round 1 of #3701: the review's shapes where the receiver's type, the static `self` or the tables name a
  # method Ruby does not run.
  REVIEW = [
    # (a10) a project `new` on the class object builds another class's instance.
    fixture("new_dispatching", "area", "R.new.run", :opaque_receiver, <<~RUBY),
      class Shape
        def self.new(kind) = kind == :sq ? Square.allocate : super()
        def area = 0
      end
      class Square < Shape; def area = 4; end
      class R; def run = Shape.new(:sq).area; end
    RUBY
    # (a10g) a project `new` wraps the instance in a proxy.
    fixture("new_proxy", "greet", "R.new.run", :opaque_receiver, <<~RUBY),
      class Proxy; def initialize(t) = @t = t; def greet = 9; end
      class Foo
        def self.new(*) = Proxy.new(super)
        def greet = 1
      end
      class R; def run = Foo.new.greet; end
    RUBY
    # (a10h) a module the class extends defines `new`.
    fixture("new_extended", "greet", "R.new.run", :opaque_receiver, <<~RUBY),
      class Other; def greet = 2; end
      module Factory; def new(*) = Other.allocate; end
      class Foo
        extend Factory
        def greet = 1
      end
      class R; def run = Foo.new.greet; end
    RUBY
    # (a4b) a subclass defines the name under no literal name.
    fixture("dynamic_subclass", "greet", "Sub.new.run", :site_unrecoverable, <<~RUBY, nth: 1),
      class Base
        def greet = 1
        def run = greet
      end
      class Sub < Base
        %i[greet].each { |n| define_method(n) { 2 } }
      end
    RUBY
    # (a4e) the same, for a receiver the instance variable holds.
    fixture("dynamic_subclass_ivar", "greet", "R.new.run", :opaque_receiver, <<~RUBY),
      class Base; def greet = 1; end
      class Sub < Base
        %i[greet].each { |n| define_method(n) { 2 } }
      end
      class R
        def initialize = @b = (ENV["Q"] ? Base.new : Sub.new)
        def run = @b.greet
      end
    RUBY
    # (a4f) an includer defines the name under no literal name, ahead of the module.
    fixture("dynamic_includer", "greet", "Host.new.run", :unknown_self, <<~RUBY, nth: 1),
      module Greeter
        def greet = 1
        def run = greet
      end
      class Host
        include Greeter
        %i[greet].each { |n| define_method(n) { 2 } }
      end
    RUBY
    # (a4d) the class itself defines the name again under no literal name, after its `def`.
    fixture("dynamic_redefinition", "greet", "R.new.run", :site_unrecoverable, <<~RUBY),
      class C
        def greet = 1
        %i[greet].each { |n| define_method(n) { 2 } }
      end
      class R; def run = C.new.greet; end
    RUBY
    # (a8) `self` in a `class << self` body is the singleton class: `Module#greet` answers there.
    fixture("singleton_class_body", "greet", "C.reopen", :unknown_self, <<~RUBY),
      class Module; def greet = 1; end
      class C
        def self.greet = 2
        def self.reopen
          class << self
            greet
          end
        end
      end
    RUBY
    # (a6j) a local extended through `send`.
    fixture("send_extend_local", "c.greet", "R.new.run", :opaque_receiver, <<~RUBY, offset: 2),
      class C; def greet = 1; end
      module Loud; def greet = 2; end
      class R
        def run
          c = C.new
          c.send(:extend, Loud)
          c.greet
        end
      end
    RUBY
    # (a6n) a local extended through `extend_object`.
    fixture("extend_object_local", "c.greet", "R.new.run", :opaque_receiver, <<~RUBY, offset: 2),
      class C; def greet = 1; end
      module Loud; def greet = 2; end
      class R
        def run
          c = C.new
          Loud.send(:extend_object, c)
          c.greet
        end
      end
    RUBY
    # (a6f) a global variable's object extended.
    fixture("global_receiver", "$obj.greet", "R.new.run", :opaque_receiver, <<~RUBY, offset: 5),
      class C; def greet = 1; end
      module Loud; def greet = 2; end
      $obj = C.new
      $obj.extend(Loud)
      class R; def run = $obj.greet; end
    RUBY
    # (a6s) an instance variable's object extended through `send` in another method; every write of it is a
    # literal, so only the text of the project says so.
    fixture("send_extend_ivar", "@c.greet", "R.new.run", :opaque_receiver, <<~RUBY, offset: 3),
      class String; def greet = 1; end
      module Loud; def greet = 2; end
      class R
        def initialize = @c = "x"
        def wire = @c.send(:extend, Loud)
        def run = (wire; @c.greet)
      end
    RUBY
    # (a12d) a private method called on another receiver reaches `method_missing`.
    fixture("private_explicit", "greet", "R.new.run", :no_definer, <<~RUBY)
      class Ghost
        def method_missing(name, *) = 1
        def respond_to_missing?(*) = true
        private def greet = 2
      end
      class R; def run = Ghost.new.greet; end
    RUBY
  ].freeze

  def self.project(...) = DefinitionTypedWitness.project(...)

  TAG = "class Tag\n  def render_all = render\n  def render = \"tag\"\nend\n"
  LOUD = "module Loud\n  def greet = 2\nend\n"
  SELF_CALL = "class C\n  def greet = 1\n  def run = greet\nend\n"

  # Fix round 2 of #3701: a file the fold does not read that subclasses a project class through another such file
  # (o1), a support module a test subclass includes (o2), a rake task (o3); and a module mixed into an object no
  # constant names, or one no source declares (p1–p3, a7, a7c).
  ROUND2 = [
    project("outside_two_levels", "render", "DeepTag.new.render_all", :unknown_self,
            { "lib/tag.rb" => TAG, "test/support/base_tag.rb" => "class TestTag < Tag\nend\n",
              "test/deep_test.rb" => "class DeepTag < TestTag\n  def render = 'deep'\nend\n" },
            nth: 1, paths: ["lib"]),
    project("outside_support_module", "render", "ModTag.new.render_all", :unknown_self,
            { "lib/tag.rb" => TAG,
              "test/support/render_override.rb" => "module RenderOverride\n  def render = 'mod'\nend\n",
              "test/mod_test.rb" => "class ModTag < Tag\n  include RenderOverride\nend\n" },
            nth: 1, paths: ["lib"]),
    project("outside_rake_task", "render", "RakeTag.new.render_all", :unknown_self,
            { "lib/tag.rb" => TAG, "lib/tasks/tags.rake" => "class RakeTag < Tag\n  def render = 'rake'\nend\n" },
            nth: 1, paths: ["lib"]),
    fixture("prepend_through_a_parameter", "greet", "r = R.new; r.setup(A); r.run", :opaque_receiver, <<~RUBY),
      class A; def greet = 1; end
      module Loud; def greet = 2; end
      class R
        def setup(k) = k.prepend(Loud)
        def run = A.new.greet
      end
    RUBY
    fixture("extend_by_send_elsewhere", "greet", "c = C.new; Wire.call(c); c.run", :unknown_self,
            "#{LOUD}#{SELF_CALL}class Wire\n  def self.call(c) = c.send(:extend, Loud)\nend\n", nth: 2),
    fixture("singleton_class_include_elsewhere", "greet", "c = C.new; Wire.call(c); c.run", :unknown_self,
            "#{LOUD}#{SELF_CALL}class Wire\n  def self.call(c) = c.singleton_class.include(Loud)\nend\n", nth: 2),
    fixture("constant_alias_extend_self", "greet", "C.new.run", :unknown_self,
            "#{LOUD}L = Loud\nclass C\n  def initialize = extend(L)\n  def greet = 1\n  def run = greet\nend\n",
            nth: 2),
    fixture("constant_alias_extend_local", "greet", "i = C.new; Wire.call(i); i.run", :unknown_self,
            "#{LOUD}L = Loud\nclass C\n  def greet = 1\n  def run = self.greet\nend\n" \
            "class Wire\n  def self.call(i) = i.extend(L)\nend\n", nth: 2)
  ].freeze
end
