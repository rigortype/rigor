# ADR-141 WD7 amendment (#2542): a file stood down for `@rbs inherits` keeps its `@rbs use`, so the short names its
# skeleton writes (the tag's type argument, a `Data.define` member's type) resolve through the import.
# @rbs use Ledger::Entry

module Shelf
  # @rbs inherits Array[Entry]
  class Names < Array
    #: () -> Integer
    def total = size
  end

  Row = Data.define(
    :entry #: Entry
  )
end
