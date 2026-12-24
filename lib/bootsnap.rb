# frozen_string_literal: true

require_relative "bootsnap/version"
require_relative "bootsnap/bundler"

module Bootsnap
  InvalidConfiguration = Class.new(StandardError)

  # JITs shouldn't change the cache key as they have no impact on iseq generation
  RUBY_CACHE_KEY = RUBY_DESCRIPTION.gsub(/\s\+\wJIT/, "").freeze

  class << self
    attr_reader :cache_dir, :logger, :app_root

    def app_root=(path)
      @app_root = if path
        path = path.to_s
        begin
          -File.realpath(path)
        rescue Errno::ENOENT
          -File.expand_path(path)
        end
      end
      # Trailing separator so `/app` doesn't match `/app-old`.
      @app_root_prefix = @app_root && -File.join(@app_root, "")
    end

    def log_stats!
      stats = {hit: 0, revalidated: 0, miss: 0, stale: 0, untrusted: 0}
      self.instrumentation = ->(event, _path) { stats[event] += 1 }
      Kernel.at_exit do
        stats.each do |event, count|
          $stderr.puts "bootsnap #{event}: #{count}"
        end
      end
    end

    def log!
      self.logger = $stderr.method(:puts)
    end

    def logger=(logger)
      @logger = logger
      self.instrumentation = if logger.respond_to?(:debug)
        ->(event, path) { @logger.debug("[Bootsnap] #{event} #{path}") unless event == :hit }
      else
        ->(event, path) { @logger.call("[Bootsnap] #{event} #{path}") unless event == :hit }
      end
    end

    def instrumentation=(callback)
      @instrumentation = callback
      if respond_to?(:instrumentation_enabled=, true)
        self.instrumentation_enabled = !!callback
      end
    end

    def _instrument(event, path)
      @instrumentation.call(event, path)
    end

    def _warn_untrusted_cache(cache_path)
      return if @untrusted_cache_warned

      @untrusted_cache_warned = true
      warn(
        "[bootsnap] Ignoring cache entry #{cache_path} as it isn't owned by a trusted user. " \
        "Further untrusted entries won't be reported. " \
        "See https://github.com/rails/bootsnap#cache-directory-permissions",
      )
    end

    def setup(
      cache_dir:,
      app_root: nil,
      development_mode: true,
      load_path_cache: true,
      ignore_directories: nil,
      readonly: false,
      revalidation: false,
      compile_cache_iseq: true,
      compile_cache_yaml: true,
      compile_cache_json: (compile_cache_json_unset = true),
      config_path: nil
    )
      unless compile_cache_json_unset
        warn("Bootsnap.setup `compile_cache_json` argument is deprecated and has no effect")
      end

      self.app_root = app_root || infer_app_root(caller_locations(1))
      @cache_dir = "#{cache_dir}/bootsnap"

      if load_path_cache
        Bootsnap::LoadPathCache.setup(
          cache_path: "#{@cache_dir}/load-path-cache",
          development_mode: development_mode,
          ignore_directories: ignore_directories,
          readonly: readonly,
        )
      end

      Bootsnap::CompileCache.setup(
        cache_dir: "#{@cache_dir}/compile-cache",
        iseq: compile_cache_iseq,
        yaml: compile_cache_yaml,
        readonly: readonly,
        revalidation: revalidation,
        development_mode: development_mode,
      )

      load_config(config_path)
    end

    def load_config(config_path)
      if config_path
        config_path = File.expand_path(config_path)
        if File.exist?(config_path)
          require(config_path)
        end
      end
    end

    def enable_frozen_string_literal(app_only: false)
      if app_only
        gems_root = File.join(Bundler.bundle_path.cleanpath, "")
        app_root = File.join(Bootsnap.app_root || Dir.pwd, "")
        Bootsnap::CompileCache::ISeq.default_compiler = Bootsnap::CompileCache::ISeq::DEFAULT
        Bootsnap::CompileCache::ISeq.compiler_selector = lambda { |path|
          # Enable `frozen_string_literal: true` for app code, but not gems.

          if path.start_with?(app_root) && !path.start_with?(gems_root)
            Bootsnap::CompileCache::ISeq::FROZEN_STRING_LITERAL
          else
            Bootsnap::CompileCache::ISeq::DEFAULT
          end
        }
      else
        options = RubyVM::InstructionSequence.compile_option.merge(frozen_string_literal: true)
        RubyVM::InstructionSequence.compile_option = options
      end
    end

    def unload_cache!
      LoadPathCache.unload!
      CompileCache::Native.release_iseq_buffer if defined?(CompileCache::Native)
      CompileCache::Archives.release if defined?(CompileCache::Archives)
    end

    def default_setup
      env = ENV["RAILS_ENV"] || ENV["RACK_ENV"] || ENV["ENV"]
      development_mode = ["", nil, "development"].include?(env)

      if enabled?("BOOTSNAP")
        locations = caller_locations(1)
        app_root = ENV["BOOTSNAP_APP_ROOT"] || app_root_from_stack(locations)
        cache_dir = ENV["BOOTSNAP_CACHE_DIR"]
        unless cache_dir
          unless app_root
            $stderr.puts("[bootsnap/setup] couldn't infer cache directory! Either:")
            $stderr.puts("[bootsnap/setup]   1. require bootsnap/setup from your application's config directory; or")
            $stderr.puts("[bootsnap/setup]   2. Define the environment variable BOOTSNAP_APP_ROOT; or")
            $stderr.puts("[bootsnap/setup]   3. Define the environment variable BOOTSNAP_CACHE_DIR")

            raise("couldn't infer bootsnap cache directory")
          end

          cache_dir = File.join(app_root, "tmp", "cache")
        end

        app_root ||= infer_app_root(locations)

        ignore_directories = if ENV.key?("BOOTSNAP_IGNORE_DIRECTORIES")
          ENV["BOOTSNAP_IGNORE_DIRECTORIES"].split(",")
        end

        setup(
          app_root: app_root,
          cache_dir: cache_dir,
          development_mode: development_mode,
          load_path_cache: enabled?("BOOTSNAP_LOAD_PATH_CACHE"),
          compile_cache_iseq: enabled?("BOOTSNAP_COMPILE_CACHE"),
          compile_cache_yaml: enabled?("BOOTSNAP_COMPILE_CACHE"),
          readonly: bool_env("BOOTSNAP_READONLY"),
          revalidation: bool_env("BOOTSNAP_REVALIDATE"),
          ignore_directories: ignore_directories,
          config_path: ENV["BOOTSNAP_CONFIG"] || File.join(app_root, "config", "bootsnap.rb"),
        )

        if ENV["BOOTSNAP_LOG"]
          log!
        elsif ENV["BOOTSNAP_STATS"]
          log_stats!
        end
      end
    end

    if /mswin|mingw|cygwin/.match?(RbConfig::CONFIG["host_os"])
      def absolute_path?(path)
        path[1] == ":"
      end
    else
      def absolute_path?(path)
        path.start_with?("/")
      end
    end

    # Keys are made relative (no leading separator) so they can never
    # collide with the absolute path of a file outside the app root.
    def normalize_path(absolute_path)
      if @app_root_prefix && absolute_path.start_with?(@app_root_prefix)
        absolute_path.byteslice(@app_root_prefix.bytesize, absolute_path.bytesize)
      else
        absolute_path
      end
    end

    # Like FileUtils.mkdir_p, without loading fileutils.
    def mkdir_p(path)
      stack = []
      until File.directory?(path)
        stack.push path
        path = File.dirname(path)
      end
      stack.reverse_each do |dir|
        Dir.mkdir(dir)
      rescue SystemCallError
        # Check for broken symlinks. Calling File.realpath will raise Errno::ENOENT if that is the case
        File.realpath(dir) if File.symlink?(dir)
        raise unless File.directory?(dir)
      end
    end

    # This is a semi-accurate ruby implementation of the native `rb_get_path(VALUE)` function.
    # The native version is very intricate and may behave differently on windows etc.
    # But we only use it for non-MRI platform.
    def rb_get_path(fname)
      path_path = fname.respond_to?(:to_path) ? fname.to_path : fname
      String.try_convert(path_path) || raise(TypeError, "no implicit conversion of #{path_path.class} into String")
    end

    # Allow the C extension to redefine `rb_get_path` without warning.
    alias_method :rb_get_path, :rb_get_path

    private

    def infer_app_root(locations)
      ENV["BOOTSNAP_APP_ROOT"] || app_root_from_stack(locations) || bundler_root || Dir.pwd
    end

    def app_root_from_stack(locations)
      own_dir = File.join(__dir__, "")
      locations.each do |location|
        path = location.absolute_path
        next if path.nil? || path.start_with?(own_dir)

        dir = File.dirname(path)
        until (parent = File.dirname(dir)) == dir
          return parent if File.basename(dir) == "config"

          dir = parent
        end
      end
      nil
    end

    def bundler_root
      ::Bundler.root.to_s if bundler?
    rescue ::Bundler::GemfileNotFound
      nil
    end

    def enabled?(key)
      !ENV["DISABLE_#{key}"]
    end

    def bool_env(key, default: false)
      value = ENV.fetch(key) { default }
      !["0", "false", false].include?(value)
    end
  end
end

require_relative "bootsnap/compile_cache"
require_relative "bootsnap/load_path_cache"
