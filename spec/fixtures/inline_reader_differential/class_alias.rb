# `#: class-alias`, read only by the built-in reader.
class Original
  #: () -> Integer
  def count = 1
end

Alias = Original #: class-alias
