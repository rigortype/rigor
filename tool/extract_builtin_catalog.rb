#!/usr/bin/env ruby
# frozen_string_literal: true

# Extracts a PHPStan-functionMap-style catalog of CRuby built-in methods from the reference checkout at
# `references/ruby` and the RBS signatures the locked `rbs` gem ships. Topics handled by this tool today:
# Numeric/Integer/Float, String/Symbol, and Array.
#
# Usage:
#   ruby tool/extract_builtin_catalog.rb              # all topics
#   ruby tool/extract_builtin_catalog.rb numeric      # one topic
#   ruby tool/extract_builtin_catalog.rb string array # several topics
#
# Each topic reads:
# - `Init_<Topic>()` in the matching `references/ruby/<topic>.c` —
#   flat C registration block (rb_define_class / _method / _alias /
#   _const / _include_module). Parsed with regex over the bracketed
#   function body; this is robust because the block is a
#   straightforward sequence of single-statement macro calls.
# - The matching `references/ruby/<topic>.rb` prelude (when one
#   exists). Parsed with Prism. Records `Primitive.attr!` markers
#   (notably `:leaf`) and the C target named inside
#   `Primitive.cexpr!` so each prelude method is linked back to its
#   underlying `rb_*` function.
# - The matching `core/<class>.rbs` files (`stdlib/` for a default gem)
#   inside the installed `rbs` gem. Parsed with that same gem and joined onto each (class, selector, kind)
#   record.
#
# Purity classification (per method):
#
# - `leaf` — prelude :leaf marker (VM-enforced), or C body uses no
#   dispatch / yield / mutation primitives.
# - `trivial` — prelude body is a single literal return (self /
#   true / false / nil / Integer literal).
# - `leaf_when_numeric` — C body falls through to
#   `rb_num_coerce_*` only when an operand is non-numeric; safe to
#   fold when every argument is itself a concrete numeric.
# - `inline_block` — prelude :inline_block / :use_block.
# - `block_dependent` — C body uses `rb_yield*` / `rb_block_given_p`.
# - `mutates_self` — C body calls `rb_check_frozen` (typical
#   prelude to mutation).
# - `dispatch` — C body calls user-redefinable methods (rb_funcall*,
#   rb_equal, rb_Float, num_funcall*, etc).
# - `unknown` — C body not located in indexed C files.

# Without Bundler, `require "rbs"` activates the newest installed gem, and the catalogs would quote that version.
ENV["BUNDLE_GEMFILE"] = File.expand_path("../Gemfile", __dir__)
require "bundler/setup"

require "prism"
require "rbs"
require "yaml"
require "fileutils"
require "set"

ROOT = File.expand_path("..", __dir__)

# The gem Bundler resolved from `Gemfile.lock`, so the catalogs quote the signatures Rigor checks against. `rbs_paths`
# below is relative to its root, and the catalogs cite it as `rbs/<path>`; the version is recorded once per file.
RBS_GEM = Gem.loaded_specs.fetch("rbs")

# ---------------------------------------------------------------------
# Per-topic configuration table. Adding a new topic is purely a data change here — no class needs editing.
# ---------------------------------------------------------------------

# Class-variable globals that show up in any Init_* block. Each topic merges its own additions on top of this base.
BASE_CLASS_VARS = {
  "rb_cObject" => "Object",
  "rb_cBasicObject" => "BasicObject",
  "rb_eStandardError" => "StandardError",
  "rb_eRuntimeError" => "RuntimeError",
  "rb_eRangeError" => "RangeError",
  "rb_eTypeError" => "TypeError",
  "rb_eArgError" => "ArgumentError",
  "rb_eIndexError" => "IndexError",
  "rb_eKeyError" => "KeyError",
  "rb_eNotImpError" => "NotImplementedError",
  "rb_eNameError" => "NameError",
  "rb_eFrozenError" => "FrozenError",
  "rb_mComparable" => "Comparable",
  "rb_mEnumerable" => "Enumerable",
  "rb_mKernel" => "Kernel",
  "rb_cNumeric" => "Numeric",
  "rb_cInteger" => "Integer",
  "rb_cFloat" => "Float",
  "rb_cString" => "String",
  "rb_cSymbol" => "Symbol",
  "rb_cArray" => "Array",
  "rb_cHash" => "Hash",
  "rb_cRegexp" => "Regexp",
  "rb_cRange" => "Range",
  "rb_cEncoding" => "Encoding",
  "rb_cMatchData" => "MatchData",
  "rb_cSet" => "Set",
  "rb_cTime" => "Time",
  "rb_cDate" => "Date",
  "rb_cDateTime" => "DateTime",
  "rb_cRational" => "Rational",
  "rb_cComplex" => "Complex",
  "rb_cPathname" => "Pathname",
  "rb_cRandom" => "Random",
  "rb_cStruct" => "Struct",
  "rb_cProc" => "Proc",
  "rb_cMethod" => "Method",
  "rb_cUnboundMethod" => "UnboundMethod",
  "rb_eException" => "Exception"
}.freeze

TOPICS = {
  "numeric" => {
    init_function: "Init_Numeric",
    ruby_c_path: "references/ruby/numeric.c",
    ruby_prelude_path: "references/ruby/numeric.rb",
    rbs_paths: {
      "Numeric" => "core/numeric.rbs",
      "Integer" => "core/integer.rbs",
      "Float" => "core/float.rbs"
    },
    c_index_paths: %w[references/ruby/numeric.c references/ruby/bignum.c references/ruby/object.c],
    output_path: "data/builtins/ruby_core/numeric.yml"
  },
  "string" => {
    init_function: "Init_String",
    ruby_c_path: "references/ruby/string.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "String" => "core/string.rbs",
      "Symbol" => "core/symbol.rbs"
    },
    c_index_paths: %w[references/ruby/string.c],
    output_path: "data/builtins/ruby_core/string.yml"
  },
  "array" => {
    init_function: "Init_Array",
    ruby_c_path: "references/ruby/array.c",
    ruby_prelude_path: "references/ruby/array.rb",
    rbs_paths: {
      "Array" => "core/array.rbs"
    },
    c_index_paths: %w[references/ruby/array.c],
    output_path: "data/builtins/ruby_core/array.yml"
  },
  "hash" => {
    init_function: "Init_Hash",
    ruby_c_path: "references/ruby/hash.c",
    ruby_prelude_path: "references/ruby/hash.rb",
    rbs_paths: {
      "Hash" => "core/hash.rbs"
    },
    c_index_paths: %w[references/ruby/hash.c],
    output_path: "data/builtins/ruby_core/hash.yml"
  },
  "io" => {
    init_function: "Init_IO",
    ruby_c_path: "references/ruby/io.c",
    ruby_prelude_path: "references/ruby/io.rb",
    rbs_paths: {
      "IO" => "core/io.rbs"
    },
    c_index_paths: %w[references/ruby/io.c],
    output_path: "data/builtins/ruby_core/io.yml"
  },
  "file" => {
    init_function: "Init_File",
    ruby_c_path: "references/ruby/file.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "File" => "core/file.rbs",
      "FileTest" => "core/file_test.rbs"
    },
    c_index_paths: %w[references/ruby/file.c],
    output_path: "data/builtins/ruby_core/file.yml"
  },
  "range" => {
    init_function: "Init_Range",
    ruby_c_path: "references/ruby/range.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Range" => "core/range.rbs"
    },
    c_index_paths: %w[references/ruby/range.c],
    output_path: "data/builtins/ruby_core/range.yml"
  },
  "set" => {
    # Set was rewritten in C and folded into CRuby for Ruby 3.2+. On the `ruby_4_0` reference branch the Init function
    # lives in `set.c`; there is no `set.rb` prelude (the C side calls `rb_provide("set.rb")` at the end of Init_Set so
    # a top-level `require "set"` is a no-op against the built-in).
    init_function: "Init_Set",
    ruby_c_path: "references/ruby/set.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Set" => "core/set.rbs"
    },
    c_index_paths: %w[references/ruby/set.c],
    output_path: "data/builtins/ruby_core/set.yml"
  },
  "time" => {
    # Time is a pure-C built-in: `Init_Time` registers the class body, and the Ruby-side prelude lives in `timev.rb`
    # (compiled to `timev.rbinc` and `#include`d at the bottom of `time.c`). The prelude carries the class-side surface
    # (`Time.now`, `Time.at`, `Time.new`) through Primitive cexpr stubs, so it MUST be parsed for the catalog to capture
    # those entries.
    init_function: "Init_Time",
    ruby_c_path: "references/ruby/time.c",
    ruby_prelude_path: "references/ruby/timev.rb",
    rbs_paths: {
      "Time" => "core/time.rbs"
    },
    c_index_paths: %w[references/ruby/time.c],
    output_path: "data/builtins/ruby_core/time.yml"
  },
  "date" => {
    # Date is a stdlib gem (date_core.c) bundled with CRuby. The single Init function `Init_date_core` registers BOTH
    # `Date` and `DateTime` (the latter inheriting from the former), so a single topic suffices — `rbs_paths` carries
    # one entry per class. The Ruby-side prelude (`lib/date.rb`) only contributes `Date#infinite?` and the nested
    # `Date::Infinity` class; the bulk of the surface is in C.
    init_function: "Init_date_core",
    ruby_c_path: "references/ruby/ext/date/date_core.c",
    ruby_prelude_path: "references/ruby/ext/date/lib/date.rb",
    rbs_paths: {
      "Date" => "stdlib/date/0/date.rbs",
      "DateTime" => "stdlib/date/0/date_time.rbs"
    },
    c_index_paths: %w[references/ruby/ext/date/date_core.c],
    output_path: "data/builtins/ruby_core/date.yml"
  },
  "comparable" => {
    init_function: "Init_Comparable",
    ruby_c_path: "references/ruby/compar.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Comparable" => "core/comparable.rbs"
    },
    c_index_paths: %w[references/ruby/compar.c],
    output_path: "data/builtins/ruby_core/comparable.yml"
  },
  "enumerable" => {
    init_function: "Init_Enumerable",
    ruby_c_path: "references/ruby/enum.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Enumerable" => "core/enumerable.rbs"
    },
    c_index_paths: %w[references/ruby/enum.c],
    output_path: "data/builtins/ruby_core/enumerable.yml"
  },
  "rational" => {
    init_function: "Init_Rational",
    ruby_c_path: "references/ruby/rational.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Rational" => "core/rational.rbs"
    },
    c_index_paths: %w[references/ruby/rational.c],
    output_path: "data/builtins/ruby_core/rational.yml"
  },
  "complex" => {
    init_function: "Init_Complex",
    ruby_c_path: "references/ruby/complex.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Complex" => "core/complex.rbs"
    },
    c_index_paths: %w[references/ruby/complex.c],
    output_path: "data/builtins/ruby_core/complex.yml"
  },
  "pathname" => {
    init_function: "InitVM_pathname",
    ruby_c_path: "references/ruby/pathname.c",
    ruby_prelude_path: "references/ruby/pathname_builtin.rb",
    rbs_paths: {
      "Pathname" => "stdlib/pathname/0/pathname.rbs"
    },
    c_index_paths: %w[references/ruby/pathname.c],
    output_path: "data/builtins/ruby_core/pathname.yml"
  },
  "random" => {
    init_function: "InitVM_Random",
    ruby_c_path: "references/ruby/random.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Random" => "core/random.rbs"
    },
    c_index_paths: %w[references/ruby/random.c],
    output_path: "data/builtins/ruby_core/random.yml"
  },
  "struct" => {
    # Class registration lives in `InitVM_Struct` — the outer `Init_Struct` only sets up symbol IDs and forwards to
    # `InitVM(Struct)`. The same `InitVM_*` indirection that Random and Pathname use. `InitVM_Struct` defines both
    # `Struct` and `Data` in one pass, so the YAML carries both classes; only `Struct` is wired into `CATALOG_BY_CLASS`
    # today.
    init_function: "InitVM_Struct",
    ruby_c_path: "references/ruby/struct.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Struct" => "core/struct.rbs"
    },
    c_index_paths: %w[references/ruby/struct.c],
    output_path: "data/builtins/ruby_core/struct.yml"
  },
  "encoding" => {
    init_function: "Init_Encoding",
    ruby_c_path: "references/ruby/encoding.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Encoding" => "core/encoding.rbs"
    },
    c_index_paths: %w[references/ruby/encoding.c],
    output_path: "data/builtins/ruby_core/encoding.yml"
  },
  "re" => {
    # `Init_Regexp` registers BOTH `Regexp` and `MatchData` (and the `RegexpError` exception class) in a single C init
    # block, so a single topic suffices — `rbs_paths` carries one entry per class. There is no Ruby-side prelude.
    init_function: "Init_Regexp",
    ruby_c_path: "references/ruby/re.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Regexp" => "core/regexp.rbs",
      "MatchData" => "core/match_data.rbs"
    },
    c_index_paths: %w[references/ruby/re.c],
    output_path: "data/builtins/ruby_core/re.yml"
  },
  "proc" => {
    # `Init_Proc` registers `Proc`, `Method`, AND `UnboundMethod` in a single C init block (plus the `LocalJumpError` /
    # `SystemStackError` exception classes), so a single topic suffices — `rbs_paths` carries one entry per class. There
    # is no Ruby-side prelude.
    init_function: "Init_Proc",
    ruby_c_path: "references/ruby/proc.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Proc" => "core/proc.rbs",
      "Method" => "core/method.rbs",
      "UnboundMethod" => "core/unbound_method.rbs"
    },
    c_index_paths: %w[references/ruby/proc.c],
    output_path: "data/builtins/ruby_core/proc.yml"
  },
  "exception" => {
    init_function: "Init_Exception",
    ruby_c_path: "references/ruby/error.c",
    ruby_prelude_path: nil,
    rbs_paths: {
      "Exception" => "core/exception.rbs"
    },
    c_index_paths: %w[references/ruby/error.c],
    output_path: "data/builtins/ruby_core/exception.yml"
  }
}.freeze

# ---------------------------------------------------------------------
# C side: parse the Init_<Topic>() body.
# ---------------------------------------------------------------------

class CInitParser
  CLASS_DEFINE_RE = /^\s*(\w+)\s*=\s*rb_define_class\(\s*"([^"]+)"\s*,\s*(\w+)\s*\)\s*;/
  # `rb_mFoo = rb_define_module("Foo");` — module registration. Modules have no parent class, so the captured field
  # reduces to a one-arg form. Recorded with `parent: "Module"` so downstream tools that iterate `classes` get a stable
  # parent slot.
  MODULE_DEFINE_RE = /^\s*(\w+)\s*=\s*rb_define_module\(\s*"([^"]+)"\s*\)\s*;/
  # Range/Struct-style class registration. The first arg is the class name, the second is the parent (a `rb_c*` global),
  # the rest are the struct accessor names which we ignore. Multi-line forms are joined into a single logical line by
  # `init_region` before the regex runs.
  STRUCT_DEFINE_RE =
    /^\s*(\w+)\s*=\s*rb_struct_define_without_accessor\(\s*"([^"]+)"\s*,\s*(\w+)\s*,.*?\)\s*;/
  DEFINE_METHOD_RE = /^\s*rb_define_method\(\s*(\w+)\s*,\s*"([^"]+)"\s*,\s*(\w+)\s*,\s*(-?\d+)\s*\)\s*;/
  DEFINE_SINGLETON_RE = /^\s*rb_define_singleton_method\(\s*(\w+)\s*,\s*"([^"]+)"\s*,\s*(\w+)\s*,\s*(-?\d+)\s*\)\s*;/
  DEFINE_ALIAS_RE = /^\s*rb_define_alias\(\s*(\w+)\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*\)\s*;/
  DEFINE_CONST_RE = /^\s*rb_define_const\(\s*(\w+)\s*,\s*"([^"]+)"\s*,\s*(.+?)\)\s*;/
  INCLUDE_MODULE_RE = /^\s*rb_include_module\(\s*(\w+)\s*,\s*(\w+)\s*\)\s*;/
  UNDEF_METHOD_RE = /^\s*rb_undef_method\(\s*(?:CLASS_OF\(\s*)?(\w+)\)?\s*,\s*"([^"]+)"\s*\)\s*;/

  Result = Struct.new(:classes, :methods, :aliases, :constants, :includes, :undefs, keyword_init: true)

  def initialize(path:, init_function:, class_var_map:)
    @path = path
    @init_function = init_function
    @class_var_map = class_var_map
    @relative_path = path.sub("#{ROOT}/", "")
    # Pre-strip block comments from the source so multi-line `/* ... */` rdoc blocks (very common right above a class
    # registration) do not leak unbalanced parens into `join_continuations`'s state machine. Line numbers MUST be
    # preserved — we replace comment characters with spaces and keep newlines intact rather than collapsing the file.
    @lines = strip_block_comments(File.read(path, encoding: "UTF-8")).each_line.to_a
    @disabled = disabled_lines(@lines)
  end

  def parse
    region = init_region
    var_to_class = @class_var_map.dup

    classes = {}
    methods = []
    aliases = []
    constants = []
    includes = []
    undefs = []

    region.each do |lineno, line|
      next if class_definition(line, lineno, var_to_class, classes)
      next if module_definition(line, lineno, var_to_class, classes)
      next if struct_definition(line, lineno, var_to_class, classes)
      next if method_definition(line, lineno, var_to_class, methods)
      next if singleton_definition(line, lineno, var_to_class, methods)
      next if alias_definition(line, lineno, var_to_class, aliases)
      next if const_definition(line, lineno, var_to_class, constants)
      next if include_definition(line, lineno, var_to_class, includes)
      next if undef_definition(line, lineno, var_to_class, undefs)
    end

    Result.new(
      classes: classes, methods: methods, aliases: aliases,
      constants: constants, includes: includes, undefs: undefs
    )
  end

  private

  def init_region
    re = /^#{Regexp.escape(@init_function)}\(void\)/
    start_idx = @lines.index { |l| l =~ re }
    raise "#{@init_function} not found in #{@path}" unless start_idx

    open_idx = @lines[start_idx..].index { |l| l.start_with?("{") }
    raise "#{@init_function} body not found" unless open_idx

    body_start = start_idx + open_idx + 1
    depth = 1
    raw = []
    (body_start...@lines.length).each do |i|
      line = @lines[i]
      depth += line.count("{")
      depth -= line.count("}")
      break if depth <= 0

      raw << [i + 1, line]
    end
    join_continuations(raw)
  end

  # Joins consecutive lines whose paren depth has not yet returned to zero into a single logical line, keyed by the
  # first line's number. This lets the per-statement regexes recognise multi-line forms like
  # `rb_struct_define_without_accessor( … , "begin", "end", NULL);` without each regex having to deal with newlines.
  def join_continuations(raw)
    out = []
    buffer = nil
    paren_depth = 0
    raw.each do |lineno, line|
      stripped = strip_line_comments(line)
      paren_depth += stripped.count("(") - stripped.count(")")
      if buffer
        buffer[1] = "#{buffer[1].chomp.rstrip} #{line.lstrip}"
      else
        buffer = [lineno, line]
      end
      if paren_depth <= 0
        out << buffer
        buffer = nil
        paren_depth = 0
      end
    end
    out << buffer if buffer
    out
  end

  def strip_line_comments(line)
    line.gsub(%r{/\*.*?\*/}, "").gsub(%r{//[^\n]*}, "")
  end

  # Replaces `/* ... */` block-comment contents with spaces while preserving newlines so per-line indexing stays valid.
  # Without this, multi-line rdoc blocks (e.g. the long `/* ... */` above `cDateTime = rb_define_class(...)` in
  # `date_core.c`) leak unbalanced parens into `join_continuations`, which then merges the next code line into the
  # comment buffer and prevents the class-registration regex from matching.
  def strip_block_comments(text)
    out = +""
    i = 0
    in_comment = false
    while i < text.length
      ch = text[i]
      next2 = text[i, 2]
      if in_comment
        if next2 == "*/"
          out << "  "
          i += 2
          in_comment = false
        else
          out << (ch == "\n" ? "\n" : " ")
          i += 1
        end
      elsif next2 == "/*"
        in_comment = true
        out << "  "
        i += 2
      else
        out << ch
        i += 1
      end
    end
    out
  end

  # The line numbers of every `#if 0 … #endif` region (nested conditionals counted, an `#else` / `#elif` of the region
  # itself ending it). CRuby keeps registrations there for RDoc only: `random.c`'s `#if 0 /* for RDoc: it can't
  # handle unnamed base class */` block registers `Random#seed`, `#rand`, `#bytes` and `#initialize`, which run on
  # `Random::Base`. A definition in such a region is recorded with `rdoc_only: true`, so the fold catalogue keeps
  # its entry while a reader asking which class CRuby defines a method on (`CRubyDefiners`) can leave it out.
  def disabled_lines(lines)
    disabled = Set.new
    depth = 0
    lines.each_with_index do |line, index|
      if depth.zero?
        next unless line.match?(/\A\s*#\s*if\s+0\b/)

        depth = 1
      else
        depth = disabled_depth(line, depth)
      end
      disabled << (index + 1)
    end
    disabled
  end

  def disabled_depth(line, depth)
    case line[/\A\s*#\s*(if|ifdef|ifndef|elif|else|endif)\b/, 1]
    when "if", "ifdef", "ifndef" then depth + 1
    when "endif" then depth - 1
    when "elif", "else" then depth == 1 ? 0 : depth
    else depth
    end
  end

  def rdoc_only(record, lineno)
    record["rdoc_only"] = true if @disabled.include?(lineno)
    record
  end

  def loc(lineno)
    "#{@relative_path}:#{lineno}"
  end

  def class_definition(line, lineno, var_to_class, classes)
    return false unless (m = line.match(CLASS_DEFINE_RE))

    var, name, parent_var = m.captures
    var_to_class[var] = name
    classes[name] = rdoc_only({ "parent" => var_to_class.fetch(parent_var, parent_var), "defined_at" => loc(lineno) },
                              lineno)
    true
  end

  # `rb_mFoo = rb_define_module("Foo")` — Comparable / Enumerable / Kernel / etc. live here. Modules have no class
  # parent; downstream readers that iterate `classes` get `"Module"` as the stable parent slot so the per-class shape
  # stays uniform with class entries.
  def module_definition(line, lineno, var_to_class, classes)
    return false unless (m = line.match(MODULE_DEFINE_RE))

    var, name = m.captures
    var_to_class[var] = name
    classes[name] = { "parent" => "Module", "defined_at" => loc(lineno) }
    true
  end

  # Range registers itself with `rb_struct_define_without_accessor` (see `Init_Range` in references/ruby/range.c). Treat
  # it as a plain class declaration so downstream method/include definitions land in the right bucket.
  def struct_definition(line, lineno, var_to_class, classes)
    return false unless (m = line.match(STRUCT_DEFINE_RE))

    var, name, parent_var = m.captures
    var_to_class[var] = name
    classes[name] = { "parent" => var_to_class.fetch(parent_var, parent_var), "defined_at" => loc(lineno) }
    true
  end

  def method_definition(line, lineno, var_to_class, methods)
    return false unless (m = line.match(DEFINE_METHOD_RE))

    klass_var, selector, cfunc, arity = m.captures
    methods << rdoc_only({
                           "class" => var_to_class.fetch(klass_var, klass_var),
                           "selector" => selector, "kind" => "instance",
                           "cfunc" => cfunc, "arity" => Integer(arity), "defined_at" => loc(lineno)
                         }, lineno)
    true
  end

  def singleton_definition(line, lineno, var_to_class, methods)
    return false unless (m = line.match(DEFINE_SINGLETON_RE))

    klass_var, selector, cfunc, arity = m.captures
    methods << rdoc_only({
                           "class" => var_to_class.fetch(klass_var, klass_var),
                           "selector" => selector, "kind" => "singleton",
                           "cfunc" => cfunc, "arity" => Integer(arity), "defined_at" => loc(lineno)
                         }, lineno)
    true
  end

  def alias_definition(line, lineno, var_to_class, aliases)
    return false unless (m = line.match(DEFINE_ALIAS_RE))

    klass_var, new_name, old_name = m.captures
    aliases << {
      "class" => var_to_class.fetch(klass_var, klass_var),
      "new" => new_name, "old" => old_name, "defined_at" => loc(lineno)
    }
    true
  end

  def const_definition(line, lineno, var_to_class, constants)
    return false unless (m = line.match(DEFINE_CONST_RE))

    klass_var, name, expr = m.captures
    constants << {
      "class" => var_to_class.fetch(klass_var, klass_var),
      "name" => name, "c_expression" => expr.strip, "defined_at" => loc(lineno)
    }
    true
  end

  def include_definition(line, lineno, var_to_class, includes)
    return false unless (m = line.match(INCLUDE_MODULE_RE))

    klass_var, module_var = m.captures
    includes << {
      "class" => var_to_class.fetch(klass_var, klass_var),
      "module" => var_to_class.fetch(module_var, module_var), "defined_at" => loc(lineno)
    }
    true
  end

  def undef_definition(line, lineno, var_to_class, undefs)
    return false unless (m = line.match(UNDEF_METHOD_RE))

    klass_var, selector = m.captures
    undefs << {
      "class" => var_to_class.fetch(klass_var, klass_var),
      "selector" => selector, "defined_at" => loc(lineno)
    }
    true
  end
end

# ---------------------------------------------------------------------
# C body indexer + classifier.
# ---------------------------------------------------------------------

class CBodyIndex
  FUNC_HEADER_RE = /\A([A-Za-z_]\w*)\s*\(/
  TYPE_LINE_RE = /\b(?:VALUE|void|int|long|double|bool|char|short|unsigned|size_t|ID|rb_\w+_t)\b\s*\*?\s*\z/
  MACRO_ALIAS_RE = /\A\s*#\s*define\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*$/

  Body = Struct.new(:cfunc, :path, :start_line, :text, :params, keyword_init: true)

  def initialize(paths)
    @paths = paths
    @bodies = nil
    @aliases = {}
  end

  def lookup(cfunc)
    @bodies ||= build
    target = cfunc
    seen = Set.new
    while @aliases.key?(target) && !seen.include?(target)
      seen << target
      target = @aliases[target]
    end
    @bodies[target]
  end

  # Returns the set of cfunc names whose bodies are mutation- gate helpers — the per-class wrappers (`time_modify`,
  # `str_modifiable`, …) that the C-body classifier MUST treat the same way as `rb_check_frozen` itself.
  #
  # Two seeding rules feed the set:
  #
  # 1. **Pure frozen-check wrappers**: bodies that consist of
  #    one or more `rb_check_frozen(...)` calls and nothing
  #    else.
  # 2. **Transitive closure** (v0.1.2 extension): bodies that
  #    call an already-recognised helper `h(<param>, ...)`
  #    where `<param>` is one of the wrapper's own formal
  #    parameters. The "first arg is our parameter" rule is
  #    the safety net against the `Array#to_a` regression
  #    (`rb_ary_to_a` allocates `dup` then calls
  #    `rb_ary_replace(dup, ary)` — the first arg is `dup`,
  #    a local, NOT one of the function's formal params, so
  #    `rb_ary_to_a` is correctly excluded). The closure runs
  #    to a fixed point, picking up two-hop chains like
  #    `time_localtime_m -> time_localtime -> time_modify`
  #    that the previous "frozen-check only" recogniser
  #    missed.
  #
  # Cross-source helpers and complex wrappers that don't match either rule still need a per-class blocklist entry in the
  # corresponding `*_catalog.rb` file.
  def mutator_helpers
    @mutator_helpers ||= compute_mutator_helpers
  end

  private

  def build
    bodies = {}
    @paths.each { |path| index_file(path, bodies) }
    bodies
  end

  # A body counts as a mutation-gate wrapper iff its text after stripping comments contains exactly
  # `rb_check_frozen(...)` and no other tokens that would smell like real work (assignments, control flow, function
  # calls other than `rb_check_frozen`). Bodies that just forward to `rb_check_frozen` are safe to treat as mutators
  # because their callers are by definition about to mutate the same receiver — the wrapper exists only to centralise
  # the frozen-check call pattern.
  def compute_mutator_helpers
    @bodies ||= build
    helpers = Set.new

    # Seed-only recognition: a function is a mutator helper iff its body matches the pure-frozen-check shape OR its name
    # follows the `_modify` / `_modifiable` convention AND its body issues a frozen-check call.
    #
    # Earlier iterations of this slice tried a "transitive closure on first-arg-is-formal-param" rule to chain through
    # helpers like `time_localtime -> time_modify`. The closure caught a few real cases (`Time#localtime` via
    # `time_localtime_m`) but also false-positived on functions where the first arg is a formal param yet the helper
    # doesn't actually mutate that arg (`rb_ary_reject` passes `ary` to `ary_reject` which iterates `ary` and pushes to
    # a separately-passed array). Static C-level analysis can't distinguish "uses formal as receiver" from "uses formal
    # as input"; the closure was too permissive for v0.1.x conservatism. The seed-only recogniser is the principled
    # middle ground — it catches the gates the original v0.0.5 fix missed (`str_modifiable`, `rb_struct_modify`,
    # `rb_class_modify_check`, …) without the over-classification risk. Per-class blocklists in `*_catalog.rb` continue
    # to absorb anything still missing.
    @bodies.each do |name, body|
      stripped = CBodyClassifier.strip_comments(body.text)
      helpers << name if pure_frozen_check_wrapper?(stripped) || naming_convention_helper?(name, stripped)
    end

    helpers
  end

  # Parses the parenthesised argument list off a function signature like `static VALUE \nfoo(VALUE x, int y)\n`. The
  # caller passes the joined header text up to (but not including) the opening brace. Returns an Array of formal
  # parameter names, or [] when the parse fails or the signature is `(void)` / unparseable.
  def parse_signature_params(header_text)
    match = header_text.match(/\(([^)]*)\)/m)
    return [] unless match

    raw = match[1].strip
    return [] if raw.empty? || raw == "void"

    raw.split(",").filter_map do |chunk|
      # Take the last identifier of each comma-separated parameter slot — that's the formal name (the rest is the type,
      # possibly with `*` or `[]` decoration).
      ident = chunk.gsub(/[*\[\]]/, " ").split.last
      ident if ident && ident.match?(/\A[A-Za-z_]\w*\z/)
    end
  end

  PURE_FROZEN_CHECK_RE = /\A
    \s*\{\s*
    (?:rb_check_frozen\(\s*\w+\s*\)\s*;\s*)+
    \}\s*
  \z/x
  private_constant :PURE_FROZEN_CHECK_RE

  # Matches names like `str_modifiable`, `time_modify`, `rb_struct_modify`, `rb_class_modify_check`, `range_modify`,
  # `str_modify_keep_cr`. Requires word boundaries around the `_modify` / `_modifiable` token so unrelated names like
  # `something_modifier` don't accidentally match.
  NAMING_HELPER_RE = /(?:_(?:modify|modifiable))(?:\b|_)/
  private_constant :NAMING_HELPER_RE

  def pure_frozen_check_wrapper?(text)
    PURE_FROZEN_CHECK_RE.match?(text)
  end

  # Naming-convention helper: function name matches the `_modify` / `_modifiable` convention AND its body issues a
  # `rb_check_frozen` / `rb_check_lockedtmp` call. The body-content guard rules out a function that just happens to have
  # `_modify` in its name without actually being a mutation gate.
  def naming_convention_helper?(name, stripped_text)
    return false unless NAMING_HELPER_RE.match?(name)

    stripped_text.include?("rb_check_frozen") || stripped_text.include?("rb_check_lockedtmp")
  end

  def collect_macro_alias(line)
    return unless (m = line.match(MACRO_ALIAS_RE))

    @aliases[m[1]] = m[2]
  end

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def index_file(path, bodies)
    lines = File.readlines(path)
    rel = path.sub("#{ROOT}/", "")

    i = 0
    while i < lines.length
      header = lines[i]
      collect_macro_alias(header)
      if (m = header.match(FUNC_HEADER_RE)) && i.positive?
        prev = lines[i - 1].rstrip
        if prev =~ TYPE_LINE_RE && !prev.end_with?(";") && !prev.lstrip.start_with?("#")
          name = m[1]
          j = i + 1
          j += 1 while j < lines.length && !lines[j].start_with?("{")
          if j < lines.length
            depth = 0
            k = j
            while k < lines.length
              depth += lines[k].count("{")
              depth -= lines[k].count("}")
              break if depth.zero?

              k += 1
            end
            if k < lines.length
              body_text = lines[j..k].join
              params = parse_signature_params(lines[i..(j - 1)].join)
              bodies[name] ||= Body.new(
                cfunc: name, path: rel, start_line: i + 1, text: body_text, params: params
              )
              i = k + 1
              next
            end
          end
        end
      end
      i += 1
    end
  end
  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
end

module CBodyClassifier
  module_function

  DISPATCH_RE = /
    \b(?:
      rb_funcall\w* |
      rb_check_funcall\w* |
      num_funcall\d? |
      rb_exec_recursive\w* |
      do_coerce |
      rb_equal | rb_eql |
      rb_Float | rb_Integer | rb_String | rb_Array | rb_Hash |
      rb_to_int | rb_to_float | rb_to_str |
      rb_check_string_type |
      rb_convert_type\w* |
      rb_inspect |
      rb_method_basic_definition_p
    )\b
  /x
  COERCE_FALLBACK_RE = /\brb_num_coerce_(?:bin|cmp|relop)\b/
  BLOCK_RE = /\b(?:rb_yield\w*|rb_block_given_p|rb_iterator_p|rb_block_call\w*)\b/
  # The curated raw mutators, as patterns rather than as one alternation, because {mutates?} needs to ask
  # WHICH VALUE each one is applied to and not merely whether the body mentions it.
  RAW_MUTATORS = %w[
    rb_check_frozen\w*
    rb_str_modify\w* rb_str_resize rb_str_set_len rb_str_buf_cat\w* rb_str_buf_append
    rb_str_replace rb_str_update
    rb_ary_modify\w* rb_ary_set_len rb_ary_resize rb_ary_replace rb_ary_store rb_ary_push\w*
    rb_ary_pop rb_ary_shift rb_ary_unshift rb_ary_concat\w* rb_ary_splice rb_ary_clear
    rb_ary_delete\w* rb_ary_insert rb_ary_sort_bang
    rb_hash_modify\w* rb_hash_aset rb_hash_delete\w* rb_hash_clear
    rb_obj_taint rb_obj_freeze\w*
  ].freeze
  # Every way a C body reaches a Ruby exception. Curated rather than shaped: CRuby is full of
  # `*_error*` names that only read, print or flag an exception (`rb_errinfo`, `rb_ec_raised_p`,
  # `rb_ec_error_print`, the whole `rb_debug_*` family), and a `\w*(raise|error|fail)\w*` pattern
  # sweeps those in.
  #
  # Deliberately NOT here, because they answer a different question and folding one into this facet
  # would make it unusable in the opposite direction (#417):
  #
  # - argument coercion and arity — `rb_num2*`, `rb_check_arity`, `rb_scan_args`. Every `-1`-arity C
  #   function checks its arity; a TypeError on a bad argument is not the raise-as-validation idiom a
  #   consumer of this facet is trying to exclude.
  # - the frozen gate — `rb_check_frozen*`, which is a {RAW_MUTATORS} member and is recorded as
  #   mutation, not as raising.
  RAISERS = %w[
    rb_raise\w* rb_f_raise rb_exc_raise rb_exc_fatal
    rb_key_err_raise rb_name_err_raise rb_name_error\w* rb_enc_raise rb_enc_reg_raise
    rb_cstr_to_dbl_raise rb_invalid_str rb_must_asciicompat
    rb_sys_fail\w* rb_syserr_fail\w* rb_sys_enc_fail\w* rb_exec_fail rb_execarg_fail
    rb_eof_error rb_loaderror\w* rb_memerror rb_error_arity rb_error_frozen\w*
    rb_econv_check_error rb_num_zerodiv rb_cmperr\w*
    rb_bug rb_bug_errno rb_bug_for_fatal_signal rb_async_bug_errno rb_assert_failure\w*
  ].freeze
  RAISE_RE = /\b(?:#{RAISERS.join('|')})\b/

  def classify(body_text, mutator_helpers: nil, formal_params: [])
    text = strip_comments(body_text)

    {
      block: text =~ BLOCK_RE ? true : false,
      mutate: mutates?(text, mutator_helpers, formal_params),
      coerce_fallback: text =~ COERCE_FALLBACK_RE ? true : false,
      dispatch: text =~ DISPATCH_RE ? true : false,
      raises: text =~ RAISE_RE ? true : false
    }
  end

  # A body counts as mutating self iff it applies a mutator — a curated raw one ({RAW_MUTATORS}) or a
  # recognised `mutator_helpers` member — **to one of its own formal parameters**, that parameter not
  # having been rebound earlier in the body.
  #
  # The "first argument is a live formal" rule is the whole safety net, and it has to cover BOTH sources.
  # Until #418 the raw list short-circuited ahead of it — `return true if text =~ MUTATE_RE` — so any
  # body that merely *mentioned* a raw mutator was mutating, whatever it applied it to. `rb_ary_sort` is
  # `ary = rb_ary_dup(ary); rb_ary_sort_bang(ary);`: it sorts the dup, and the receiver is untouched. The
  # rebinding guard below already detected that; it just sat on the branch the short-circuit skipped.
  #
  # Applying a mutator to a local is the ordinary build-a-new-object shape (`rb_ary_to_a` calls
  # `rb_ary_replace(dup, ary)`), and it is what separates `Array#sort` from `Array#sort!`.
  def mutates?(text, mutator_helpers, formal_params)
    calls_mutator_on_own_param?(text, RAW_MUTATORS, formal_params) ||
      calls_helper_on_own_param?(text, mutator_helpers, formal_params)
  end

  # Formal parameter names that the convention reserves for variadic-method bookkeeping (`int argc, VALUE *argv, VALUE
  # self`). The "self" position in such a signature is the final formal, not `argc` / `argv` — and only the self
  # position is what a downstream mutator helper would target. Filtering these out prevents false-positive matches on
  # `helper(argc, ...)` patterns that have nothing to do with mutation.
  VARARG_FORMAL_NAMES = %w[argc argv _argc _argv].freeze

  def calls_helper_on_own_param?(body_text, helpers, formal_params)
    on_own_param?(body_text, helpers, formal_params) { |helper| Regexp.escape(helper) }
  end

  # The {RAW_MUTATORS} arm. Its members are already regex source (`rb_ary_push\w*`), so unlike a helper
  # name they are interpolated rather than escaped.
  def calls_mutator_on_own_param?(body_text, mutators, formal_params)
    on_own_param?(body_text, mutators, formal_params) { |mutator| mutator }
  end

  # Whether the body applies any of `callees` to one of its own formal parameters as the first argument.
  def on_own_param?(body_text, callees, formal_params)
    return false if callees.nil? || callees.empty?
    return false if formal_params.nil? || formal_params.empty?

    text = strip_comments(body_text.to_s)
    (formal_params - VARARG_FORMAL_NAMES).any? do |param|
      next false if formal_param_reassigned?(text, param)

      callees.any? do |callee|
        text.match?(/\b#{yield(callee)}\s*\(\s*#{Regexp.escape(param)}\b/)
      end
    end
  end

  # Detects `<param> = ...` (excluding `==` / `>=` / `<=` / `!=`) — the C shadowing pattern that lets a body locally
  # reassign a formal parameter (`time = time_dup(time);`). When a formal is reassigned, downstream uses of the same
  # identifier no longer refer to the caller's value, so a syntactic `helper(<formal>, ...)` match would falsely imply
  # the caller's value is mutated.
  #
  # The negative lookbehind on `[.\w>]` excludes struct field initialisers (`.self = self`), arrow-deref initialisers
  # (`x->self = ...`), and identifier prefix matches (`myself = ...`) — none of those reassign the formal binding.
  def formal_param_reassigned?(text, param)
    text.match?(/(?<![.\w>])#{Regexp.escape(param)}\s*=(?![=])/)
  end

  def strip_comments(text)
    text.gsub(%r{/\*.*?\*/}m, "").gsub(%r{//[^\n]*}, "")
  end
end

# ---------------------------------------------------------------------
# Prelude side: parse the *.rb prelude file (when present).
# ---------------------------------------------------------------------

class PreludeParser
  PreludeMethod = Struct.new(
    :class_name, :selector, :kind, :attrs, :arity,
    :body_kind, :cexpr_target, :cexpr_cfunc, :defined_at,
    keyword_init: true
  )

  CFUNC_RE = /\A([A-Za-z_]\w*)\s*\(/

  def initialize(path)
    @path = path
    @relative_path = path.sub("#{ROOT}/", "")
    @result = Prism.parse_file(path)
  end

  def parse
    methods = []
    aliases = []

    @result.value.statements.body.each do |klass_node|
      next unless klass_node.is_a?(Prism::ClassNode)

      class_name = klass_node.constant_path.slice
      collect_class_members(class_name, klass_node.body, methods, aliases)
    end

    [methods, aliases]
  end

  private

  def collect_class_members(class_name, body_node, methods, aliases)
    return unless body_node

    body_node.body.each do |node|
      case node
      when Prism::DefNode
        methods << build_method_record(class_name, node)
      when Prism::AliasMethodNode
        aliases << {
          "class" => class_name, "new" => node.new_name.unescaped, "old" => node.old_name.unescaped,
          "defined_at" => "#{@relative_path}:#{node.location.start_line}"
        }
      end
    end
  end

  def build_method_record(class_name, def_node)
    attrs, body_kind, cexpr_target = analyse_body(def_node.body)
    cexpr_cfunc = cexpr_target && CFUNC_RE.match(cexpr_target)&.[](1)

    PreludeMethod.new(
      class_name: class_name, selector: def_node.name.to_s,
      kind: def_node.receiver ? "singleton" : "instance",
      attrs: attrs, arity: parameter_arity(def_node.parameters),
      body_kind: body_kind, cexpr_target: cexpr_target, cexpr_cfunc: cexpr_cfunc,
      defined_at: "#{@relative_path}:#{def_node.location.start_line}"
    )
  end

  def parameter_arity(params)
    return 0 if params.nil?

    required = params.requireds.length
    optional = params.optionals.length
    rest = params.rest
    keywords = params.keywords.length + (params.keyword_rest ? 1 : 0)
    optional.zero? && rest.nil? && keywords.zero? ? required : -(required + 1)
  end

  def analyse_body(body)
    return [[], "empty", nil] unless body

    # `def foo; …; rescue; …; end` gives a `Prism::BeginNode` body wrapping the actual statements. The classifier only
    # inspects the top-level statement list, so we descend into the begin-block's `statements` for the rescue-on-def
    # idiom (used widely in `pathname_builtin.rb`).
    statements_node = body.is_a?(Prism::BeginNode) ? body.statements : body
    return [[], "empty", nil] if statements_node.nil?

    statements = statements_node.body
    attrs = []
    cexpr_target = nil
    other_statements = []

    statements.each do |stmt|
      sym = primitive_attr_symbols(stmt)
      if sym
        attrs.concat(sym)
        next
      end
      target = primitive_cexpr_target(stmt)
      cexpr_target ||= target if target
      other_statements << stmt unless target
    end

    [attrs.uniq, classify_body(other_statements, cexpr_target), cexpr_target]
  end

  def primitive_attr_symbols(node)
    return nil unless node.is_a?(Prism::CallNode)
    return nil unless node.name == :attr!
    return nil unless node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :Primitive

    (node.arguments&.arguments || []).filter_map do |arg|
      arg.is_a?(Prism::SymbolNode) ? arg.unescaped : nil
    end
  end

  def primitive_cexpr_target(node)
    return nil unless node.is_a?(Prism::CallNode)
    return nil unless %i[cexpr! cstmt! cconst!].include?(node.name)
    return nil unless node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :Primitive

    arg = node.arguments&.arguments&.first
    return nil unless arg.is_a?(Prism::StringNode)

    arg.unescaped.strip
  end

  # rubocop:disable Metrics/CyclomaticComplexity
  def classify_body(statements, cexpr_target)
    return "leaf_cexpr" if cexpr_target && statements.empty?
    return "leaf_cexpr_with_dispatch" if cexpr_target

    return "empty" if statements.empty?
    return "trivial_self" if statements.size == 1 && statements.first.is_a?(Prism::SelfNode)
    return "trivial_literal" if statements.size == 1 && literal?(statements.first)

    "composed"
  end
  # rubocop:enable Metrics/CyclomaticComplexity

  def literal?(node)
    case node
    when Prism::TrueNode, Prism::FalseNode, Prism::NilNode,
         Prism::IntegerNode, Prism::FloatNode, Prism::SymbolNode
      true
    else
      false
    end
  end
end

# ---------------------------------------------------------------------
# RBS side.
# ---------------------------------------------------------------------

class RbsCatalog
  def initialize(class_files)
    @methods = {}
    @aliases = {}

    class_files.each { |class_name, path| load_file(class_name, path) }
  end

  def method_signature(class_name, selector, kind)
    @methods[[class_name, kind, selector]]
  end

  def alias_for(class_name, new_name)
    @aliases[[class_name, new_name]]
  end

  private

  def load_file(class_name, path)
    content = File.read(File.join(RBS_GEM.full_gem_path, path), encoding: "UTF-8")
    _buffer, _directives, decls = RBS::Parser.parse_signature(content)
    klass = decls.find do |d|
      d.is_a?(RBS::AST::Declarations::Class) && d.name.to_s.delete_prefix("::") == class_name
    end
    return unless klass

    klass.members.each do |member|
      case member
      when RBS::AST::Members::MethodDefinition then record_method(class_name, path, member)
      when RBS::AST::Members::Alias then record_alias(class_name, path, member)
      end
    end
  end

  def record_method(class_name, path, member)
    sigs = member.overloads.map { |o| o.method_type.to_s }
    line = member.location&.start_line
    rel = "rbs/#{path}"
    kind = member.kind == :singleton ? "singleton" : "instance"
    @methods[[class_name, kind, member.name.to_s]] = {
      "rbs" => sigs, "rbs_at" => line ? "#{rel}:#{line}" : rel
    }
  end

  def record_alias(class_name, path, member)
    line = member.location&.start_line
    rel = "rbs/#{path}"
    @aliases[[class_name, member.new_name.to_s]] = {
      "old" => member.old_name.to_s, "rbs_at" => line ? "#{rel}:#{line}" : rel
    }
  end
end

# ---------------------------------------------------------------------
# Merge + classify.
# ---------------------------------------------------------------------

class CatalogBuilder # rubocop:disable Metrics/ClassLength
  def initialize(c_result:, prelude_methods:, prelude_aliases:, rbs:, c_bodies:, topic_config:)
    @c_result = c_result
    @prelude_methods = prelude_methods
    @prelude_aliases = prelude_aliases
    @rbs = rbs
    @c_bodies = c_bodies
    @topic_config = topic_config
  end

  def build
    classes = bootstrap_classes

    record_c_methods(classes)
    record_prelude_methods(classes)
    record_constants(classes)
    record_aliases(classes)
    record_includes(classes)

    {
      "schema_version" => 1,
      "generated_from" => generated_from,
      "purity_levels" => purity_levels,
      "classes" => classes
    }
  end

  private

  def generated_from
    {
      "ruby_init_c" => @topic_config[:ruby_c_path],
      "ruby_prelude" => @topic_config[:ruby_prelude_path],
      "rbs_version" => RBS_GEM.version.to_s,
      "rbs" => @topic_config[:rbs_paths].values.map { |path| "rbs/#{path}" }
    }
  end

  def purity_levels
    {
      "leaf" => "Prelude :leaf marker (VM-enforced) or C body uses no dispatch/yield/mutation.",
      "trivial" => "Prelude method body is a literal return (self/true/false/nil/Integer).",
      "leaf_when_numeric" => "C body falls through to rb_num_coerce_* only when an operand is non-numeric; safe to fold when every argument is a concrete numeric.",
      "inline_block" => "Prelude method carries :inline_block or :use_block; block-dependent.",
      "block_dependent" => "C body yields or checks rb_block_given_p.",
      "mutates_self" => "C body checks rb_check_frozen — typically a prelude to mutation.",
      "dispatch" => "C body calls user-redefinable methods (rb_funcall*, rb_equal, rb_Float, num_funcall*, etc).",
      "unknown" => "C body not located in indexed C files."
    }
  end

  def bootstrap_classes
    classes = {}
    @c_result.classes.each do |name, info|
      classes[name] = {
        "parent" => info["parent"], "defined_at" => info["defined_at"],
        "includes" => [], "constants" => {}, "aliases" => {},
        "instance_methods" => {}, "singleton_methods" => {}, "undefined" => []
      }
      classes[name]["rdoc_only"] = true if info["rdoc_only"]
    end
    classes
  end

  def record_c_methods(classes)
    @c_result.methods.each do |entry|
      bucket = method_bucket(classes, entry["class"], entry["kind"])
      next unless bucket

      record = {
        "source" => "c", "cfunc" => entry["cfunc"],
        "arity" => entry["arity"], "defined_at" => entry["defined_at"]
      }
      apply_c_classification(record, entry["cfunc"])
      apply_rbs(record, entry["class"], entry["selector"], entry["kind"])
      record["rdoc_only"] = true if entry["rdoc_only"]
      bucket[entry["selector"]] = record
    end

    @c_result.undefs.each do |entry|
      classes.dig(entry["class"], "undefined")&.push(entry["selector"])
    end
  end

  def apply_c_classification(record, cfunc)
    body = @c_bodies.lookup(cfunc)
    unless body
      record["purity"] = "unknown"
      record["c_body_at"] = "not_found"
      return
    end

    record["c_body_at"] = "#{body.path}:#{body.start_line}"
    effects = CBodyClassifier.classify(
      body.text, mutator_helpers: @c_bodies.mutator_helpers, formal_params: body.params || []
    )
    record["c_effects"] = effects.select { |_, v| v }.keys.map(&:to_s)
    record["purity"] = c_purity_from_effects(effects)
  end

  def c_purity_from_effects(effects)
    return "block_dependent" if effects[:block]
    return "mutates_self" if effects[:mutate]
    return "dispatch" if effects[:dispatch]
    return "leaf_when_numeric" if effects[:coerce_fallback]

    "leaf"
  end

  # rubocop:disable Metrics/AbcSize
  def record_prelude_methods(classes)
    @prelude_methods.each do |m|
      bucket = method_bucket(classes, m.class_name, m.kind)
      next unless bucket

      existing = bucket[m.selector]
      record = {
        "source" => existing ? "c+prelude" : "prelude",
        "prelude_attrs" => m.attrs, "body_kind" => m.body_kind,
        "cexpr_target" => m.cexpr_target, "prelude_at" => m.defined_at,
        "purity" => classify_purity(m)
      }
      record["arity"] = existing ? existing["arity"] : m.arity
      record["cfunc"] = existing ? existing["cfunc"] : m.cexpr_cfunc
      record["defined_at"] = (existing && existing["defined_at"]) || m.defined_at
      record["c_body_at"] = existing["c_body_at"] if existing && existing["c_body_at"]
      record["c_effects"] = existing["c_effects"] if existing && existing["c_effects"]

      if !existing && m.cexpr_cfunc
        c_record = {}
        apply_c_classification(c_record, m.cexpr_cfunc)
        record["c_body_at"] = c_record["c_body_at"] if c_record["c_body_at"]
        record["c_effects"] = c_record["c_effects"] if c_record["c_effects"]
      end

      apply_rbs(record, m.class_name, m.selector, m.kind)
      bucket[m.selector] = record
    end
  end
  # rubocop:enable Metrics/AbcSize

  def record_constants(classes)
    @c_result.constants.each do |c|
      classes.dig(c["class"], "constants")&.[]=(c["name"], {
        "c_expression" => c["c_expression"], "defined_at" => c["defined_at"]
      })
    end
  end

  def record_aliases(classes)
    @c_result.aliases.each do |a|
      classes.dig(a["class"], "aliases")&.[]=(a["new"], {
        "old" => a["old"], "source" => "c", "defined_at" => a["defined_at"]
      })
    end
    @prelude_aliases.each do |a|
      classes.dig(a["class"], "aliases")&.[]=(a["new"], {
        "old" => a["old"], "source" => "prelude", "defined_at" => a["defined_at"]
      })
    end
  end

  def record_includes(classes)
    @c_result.includes.each do |inc|
      classes.dig(inc["class"], "includes")&.push({
        "module" => inc["module"], "defined_at" => inc["defined_at"]
      })
    end
  end

  def classify_purity(prelude_method)
    return "leaf" if prelude_method.attrs.include?("leaf")
    return "inline_block" if prelude_method.attrs.intersect?(%w[inline_block use_block])
    return "trivial" if %w[trivial_self trivial_literal].include?(prelude_method.body_kind)
    # `composed` prelude bodies (every prelude method whose body is neither `Primitive.attr!(:leaf)`, a literal return,
    # nor `self`) invariably end in a Ruby method dispatch — and Ruby methods are all user-overridable, so the catalog
    # must treat them as `dispatch` for folding-safety. Same effect as the previous `unknown` classification (both fall
    # outside `FOLDABLE_PURITIES`) but more accurate self-documentation.
    return "dispatch" if prelude_method.body_kind == "composed"

    "unknown"
  end

  def method_bucket(classes, class_name, kind)
    klass = classes[class_name]
    return nil unless klass

    kind == "singleton" ? klass["singleton_methods"] : klass["instance_methods"]
  end

  def apply_rbs(record, class_name, selector, kind)
    info = @rbs.method_signature(class_name, selector, kind)
    return unless info

    record["rbs"] = info["rbs"]
    record["rbs_at"] = info["rbs_at"]
  end
end

# ---------------------------------------------------------------------
# Per-topic driver.
# ---------------------------------------------------------------------

def run_topic(topic_name, config)
  c_path = File.join(ROOT, config[:ruby_c_path])
  c_result = CInitParser.new(
    path: c_path,
    init_function: config[:init_function],
    class_var_map: BASE_CLASS_VARS
  ).parse

  prelude_methods, prelude_aliases =
    if config[:ruby_prelude_path]
      PreludeParser.new(File.join(ROOT, config[:ruby_prelude_path])).parse
    else
      [[], []]
    end

  rbs = RbsCatalog.new(config[:rbs_paths])
  c_bodies = CBodyIndex.new(config[:c_index_paths].map { |p| File.join(ROOT, p) })

  catalog = CatalogBuilder.new(
    c_result: c_result, prelude_methods: prelude_methods,
    prelude_aliases: prelude_aliases, rbs: rbs, c_bodies: c_bodies,
    topic_config: config
  ).build

  output = File.join(ROOT, config[:output_path])
  FileUtils.mkdir_p(File.dirname(output))
  File.write(output, "# DO NOT EDIT — generated by tool/extract_builtin_catalog.rb\n#{catalog.to_yaml}")

  emit_stats(topic_name, output, catalog)
end

def emit_stats(topic_name, output, catalog)
  stats = Hash.new(0)
  stats[:classes] = catalog["classes"].size
  stats[:instance_methods] = catalog["classes"].values.sum { |c| c["instance_methods"].size }
  stats[:singleton_methods] = catalog["classes"].values.sum { |c| c["singleton_methods"].size }
  stats[:aliases] = catalog["classes"].values.sum { |c| c["aliases"].size }
  stats[:constants] = catalog["classes"].values.sum { |c| c["constants"].size }
  catalog["classes"].each_value do |c|
    c["instance_methods"].each_value { |m| stats[m["purity"].to_sym] += 1 }
    c["singleton_methods"].each_value { |m| stats[m["purity"].to_sym] += 1 }
  end
  warn("[#{topic_name}] wrote #{output}")
  warn(stats.map { |k, v| "  #{k}: #{v}" }.join("\n"))
end

selected = ARGV.empty? ? TOPICS.keys : ARGV.dup
unknown = selected - TOPICS.keys
abort("unknown topic(s): #{unknown.join(', ')}; available: #{TOPICS.keys.join(', ')}") unless unknown.empty?

selected.each do |topic_name|
  run_topic(topic_name, TOPICS.fetch(topic_name))
end
