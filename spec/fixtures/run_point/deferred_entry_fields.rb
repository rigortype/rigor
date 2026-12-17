# ADR-138 G2 (#3779): programs whose deferred entries and run-point restores move Scope fields, read by
# spec/rigor/scope/field_policy_spec.rb. Every field a restore or an entry moves here must have a non-keep cell.

class G2
  LIM = nil
  def initialize; @io = nil; @list = []; end
  def helper = nil

  def a(s = nil, t = "x")
    cb = nil
    arr = []
    h = { a: 1 }
    str = "abc"
    return unless s.is_a?(String)
    return unless @io.is_a?(String)
    return unless $g.is_a?(String)
    return unless LIM.is_a?(String)
    return unless h[:a]
    return unless str.strip.is_a?(String)
    return if arr.empty?
    return unless t =~ /(a)/
    $_ = "l"
    begin
      raise "x"
    rescue => e
      run = proc { cb.call; s.length; arr.first; h[:a]; str.strip; $1; $_; $!; @io.length; $g.length; LIM.length; e }
      la = -> { cb; s; arr; h; str }
      l2 = lambda { cb; s; arr; h; str }
      define_singleton_method(:zz) { cb; s; arr; h; str }
      Thread.new { cb; s; arr; h; str; $1 }
      at_exit { cb; s; arr }
      [1].each { |x| cb; s; arr; h; str; x }
      helper { cb; s; arr; h; str }
    end
    cb = -> { :ok }
    s = nil
    arr = [1]
    h = {}
    str = nil
    run.call
    [la, l2]
  end

  def b(x)
    v = x
    return unless v.is_a?(Integer)
    never = v.is_a?(String) ? v : nil
    w = []
    w << 1
    pr = proc { v + 1; w.size; never }
    v = "s"
    w = nil
    never = 1
    pr
  end
end
END { $g }

class Foo
  attr_accessor :name
  def initialize; @name = nil; @items = []; end

  def m(x, h, s)
    cfg = h
    return unless cfg[:a]
    return unless cfg.fetch(:b).is_a?(String)
    v = x
    return unless v.is_a?(Integer)
    return unless v.is_a?(String)
    list = []
    list << 1
    str = +"a"
    str << "b"
    o = Foo.new
    o.name = "n"
    return unless o.name
    hh = { a: 1 }
    hh[:b] ||= 2
    iv = @items
    nm = @name
    first = s.first
    pr = proc { cfg[:a]; cfg.fetch(:b); v; list.size; str; o.name; hh[:b]; iv; nm; first }
    cfg = nil
    v = nil
    list = nil
    str = nil
    o = nil
    hh = nil
    iv = nil
    nm = nil
    first = nil
    pr
  end
end

LIM = nil
NAMES = %w[a b].freeze
class C
  def initialize; @io = nil; end
  def helper = nil

  def guards
    return unless $g.is_a?(String)
    return unless @io.is_a?(String)
    return unless LIM.is_a?(String)
    run = -> { $g.length; @io.length; LIM.length }
    helper
    run
  end

  def locals(x, y)
    v = x
    return unless v == 1
    w = y
    return if w.nil?
    names = NAMES
    list = []
    list << 1
    opt = x ? [1] : []
    h = {}
    h[:k] ||= 1
    pr = proc { v; w; names; list.size; opt; h[:k] }
    v = nil
    w = nil
    names = nil
    list = nil
    opt = nil
    h = nil
    pr
  end
end
