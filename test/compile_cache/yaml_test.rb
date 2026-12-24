# frozen_string_literal: true

require "test_helper"
require "open3"

class CompileCacheYAMLTest < Minitest::Test
  include TmpdirHelper

  module FakeYaml
    Fallback = Class.new(StandardError)
    class << self
      def load_file(_path, symbolize_names: false, freeze: false, fallback: nil)
        raise Fallback
      end

      def unsafe_load_file(_path, symbolize_names: false, freeze: false, fallback: nil)
        raise Fallback
      end
    end
  end

  def setup
    skip("Unsupported platform") unless Bootsnap::CompileCache.supported? && Bootsnap::CompileCache::YAML.supported?
    super
    Bootsnap::CompileCache::YAML.init!
    FakeYaml.singleton_class.prepend(Bootsnap::CompileCache::YAML::Patch)
  end

  def test_yaml_strict_load
    document = ::Bootsnap::CompileCache::YAML.strict_load(<<~YAML)
      ---
      :foo: 42
      bar: [1]
    YAML
    expected = {
      foo: 42,
      "bar" => [1],
    }
    assert_equal expected, document
  end

  def test_strict_load_reject_dates
    error = assert_raises Psych::DisallowedClass do
      ::Bootsnap::CompileCache::YAML.strict_load(<<~YAML)
        ---
        :foo: 2023-01-20
      YAML
    end
    assert_includes error.message, "Date"
  end

  def test_strict_load_reject_times
    error = assert_raises Psych::DisallowedClass do
      ::Bootsnap::CompileCache::YAML.strict_load(<<~YAML)
        ---
        :foo: 2023-01-20 13:18:31.083375000 -05:00
      YAML
    end
    assert_includes error.message, "Time"
  end

  def test_strict_load_reject_aliases
    assert_raises Psych::BadAlias do
      ::Bootsnap::CompileCache::YAML.strict_load(<<~YAML)
        ---
        foo: &foo
          a: b
        bar:
          <<: *foo
      YAML
    end
  end

  def test_yaml_tags
    error = assert_raises Bootsnap::CompileCache::YAML::UnsupportedTags do
      ::Bootsnap::CompileCache::YAML.strict_load("!many Boolean")
    end
    assert_equal "YAML tags are not supported: !many", error.message

    error = assert_raises Bootsnap::CompileCache::YAML::UnsupportedTags do
      ::Bootsnap::CompileCache::YAML.strict_load("!ruby/object {}")
    end
    assert_equal "YAML tags are not supported: !ruby/object", error.message
  end

  def test_symbols_encoding
    symbols = [:ascii, :utf8_fée]
    Help.set_file("a.yml", YAML.dump(symbols), 100)

    loaded_symbols = FakeYaml.load_file("a.yml")
    assert_equal(symbols, loaded_symbols)
    assert_equal(symbols.map(&:encoding), loaded_symbols.map(&:encoding))
  end

  def test_custom_symbols_encoding
    sym = "壁に耳あり、障子に目あり".to_sym # rubocop:disable Lint/SymbolConversion
    Help.set_file("a.yml", YAML.dump(sym), 100)
    # YAML is limited to UTF-8 and UTF-16 by spec, but Psych does respect Encoding.default_internal
    # so strings and symbol can actually be of any encoding.
    with_default_encoding_internal(Encoding::EUC_JP) do
      assert_raises(FakeYaml::Fallback) { FakeYaml.load_file("a.yml") }
      assert_raises(FakeYaml::Fallback) { FakeYaml.unsafe_load_file("a.yml") }
      refute Bootsnap::CompileCache::YAML.precompile("a.yml")
    end
  end

  def test_nil_and_utf8_default_internal_share_cache_entries
    Help.set_file("a.yml", YAML.dump({"壁" => ["耳あり", :障子に目あり], :ascii => "plain"}), 100)
    FakeYaml.load_file("a.yml")
    Bootsnap::CompileCache::YAML::SafeLoad.expects(:input_to_storage).never

    [nil, Encoding::UTF_8].each do |encoding|
      with_default_encoding_internal(encoding) do
        expected = ::YAML.load_file("a.yml")
        2.times do
          actual = FakeYaml.load_file("a.yml")
          assert_equal expected, actual
          assert_equal deep_encodings(expected), deep_encodings(actual), "with default_internal=#{encoding.inspect}"
        end
      end
    end
  end

  def test_load_psych_4_with_alias
    Help.set_file("a.yml", "foo: &foo\n  bar: 42\nplop:\n  <<: *foo", 100)

    foo = {"bar" => 42}
    expected = {"foo" => foo, "plop" => foo}
    assert_equal(expected, FakeYaml.unsafe_load_file("a.yml"))

    assert_raises Psych::BadAlias do
      FakeYaml.load_file("a.yml")
    end
  end

  def test_load_empty_file
    Help.set_file("a.yml", "", 100)

    assert_nil(FakeYaml.load_file("a.yml"))
    assert_nil(FakeYaml.load_file("a.yml"))
    assert_equal(false, FakeYaml.unsafe_load_file("a.yml"))
    assert_nil(FakeYaml.load_file("a.yml"))
  end

  def test_documents_loading_as_nil_are_cached
    ["", "# comment\n", "--- ~\n"].each_with_index do |contents, index|
      path = Help.set_file("nil#{index}.yml", contents, 100)
      assert_nil(FakeYaml.load_file(path))

      events = []
      Bootsnap.instrumentation = ->(event, _path) { events << event }
      assert_nil(FakeYaml.load_file(path))
      assert_equal([:hit], events, contents.inspect)
    ensure
      Bootsnap.instrumentation = nil
    end
  end

  def test_load_psych_4_with_unsafe_class
    Help.set_file("a.yml", "---\nfoo: !ruby/regexp /bar/\n", 100)

    expected = {"foo" => /bar/}
    assert_equal(expected, FakeYaml.unsafe_load_file("a.yml"))

    assert_raises Psych::DisallowedClass do
      FakeYaml.load_file("a.yml")
    end
  end

  def test_yaml_input_to_output_safe
    document = ::Bootsnap::CompileCache::YAML::SafeLoad.input_to_output(<<~YAML, "file.yml", {})
      ---
      :foo: 42
      bar: [1]
    YAML
    expected = {
      foo: 42,
      "bar" => [1],
    }
    assert_equal expected, document
  end

  def test_yaml_input_to_output_unsafe
    document = ::Bootsnap::CompileCache::YAML::UnsafeLoad.input_to_output(<<~YAML, "file.yml", {})
      ---
      :foo: 42
      bar: [1]
    YAML
    expected = {
      foo: 42,
      "bar" => [1],
    }
    assert_equal expected, document
  end

  def test_yaml_input_to_output_safe_syntax_error_includes_filename
    error = assert_raises Psych::SyntaxError do
      ::Bootsnap::CompileCache::YAML::SafeLoad.input_to_output("a: 1\nb\nc: 2\n", "bad.yml", {})
    end
    assert_equal "bad.yml", error.file
    assert_includes error.message, "bad.yml"
  end

  def test_yaml_input_to_output_unsafe_syntax_error_includes_filename
    error = assert_raises Psych::SyntaxError do
      ::Bootsnap::CompileCache::YAML::UnsafeLoad.input_to_output("a: 1\nb\nc: 2\n", "bad.yml", {})
    end
    assert_equal "bad.yml", error.file
    assert_includes error.message, "bad.yml"
  end

  def test_load_file_symbolize_names_after_unsafe_cache
    skip unless ::Bootsnap::CompileCache::YAML.supported_options.include?(:symbolize_names)

    Help.set_file("a.yml", "---\nfoo: bar", 100)

    kwargs = {symbolize_names: true}
    FakeYaml.unsafe_load_file("a.yml", **kwargs)

    2.times do
      assert_equal({foo: "bar"}, FakeYaml.load_file("a.yml", **kwargs))
      assert_equal({symbolize_names: true}, kwargs)
    end
  end

  def test_load_file_uses_cache_compiled_by_unsafe_load_file
    Help.set_file("a.yml", "foo: [bar]\n", 100)
    assert_equal({"foo" => ["bar"]}, FakeYaml.unsafe_load_file("a.yml"))

    Bootsnap::CompileCache::YAML::SafeLoad.expects(:input_to_output).never
    2.times { assert_equal({"foo" => ["bar"]}, FakeYaml.load_file("a.yml")) }
  end

  def test_precompile_regexp
    Help.set_file("a.yml", ::YAML.dump(foo: /bar/), 100)
    assert Bootsnap::CompileCache::YAML.precompile("a.yml")
  end

  def test_precompile_date
    Help.set_file("a.yml", ::YAML.dump(Date.today), 100)
    assert Bootsnap::CompileCache::YAML.precompile("a.yml")
  end

  def test_precompile_object
    Help.set_file("a.yml", ::YAML.dump(Object.new), 100)
    refute Bootsnap::CompileCache::YAML.precompile("a.yml")
  end

  def test_unsafe_load_file
    Help.set_file("a.yml", "foo: &foo\n  bar: 42\nplop:\n  <<: *foo", 100)
    assert_equal({"foo" => {"bar" => 42}, "plop" => {"bar" => 42}}, FakeYaml.unsafe_load_file("a.yml"))
  end

  def test_unsafe_load_file_supports_regexp
    Help.set_file("a.yml", ::YAML.dump(foo: /bar/), 100)
    assert_equal({foo: /bar/}, FakeYaml.unsafe_load_file("a.yml"))
  end

  def test_unsafe_load_file_supports_date
    today = Date.today
    Help.set_file("a.yml", ::YAML.dump(today), 100)
    2.times { assert_equal(today, FakeYaml.unsafe_load_file("a.yml")) }
  end

  def test_unsafe_load_file_supports_datetime
    dt = DateTime.now
    Help.set_file("a.yml", ::YAML.dump(dt), 100)
    2.times { assert_equal(dt, FakeYaml.unsafe_load_file("a.yml")) }
  end

  def test_unsafe_load_file_supports_bigint
    bigint = 2**150
    Help.set_file("a.yml", ::YAML.dump(bigint), 100)
    2.times { assert_equal(bigint, FakeYaml.unsafe_load_file("a.yml")) }
  end

  def test_unsafe_load_file_syntax_error_includes_filename
    Help.set_file("bad.yml", "a: 1\nb\nc: 2\n", 100)
    expected_path = File.realpath("bad.yml")
    error = assert_raises Psych::SyntaxError do
      FakeYaml.unsafe_load_file("bad.yml")
    end
    assert_equal expected_path, error.file
    assert_includes error.message, expected_path
  end

  def test_load_file_syntax_error_includes_filename
    Help.set_file("bad.yml", "a: 1\nb\nc: 2\n", 100)
    expected_path = File.realpath("bad.yml")
    error = assert_raises Psych::SyntaxError do
      FakeYaml.load_file("bad.yml")
    end
    assert_equal expected_path, error.file
    assert_includes error.message, expected_path
  end

  def test_input_to_storage_syntax_error_includes_filename
    error = assert_raises Psych::SyntaxError do
      Bootsnap::CompileCache::YAML.input_to_storage("a: 1\nb\nc: 2\n", "bad.yml")
    end
    assert_equal "bad.yml", error.file
    assert_includes error.message, "bad.yml"
  end

  def test_strict_load_syntax_error_includes_filename
    error = assert_raises Psych::SyntaxError do
      ::Bootsnap::CompileCache::YAML.strict_load("a: 1\nb\nc: 2\n", filename: "bad.yml")
    end
    assert_equal "bad.yml", error.file
    assert_includes error.message, "bad.yml"
  end

  def test_no_read_permission
    if /mswin|mingw|cygwin/.match?(RbConfig::CONFIG["host_os"])
      # On windows removing read permission doesn't prevent reading.
      pass
    else
      file = "a.yml"
      Help.set_file(file, ::YAML.dump(Object.new), 100)
      FileUtils.chmod(0o000, file)
      exception = assert_raises(Errno::EACCES) do
        FakeYaml.load_file(file)
      end
      assert_match(file, exception.message)
    end
  end

  def test_precompile_after_content_change_of_same_size
    Bootsnap::CompileCache::Native.revalidation = true

    Help.set_file("a.yml", "foo: aaa\n", 100)
    assert Bootsnap::CompileCache::YAML.precompile(File.realpath("a.yml"))

    # Same byte size, different content, newer mtime: takes the `stale` branch,
    # where the digest check reads the file before the regenerate path re-reads it.
    Help.set_file("a.yml", "foo: bbb\n", 200)
    assert Bootsnap::CompileCache::YAML.precompile(File.realpath("a.yml"))

    Bootsnap::CompileCache::Native.revalidation = false
    assert_equal({"foo" => "bbb"}, FakeYaml.load_file("a.yml"))
  ensure
    Bootsnap::CompileCache::Native.revalidation = false
  end

  def test_non_main_ractor_falls_back_to_psych
    skip("Ractor unavailable") unless defined?(Ractor)

    Help.set_file("a.yml", "foo: bar\n", 100)
    # Starting a Ractor leaves the process in multi-Ractor mode, which made later tests hang on CI.
    script = <<~RUBY
      require "yaml"
      require "bootsnap"
      require "bootsnap/compile_cache/yaml"
      Bootsnap::CompileCache::YAML.init!
      module FakeYaml
        Fallback = Class.new(StandardError)
        def self.load_file(_path) = raise(Fallback)
      end
      FakeYaml.singleton_class.prepend(Bootsnap::CompileCache::YAML::Patch)
      Warning[:experimental] = false
      ractor = Ractor.new(File.realpath("a.yml").freeze) { |path| FakeYaml.load_file(path) }
      begin
        ractor.respond_to?(:value) ? ractor.value : ractor.take
      rescue Ractor::RemoteError => error
        print error.cause.class
      end
    RUBY
    output, error, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
    assert_predicate status, :success?, error
    assert_equal "FakeYaml::Fallback", output
  end

  def test_storage_to_output_clears_storage
    yaml = Bootsnap::CompileCache::YAML

    safe = yaml.dump(true, {"foo" => ["bar"]})
    assert_equal({"foo" => ["bar"]}, yaml::SafeLoad.storage_to_output(safe, nil))
    assert_empty safe

    unsafe = yaml.dump(false, {"foo" => /bar/})
    assert_equal({"foo" => /bar/}, yaml::UnsafeLoad.storage_to_output(unsafe, nil))
    assert_empty unsafe

    unsafe = yaml.dump(false, {"foo" => /bar/})
    assert_nil yaml::SafeLoad.storage_to_output(unsafe, nil)
    assert_empty unsafe

    malformed = +"\x01\xc1".b
    assert_nil yaml::SafeLoad.storage_to_output(malformed, nil)
    assert_empty malformed
  end

  def test_cache_hit_options
    skip unless ::Bootsnap::CompileCache::YAML.supported_options.include?(:freeze)

    Help.set_file("a.yml", "foo: [bar]\n", 100)
    FakeYaml.load_file("a.yml")

    2.times do
      result = FakeYaml.load_file("a.yml", freeze: true)
      assert_predicate result, :frozen?
      assert_predicate result["foo"], :frozen?
      assert_predicate result["foo"][0], :frozen?
      refute_predicate FakeYaml.load_file("a.yml")["foo"], :frozen?
      assert_equal({foo: ["bar"]}, FakeYaml.load_file("a.yml", symbolize_names: true))
    end
  end

  def test_malformed_cache_is_regenerated
    Help.set_file("a.yml", "foo: [bar]\n", 100)
    FakeYaml.load_file("a.yml")

    cache_file = Dir.glob("#{Bootsnap::CompileCache::YAML.cache_dir}/**/*").find { |f| File.file?(f) }
    payload_size = Bootsnap::CompileCache::YAML.dump(true, {"foo" => ["bar"]}).bytesize
    content = File.binread(cache_file)
    header_size = content.bytesize - payload_size
    # 0xc1 is the one marker MessagePack never uses.
    File.binwrite(cache_file, content.byteslice(0, header_size) + "\x01".b + ("\xc1".b * (payload_size - 1)))

    assert_equal({"foo" => ["bar"]}, FakeYaml.load_file("a.yml"))
    assert_equal content, File.binread(cache_file)
  end

  def test_precompile_with_unsupported_psych
    Bootsnap::CompileCache::YAML.stub(:supported?, false) do
      refute Bootsnap::CompileCache::YAML.precompile("a.yml")
    end
  end

  private

  def deep_encodings(obj)
    case obj
    when Hash then obj.map { |k, v| [deep_encodings(k), deep_encodings(v)] }
    when Array then obj.map { |v| deep_encodings(v) }
    when String, Symbol then obj.encoding
    end
  end

  def with_default_encoding_internal(encoding)
    original_internal = Encoding.default_internal
    $VERBOSE = false
    Encoding.default_internal = encoding
    $VERBOSE = true
    begin
      yield
    ensure
      $VERBOSE = false
      Encoding.default_internal = original_internal
      $VERBOSE = true
    end
  end
end
