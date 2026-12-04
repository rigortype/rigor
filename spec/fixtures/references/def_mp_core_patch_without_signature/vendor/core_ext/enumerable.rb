# A stand-in for a library that patches a core module and ships no signature.
module Enumerable
  def index_by = :core_ext
end
