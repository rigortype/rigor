module Blk
  extend ActiveSupport::Concern

  included do
    def greet = :block
  end
end

class C
  def greet = :c
  include Blk
end
