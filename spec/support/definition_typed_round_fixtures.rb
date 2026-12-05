# frozen_string_literal: true

require_relative "definition_typed_witness"

# Fix rounds 2 and 3 of #3701 (#143 S4, issue #3564): the reviews' multi-file and mixin shapes for
# `spec/integration/definition_typed_witness_spec.rb` ({DefinitionTypedWitnessFixtures} lists them after its own).
module DefinitionTypedRoundFixtures
  def self.fixture(...) = DefinitionTypedWitness.fixture(...)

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

  SEARCHABLE = <<~RUBY
    module Searchable
      def self.included(base) = base.extend(ClassMethods)

      module ClassMethods
        def search = :module
      end
    end
  RUBY

  # Fix round 3 of #3701: a mixin on a hook's parameter lands on the hook owner's includers, extenders or
  # subclasses, which the project and the outside closure name.
  ROUND3 = [
    # The module a hook extends the includer with defines the name: Ruby runs it, and the answer refuses (the tables
    # read the hook's edge on the class object's chain first).
    fixture("hook_class_methods", "search", "R.new.run", :singleton_hook,
            "#{SEARCHABLE}class Issue\n  include Searchable\nend\nclass R\n  def run = Issue.search\nend\n"),
    # It defines another name: the hook does not reach this one, and the class's own method answers.
    fixture("hook_class_methods_other_name", "title", "R.new.run", :holds,
            "#{SEARCHABLE}class Issue\n  include Searchable\n  def self.title = :issue\nend\n" \
            "class R\n  def run = Issue.title\nend\n"),
    # A test class includes the hook's owner beside subclassing the class: the hook's module lands on it.
    project("hook_outside_includer", "greet", "FakeBase.new.run", :unknown_self,
            { "lib/a.rb" => "module Loud\n  def greet = 2\nend\nmodule Hooked\n  " \
                            "def self.included(base) = base.prepend(Loud)\nend\nclass Base\n  def greet = 1\n  " \
                            "def run = greet\nend\n",
              "test/fake.rb" => "class FakeBase < Base\n  include Hooked\nend\n" },
            nth: 2, paths: ["lib"]),
    # (h10c) An `inherited` hook prepends a module a test file declares into a subclass a test file declares: the
    # answer that reaches the hook's owner refuses.
    project("hook_outside_subclass", "greet", "TSub.new.run", :unknown_self,
            { "lib/base.rb" => "class Base\n  def self.inherited(sub)\n    super\n    " \
                               "sub.prepend(OutsideLoud)\n  end\n  def greet = 1\n  def run = greet\nend\n",
              "test/support/outside_loud.rb" => "module OutsideLoud\n  def greet = 2\nend\n",
              "test/t_test.rb" => "class TSub < Base\nend\n" },
            nth: 1, paths: ["lib"]),
    # (h8c) `Const.new` where the class's project `self.new` returns a module: a mixin into an unknown object.
    fixture("new_returning_a_module", "greet", "install(Host); Host.new.run", :unknown_self, <<~RUBY, nth: 2),
      module Loud; def greet = 2; end
      class Host
        def greet = 1
        def run = greet
      end
      class Patch
        def self.new(*) = Loud
      end
      def install(k) = k.prepend(Patch.new)
    RUBY
    # `base.send(:include, X)` in a hook puts `X` ahead of the includer's superclass.
    fixture("hook_send_include", "greet", "C.new.run", :unknown_self, <<~RUBY, nth: 2)
      module Loud; def greet = 2; end
      module Hooked
        def self.included(base) = base.send(:include, Loud)
      end
      class Base; def greet = 1; end
      class C < Base
        include Hooked
        def run = greet
      end
    RUBY
  ].freeze
end
