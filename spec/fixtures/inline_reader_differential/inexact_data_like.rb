# ADR-141 WD3 guard 2: a `Data.define` whose members are not literal symbols is not declared, where the gem declares
# it with a `new` that takes no argument.
class Fields
  FIELDS = %i[a b].freeze
  Spread = Data.define(*FIELDS)
  Named = Data.define("a", "b")

  #: () -> Integer
  def count = 2
end
