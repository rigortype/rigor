# frozen_string_literal: true

# ADR-103 WD20 — a memoizing write to the receiver's own ivar is `mutate.self.memo`, which `%a{pure}` tolerates,
# directly and through a call edge. Anything else the method does still counts.
module MemoWrites
  class Profile
    def initialize(name)
      @name = name
    end

    def display_name
      @display_name ||= @name.upcase
    end
  end

  class Registry
    def self.shared
      @@shared ||= {}
    end
  end

  class Person
    def initialize(first, last, profile)
      @first = first
      @last = last
      @profile = profile
    end

    def full_name
      @full_name ||= "#{@first} #{@last}"
    end

    def label = @profile.display_name

    def touch
      @touched = true
    end

    def cached_tags(tags)
      return @tags if @tags

      @tags = tags << :seen
    end

    def guarded_unless
      @guarded = compute unless defined?(@guarded)
      @guarded
    end

    def reset_too
      @value ||= compute
      @value = nil if @value.zero?
      @value
    end

    def lazy
      return @lazy if @lazy

      @lazy = File.read("x")
    end

    def compute = 1

    # Memoize-then-mutate: the memoized object is changed in the same method, so the write is not a cache fill.
    def push_paren(item)
      (@d ||= []) << item
    end

    def push_local(item)
      list = (@e ||= [])
      list << item
    end

    def push_bare(item)
      list = @k ||= []
      list << item
    end

    def index_paren(key)
      (@g ||= {})[key] = compute
    end

    def reflective_reset
      @i ||= compute
      instance_variable_set(:@i, 2)
    end

    # Memo writes whose value is only returned or read.
    def endless_memo = (@em ||= compute)

    def returned_memo
      return @rm ||= compute
    end

    def frozen_memo
      (@fm ||= compute.to_s).freeze
    end

    # A memoized accessor, and methods that mutate what it returns: the change is the receiver's own state.
    def listeners
      @listeners ||= []
    end

    def subscribe(listener)
      listeners << listener
      nil
    end

    def cache
      @cache ||= {}
    end

    def store(key, value)
      cache[key] = value
    end

    # A memo write inside a value-producing branch or block, whose result the method then mutates.
    def branch_memo(shared, item)
      list = if shared then @sh ||= [] else [] end
      list << item
    end

    def begin_memo(item)
      list = begin
        @bm ||= []
      end
      list << item
    end

    def block_memo(item)
      [1].map { @mm ||= [] }.first << item
    end

    def case_memo(key, item)
      list = case key
             when :a then @cm ||= []
             else []
             end
      list << item
    end

    # A one-shot flag is state, not a cache.
    def close!
      @closed ||= true
    end

    # Controls that report whatever the memo rule says.
    def push_after(item)
      @c ||= []
      @c << item
    end

    def index_or(key)
      @f ||= {}
      @f[key] ||= compute
    end

    def reset_after
      @b ||= compute
      @b = nil
    end

    def counter
      @n = (@n || 0) + 1
    end
  end
end
