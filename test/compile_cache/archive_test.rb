# frozen_string_literal: true

require "test_helper"
require "bootsnap/bootsnap"
require "bootsnap/compile_cache/archive"

class CompileCacheArchiveTest < Minitest::Test
  include TmpdirHelper

  Archive = Bootsnap::CompileCache::Archive

  def teardown
    Archive.release_all
    super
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

  private

  def read_archive(path)
    Archive.new(path, "/", false).send(:entries)
  end

  def write_archive(path, entries)
    Archive.new(path, "/root", true).write(entries.transform_keys { |rel| "/root/#{rel}" })
  end

  def fake_entry(data)
    [0, 0, 0, 0, data.bytesize].pack("QQQLL") + data
  end
end
