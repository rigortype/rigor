# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #3469 — the read errors that make a signature file "unreadable": a file the RBS loader skips so the
    # rest of the environment still loads, and whose cache row folds in {Cache::RbsDescriptor::UNREADABLE_DIGEST}
    # instead of a content digest. One list, so the loader and the cache key agree on which files they skip.
    #
    # - `ENOENT` — a dangling symlink, or a file removed between the glob and the read
    # - `EISDIR` — a directory named `*.rbs`
    # - `EACCES` — a file the user cannot read (`chmod 000`)
    # - `ELOOP` — a symlink loop (`x.rbs -> loop.rbs -> x.rbs`)
    # - `ENOTDIR` — a symlink through a file (`w.rbs -> foo.rbs/inner`)
    # - `ENAMETOOLONG` — a symlink whose target is longer than the system's name limit
    #
    # Named subclasses rather than `SystemCallError`, so an unexpected I/O failure still surfaces.
    module UnreadableSignature
      ERRORS = [Errno::ENOENT, Errno::EISDIR, Errno::EACCES, Errno::ELOOP, Errno::ENOTDIR, Errno::ENAMETOOLONG].freeze
    end
  end
end
