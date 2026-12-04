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
  end
end
