# ADR-141 WD3 guard 6: visibility, read off the Prism tree.
class Account
  #: () -> Integer
  def balance = 0

  #: () -> Integer
  private def secret = 1

  #: () -> Integer
  def named = 2
  private :named

  attr_accessor :pin #: Integer
  private :pin=

  private

  #: () -> Integer
  def sectioned = 3
end

module Helpers
  module_function

  #: () -> String
  def helper = "help"
end

class AfterHelpers
  #: () -> Integer
  def plain = 4
end
