class Thumb
  extend Shell

  def self.convert(path) = "convert #{shell_quote(path)}"
end

class Preview
  include Shell

  def command = "convert #{shell_quote('in.png')}"
end
