# cell: bounded/every/table
# assumption: NT
# ruby: 3
# ruby -w: method redefined (greet)
# today: call.undefined-method@9
# note: NT probe: the replacement returns another class. Ruby prints 3 (String#chars); a tier that keeps the nominal Symbol reports `undefined method chars for Symbol`.
class Page; def name = :n; def greet = name.to_sym; end
[Page].each { |k| k.send(:define_method, %w[greet].first) { "abc" } }
puts Page.new.greet.chars.size
