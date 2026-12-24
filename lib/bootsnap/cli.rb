# frozen_string_literal: true

require "bootsnap"
require "bootsnap/cli/worker_pool"
require "optparse"
require "fileutils"

module Bootsnap
  class CLI
    attr_reader :cache_dir, :argv

    attr_accessor :compile_gemfile, :exclude, :verbose, :iseq, :yaml, :jobs, :app_root, :clean

    def initialize(argv)
      @argv = argv
      self.cache_dir = ENV.fetch("BOOTSNAP_CACHE_DIR", "tmp/cache")
      self.app_root = ENV.fetch("BOOTSNAP_APP_ROOT") { Dir.pwd }
      self.compile_gemfile = false
      self.exclude = nil
      self.verbose = false
      self.jobs = nil
      self.iseq = true
      self.yaml = true
      self.clean = false
    end

    def precompile_command(*sources)
      require "bootsnap/compile_cache"

      fix_default_encoding do
        CompileCache.setup(
          cache_dir: cache_dir,
          iseq: iseq,
          yaml: yaml,
          revalidation: true,
        )

        self.iseq &&= CompileCache::ISeq.supported?
        self.yaml &&= CompileCache::YAML.supported?

        Bootsnap.app_root = app_root
        Bootsnap.load_config(ENV["BOOTSNAP_CONFIG"] || File.join(Bootsnap.app_root, "config", "bootsnap.rb"))
        if (iseq || yaml) && defined?(CompileCache::Archives)
          CompileCache::Archives.setup(development_mode: false, readonly: false, precompile: true)
        end

        @work_pool = WorkerPool.create(size: jobs, jobs: {
          ruby: method(:precompile_ruby),
          archive: method(:precompile_archive),
          yaml: method(:precompile_yaml),
        })
        @work_pool.spawn

        main_sources = sources.map { |d| File.expand_path(d) }
        paths = [[main_sources, exclude]]

        if compile_gemfile
          # Gems that include JSON or YAML files usually don't put them in `lib/`.
          # So we look at the gem root.
          # Similarly, gems that include Rails engines generally file Ruby files in `app/`.
          # However some gems embed their tests, they're very unlikely to be loaded, so not worth precompiling.
          gem_exclude = Regexp.union([exclude, "/spec/", "/test/", "/features/"].compact)

          gem_pattern = %r{^#{Regexp.escape(Bundler.bundle_path.to_s)}/?(?:bundler/)?gems/[^/]+}
          gem_paths = $LOAD_PATH.map { |p| p[gem_pattern] || p }.uniq

          paths << [gem_paths, gem_exclude]
        end

        archive_roots = precompile_files(paths)

        if (exitstatus = @work_pool.shutdown)
          exit(exitstatus)
        end

        clean_archives(archive_roots) if clean
      end
      0
    end

    dir_sort = begin
      Dir[__FILE__, sort: false]
      true
    rescue ArgumentError, TypeError
      false
    end

    if dir_sort
      def list_files(path, pattern)
        if File.directory?(path)
          Dir[File.join(path, pattern), sort: false]
        elsif File.exist?(path)
          [path]
        else
          []
        end
      end
    else
      def list_files(path, pattern)
        if File.directory?(path)
          Dir[File.join(path, pattern)]
        elsif File.exist?(path)
          [path]
        else
          []
        end
      end
    end

    def run
      parser.parse!(argv)
      command = argv.shift
      method = "#{command}_command"
      if respond_to?(method)
        public_send(method, *argv)
      else
        invalid_usage!("Unknown command: #{command}")
      end
    end

    private

    def precompile_files(paths_and_excludes)
      archive_dirs = {}
      paths_and_excludes.each do |load_paths, exclude|
        load_paths.each do |path|
          next if exclude&.match?(path)

          if (root = defined?(CompileCache::Archives) && CompileCache::Archives.precompile_root(path))
            (archive_dirs[root] ||= []) << [path, exclude]
          else
            list_ruby_files(path, exclude).each { |file| @work_pool.push(:ruby, file) } if iseq
            list_yaml_files(path, exclude).each { |file| @work_pool.push(:yaml, file) } if yaml
          end
        end
      end

      # A worker scans and compiles a whole archive, so start with the app, the largest.
      archive_dirs.sort_by { |root, _| root == Bootsnap.app_root ? 0 : 1 }.each do |root, dirs|
        @work_pool.push(:archive, root, dirs)
      end
      archive_dirs.keys
    end

    def clean_archives(roots)
      return unless defined?(CompileCache::Archives) && CompileCache::Archives.enabled?

      if iseq
        CompileCache::Archives.clean(CompileCache::ISeq.cache_dir, roots,
                                     relocatable: CompileCache::ISeq::LOCATION_INDEPENDENT_ISEQ)
      end
      CompileCache::Archives.clean(CompileCache::YAML.cache_dir, roots, relocatable: true) if yaml
    end

    def list_ruby_files(path, exclude)
      files = list_files(path, "**/{*.rb,*.rake,Rakefile}")
      exclude ? files.grep_v(exclude) : files
    end

    # We ignore hidden files to not match the various .ci.yml files
    def list_yaml_files(path, exclude)
      files = list_files(path, "**/*.{yml,yaml}").reject { |file| File.basename(file).start_with?(".") }
      exclude ? files.grep_v(exclude) : files
    end

    def precompile_archive(root, dirs)
      if iseq
        ruby_files = dirs.flat_map { |path, exclude| list_ruby_files(path, exclude) }.uniq
        CompileCache::ISeq.precompile_archive(root, ruby_files)
        $stderr.puts(ruby_files) if verbose
      end
      if yaml
        yaml_files = dirs.flat_map { |path, exclude| list_yaml_files(path, exclude) }.uniq
        CompileCache::YAML.precompile_archive(root, yaml_files)
        $stderr.puts(yaml_files) if verbose
      end
    end

    def precompile_yaml(*yaml_files)
      Array(yaml_files).each do |yaml_file|
        if CompileCache::YAML.precompile(yaml_file) && verbose
          $stderr.puts(yaml_file)
        end
      end
    end

    def precompile_ruby(*ruby_files)
      Array(ruby_files).each do |ruby_file|
        if CompileCache::ISeq.precompile(ruby_file) && verbose
          $stderr.puts(ruby_file)
        end
      end
    end

    def fix_default_encoding
      if Encoding.default_external == Encoding::US_ASCII
        Encoding.default_external = Encoding::UTF_8
        begin
          yield
        ensure
          Encoding.default_external = Encoding::US_ASCII
        end
      else
        yield
      end
    end

    def invalid_usage!(message)
      $stderr.puts message
      $stderr.puts
      $stderr.puts parser
      1
    end

    def cache_dir=(dir)
      @cache_dir = File.expand_path(File.join(dir, "bootsnap/compile-cache"))
    end

    def exclude_pattern(pattern)
      (@exclude_patterns ||= []) << Regexp.new(pattern)
      self.exclude = Regexp.union(@exclude_patterns)
    end

    def parser
      @parser ||= OptionParser.new do |opts|
        opts.version = Bootsnap::VERSION
        opts.program_name = "bootsnap"

        opts.banner = "Usage: bootsnap COMMAND [ARGS]"
        opts.separator ""
        opts.separator "GLOBAL OPTIONS"
        opts.separator ""

        help = <<~HELP
          Path to the bootsnap cache directory. Defaults to tmp/cache
        HELP
        opts.on("--cache-dir DIR", help.strip) do |dir|
          self.cache_dir = dir
        end

        help = <<~HELP
          Path to the application root. Defaults to BOOTSNAP_APP_ROOT or the current directory
        HELP
        opts.on("--app-root DIR", help.strip) do |dir|
          self.app_root = dir
        end

        help = <<~HELP
          Print precompiled paths.
        HELP
        opts.on("--verbose", "-v", help.strip) do
          self.verbose = true
        end

        help = <<~HELP
          Number of workers to use. Default to number of processors, set to 0 to disable multi-processing.
        HELP
        opts.on("--jobs JOBS", "-j", help.strip) do |jobs|
          self.jobs = Integer(jobs)
        end

        opts.separator ""
        opts.separator "COMMANDS"
        opts.separator ""
        opts.separator "    precompile [DIRECTORIES...]: Precompile all .rb files in the passed directories"

        help = <<~HELP
          Precompile the gems in Gemfile
        HELP
        opts.on("--gemfile", help) { self.compile_gemfile = true }

        help = <<~HELP
          Path pattern to not precompile. e.g. --exclude 'aws-sdk|google-api'
        HELP
        opts.on("--exclude PATTERN", help) { |pattern| exclude_pattern(pattern) }

        help = <<~HELP
          Disable ISeq (.rb) precompilation.
        HELP
        opts.on("--no-iseq", help) { self.iseq = false }

        help = <<~HELP
          Disable YAML precompilation.
        HELP
        opts.on("--no-yaml", help) { self.yaml = false }

        help = <<~HELP
          Delete the cache archives this run didn't precompile, like those of gems no longer in the bundle.
        HELP
        opts.on("--clean", help) { self.clean = true }

        help = <<~HELP
          Disable JSON precompilation. Deprecated.
        HELP
        opts.on("--no-json", help) { $stderr.puts("The --no-json option is deprecated and now a noop.") }
      end
    end
  end
end
