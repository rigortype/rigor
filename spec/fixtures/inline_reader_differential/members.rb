# Mixins, attributes, ivars, constants and superclass arguments both readers read alike.
module Countable
end

class Inventory < Array #[String]
  # @rbs @owner: String

  include Countable
  extend Comparable

  attr_reader :size_limit #: Integer
  attr_writer :label #: String

  MAX = 10 #: Integer

  # @rbs (Integer) -> String
  #    | (String) -> String
  def describe(value) = value.to_s

  #: %a{pure} () -> Integer
  def total = 0
end
