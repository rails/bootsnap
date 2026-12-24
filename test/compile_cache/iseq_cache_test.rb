# frozen_string_literal: true

require "test_helper"

class CompileCacheISeqTest < Minitest::Test
  include CompileCacheISeqHelper
  include TmpdirHelper

  def test_ruby_bug_18250
    Help.set_file("a.rb", "def foo(*); ->{ super }; end; def foo(**); ->{ super }; end", 100)
    Bootsnap::CompileCache::ISeq.fetch("a.rb")
  end

  def test_direct_iseq_load_skips_storage_to_output_on_hit
    skip("rb_iseq_load_from_binary unavailable") unless Bootsnap::CompileCache::Native::DIRECT_ISEQ_LOAD

    compiler = Bootsnap::CompileCache::ISeq::Compiler.new("-direct")
    path = File.expand_path(Help.set_file("a.rb", "40.+(2)", 100))
    fetch = -> { Bootsnap::CompileCache::Native.fetch_iseq(Bootsnap::CompileCache::ISeq.cache_dir, compiler.namespace, path, path, compiler, path) }

    fetch.call # miss, populates the cache

    calls = 0
    trace = TracePoint.new(:call) { |tp| calls += 1 if tp.method_id == :storage_to_output }
    iseq = trace.enable { fetch.call }

    assert_equal 0, calls
    assert_instance_of RubyVM::InstructionSequence, iseq
    assert_equal 42, iseq.eval
    assert_equal path, iseq.path
  end

  def test_direct_iseq_load_broken_binary_falls_back_to_handler
    skip("rb_iseq_load_from_binary unavailable") unless Bootsnap::CompileCache::Native::DIRECT_ISEQ_LOAD

    compiler = Bootsnap::CompileCache::ISeq::Compiler.new("-direct")
    path = File.expand_path(Help.set_file("a.rb", "40.+(2)", 100))
    fetch = -> { Bootsnap::CompileCache::Native.fetch_iseq(Bootsnap::CompileCache::ISeq.cache_dir, compiler.namespace, path, path, compiler, path) }
    fetch.call

    entry = Dir["#{Bootsnap::CompileCache::ISeq.cache_dir}#{compiler.namespace}/**/*"].find { |f| File.file?(f) }
    content = File.binread(entry)
    content[32 + 12, 4] = [0xFFFFFFFF].pack("L") # ibf header `size` field, larger than the payload
    File.binwrite(entry, content)

    result = nil
    _out, err = capture_io { result = fetch.call }
    assert_match(/rejecting broken binary/, err)
    assert_equal 42, result.eval
  end

  def test_direct_iseq_load_buffer_reuse_and_release
    skip("rb_iseq_load_from_binary unavailable") unless Bootsnap::CompileCache::Native::DIRECT_ISEQ_LOAD

    compiler = Bootsnap::CompileCache::ISeq::Compiler.new("-direct")
    small = File.expand_path(Help.set_file("small.rb", "40.+(2)", 100))
    # Methods go in a fresh class so evaluating the iseq repeatedly doesn't redefine them.
    methods = (1..2000).map { |i| "def m#{i}(a, b = #{i}); a + b + #{i}; end" }
    large_source = ["Class.new do", *methods, "end.new.m2000(1)"].join("\n")
    large = File.expand_path(Help.set_file("large.rb", large_source, 100))
    fetch = ->(path) { Bootsnap::CompileCache::Native.fetch_iseq(Bootsnap::CompileCache::ISeq.cache_dir, compiler.namespace, path, path, compiler, path) }
    [small, large].each(&fetch) # miss, populates the cache

    large_entry = Dir["#{Bootsnap::CompileCache::ISeq.cache_dir}#{compiler.namespace}/**/*"].max_by { |f| File.size(f) }
    assert_operator File.size(large_entry), :>, 64 * 1024, "large.rb should exceed the reusable buffer"

    3.times do
      assert_equal 42, fetch.call(small).eval
      assert_equal 4001, fetch.call(large).eval
    end

    Bootsnap::CompileCache::Native.release_iseq_buffer
    Bootsnap::CompileCache::Native.release_iseq_buffer
    assert_equal 42, fetch.call(small).eval
  end

  def test_compiler_selector
    compiler_selector = Bootsnap::CompileCache::ISeq.compiler_selector

    target = Help.set_file("a.rb", "p(frozen: 'test'.frozen?)")
    out, _err = capture_io do
      load(target)
    end
    assert_equal({frozen: false}.inspect, out.strip)

    Bootsnap::CompileCache::ISeq.compiler_selector = lambda { |path|
      if path.end_with?("a.rb")
        Bootsnap::CompileCache::ISeq::FROZEN_STRING_LITERAL
      else
        Bootsnap::CompileCache::ISeq::DEFAULT
      end
    }

    target = Help.set_file("a.rb", "p(frozen: 'test'.frozen?)")
    out, _err = capture_io do
      load(target)
    end
    assert_equal({frozen: true}.inspect, out.strip)

    target = Help.set_file("b.rb", "p(frozen: 'test'.frozen?)")
    out, _err = capture_io do
      load(target)
    end
    assert_equal({frozen: false}.inspect, out.strip)
  ensure
    Bootsnap::CompileCache::ISeq.compiler_selector = compiler_selector
  end

  def test_input_to_output_encoding
    compiler = Bootsnap::CompileCache::ISeq::FROZEN_STRING_LITERAL
    source = "_a = 'fée'.encoding".b
    File.binwrite("a.rb", source)
    iseq = compiler.input_to_output(source, "a.rb", nil)
    assert_equal Encoding.default_external, iseq.eval
  end

  def test_source_encoding_does_not_depend_on_default_internal
    fixtures = {
      "utf8" => ["# encoding: UTF-8\n# frozen_string_literal: true\n'fée'.itself\n", Encoding::UTF_8],
      "latin1" => ["# encoding: ISO-8859-1\n# frozen_string_literal: true\n'caf\xE9'.itself\n".b, Encoding::ISO_8859_1],
    }

    fixtures.each do |name, (source, encoding)|
      [nil, Encoding::UTF_8, Encoding::ASCII_8BIT, Encoding::ISO_8859_1].each_with_index do |internal, index|
        path = "#{name}-#{index}.rb"
        File.binwrite(path, source)

        with_default_encoding(internal: internal, external: Encoding::BINARY) do
          2.times do
            result = Bootsnap::CompileCache::ISeq.fetch(path).eval
            assert_equal encoding, result.encoding
            assert_equal source.b.lines.last.strip[1...-8], result.b
            assert_predicate result, :frozen?
          end
        end
      end
    end
  end

  def test_symlinked_path_keeps_realpath
    FileUtils.mkdir("real")
    File.symlink(File.expand_path("real"), "link")
    File.write("real/a.rb", "__dir__")
    path = File.expand_path("link/a.rb")
    real_path = File.expand_path("real/a.rb")

    events = []
    Bootsnap.instrumentation = ->(event, _path) { events << event }

    [Bootsnap::CompileCache::ISeq::DEFAULT, Bootsnap::CompileCache::ISeq::FROZEN_STRING_LITERAL].each do |compiler|
      Bootsnap::CompileCache::ISeq.default_compiler = compiler
      [path, real_path].each do |fetched_path|
        events.clear
        2.times do
          iseq = Bootsnap::CompileCache::ISeq.fetch(fetched_path)
          assert_equal fetched_path, iseq.path
          assert_equal real_path, iseq.absolute_path
          assert_equal File.dirname(real_path), iseq.eval
        end
        assert_equal %i[miss hit], events
      end
    end
  ensure
    Bootsnap.instrumentation = nil
    Bootsnap::CompileCache::ISeq.default_compiler = Bootsnap::CompileCache::ISeq::DEFAULT
  end

  def test_coverage_supported_compares_versions_numerically
    refute Bootsnap::CompileCache::ISeq.coverage_supported?("3.4.0")
    refute Bootsnap::CompileCache::ISeq.coverage_supported?("4.0.3")
    assert Bootsnap::CompileCache::ISeq.coverage_supported?("4.0.4")
    assert Bootsnap::CompileCache::ISeq.coverage_supported?("4.0.10")
    assert Bootsnap::CompileCache::ISeq.coverage_supported?("4.1.0")
  end

  def with_default_encoding(internal:, external:)
    previous_external = Encoding.default_external
    previous_internal = Encoding.default_internal

    silence_warnings do
      Encoding.default_external = external
      Encoding.default_internal = internal
    end
    yield
  ensure
    silence_warnings do
      Encoding.default_external = previous_external
      Encoding.default_internal = previous_internal
    end
  end

  def silence_warnings
    verbose = $VERBOSE
    $VERBOSE = false
    yield
  ensure
    $VERBOSE = verbose
  end
end
