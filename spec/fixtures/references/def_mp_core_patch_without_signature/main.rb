require_relative "vendor/core_ext/enumerable"

class Base
  def index_by = :base
end

class C < Base
  include Enumerable
end

p C.new.index_by
