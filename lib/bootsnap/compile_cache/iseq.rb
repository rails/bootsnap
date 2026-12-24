# frozen_string_literal: true

require "bootsnap/bootsnap"
require "bootsnap/compile_cache/archives"

module Bootsnap
  module CompileCache
    module ISeq
      class << self
        attr_reader :cache_dir
        attr_accessor :compiler_selector, :default_compiler

        def cache_dir=(cache_dir)
          @cache_dir = cache_dir && (cache_dir.end_with?("/") ? "#{cache_dir}iseq" : "#{cache_dir}-iseq")
        end

        def supported?
          CompileCache.supported? && defined?(RubyVM)
        end

        def coverage_supported?(ruby_version = RUBY_VERSION)
          Gem::Version.new(ruby_version) >= Gem::Version.new("4.0.4")
        end
      end

      if supported?
        LOCATION_INDEPENDENT_ISEQ = RubyVM::InstructionSequence.method(:load_from_binary).arity != 1

        class Compiler
          attr_reader :namespace

          def initialize(namespace = nil, compile_options = nil)
            @namespace = namespace
            @options = compile_options.freeze
            update_options
          end

          def update_options
            @compile_options = if @options.nil? || @options < RubyVM::InstructionSequence.compile_option
              nil
            else
              RubyVM::InstructionSequence.compile_option.merge(@options).freeze
            end
          end

          has_ruby_bug_22023 = case RUBY_VERSION
          when /^3\.3\./
            true
          when /^3\.4\.(\d+)/
            $1.to_i < 10
          when /^4\.0\.(\d+)/
            $1.to_i < 4
          else
            false
          end

          if has_ruby_bug_22023 && RUBY_DESCRIPTION.include?("+PRISM")
            module PatchRubyBug22023
              def compile_file(path, options = nil)
                compile_file_prism(path, options)
              end

              has_ruby_bug_22023_bis = !RubyVM::InstructionSequence.compile_file_prism(
                File.expand_path("../ruby_bug_22023_canary.rb", __FILE__),
                {frozen_string_literal: true},
              ).eval.frozen?

              if has_ruby_bug_22023_bis
                def compile_file_prism(path, options = nil)
                  source = ::File.read(path, external_encoding: Encoding::UTF_8, internal_encoding: nil)
                  compile_prism(source, path, path, nil, options)
                end
              end
            end
            RubyVM::InstructionSequence.singleton_class.prepend(PatchRubyBug22023)
          end

          if LOCATION_INDEPENDENT_ISEQ
            # Cached iseqs get their realpath when loaded, and resolving it costs a syscall,
            # so a trailing byte records whether the source was reached through a symlink.
            def input_to_storage(_, path)
              iseq = RubyVM::InstructionSequence.compile_file(path, @compile_options)
              iseq.to_binary << (iseq.absolute_path == File.expand_path(path) ? 0 : 1)
            rescue SyntaxError # Ruby [Bug #22023]
              UNCOMPILABLE
            end
          else
            def input_to_storage(_, path)
              RubyVM::InstructionSequence.compile_file(path, @compile_options).to_binary
            rescue SyntaxError # Ruby [Bug #22023]
              UNCOMPILABLE
            end
          end

          if LOCATION_INDEPENDENT_ISEQ
            def storage_to_output(binary, abspath)
              realpath = binary.getbyte(-1) == 0 ? abspath : File.realpath(abspath)
              binary = binary.byteslice(0, binary.bytesize - 1)
              iseq = RubyVM::InstructionSequence.load_from_binary(binary, abspath, realpath)
              binary.clear
              iseq
            rescue RuntimeError => error
              if error.message == "broken binary format"
                $stderr.puts("[Bootsnap::CompileCache] warning: rejecting broken binary")
                nil
              else
                raise
              end
            end
          else
            def storage_to_output(binary, _abspath)
              iseq = RubyVM::InstructionSequence.load_from_binary(binary)
              binary.clear
              iseq
            rescue RuntimeError => error
              if error.message == "broken binary format"
                $stderr.puts("[Bootsnap::CompileCache] warning: rejecting broken binary")
                nil
              else
                raise
              end
            end
          end

          def input_to_output(source, path, _kwargs)
            if @compile_options
              if source
                RubyVM::InstructionSequence.compile(
                  source.force_encoding(Encoding.default_external),
                  path,
                  File.realpath(path),
                  nil,
                  @compile_options,
                )
              else
                RubyVM::InstructionSequence.compile_file(path, @compile_options)
              end
            end
          end
        end

        DEFAULT = Compiler.new
        FROZEN_STRING_LITERAL = Compiler.new("-fstr", {frozen_string_literal: true}.freeze)

        @default_compiler = DEFAULT
        @coverage_support_warning_emitted = false

        def self.fetch(abspath, cache_dir: ISeq.cache_dir)
          abspath = abspath.to_s

          cache_key = LOCATION_INDEPENDENT_ISEQ ? Bootsnap.normalize_path(abspath) : abspath
          compiler = compiler_for(abspath)

          # Having coverage enabled prevents iseq dumping/loading.
          if coverage_on?
            return nil if compiler.equal?(DEFAULT)

            if coverage_supported?
              return compiler.input_to_output(nil, abspath, nil)
            elsif !@coverage_support_warning_emitted
              @coverage_support_warning_emitted = true
              warn(<<~MSG)
                Using `Bootsnap.enable_frozen_string_literal` with code coverage enabled is only supported on Ruby 4.0.4+.
                Files loaded while coverage is on, will have mutable string literals.
              MSG
            end

            return nil
          end

          if cache_dir
            if Archives.enabled?
              iseq = Archives.fetch(abspath, cache_dir, compiler.namespace, compiler, abspath, self,
                                    relocatable: LOCATION_INDEPENDENT_ISEQ, direct_iseq: true)
              return iseq if iseq
            end

            Bootsnap::CompileCache::Native.fetch_iseq(
              cache_dir,
              compiler.namespace,
              abspath,
              cache_key,
              compiler,
              abspath,
            )
          else
            compiler.input_to_output(nil, abspath, nil)
          end
        end

        RUBY_FILES = "**/{*.rb,*.rake,Rakefile}"

        def self.build_archive(archive, compiler)
          files = Archives.files(archive, RUBY_FILES).select { |abspath| compiler_for(abspath).equal?(compiler) }
          archive.build(files, compiler)
        end

        # Rebuilds the archives rooted at `root` from `paths`. Files that belong to
        # another archive get a per-file entry.
        def self.precompile_archive(root, paths)
          paths.map(&:to_s).group_by { |abspath| compiler_for(abspath) }.each do |compiler, abspaths|
            Archives.precompile(root, abspaths, cache_dir, compiler.namespace, compiler,
                                relocatable: LOCATION_INDEPENDENT_ISEQ).each { |abspath| precompile(abspath) }
          end
        end

        def self.compiler_for(abspath)
          compiler_selector&.call(abspath) || default_compiler
        end

        def self.precompile(path)
          abspath = path.to_s
          compiler = compiler_for(abspath)

          cache_key = LOCATION_INDEPENDENT_ISEQ ? Bootsnap.normalize_path(abspath) : abspath

          Bootsnap::CompileCache::Native.precompile(
            cache_dir,
            compiler.namespace,
            abspath,
            cache_key,
            compiler,
          )
        end

        def self.coverage_on?
          defined?(Coverage.state) && Coverage.state != :idle
        end

        module InstructionSequenceMixin
          def load_iseq(path)
            Bootsnap::CompileCache::ISeq.fetch(path.to_s)
          rescue RuntimeError => error
            if error.message.include?("unmatched platform")
              puts("unmatched platform for file #{path}")
            end
            raise
          end

          def compile_option=(hash)
            super
            Bootsnap::CompileCache::ISeq.compile_option_updated
          end
        end

        def self.compile_option_updated
          Bootsnap::CompileCache::Native.compile_option = RubyVM::InstructionSequence.compile_option.inspect
          FROZEN_STRING_LITERAL.update_options
        end
        compile_option_updated if supported?

        def self.install!(cache_dir)
          Bootsnap::CompileCache::ISeq.cache_dir = cache_dir

          return unless supported?

          Bootsnap::CompileCache::ISeq.compile_option_updated

          class << RubyVM::InstructionSequence
            prepend(InstructionSequenceMixin)
          end
        end
      else
        def self.install!(...)
          # noop
        end

        def self.precompile(...)
          # noop
        end
      end
    end
  end
end
