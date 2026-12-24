# frozen_string_literal: true

module Bootsnap
  module CompileCache
    # Layout: header, index sorted by the FNV-1a hash of each path relative to the
    # root, the paths, then the entries, each a cache key followed by its data.
    #
    # Native defines its allocator, `#fetch`, `#write`, `#revalidated?`, `#invalidate`,
    # `.release_all` and the private `#setup`, `#fresh_entry`, `#entry_count` and
    # `#entries`, when archives are supported.
    class Archive
      attr_reader :root

      def initialize(path, root, writable)
        setup(path, root)
        @root = root
        @writable = writable
        @built = false
      end

      # Whether the archive can still be rebuilt in this process.
      def buildable?
        @writable && !@built
      end

      # Rewrites the archive with an entry for each of `abspaths`, keeping the ones that
      # are up to date. Returns whether it changed.
      def build(abspaths, handler)
        @built = true
        invalidate
        previous_count = entry_count

        rebuilt = {}
        compiled = false
        abspaths.each do |abspath|
          if (entry = fresh_entry(abspath))
            rebuilt[abspath] = entry
          elsif (entry = Native.compile_entry(abspath, handler))
            rebuilt[abspath] = entry
            compiled = true
          end
        end
        return false unless compiled || revalidated? || rebuilt.size != previous_count

        write(rebuilt)
        true
      end
    end
  end
end
