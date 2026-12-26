# ADR-129 G1' witness for :in_loop_pass. The outer loop enters past a match, so its head is settled over a pass, which
# installs the flag, and a loop in value position is typed by evaluating it, so the inner loop reads the flag inside
# `type_of` and floors its own head.
class Probe
  def run(s)
    return unless s =~ /(\d+)/

    i = 0
    values = nil
    while i < 3
      j = 0
      values = [
        while j < 3
          j += 1
          break $1
        end
      ]
      i += 1
    end
    values
  end
end
Probe.new.run("a1")
