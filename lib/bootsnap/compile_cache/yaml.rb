# frozen_string_literal: true

require "bootsnap/bootsnap"
require "bootsnap/compile_cache/archives"

module Bootsnap
  module CompileCache
    module YAML
      Uncompilable = Class.new(StandardError)
      UnsupportedTags = Class.new(Uncompilable)

      SUPPORTED_INTERNAL_ENCODINGS = [
        nil,
        Encoding::UTF_8,
      ].freeze

      SAFE_FLAG = 1
      UNSAFE_FLAG = 0
      # Psych.load_file returns nil for an empty document, but Psych.unsafe_load_file false.
      EMPTY_FLAG = 2

      # storage_to_output returns nil for entries that can't be used, so documents that
      # load as nil are returned as NIL_DOCUMENT instead, and turned back into nil by fetch.
      NIL_DOCUMENT = Object.new.freeze

      module UnsafeLoad
        extend self

        def input_to_storage(contents, path)
          obj = ::YAML.unsafe_load(contents, filename: path)
          CompileCache::YAML.dump(false, obj)
        end

        def storage_to_output(data, kwargs)
          return false if data.getbyte(0) == EMPTY_FLAG

          CompileCache::YAML.load(data, kwargs)
        ensure
          data.clear
        end

        def input_to_output(data, path, kwargs)
          ::YAML.unsafe_load(data, filename: path, **(kwargs || {}))
        end
      end

      module SafeLoad
        extend self

        def input_to_storage(contents, path)
          obj = begin
            CompileCache::YAML.strict_load(contents, filename: path)
          rescue Psych::DisallowedClass, Psych::BadAlias, Uncompilable
            return UNCOMPILABLE
          end
          return EMPTY_FLAG.chr.b if obj.nil? && !::YAML.parse(contents, filename: path)

          CompileCache::YAML.dump(true, obj)
        end

        def storage_to_output(data, kwargs)
          # An entry compiled by unsafe_load_file is treated as stale, so it gets recompiled safely.
          case data.getbyte(0)
          when SAFE_FLAG
            CompileCache::YAML.load(data, kwargs)
          when EMPTY_FLAG
            NIL_DOCUMENT
          end
        ensure
          data.clear
        end

        def input_to_output(data, path, kwargs)
          ::YAML.load(data, filename: path, **(kwargs || {}))
        end
      end

      module Patch
        def load_file(path, *args)
          return super unless CompileCache::YAML.main_ractor?
          return super unless CompileCache::YAML.supported_internal_encoding?

          return super if args.size > 1

          if (kwargs = args.first)
            return super unless kwargs.is_a?(Hash)
            return super unless (kwargs.keys - CompileCache::YAML.supported_options).empty?
          end

          CompileCache::YAML.fetch(File.realpath(path), CompileCache::YAML::SafeLoad, kwargs)
        end

        ruby2_keywords :load_file

        def unsafe_load_file(path, *args)
          return super unless CompileCache::YAML.main_ractor?
          return super unless CompileCache::YAML.supported_internal_encoding?

          return super if args.size > 1

          if (kwargs = args.first)
            return super unless kwargs.is_a?(Hash)
            return super unless (kwargs.keys - CompileCache::YAML.supported_options).empty?
          end

          CompileCache::YAML.fetch(File.realpath(path), CompileCache::YAML::UnsafeLoad, kwargs)
        end

        ruby2_keywords :unsafe_load_file
      end

      class << self
        attr_accessor(:supported_options)
        attr_reader(:implementation, :cache_dir)

        def cache_dir=(cache_dir)
          @cache_dir = cache_dir.end_with?("/") ? "#{cache_dir}yaml" : "#{cache_dir}-yaml"
        end

        def fetch(abspath, handler, kwargs)
          if Archives.enabled?
            output = Archives.fetch(abspath, cache_dir, nil, handler, kwargs, self, relocatable: true)
          end
          if nil.equal?(output)
            key = Bootsnap.normalize_path(abspath)
            output = CompileCache::Native.fetch(cache_dir, nil, abspath, key, handler, kwargs)
          end
          output unless NIL_DOCUMENT.equal?(output)
        end

        # Entries are built by trying a safe load then an unsafe one, so they suit both.
        def build_archive(archive, _handler)
          archive.build(Archives.files(archive, "**/*.{yml,yaml}"), self)
        end

        # Rebuilds the archive rooted at `root` from `paths`. Files that belong to another
        # archive get a per-file entry.
        def precompile_archive(root, paths)
          return unless supported_internal_encoding?

          Archives.precompile(root, paths.map(&:to_s), cache_dir, nil, self, relocatable: true)
            .each { |abspath| precompile(abspath) }
        end

        def precompile(path)
          return false unless CompileCache::YAML.supported_internal_encoding?

          abspath = path.to_s
          cache_key = Bootsnap.normalize_path(abspath)

          CompileCache::Native.precompile(
            cache_dir,
            nil,
            abspath,
            cache_key,
            self,
          )
        end

        def install!(cache_dir)
          self.cache_dir = cache_dir

          return unless supported?

          init!
          ::YAML.singleton_class.prepend(Patch)
        end

        def supported?
          # The serializer crashes on TruffleRuby with Regexp, Time and large Integer values.
          return false if RUBY_ENGINE == "truffleruby"

          require "yaml" unless defined?(::YAML)
          ::YAML.name == "Psych" && Gem::Version.new(::YAML::VERSION) >= Gem::Version.new("4")
        end

        def input_to_storage(contents, path)
          obj = SafeLoad.input_to_storage(contents, path)
          if UNCOMPILABLE.equal?(obj)
            obj = UnsafeLoad.input_to_storage(contents, path)
          end
          obj
        end

        # The cache relies on state and native methods only the main Ractor can use,
        # so other Ractors go straight to Psych.
        if defined?(Ractor.main?)
          def main_ractor?
            Ractor.main?
          end
        elsif defined?(Ractor)
          def main_ractor?
            Ractor.current == Ractor.main
          end
        else
          def main_ractor?
            true
          end
        end

        # Psych transcodes strings to `Encoding.default_internal`, which the cache doesn't account for.
        # It returns the same strings for nil and UTF-8 though, and Rails sets UTF-8.
        def supported_internal_encoding?
          SUPPORTED_INTERNAL_ENCODINGS.include?(Encoding.default_internal)
        end

        def init!
          require "date"

          unless const_defined?(:NoTagsVisitor)
            visitor = Class.new(Psych::Visitors::NoAliasRuby) do
              def visit(target)
                if target.tag
                  raise UnsupportedTags, "YAML tags are not supported: #{target.tag}"
                end

                super
              end
            end
            const_set(:NoTagsVisitor, visitor)
          end

          self.supported_options = []
          params = ::YAML.method(:load).parameters
          if params.include?([:key, :symbolize_names])
            supported_options << :symbolize_names
          end
          if params.include?([:key, :freeze])
            supported_options << :freeze
          end
          supported_options.freeze
        end

        def strict_load(payload, filename: nil)
          ast = ::YAML.parse(payload, filename: filename)
          return unless ast

          loader = ::Psych::ClassLoader::Restricted.new(["Symbol"], [])
          scanner = ::Psych::ScalarScanner.new(loader)

          NoTagsVisitor.new(scanner, loader).visit(ast)
        end

        def dump(safe, obj)
          buffer = (safe ? SAFE_FLAG : UNSAFE_FLAG).chr.b
          Bootsnap::Serializer.dump(obj, buffer)
        rescue Bootsnap::Serializer::UnsupportedType
          UNCOMPILABLE
        end

        # Returning nil makes the native fetch discard the entry and recompile it.
        def load(data, kwargs)
          output = Bootsnap::Serializer.load(data, 1, kwargs&.[](:freeze), kwargs&.[](:symbolize_names))
          nil.equal?(output) ? NIL_DOCUMENT : output
        rescue Bootsnap::Serializer::MalformedError
          nil
        end
      end
    end
  end
end
