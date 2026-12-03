require "json"
require "logger"
LOG = Logger.new($stdout)

# The red team's two seeded bugs (design record, Appendix A row M1, fixture set `tp`), and a control with no hand-off.
def tp_element
  a = ["x", "y"]
  JSON.generate(a)
  a.first.upcas
end

def tp_typo_key
  h = { name: "x" }
  LOG.debug(h)
  h[:nmae].upcase
end

def control
  a = ["x"]
  a.first.upcas
end
