# RDoc directives are not annotations.
class Documented
  #: () -> Integer
  def visible = 1

  def hidden #:nodoc:
    2
  end

  #:stopdoc:
  def internal = 3
  #:startdoc:
end
