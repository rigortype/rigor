class Account
  def initialize
    @owner = "ada"
    @token = "secret"
  end

  def instance_variables_to_inspect = [:@owner]
end

puts Account.new.inspect.sub(/0x\h+/, "")
p Account.new.instance_variables_to_inspect
