# frozen_string_literal: true

require "test_helper"

class NormalizePathTest < Minitest::Test
  include TmpdirHelper

  def setup
    super
    @prev_app_root = Bootsnap.app_root
    @app_root = File.realpath(@tmp_dir)
  end

  def teardown
    Bootsnap.app_root = @prev_app_root
    super
  end

  def test_no_app_root
    Bootsnap.app_root = nil
    assert_equal "#{@app_root}/config/app.yml", Bootsnap.normalize_path("#{@app_root}/config/app.yml")
  end

  def test_strips_app_root
    Bootsnap.app_root = @app_root
    assert_equal "config/app.yml", Bootsnap.normalize_path("#{@app_root}/config/app.yml")
  end

  def test_app_root_with_trailing_slash
    Bootsnap.app_root = "#{@app_root}/"
    assert_equal "config/app.yml", Bootsnap.normalize_path("#{@app_root}/config/app.yml")
  end

  def test_sibling_directory_is_not_stripped
    Bootsnap.app_root = @app_root
    sibling = "#{@app_root}-old/config/app.yml"
    assert_equal sibling, Bootsnap.normalize_path(sibling)
  end

  def test_symlinked_app_root
    FileUtils.mkdir_p("release")
    File.symlink(File.join(@app_root, "release"), "current")

    Bootsnap.app_root = File.join(@tmp_dir, "current")
    assert_equal "config/app.yml", Bootsnap.normalize_path("#{@app_root}/release/config/app.yml")
  end

  def test_moved_app_reuses_yaml_cache_entry
    skip("Unsupported platform") unless Bootsnap::CompileCache.supported?
    Bootsnap::CompileCache::YAML.init!

    mtime = Time.now - 60
    first = Help.set_file("build/config/app.yml", "foo: 1", mtime)
    second = Help.set_file("deploy/config/app.yml", "foo: 1", mtime)

    Bootsnap.app_root = "build"
    assert Bootsnap::CompileCache::YAML.precompile(File.realpath(first))

    Bootsnap.app_root = "deploy"
    assert Bootsnap::CompileCache::YAML.precompile(File.realpath(second))

    entries = Dir["#{Bootsnap::CompileCache::YAML.cache_dir}/**/*"].select { |f| File.file?(f) }
    assert_equal [Help.cache_path(Bootsnap::CompileCache::YAML.cache_dir, "config/app.yml")], entries
  end
end
