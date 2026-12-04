class Item
  def label = "item"
end

class Proxy
  def initialize(target) = @target = target
  def method_missing(name, *args) = @target.public_send(name, *args)
  def respond_to_missing?(name, include_private = false) = @target.respond_to?(name, include_private) || super
end

class LoudProxy < Proxy
  def label = super.upcase
end

puts LoudProxy.new(Item.new).label
