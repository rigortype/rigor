require "stringio"
require "rigor/testing"
include Rigor::Testing

# Issue #1429 — a guard's narrowing of a global holds until code may run that rebinds the global. A method the project
# defines may (`reset_sep`, `helper_that_writes_stdout`), and so may a block such a method runs, a lambda, and an
# unresolved callee. A core or standard-library method does not, so the narrowing survives `$sep.strip`, `puts` and
# `$stdout.flush`. Restoring reads the union of the pre-guard binding and the narrowed one, and a call that may reach a
# project method writing the global adds `Dynamic[top]` to it (issue #4140).
#
# Each example puts only the call under test between the guard and the read: an `assert_type` is itself a call the
# scan cannot resolve, so it asserts after that call or in a method of its own. Ruby 4.0.5, with an argument given
# (`$sep` is ","): the reported calls raise NoMethodError on nil, the quiet ones return normally.

$stdout = STDOUT
$sep = nil if ARGV.empty?
$sep = "," unless ARGV.empty?

def reset_sep
  $sep = nil
end

def helper_that_writes_stdout
  $stdout = STDOUT if ARGV.include?("--reset")
end

def with_retry = yield

def kept_across_core_calls
  return unless $sep

  $sep.strip
  puts $sep
  format("%s", $sep)
  copy = $sep
  copy.length # QUIET-1429
end

def kept_in_core_block
  return unless $sep

  [1, 2].each { puts "tick" }
  copy = $sep
  copy.length # QUIET-1429
end

def dropped_by_project_call
  return unless $sep

  reset_sep
  copy = $sep
  copy.length # FIRES-1429 call.possible-nil-receiver
end

def dropped_by_project_call_in_argument
  return unless $sep

  puts(reset_sep)
  copy = $sep
  copy.length # FIRES-1429 call.possible-nil-receiver
end

def dropped_by_block_that_rebinds
  return unless $sep

  [1, 2].each { reset_sep }
  copy = $sep
  copy.length # FIRES-1429 call.possible-nil-receiver
end

def dropped_in_project_helper_block
  return unless $sep

  with_retry do
    copy = $sep
    copy.length # FIRES-1429 call.possible-nil-receiver
  end
end

def dropped_in_lambda
  return unless $sep

  -> { assert_type('","?', $sep) }
end

def dropped_by_unresolved_callee(untyped)
  return unless $sep

  untyped.anything
  assert_type('"," | Dynamic[top] | nil', $sep)
end

# The issue's pair, on a guard that narrows `$stdout` to a subclass of `IO` (a `StringIO` guard reads `bot`, see
# `streams.rb`). A helper that may rewrite `$stdout` restores it to the union with the pre-guard `IO`, which keeps
# `.mtime` quiet, since the helper may leave the `File` there; a core `flush` keeps the narrowing. Ruby 4.0.5 under a
# `File`, without `--reset`: the file's mtime, twice. The base engine reported both (`IO` has no `mtime`).
def with_helper
  $stdout.is_a?(File) ? (helper_that_writes_stdout; $stdout.mtime) : nil # QUIET-1429
end

def with_flush
  $stdout.is_a?(File) ? ($stdout.flush; $stdout.mtime) : nil # QUIET-1429
end

def restored_type
  return unless $stdout.is_a?(File)

  helper_that_writes_stdout
  assert_type("Dynamic[top] | File | IO", $stdout)
end

# A constant's narrowing is restored the same way; the guard's own reading is asserted apart.
def constant_narrowed = (assert_type("File", STDOUT) if STDOUT.is_a?(File))

def constant_restored
  return unless STDOUT.is_a?(File)

  reset_sep
  assert_type("File | IO", STDOUT)
end

# `$>` is the variable `$stdout` names, so a write to it ends a guard's narrowing of `$stdout` (Ruby 4.0.5: `$stdout`
# is `STDOUT` after the write).
def alias_write
  return unless $stdout.is_a?(File)

  $> = STDOUT
  assert_type("File | IO", $stdout)
end

# Issue #1446 — a class guard disjoint from a receiver's binding leaves the receiver `bot`, but a value that passes the
# guard at run time is of the guarded class, and a call on it dispatches there: `Proc#call` runs code the method does
# not show, and so may a call on what `Array#each` yields.
CB = :x

def dropped_by_call_on_guarded_proc
  return unless $sep
  return unless CB.is_a?(Proc)

  CB.call
  copy = $sep
  copy.length # FIRES-1429 call.possible-nil-receiver
end

def dropped_by_call_on_what_a_guarded_array_yields
  return unless $sep

  list = {}
  return unless list.is_a?(Array)

  list.each { |item| item.run }
  copy = $sep
  copy.length # FIRES-1429 call.possible-nil-receiver
end
