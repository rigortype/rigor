module Loud
  def greet = :loud
end

class C
  def greet = :c
end

class Runner
  def run(x) = x.extend(Loud)
end

p Runner.new.run(C.new).greet
