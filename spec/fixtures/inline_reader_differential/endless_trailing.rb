# ADR-141 WD3 guard 4: a trailing `#:` on an endless `def`.
class Endless
  def answer = 42 #: Integer

  #: () -> String
  def name = "endless"
end
