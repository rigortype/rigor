# ADR-141 WD3 guard 5: `@rbs use` stands the whole file down. The built-in parser does not read it, so `Entry` below
# would resolve without the import, to another class or to none.
# @rbs use Ledger::Entry

class Book
  #: () -> Entry
  def first = nil
end
