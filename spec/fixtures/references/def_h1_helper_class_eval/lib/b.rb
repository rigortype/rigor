module Helper1
  def self.patch(base) = base.class_eval { def greet = :helper }
end

class C
  include Concern1
end
