module Concern1
  def self.included(base) = Helper1.patch(base)
end

class C
  def greet = :c
end
