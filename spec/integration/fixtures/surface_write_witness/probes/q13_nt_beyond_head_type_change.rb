# cell: bounded/every/table
# assumption: NT
# ruby: 3
# ruby -w: none
# today: call.undefined-method@10
# note: NT probe: an inherited def (not value-pinned) is replaced, on the subclass, by a method of another return class. Ruby prints 3. A tier that keeps the nominal Symbol reports `undefined method chars for Symbol`.
class Base; def greet = ARGV.size.to_s.to_sym; end
class Page < Base; end
[Page].each { |k| k.send(:define_method, %w[greet].first) { "abc" } }
puts Page.new.greet.chars.size
