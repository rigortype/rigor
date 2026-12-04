class Settings
  attr_reader :port

  def host = @host

  def host=(value)
    @host = value
  end

  def port=(value)
    @port = Integer(value)
  end
end
