# Issue #4094 — the positive control: the calls below leave `h` alone, so the slot still folds.
def printed_then_compared
  h = {}
  h[:k] ||= 0
  puts h
  h.size
  warn "x" if h[:k] == 0
end
