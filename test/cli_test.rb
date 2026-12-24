# frozen_string_literal: true

require "test_helper"
require "bootsnap/cli"

module Bootsnap
  class CLITest < Minitest::Test
    include TmpdirHelper

    def setup
      super
      @cache_dir = File.expand_path("tmp/cache/bootsnap/compile-cache")
    end

    def teardown
      super
      Bootsnap.app_root = nil
    end

    def test_precompile_defaults_app_root_to_pwd
      root = File.realpath(Dir.pwd)
      Bootsnap.expects(:load_config).with(File.join(root, "config", "bootsnap.rb"))
      assert_equal 0, CLI.new(["precompile", "-j", "0", "--no-iseq", "--no-yaml"]).run
      assert_equal root, Bootsnap.app_root
    end

    def test_precompile_app_root_option
      FileUtils.mkdir_p("app")
      root = File.realpath("app")
      Bootsnap.expects(:load_config).with(File.join(root, "config", "bootsnap.rb"))
      assert_equal 0, CLI.new(["precompile", "-j", "0", "--no-iseq", "--no-yaml", "--app-root", "app"]).run
      assert_equal root, Bootsnap.app_root
    end

    def test_precompile_single_file
      skip_unless_iseq
      path = Help.set_file("a.rb", "a = a = 3", 100)
      expect_precompiled(path)
      assert_equal 0, CLI.new(["precompile", "-j", "0", path]).run
    end

    def test_precompile_rake_files
      skip_unless_iseq
      path = Help.set_file("a.rake", "a = a = 3", 100)
      expect_precompiled(path)
      assert_equal 0, CLI.new(["precompile", "-j", "0", path]).run
    end

    def test_precompile_rakefile
      skip_unless_iseq
      path = Help.set_file("Rakefile", "a = a = 3", 100)
      expect_precompiled(path)
      assert_equal 0, CLI.new(["precompile", "-j", "0", path]).run
    end

    def test_no_iseq
      skip_unless_iseq
      path = Help.set_file("a.rb", "a = a = 3", 100)
      CompileCache::ISeq.expects(:precompile).never
      CompileCache::ISeq.expects(:precompile_archive).never
      assert_equal 0, CLI.new(["precompile", "-j", "0", "--no-iseq", path]).run
    end

    def test_precompile_directory
      skip_unless_iseq
      path_a = Help.set_file("foo/a.rb", "a = a = 3", 100)
      path_b = Help.set_file("foo/b.rb", "b = b = 3", 100)

      expect_precompiled(path_a, path_b)
      assert_equal 0, CLI.new(["precompile", "-j", "0", "foo"]).run
    end

    def test_precompile_exclude
      skip_unless_iseq
      path_a = Help.set_file("foo/a.rb", "a = a = 3", 100)
      Help.set_file("foo/b.rb", "b = b = 3", 100)

      expect_precompiled(path_a)
      assert_equal 0, CLI.new(["precompile", "-j", "0", "--exclude", "b.rb", "foo"]).run
    end

    def test_precompile_builds_the_app_archive
      skip_unless_iseq
      paths = Array.new(3) { |i| Help.set_file("app/m#{i}.rb", ":m#{i}.itself", 100) }

      %w[0 2].each do |jobs|
        FileUtils.rm_rf("tmp")
        assert_equal 0, CLI.new(["precompile", "-j", jobs, "--no-yaml", "app"]).run
        archive = "#{@cache_dir}-iseq-archive/#{CompileCache::Archives.name(File.realpath(Dir.pwd), true, CompileCache::ISeq::LOCATION_INDEPENDENT_ISEQ)}"
        assert_equal paths.sort, CompileCache::Archive.new(archive, "/", false).send(:entries).keys.sort
        assert_empty(Dir["#{@cache_dir}-iseq/**/*"].select { |file| File.file?(file) })
      end
    end

    def test_precompile_gemfile
      assert_equal 0, CLI.new(["precompile", "--gemfile"]).run
    end

    def test_precompile_yaml
      skip("YAML cache unsupported") unless CompileCache::YAML.supported?
      path = File.expand_path(Help.set_file("a.yaml", "foo: bar", 100))
      CompileCache::YAML.expects(:precompile_archive).with(File.realpath(Dir.pwd), [path])
      assert_equal 0, CLI.new(["precompile", "-j", "0", path]).run
    end

    def test_precompile_builds_the_yaml_app_archive
      skip("YAML cache unsupported") unless CompileCache::YAML.supported?
      paths = Array.new(3) { |i| Help.set_file("config/f#{i}.yml", "f: #{i}", 100) }
      Help.set_file("config/.hidden.yml", "f: hidden", 100)

      %w[0 2].each do |jobs|
        FileUtils.rm_rf("tmp")
        assert_equal 0, CLI.new(["precompile", "-j", jobs, "--no-iseq", "config"]).run
        archive = "#{@cache_dir}-yaml-archive/#{CompileCache::Archives.name(File.realpath(Dir.pwd), true, true)}"
        assert_equal paths.sort, CompileCache::Archive.new(archive, "/", false).send(:entries).keys.sort
        assert_empty(Dir["#{@cache_dir}-yaml/**/*"].select { |file| File.file?(file) })
      end
    end

    def test_precompile_clean_deletes_archives_it_did_not_precompile
      skip_unless_iseq
      Help.set_file("app/m.rb", ":m.itself", 100)
      stale = Help.set_file("#{@cache_dir}-iseq-archive/gone-1.0-1.bar", "", 100)
      yaml_archive = Help.set_file("#{@cache_dir}-yaml-archive/gone-1.0-1.bar", "", 100)
      app_archive = "#{@cache_dir}-iseq-archive/#{CompileCache::Archives.name(File.realpath(Dir.pwd), true, CompileCache::ISeq::LOCATION_INDEPENDENT_ISEQ)}"

      assert_equal 0, CLI.new(["precompile", "-j", "0", "--no-yaml", "app"]).run
      assert File.exist?(stale)
      inode = File.stat(app_archive).ino

      assert_equal 0, CLI.new(["precompile", "-j", "0", "--no-yaml", "--clean", "app"]).run
      refute File.exist?(stale)
      assert File.exist?(yaml_archive)
      assert_equal inode, File.stat(app_archive).ino
    end

    def test_no_yaml
      path = Help.set_file("a.yaml", "foo: bar", 100)
      CompileCache::YAML.expects(:precompile).never
      CompileCache::YAML.expects(:precompile_archive).never
      assert_equal 0, CLI.new(["precompile", "-j", "0", "--no-yaml", path]).run
    end

    if Process.respond_to?(:fork)
      def test_version_flag
        read, write = IO.pipe
        # optparse --version immediately call exit so we test in a subprocess
        pid = fork do
          $stdout.reopen(write)
          read.close
          exit(CLI.new(["--version"]).run)
        end
        write.close

        _, status = Process.waitpid2(pid)
        assert_predicate status, :success?

        assert_includes read.read, Bootsnap::VERSION
      end
    end

    private

    def expect_precompiled(*paths)
      paths = paths.map { |path| File.expand_path(path) }
      root = File.realpath(Dir.pwd)
      CompileCache::ISeq.expects(:precompile_archive).with { |r, files| r == root && files.sort == paths.sort }
    end

    def skip_unless_iseq
      skip("Unsupported platform") unless defined?(CompileCache::ISeq) && CompileCache::ISeq.supported?
    end
  end
end
