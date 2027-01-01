# frozen_string_literal: true

require "test_helper"
require "bootsnap/compile_cache/yaml"

class CompileCacheArchiveTest < Minitest::Test
  include CompileCacheISeqHelper
  include TmpdirHelper

  ISeq = Bootsnap::CompileCache::ISeq
  Archive = Bootsnap::CompileCache::Archive
  Archives = Bootsnap::CompileCache::Archives
  YAMLCache = Bootsnap::CompileCache::YAML
  Native = Bootsnap::CompileCache::Native

  def setup
    super
    @gem_home = File.join(@tmp_dir, "gem_home")
    @app_root = File.join(@tmp_dir, "app")
    FileUtils.mkdir_p([@gem_home, @app_root])
    @app_root = File.realpath(@app_root)
    @previous_app_root = Bootsnap.app_root
    Bootsnap.app_root = @app_root
    Gem.stubs(:path).returns([@gem_home])
    @events = []
    Bootsnap.instrumentation = ->(event, path) { @events << [event, path] }
  end

  def teardown
    Archive.release_all
    Bootsnap.instrumentation = nil
    Native.readonly = false
    FileUtils.rm_rf([ISeq.cache_dir, "#{ISeq.cache_dir}-archive"]) if @tmp_dir
    super
    Bootsnap.app_root = @previous_app_root
    Gem.unstub(:path)
    Archives.setup(development_mode: true, readonly: false)
  end

  def test_write_and_read
    entries = {"lib/a.rb" => fake_entry("a" * 40), "lib/b.rb" => fake_entry("b" * 33)}
    path = File.join(@tmp_dir, "archive")
    assert write_archive(path, entries)

    assert_equal entries, read_archive(path)
  end

  def test_read_rejects_corrupted_archives
    path = File.join(@tmp_dir, "archive")
    write_archive(path, {"lib/a.rb" => fake_entry("a" * 40)})
    File.binwrite(path, File.binread(path)[0..-2])
    assert_equal({}, read_archive(path))
  end

  def test_whole_gem_archive_is_built_on_miss_and_used_afterwards
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(gem_file("foo-1.0", "lib/foo.rb"), "42.itself", 100)
    spec = Help.set_file(gem_file("foo-1.0", "spec/foo_spec.rb"), "43.itself", 100)

    assert_equal 42, load_and_eval(path)
    assert_equal [[:miss, path], [:miss, spec]], @events.first(2).sort
    assert_equal [:hit, path], @events.last
    assert_equal %w[lib/foo.rb spec/foo_spec.rb], read_archive(gem_archive("foo-1.0")).keys.sort

    @events.clear
    assert_equal 43, load_and_eval(spec)
    assert_equal [[:hit, spec]], @events
    assert_empty per_file_entries
  end

  def test_archives_survive_eviction_gc_and_compaction
    Archives.setup(development_mode: true, readonly: false)
    paths = Array.new(10) { |i| Help.set_file(gem_file("foo#{i}-1.0", "lib/foo.rb"), "#{i}.itself", 100) }
    paths.each_with_index { |path, i| assert_equal i, load_and_eval(path) }

    # Old archives are only referenced by the recently used list now.
    Archives.setup(development_mode: true, readonly: false)
    GC.start
    # Ruby 3.1 has this method with different keywords.
    GC.verify_compaction_references(expand_heap: true, toward: :empty) if RUBY_VERSION >= "3.2"

    @events.clear
    paths.each_with_index { |path, i| assert_equal i, load_and_eval(path) }
    Archives.release
    paths.each_with_index { |path, i| assert_equal i, load_and_eval(path) }
    assert_equal(paths.map { |path| [:hit, path] } * 2, @events)
  end

  def test_archive_is_built_once_per_process
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(gem_file("foo-1.0", "lib/foo.rb"), "42.itself", 100)
    load_and_eval(path)

    Help.set_file(path, "43.itself", 200)
    Native.expects(:compile_entry).never
    assert_equal 43, load_and_eval(path)
    assert_equal 1, per_file_entries.size
    Native.unstub(:compile_entry)

    Archives.setup(development_mode: true, readonly: false)
    assert_equal 43, load_and_eval(path)
    @events.clear
    Archives.setup(development_mode: true, readonly: false)
    assert_equal 43, load_and_eval(path)
    assert_equal [[:hit, path]], @events
  end

  def test_archive_is_not_rewritten_without_changes
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(gem_file("foo-1.0", "lib/foo.rb"), "42.itself", 100)
    load_and_eval(path)
    archive = gem_archive("foo-1.0")
    inode = File.stat(archive).ino

    Archives.setup(development_mode: true, readonly: false)
    refute ISeq.build_archive(iseq_archive_for(path), ISeq::DEFAULT)
    assert_equal inode, File.stat(archive).ino
  end

  def test_uncompilable_files_do_not_rebuild_the_archive
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(gem_file("foo-1.0", "lib/broken.rb"), "def (", 100)
    fetch = -> { Archives.fetch(path, ISeq.cache_dir, nil, ISeq::DEFAULT, path, ISeq, relocatable: ISeq::LOCATION_INDEPENDENT_ISEQ) }

    assert_nil fetch.call
    assert_equal ["lib/broken.rb"], read_archive(gem_archive("foo-1.0")).keys

    Archives.setup(development_mode: true, readonly: false)
    ISeq.expects(:build_archive).never
    assert_nil fetch.call
  end

  def test_stale_entries_are_revalidated_from_the_archive
    Native.revalidation = true
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(gem_file("foo-1.0", "lib/foo.rb"), "42.itself", 100)
    load_and_eval(path)

    FileUtils.touch(path, mtime: 200)
    Archives.setup(development_mode: true, readonly: false)
    @events.clear
    Native.expects(:fetch_iseq).never
    Native.expects(:compile_entry).never
    assert_equal 42, load_and_eval(path)
    assert_equal [[:revalidated, path]], @events

    assert_equal 200, read_archive(gem_archive("foo-1.0")).fetch("lib/foo.rb").unpack1("Q", offset: 8)
    Archives.setup(development_mode: true, readonly: false)
    @events.clear
    assert_equal 42, load_and_eval(path)
    assert_equal [[:hit, path]], @events
  ensure
    Native.revalidation = false
  end

  def test_changed_sources_are_not_revalidated
    Native.revalidation = true
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(gem_file("foo-1.0", "lib/foo.rb"), "42.itself", 100)
    load_and_eval(path)

    Help.set_file(path, "43.itself", 200)
    assert_equal 43, load_and_eval(path)
  ensure
    Native.revalidation = false
  end

  def test_archives_evicted_during_a_require_are_reopened
    Archives.setup(development_mode: true, readonly: false)
    paths = Array.new(12) { |i| Help.set_file(gem_file("gem#{i}-1.0", "lib/gem#{i}.rb"), "#{i}.itself", 100) }
    paths.each { |path| load_and_eval(path) }

    $archive_test = [self, paths]
    Help.set_file("loader.rb", <<~RUBY)
      test, paths = $archive_test
      Bootsnap::CompileCache::Native.expects(:fetch_iseq).never
      2.times { paths.each { |path| test.send(:load_and_eval, path) } }
    RUBY
    load(File.expand_path("loader.rb"))
  ensure
    $archive_test = nil
  end

  def test_readonly_does_not_write_archives
    Native.readonly = true
    Archives.setup(development_mode: true, readonly: true)
    path = Help.set_file(gem_file("foo-1.0", "lib/foo.rb"), "42.itself", 100)
    load_and_eval(path)
    refute File.exist?(gem_archive("foo-1.0"))
  end

  def test_archive_names_only_depend_on_location_when_iseqs_do
    other_root = File.join(@tmp_dir, "moved", "app")
    if ISeq::LOCATION_INDEPENDENT_ISEQ
      assert_equal "app.bar", Archives.name(@app_root, true, ISeq::LOCATION_INDEPENDENT_ISEQ)
      assert_equal "app.bar", Archives.name(other_root, true, ISeq::LOCATION_INDEPENDENT_ISEQ)
    else
      refute_equal Archives.name(@app_root, true, ISeq::LOCATION_INDEPENDENT_ISEQ), Archives.name(other_root, true, ISeq::LOCATION_INDEPENDENT_ISEQ)
    end
    refute_equal Archives.name(File.join(@gem_home, "gems", "foo-1.0"), false, ISeq::LOCATION_INDEPENDENT_ISEQ),
                 Archives.name(File.join(@tmp_dir, "other", "gems", "foo-1.0"), false, ISeq::LOCATION_INDEPENDENT_ISEQ)
  end

  def test_yaml_gem_archive_is_built_on_miss_and_used_afterwards
    with_yaml_cache do
      Archives.setup(development_mode: true, readonly: false)
      path = Help.set_file(gem_file("foo-1.0", "config/locales/en.yml"), "en:\n  hello: world\n", 100)
      falsy = Help.set_file(gem_file("foo-1.0", "config/off.yml"), "--- false\n", 100)

      2.times do
        assert_equal({"en" => {"hello" => "world"}}, YAMLCache.fetch(path, YAMLCache::SafeLoad, nil))
        assert_equal false, YAMLCache.fetch(falsy, YAMLCache::SafeLoad, nil)
      end

      yaml_events = @events.select { |_, file| file.end_with?(".yml") }
      assert_equal [[:miss, falsy], [:miss, path]].sort, yaml_events.first(2).sort
      assert_equal [[:hit, path], [:hit, falsy], [:hit, path], [:hit, falsy]], yaml_events.drop(2)
      root = File.join(@gem_home, "gems", "foo-1.0")
      archive = "#{YAMLCache.cache_dir}-archive/#{Archives.name(root, false, true)}"
      assert_equal %w[config/locales/en.yml config/off.yml], read_archive(archive).keys.sort
      assert_empty(Dir["#{YAMLCache.cache_dir}/**/*"].select { |file| File.file?(file) })
    end
  end

  def test_yaml_documents_loading_as_nil_are_read_from_the_archive
    with_yaml_cache do
      Archives.setup(development_mode: true, readonly: false)
      path = Help.set_file(gem_file("foo-1.0", "config/empty.yml"), "", 100)

      2.times { assert_nil YAMLCache.fetch(path, YAMLCache::SafeLoad, nil) }
      assert_equal false, YAMLCache.fetch(path, YAMLCache::UnsafeLoad, nil)
      assert_equal [[:miss, path], [:hit, path], [:hit, path], [:hit, path]], @events
      assert_empty(Dir["#{YAMLCache.cache_dir}/**/*"].select { |file| File.file?(file) })
    end
  end

  def test_untrusted_archive_entries_are_ignored
    skip("Requires a source file owned by root") unless File.exist?("/etc/hosts") && File.stat("/etc/hosts").uid == 0
    skip("Files owned by root are always trusted") if Process.euid == 0

    Archives.setup(development_mode: true, readonly: false)
    owned = Help.set_file(gem_file("foo-1.0", "lib/owned.rb"), "1.itself", 100)
    root_owned = gem_file("foo-1.0", "lib/hosts.rb")
    File.symlink("/etc/hosts", root_owned)
    cache_dir = File.join(@tmp_dir, "test-cache")
    builder = Object.new
    def builder.build_archive(archive, handler)
      archive.build(Archives.files(archive, "**/*.rb"), handler)
    end
    fetch = ->(path) { Archives.fetch(path, cache_dir, nil, TestHandler, nil, builder, relocatable: true) }

    [owned, root_owned].each { |path| assert_equal "NEATO #{path.upcase}", fetch.call(path) }
    root = File.join(@gem_home, "gems", "foo-1.0")
    archive = "#{cache_dir}-archive/#{Archives.name(root, false, true)}"
    assert_equal %w[lib/hosts.rb lib/owned.rb], read_archive(archive).keys.sort

    # The archive now looks written by another user, who doesn't own lib/hosts.rb.
    Native._test_euid = Process.euid + 1
    Bootsnap.instance_variable_set(:@untrusted_cache_warned, false)
    Archives.setup(development_mode: true, readonly: false)
    @events.clear
    _, err = capture_io do
      assert_equal "NEATO #{owned.upcase}", fetch.call(owned)
      assert_nil fetch.call(root_owned)
    end
    assert_equal [[:hit, owned], [:untrusted, root_owned], [:miss, root_owned], [:untrusted, root_owned]], @events
    assert_includes err, "[bootsnap] Ignoring cache entry #{archive}"
    archive = Archive.new(archive, root, false)
    assert_nil archive.send(:fresh_entry, root_owned)
    refute_nil archive.send(:fresh_entry, owned)
  ensure
    Native._test_euid = nil if Native.respond_to?(:_test_euid=)
    Bootsnap.instance_variable_set(:@untrusted_cache_warned, nil)
  end

  def test_untrusted_archive_index_is_not_read
    skip("Requires a source file owned by root") unless File.exist?("/etc/hosts") && File.stat("/etc/hosts").uid == 0
    skip("Files owned by root are always trusted") if Process.euid == 0

    root = File.join(@tmp_dir, "root")
    source = File.join(root, "lib/hosts.rb")
    FileUtils.mkdir_p(File.dirname(source))
    File.symlink("/etc/hosts", source)
    path = File.join(@tmp_dir, "archive")
    Archive.new(path, root, true).write({source => fake_entry("a" * 40)})
    corrupted = File.binread(path)
    corrupted[48, 4] = [0x7fffffff].pack("L") # path_offset of the only entry
    File.binwrite(path, corrupted)

    Native._test_euid = Process.euid + 1
    capture_io do
      assert_nil Archive.new(path, root, false).fetch(source, TestHandler, nil, false)
    end
    assert_equal [[:untrusted, source]], @events
  ensure
    Native._test_euid = nil if Native.respond_to?(:_test_euid=)
    Bootsnap.instance_variable_set(:@untrusted_cache_warned, nil)
  end

  def test_yaml_archive_keeps_safe_load_rules
    with_yaml_cache do
      Archives.setup(development_mode: true, readonly: false)
      path = Help.set_file(gem_file("foo-1.0", "config/date.yml"), "--- 2023-01-20\n", 100)

      2.times do
        assert_equal Date.new(2023, 1, 20), YAMLCache.fetch(path, YAMLCache::UnsafeLoad, nil)
        assert_raises(Psych::DisallowedClass) { YAMLCache.fetch(path, YAMLCache::SafeLoad, nil) }
      end
    end
  end

  def test_app_archive_is_ignored_in_development_mode
    Archives.setup(development_mode: true, readonly: false)
    path = Help.set_file(File.join(@app_root, "app/models/user.rb"), "1.itself", 100)
    assert_nil iseq_archive_for(path)
  end

  def test_app_archive_is_only_written_by_precompile
    path = Help.set_file(File.join(@app_root, "app/models/user.rb"), ":user.itself", 100)

    Archives.setup(development_mode: false, readonly: false)
    load_and_eval(path)
    app_archive = app_archive_path
    refute File.exist?(app_archive)

    Archives.setup(development_mode: false, readonly: false, precompile: true)
    ISeq.precompile_archive(@app_root, [path])
    assert_equal ["app/models/user.rb"], read_archive(app_archive).keys

    Archives.setup(development_mode: false, readonly: false)
    @events.clear
    assert_equal :user, load_and_eval(path)
    assert_equal [[:hit, path]], @events
  end

  def test_precompile_writes_archives_without_per_file_entries
    path = Help.set_file(File.join(@app_root, "app/models/user.rb"), ":user.itself", 100)
    outside = Help.set_file(File.join(@tmp_dir, "outside.rb"), ":outside.itself", 100)
    Archives.setup(development_mode: false, readonly: false, precompile: true)
    app_archive = app_archive_path

    assert_equal @app_root, Archives.precompile_root(File.dirname(path))
    assert_nil Archives.precompile_root(File.dirname(outside))

    ISeq.precompile_archive(@app_root, [path])
    assert_equal ["app/models/user.rb"], read_archive(app_archive).keys
    assert_empty per_file_entries
  end

  def test_precompile_reuses_and_revalidates_archived_entries
    Native.revalidation = true
    path = Help.set_file(File.join(@app_root, "app/models/user.rb"), ":user.itself", 100)
    Archives.setup(development_mode: false, readonly: false, precompile: true)
    app_archive = app_archive_path
    ISeq.precompile_archive(@app_root, [path])
    inode = File.stat(app_archive).ino

    Native.expects(:compile_entry).never
    ISeq.precompile_archive(@app_root, [path])
    assert_equal inode, File.stat(app_archive).ino

    FileUtils.touch(path, mtime: 200)
    ISeq.precompile_archive(@app_root, [path])
    assert_equal 200, read_archive(app_archive).fetch("app/models/user.rb").unpack1("Q", offset: 8)
    Native.unstub(:compile_entry)

    Help.set_file(path, ":admin.itself", 300)
    ISeq.precompile_archive(@app_root, [path])
    Archives.setup(development_mode: false, readonly: false)
    assert_equal :admin, load_and_eval(path)
  ensure
    Native.revalidation = false
  end

  def test_precompile_leaves_files_of_other_archives_to_the_per_file_cache
    gem_home = File.join(@app_root, "vendor/bundle")
    Gem.stubs(:path).returns([gem_home])
    path = Help.set_file(File.join(@app_root, "app/user.rb"), ":user.itself", 100)
    vendored = Help.set_file(File.join(gem_home, "gems/foo-1.0/lib/foo.rb"), ":foo.itself", 100)
    Archives.setup(development_mode: false, readonly: false, precompile: true)

    ISeq.expects(:precompile).with(vendored)
    ISeq.precompile_archive(@app_root, [path, vendored])
    assert_equal ["app/user.rb"], read_archive(app_archive_path).keys
  end

  def test_gems_under_app_root_get_their_own_archive
    gem_home = File.join(@app_root, "vendor/bundle")
    Gem.stubs(:path).returns([gem_home])
    Archives.setup(development_mode: false, readonly: false)

    path = File.join(gem_home, "gems/foo-1.0/lib/foo.rb")
    archive = iseq_archive_for(path)
    assert_equal File.join(gem_home, "gems/foo-1.0"), archive.root
    assert_predicate archive, :buildable?
  end

  private

  def gem_file(gem, rel)
    File.join(@gem_home, "gems", gem, rel)
  end

  def app_archive_path
    "#{ISeq.cache_dir}-archive/#{Archives.name(@app_root, true, ISeq::LOCATION_INDEPENDENT_ISEQ)}"
  end

  def gem_archive(gem)
    root = File.join(@gem_home, "gems", gem)
    "#{ISeq.cache_dir}-archive/#{Archives.name(root, false, ISeq::LOCATION_INDEPENDENT_ISEQ)}"
  end

  def iseq_archive_for(path)
    Archives.archive_for(path, ISeq.cache_dir, nil, relocatable: ISeq::LOCATION_INDEPENDENT_ISEQ)
  end

  def with_yaml_cache
    YAMLCache.init!
    previous = YAMLCache.cache_dir
    YAMLCache.cache_dir = File.join(@tmp_dir, "compile-cache")
    yield
  ensure
    YAMLCache.instance_variable_set(:@cache_dir, previous)
  end

  def per_file_entries
    Dir[File.join(ISeq.cache_dir, "**", "*")].select { |file| File.file?(file) }
  end

  def read_archive(path)
    Archive.new(path, "/", false).send(:entries)
  end

  def write_archive(path, entries)
    Archive.new(path, "/root", true).write(entries.transform_keys { |rel| "/root/#{rel}" })
  end

  def fake_entry(data)
    [0, 0, 0, 0, data.bytesize].pack("QQQLL") + data
  end

  def load_and_eval(path)
    (ISeq.fetch(path) || RubyVM::InstructionSequence.compile_file(path)).eval
  end
end
