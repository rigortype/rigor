# A stand-in for ActiveSupport::Concern: `included do` bodies run in the includer.
module ActiveSupport
  module Concern
    def self.extended(base) = base.instance_variable_set(:@_blocks, [])

    def included(base = nil, &block)
      return @_blocks << block if base.nil?

      @_blocks.each { |body| base.class_eval(&body) }
    end
  end
end
