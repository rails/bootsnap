# frozen_string_literal: true

require "bootsnap/bootsnap"
require "bootsnap/compile_cache/archive"

module Bootsnap
  module CompileCache
    # Archives hold the cache entries of each gem, of the stdlib, and unless in
    # development mode, of the app. On a miss, the whole archive is rebuilt, once per
    # process, like `bootsnap precompile` would. The app archive is only written by
    # `bootsnap precompile`, as app files change too often to keep it current.
    module Archives
      SLASH = "/".ord

      @archives = nil

      class << self
        def enabled?
          !@archives.nil?
        end

        def setup(development_mode:, readonly:, precompile: false)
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
          @app_root = (Bootsnap.app_root if precompile || !development_mode)
          @app_archive_writable = precompile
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

        # Rebuilds the archive rooted at `root` from `abspaths`, and returns the paths
        # that belong elsewhere, like a gem vendored in the app, as another worker may
        # be writing their archive.
        def precompile(root, abspaths, cache_dir, namespace, handler, relocatable:)
          archive = archive_at(root, cache_dir, namespace, relocatable: relocatable)
          own, others = abspaths.partition { |abspath| root(abspath) == root }
          archive.build(own, handler)
          others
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
            file = name(root, root == @app_root, relocatable)
            Archive.new("#{cache_dir}#{namespace}-archive/#{file}", root, writable_root?(root))
          end
        end

        # Entries that can't be loaded elsewhere, like iseqs before Ruby 4.1 which keep
        # the path they were compiled from, go in archives named after their location.
        def name(root, app, relocatable)
          if relocatable
            return "app.bar" if app

            root_key = Bootsnap.normalize_path(root)
          else
            root_key = root
          end
          "#{app ? 'app' : File.basename(root)}-#{Native.archive_hash(root_key).to_s(16)}.bar"
        end

        def root(abspath)
          @gem_prefixes.each do |prefix|
            next unless abspath.start_with?(prefix)

            slash = abspath.index("/", prefix.size)
            return slash && abspath[0, slash]
          end

          if abspath.start_with?(@stdlib_root) && abspath.getbyte(@stdlib_root.bytesize) == SLASH
            @stdlib_root
          elsif @app_root && abspath.start_with?(@app_root) && abspath.getbyte(@app_root.bytesize) == SLASH
            @app_root
          end
        end

        # The root of the archive `bootsnap precompile` should pack the files of `dir` into.
        def precompile_root(dir)
          return unless @archives

          root = root(File.join(File.expand_path(dir), ""))
          root if root && writable_root?(root)
        end

        # Deletes the archives of `cache_dir` that aren't rooted at one of `roots`, like
        # those of gems no longer in the bundle.
        def clean(cache_dir, roots, relocatable:)
          keep = roots.to_h { |root| [name(root, root == @app_root, relocatable), true] }
          release
          parent, prefix = File.split(cache_dir)
          Dir.glob("#{prefix}*-archive/*.bar", base: parent).each do |rel|
            next if keep.include?(File.basename(rel))

            begin
              File.delete(File.join(parent, rel))
            rescue SystemCallError
            end
          end
        end

        def release
          Archive.release_all if @archives
        end

        private

        def writable_root?(root)
          root == @app_root ? @app_archive_writable : @archives_writable
        end

        def realpath(path)
          File.realpath(path)
        rescue SystemCallError
          nil
        end
      end
    end
  end
end
