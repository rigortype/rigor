require "rigor/testing"
include Rigor::Testing

# Issue #4094 — the positive control: the calls below leave `h` alone, so the slot still folds.
def printed_then_compared
  h = {}
  h[:k] ||= 0
  puts h
  h.size
  assert_type("0", h[:k])
  warn "x" if h[:k] == 0
end
