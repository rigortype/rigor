# frozen_string_literal: true

module Rigor
  module LanguageServer
    # Issue #3731 (#3730) — the epoch of the language server's world, and the builds running under it. The world is
    # what {ProjectContext} builds lazily and drops whole (the fields `ProjectContext::WORLD_FIELDS` names, and the
    # cache store); a request thread, a per-buffer publish and the save round each read it, so two of them can build
    # a field at once and a reset can land while a build runs.
    #
    # Two rules hold for every field built through {#member}:
    #
    # - **A build installs only under the epoch it started under.** A reset ({#advance}) moves the epoch, so a build
    #   that started before it installs nothing: a build that read the old `.rigor.yml` cannot put its environment
    #   back after the save round dropped it. The reader that ran a discarded build reads the field again, from the
    #   world that replaced it.
    # - **A field is built once per epoch.** A reader that finds the field being built under the current epoch waits
    #   for that build instead of starting a second one. A build running under an older epoch is not waited for, nor
    #   is one whose thread is gone: a forked child inherits the markers of threads it does not have.
    #
    # The coordinator holds no field. The owner hands it, per field, a reader and a writer of its own instance
    # variable, so the owner's writes stay plain assignments, and clears its fields in {#advance}'s block. Builds run
    # outside the lock, so a build may read other fields; a field's build reads only fields below it (the environment
    # over the project scan, which reads the world key, the discovery paths and the cache store), so no two builds
    # wait on each other.
    class WorldEpoch
      # A build in flight: the epoch it started under and the thread running it.
      Build = Data.define(:epoch, :thread)
      private_constant :Build

      # @param fields — each field's name mapped to `[reader, writer]`: the reader answers the owner's field (nil
      #   while unbuilt), the writer installs a built value. Both are called under the lock.
      def initialize(fields)
        @fields = fields.freeze
        @lock = Mutex.new
        @built = ConditionVariable.new
        @current = 0
        @settled = 0
        @builds = {}
      end

      # The current epoch. Read without the lock: a reader that must see one world across several reads takes
      # {#synchronize}.
      attr_reader :current

      # The field `name`, built with the block when the current world holds none: the block answers the value, which
      # the field's writer installs when no reset moved the epoch since the build started.
      def member(name)
        read, write = @fields.fetch(name)
        loop do
          held, epoch = claim(name, read)
          return held if epoch.nil?

          built = nil
          begin
            built = yield
          ensure
            finish(name, epoch, write, built)
          end
        end
      end

      # Moves the epoch, so no build running under the old one installs anything, and wakes every reader waiting on
      # one. The block runs under the lock: the owner drops its fields there, and no build installs between.
      def advance
        @lock.synchronize do
          @current += 1
          yield
          @built.broadcast
        end
        nil
      end

      # Runs the block under the lock, so its reads see one world and its writes land between builds.
      def synchronize(&) = @lock.synchronize(&)

      # Replaces the field `name` with what the block answers, outside {#member}, when the epoch is still `epoch` and
      # the field still holds `held`: the owner read `held` and the fields the block reads under `epoch`, so a reset
      # since then, or another replacement first, keeps the field as it is. The block runs under the lock.
      def replace(name, epoch, held)
        read, write = @fields.fetch(name)
        @lock.synchronize { write.call(yield) if epoch == @current && read.call.equal?(held) }
      end

      # Whether the epoch moved since the last call that answered true: each move is answered once. For the one
      # thread that applies a reset to state only it holds (the language server's dispatch thread), so it takes no
      # lock.
      def newly_moved?
        epoch = @current
        return false if @settled == epoch

        @settled = epoch
        true
      end

      private

      # The field's held value with a nil epoch, or nil with the epoch this thread now builds it under. Waits while
      # another live thread builds it under the current epoch.
      def claim(name, read)
        @lock.synchronize do
          loop do
            held = read.call
            return [held, nil] unless held.nil?

            running = @builds[name]
            break unless running && running.epoch == @current && running.thread.alive?

            @built.wait(@lock)
          end
          @builds[name] = Build.new(@current, Thread.current)
          [nil, @current]
        end
      end

      # Ends this thread's build of `name` and installs `built` when no reset moved the epoch since `epoch`. Every
      # waiter is woken either way: it reads the field, waits on a newer build, or builds it itself. Only this
      # build's own marker goes: a build a reset overtook leaves the marker of the one running under the new epoch.
      def finish(name, epoch, write, built)
        @lock.synchronize do
          @builds.delete(name) if @builds[name] == Build.new(epoch, Thread.current)
          write.call(built) if !built.nil? && epoch == @current
          @built.broadcast
        end
      end
    end
  end
end
