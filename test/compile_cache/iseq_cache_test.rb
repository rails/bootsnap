# frozen_string_literal: true

require "test_helper"

class CompileCacheISeqTest < Minitest::Test
  include CompileCacheISeqHelper
  include TmpdirHelper

  def test_ruby_bug_18250
    Help.set_file("a.rb", "def foo(*); ->{ super }; end; def foo(**); ->{ super }; end", 100)
    Bootsnap::CompileCache::ISeq.fetch("a.rb")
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
