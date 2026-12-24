# frozen_string_literal: true

require "bootsnap/bootsnap"
require "bootsnap/compile_cache/archive"

module Bootsnap
  module CompileCache
    # Archives hold the cache entries of each gem, and of the stdlib. On a miss, the
    # whole archive is rebuilt, once per process.
    module Archives
      SLASH = "/".ord

      @archives = nil

      class << self
        def enabled?
          !@archives.nil?
        end

        def setup(readonly:)
          gem_dirs = Gem.path.dup
          if defined?(Bundler)
            begin
              gem_dirs << Bundler.bundle_path.to_s
            rescue Bundler::BundlerError
            end
          end
          gem_dirs.concat(gem_dirs.filter_map { |dir| realpath(dir) })
          @gem_prefixes = gem_dirs.uniq.flat_map { |dir| ["#{dir}/gems/", "#{dir}/bundler/gems/"] }.uniq

          @stdlib_root = RbConfig::CONFIG["rubylibdir"]
          @archives_writable = !readonly
          @archives = {}
        end

        # Returns the output for `abspath` from its archive, or nil to fall back to the
        # per-file cache. `builder.build_archive(archive, handler)` rebuilds the archive.
        def fetch(abspath, cache_dir, namespace, handler, args, builder, relocatable:, direct_iseq: false)
          archive = archive_for(abspath, cache_dir, namespace, relocatable: relocatable)
          return unless archive

          output = archive.fetch(abspath, handler, args, direct_iseq)
          if nil.equal?(output)
            return unless archive.buildable?

            builder.build_archive(archive, handler)
            output = archive.fetch(abspath, handler, args, direct_iseq)
          elsif archive.revalidated? && archive.buildable?
            builder.build_archive(archive, handler)
          end
          output unless UNCOMPILABLE.equal?(output)
        end

        # The files of the archive's root matching `pattern`.
        def files(archive, pattern)
          root = archive.root
          Dir.glob(pattern, base: root).filter_map do |rel|
            abspath = File.join(root, rel)
            abspath if root(abspath) == root
          end
        end

        def archive_for(abspath, cache_dir, namespace, relocatable:)
          root = root(abspath)
          archive_at(root, cache_dir, namespace, relocatable: relocatable) if root
        end

        def archive_at(root, cache_dir, namespace, relocatable:)
          archives = ((@archives[cache_dir] ||= {})[namespace] ||= {})
          archives[root] ||= begin
            file = name(root, relocatable)
            Archive.new("#{cache_dir}#{namespace}-archive/#{file}", root, @archives_writable)
          end
        end

        # Entries that can't be loaded elsewhere, like iseqs before Ruby 4.1 which keep
        # the path they were compiled from, go in archives named after their location.
        def name(root, relocatable)
          root_key = relocatable ? Bootsnap.normalize_path(root) : root
          "#{File.basename(root)}-#{Native.archive_hash(root_key).to_s(16)}.bar"
        end

        def root(abspath)
          @gem_prefixes.each do |prefix|
            next unless abspath.start_with?(prefix)

            slash = abspath.index("/", prefix.size)
            return slash && abspath[0, slash]
          end

          if abspath.start_with?(@stdlib_root) && abspath.getbyte(@stdlib_root.bytesize) == SLASH
            @stdlib_root
          end
        end

        def release
          Archive.release_all if @archives
        end

        private

        def realpath(path)
          File.realpath(path)
        rescue SystemCallError
          nil
        end
      end
    end
  end
end
