module ES
  extend self

  def helper = :instance
  def self.helper = :singleton
end

class User
  include ES

  def show = helper
end

p ES.helper
p User.new.show
