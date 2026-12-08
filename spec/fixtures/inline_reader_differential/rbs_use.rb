# ADR-141 WD7 amendment (#2542): `@rbs use` is read on both readers, and heads the file's RBS as the `use` directive
# it writes, so `Entry` below names `Ledger::Entry`. A clause list may continue on a deeper-indented line.
# @rbs use Ledger::Entry,
#   Ledger::_Each as _Items, Ledger::*

class Book
  #: () -> Entry
  def first = nil

  # @rbs use: Symbol
  # @rbs return: Entry?
  def find(use) = nil
end
