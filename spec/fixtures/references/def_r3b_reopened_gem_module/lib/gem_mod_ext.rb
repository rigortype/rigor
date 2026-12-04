module GemMod
  def extra = 1
end

class Base
  def greet = :base
end

class C < Base
  include GemMod
end
