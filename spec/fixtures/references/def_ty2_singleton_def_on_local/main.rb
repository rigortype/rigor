class C
  def greet = :c
end

class Runner
  def run(y)
    def y.greet = :own
    y
  end
end

p Runner.new.run(C.new).greet
