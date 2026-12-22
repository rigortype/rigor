# ADR-129 G1' witness for :in_redo_loop. A loop a `redo` targets installs the flag around its passes, and a loop in
# value position is typed by evaluating it, so each `redo` loop here reads the flag inside `type_of`.
class Probe
  def run
    i = 0
    values = [
      while i < 3
        i += 1
        j = 0
        k = while j < 3
              j += 1
              redo if j == 2
              break j
            end
        redo if i == 2
        break k
      end
    ]
    values
  end
end
Probe.new.run
