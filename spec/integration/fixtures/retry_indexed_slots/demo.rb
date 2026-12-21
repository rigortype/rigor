require "rigor/testing"
include Rigor::Testing

# Issue #3107 — `retry` carries an indexed-slot narrowing (`h[:k]`, `a[0]`) back to the top of the `begin` body
# joined with the slot's state on every retry path, as it does a local's binding. The values in each comment are
# what Ruby 4.0 reads at the top of the body on each pass, with `flaky` raising on the first two calls. A slot the
# body or a rescue clause rewrites through a receiver whose own type the write moves (a literal hash or array) reads
# that receiver's element type: the receiver's rebind drops the narrowing. The `GUARD` rows read the same before the
# fix, by that route.

def flaky; end

# 0, 1, 2
def counted_slot
  h = {}
  h[:k] ||= 0
  begin
    assert_type("Integer", h[:k])
    warn "first" if h[:k] == 0
    h[:k] += 1
    flaky
  rescue StandardError
    retry
  end
end

# 0, "s", "s"
def rewritten_element
  a = [0]
  begin
    assert_type("Dynamic[top] | Integer | String", a[0]) # GUARD
    a[0] = "s"
    flaky
  rescue StandardError
    retry
  end
end

class SlotHolder
  # 0, nil, nil
  def ivar_receiver
    @h = { k: 0 }
    begin
      assert_type("Dynamic[top] | Integer | nil", @h[:k]) # GUARD
      @h[:k] = nil
      flaky
    rescue StandardError
      retry
    end
  end
end

# 0 only: the clause that retries never matches what `flaky` raises here.
def non_matching_retry
  h2 = { k: 0 }
  begin
    warn "zero" if h2[:k] == 0 # GUARD
    h2[:k] = 1
    flaky
  rescue ArgumentError
    retry
  rescue StandardError
    nil
  end
end

# 0, :new, :new
def rebound_receiver
  h3 = { k: 0 }
  begin
    assert_type("0 | :new", h3[:k]) # GUARD
    h3 = { k: :new }
    flaky
  rescue StandardError
    retry
  end
end

# 0, :r, :r
def written_in_rescue
  h = {}
  h[:k] ||= 0
  begin
    assert_type("Dynamic[top] | Integer | Symbol", h[:k]) # GUARD
    flaky
  rescue StandardError
    h[:k] = :r
    retry
  end
end

# 0, 1, 2: the rescue clause moves the slot's narrowing itself, so the entry joins it and widens the counter.
def incremented_in_rescue
  h = {}
  h[:k] ||= 0
  begin
    assert_type("Integer", h[:k])
    warn "first" if h[:k] == 0
    flaky
  rescue StandardError
    h[:k] += 1
    retry
  end
end

# 0 on every pass: nothing on a retry path writes the slot, so the narrowing stays.
def untouched_slot
  h = {}
  h[:k] ||= 0
  begin
    assert_type("0", h[:k])
    flaky
  rescue StandardError
    retry
  end
end

# A receiver declared `Hash[Symbol, Integer?]`: no pass reads `nil` at the top of the body, so a local copy of the
# slot reports no possible-nil receiver. The rescue clause enters with no narrowing for a slot the body writes (the
# raise sources disagree on it), and the slot must not fall back to the declared `Integer?`.
# 0, 1, 2
def typed_body_write
  h = opt_hash
  h[:k] ||= 0
  begin
    x = h[:k]
    assert_type("0 | Integer", x)
    x.succ
    h[:k] += 1
    flaky
  rescue StandardError
    retry
  end
end

# 0, 7, 7
def typed_rescue_write
  h = opt_hash
  h[:k] ||= 0
  begin
    x = h[:k]
    assert_type("0 | Dynamic[top] | Integer", x)
    x.succ
    flaky
  rescue StandardError
    h[:k] = 7
    retry
  end
end

# 0, nil, nil: the clause clears the slot, which drops its narrowing on a receiver whose type the write does not
# move, so the slot joins `Dynamic[top]` and `x == 0` does not fold.
def cleared_in_rescue
  h = nil_hash
  h[:k] ||= 0
  begin
    x = h[:k]
    assert_type("0 | Dynamic[top]", x)
    warn "first" if x == 0
    flaky
  rescue StandardError
    h[:k] = nil
    retry
  end
end

class TypedSlots
  # 0, 1, 2, then the clause stops retrying.
  def self.counter_guarded
    h = opt_hash
    h[:k] ||= 0
    tries = 0
    begin
      x = h[:k]
      assert_type("0 | Integer", x)
      x.succ
      h[:k] += 1
      flaky
    rescue StandardError
      tries += 1
      retry if tries < 3
    end
  end
end
