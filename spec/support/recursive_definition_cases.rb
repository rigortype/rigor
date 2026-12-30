# frozen_string_literal: true

require "rbs"

# Issue #4148 — signatures whose definitions ask for themselves, and the look-alikes that do not. Ruby runs none of
# them: each is a defect (or not) in the signatures alone.
module RecursiveDefinitionCases
  # rbs 3.x has no `singleton(…)` self type: the text does not parse, so there is nothing to loop over.
  SINGLETON_SELF_TYPES =
    begin
      RBS::Parser.parse_signature(
        RBS::Buffer.new(name: "probe.rbs", content: "module M : singleton(Object)\nend\n")
      )
      true
    rescue RBS::BaseError
      false
    end

  # name => [signatures, class to ask, side to ask]
  OVERFLOWING = {
    "a module that is its own singleton self type" => [
      "module M1 : singleton(M1)\n  def x: () -> Integer\nend\n", "M1", :singleton
    ],
    "a self type naming a class that includes the module" => [
      "module M1 : singleton(K1)\n  def x: () -> Integer\nend\nclass K1\n  include M1\nend\n", "K1", :instance
    ],
    "two modules naming each other" => [
      "module M1 : singleton(M2)\nend\nmodule M2 : singleton(M1)\n  def x: () -> Integer\nend\n", "M1", :instance
    ],
    "a self type naming a subclass of the including class" => [
      "module M1 : singleton(K1)\nend\nclass K1 < K0\nend\nclass K0\n  include M1\nend\n", "K1", :instance
    ],
    "a self-typed module that is extended" => [
      "module M1 : singleton(M1)\n  def x: () -> Integer\nend\nclass K\n  extend M1\nend\n", "K", :singleton
    ]
  }.freeze

  # rbs reports these two itself, with its own `RecursiveAncestorError`.
  REPORTED_BY_RBS = {
    "a self type naming a class that extends the module" => [
      "module M1 : singleton(K1)\nend\nclass K1\n  extend M1\nend\n", "K1", :singleton
    ],
    "a module that is its own instance self type" => [
      "module M1 : M1\n  def x: () -> Integer\nend\nclass K\n  include M1\nend\n", "K", :instance
    ]
  }.freeze

  # A `singleton(T)` self type that nothing leads back from.
  ACYCLIC = <<~RBS
    class Base
      def self.table: () -> String
    end
    class Sub < Base
    end
    module Unrelated : singleton(Base)
      def y: () -> Integer
    end
    class Other
      include Unrelated
    end
    module Ext : singleton(Base)
      def z: () -> Integer
    end
    class Third
      extend Ext
    end
  RBS
end
