# frozen_string_literal: true

# Issues #3582 and #3583 — a mixin argument that a constant of the same body binds to modules is read as those
# modules: `HELPER = Polite; include HELPER` mixes in `Polite`, `MODS = [Loud].freeze; include(*MODS)` mixes in
# `Loud`. Every other binding keeps the decline (`Dynamic[top]`): a conditional, repeated, `||=` or `remove_const`'d
# constant, an unfrozen array and a splat of a method call. (A reference whose name the body rebinds between the
# write and the include is pinned in `mixin_tables_spec.rb`: a second `Polite` here would cloud every row.) The
# prepend row uses a module of its own: one module both included and prepended declines either way today. Each
# `# =>` comment is what Ruby 4.0.5 prints for the call.

module Polite
  def greet = :polite
end

module Loud
  def greet = :loud
end

module Shout
  def greet = :shout
end

class Base
  def greet = :base
end

class AliasPage < Base
  HELPER = Polite
  include HELPER

  def run = greet
end

class SplatPage < Base
  MODS = [Loud].freeze
  include(*MODS)

  def run = greet
end

class TwoPage < Base
  BOTH = [Loud, Polite].freeze
  include(*BOTH)

  def run = greet
end

class PrependPage < Base
  FIRST = Shout
  prepend FIRST

  def run = greet
end

class ConditionalPage < Base
  if Base
    MAYBE = Polite
  end
  include MAYBE

  def run = greet
end

class RepeatedPage < Base
  TWICE = Polite
  TWICE = Loud
  include TWICE

  def run = greet
end

class MemoPage < Base
  MEMO ||= Polite
  include MEMO

  def run = greet
end

class RemovedPage < Base
  GONE = Polite
  include GONE

  def run = greet
end
RemovedPage.send(:remove_const, :GONE)

class UnfrozenPage < Base
  LIST = [Loud]
  include(*LIST)

  def run = greet
end

class CallPage < Base
  def self.mods = [Loud]
  include(*mods)

  def run = greet
end

require "rigor/testing"
include Rigor::Testing

assert_type(":polite", AliasPage.new.run) # => :polite
assert_type(":loud", SplatPage.new.run) # => :loud
assert_type(":loud", TwoPage.new.run) # => :loud
assert_type(":shout", PrependPage.new.run) # => :shout
assert_type("Dynamic[top]", ConditionalPage.new.run) # => :polite
assert_type("Dynamic[top]", RepeatedPage.new.run) # => :loud
assert_type("Dynamic[top]", MemoPage.new.run) # => :polite
assert_type("Dynamic[top]", RemovedPage.new.run) # => :polite
assert_type("Dynamic[top]", UnfrozenPage.new.run) # => :loud
assert_type("Dynamic[top]", CallPage.new.run) # => :loud
