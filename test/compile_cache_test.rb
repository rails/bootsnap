# frozen_string_literal: true

require "test_helper"

class CompileCacheTest < Minitest::Test
  include CompileCacheISeqHelper
  include TmpdirHelper
  include GenericNativeFetchHelper

  def teardown
    super
    Bootsnap::CompileCache::Native.readonly = false
    Bootsnap::CompileCache::Native.revalidation = false
    Bootsnap.instrumentation = nil
    Bootsnap.instance_variable_set(:@untrusted_cache_warned, nil)
    Bootsnap::CompileCache::Native._test_euid = nil if Bootsnap::CompileCache::Native.respond_to?(:_test_euid=)
  end

  # Makes the files we create look like they were written by another user,
  # as actually creating such files requires root.
  def pretend_to_be_another_user
    skip("File ownership isn't checked on Windows") unless Bootsnap::CompileCache::Native.respond_to?(:_test_euid=)
    skip("Files owned by root are always trusted") if Process.euid == 0

    Bootsnap::CompileCache::Native._test_euid = Process.euid + 1
  end

  def test_compile_option_crc32
    # Just assert that this works.
    Bootsnap::CompileCache::Native.compile_option_crc32 = 0xffffffff
    assert_raises(RangeError) do
      Bootsnap::CompileCache::Native.compile_option_crc32 = 0xffffffff + 1
    end
  end

  def test_coverage_running
    require "coverage"
    begin
      Coverage.start
      path = Help.set_file("a.rb", "a = a = 3", 100)
      load(path)
    ensure
      Coverage.result
    end
  end

  def test_no_write_permission_to_cache
    if /mswin|mingw|cygwin/.match?(RbConfig::CONFIG["host_os"])
      # Always pass this test on Windows because directories aren't read, only
      # listed. You can restrict the ability to list directory contents on
      # Windows or you can set ACLS on a folder such that it is not allowed to
      # list contents.
      #
      # Since we can't read directories on windows, this specific test doesn't
      # make sense. In addition we test read-only files in
      # `test_can_open_read_only_cache` so we are covered testing reading
      # read-only files.
      pass
    else
      path = Help.set_file("a.rb", "a = a = 3", 100)
      folder = File.dirname(Help.cache_path(@tmp_dir, path))
      FileUtils.mkdir_p(folder)
      FileUtils.chmod(0o400, folder)
      load(path)
    end
  end

  def test_no_read_permission
    if /mswin|mingw|cygwin/.match?(RbConfig::CONFIG["host_os"])
      # On windows removing read permission doesn't prevent reading.
      pass
    else
      path = Help.set_file("a.rb", "a = a = 3", 100)
      FileUtils.chmod(0o000, path)
      exception = assert_raises(LoadError) do
        load(path)
      end
      assert_match(path, exception.message)
    end
  end

  def test_can_open_read_only_cache
    path = Help.set_file("a.rb", "a = a = 3", 100)
    # Load once to create the cache file
    load(path)
    FileUtils.chmod(0o400, path)
    # Loading again after the file is marked read-only should still succeed
    load(path)
  end

  def test_file_is_only_read_once
    path = Help.set_file("a.rb", "a = a = 3", 100)
    storage = RubyVM::InstructionSequence.compile_file(path).to_binary
    output = RubyVM::InstructionSequence.load_from_binary(storage)
    # This doesn't really *prove* the file is only read once, but
    # it at least asserts the input is only cached once.
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).times(1).returns(storage)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).times(2).returns(output)
    load(path)
    load(path)
  end

  def test_raises_syntax_error
    path = Help.set_file("a.rb", "a = (3", 100)
    assert_raises(SyntaxError) do
      # SyntaxError emits directly to stderr in addition to raising, it seems.
      capture_io { load(path) }
    end
  end

  def test_no_recache_when_mtime_and_size_same
    path = Help.set_file("a.rb", "a = a = 3", 100)
    storage = RubyVM::InstructionSequence.compile_file(path).to_binary
    output = RubyVM::InstructionSequence.load_from_binary(storage)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).times(1).returns(storage)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).times(2).returns(output)

    load(path)
    Help.set_file(path, "a = a = 4", 100)
    load(path)
  end

  def test_recache_when_mtime_different
    path = Help.set_file("a.rb", "a = a = 3", 100)
    storage = RubyVM::InstructionSequence.compile_file(path).to_binary
    output = RubyVM::InstructionSequence.load_from_binary(storage)
    # Totally lies the second time but that's not the point.
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).times(2).returns(storage)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).times(2).returns(output)

    load(path)
    Help.set_file(path, "a = a = 2", 101)
    load(path)
  end

  def test_recache_when_size_different
    path = Help.set_file("a.rb", "a = a = 3", 100)
    storage = RubyVM::InstructionSequence.compile_file(path).to_binary
    output = RubyVM::InstructionSequence.load_from_binary(storage)
    # Totally lies the second time but that's not the point.
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).times(2).returns(storage)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).times(2).returns(output)

    load(path)
    Help.set_file(path, "a = 33", 100)
    load(path)
  end

  def test_dont_store_cache_after_a_miss_when_readonly
    Bootsnap::CompileCache::Native.readonly = true

    path = Help.set_file("a.rb", "a = a = 3", 100)
    output = RubyVM::InstructionSequence.compile_file(path)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).never
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).never
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_output).once.returns(output)

    load(path)
  end

  def test_dont_store_cache_after_a_stale_when_readonly
    path = Help.set_file("a.rb", "a = a = 3", 100)
    load(path)

    Bootsnap::CompileCache::Native.readonly = true

    output = RubyVM::InstructionSequence.compile_file(path)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).never
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).once.returns(output)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_output).never

    load(path)
  end

  def test_revalidation
    Bootsnap::CompileCache::Native.revalidation = true

    file_path = Help.set_file("a.rb", "a = a = 3", 100)
    load(file_path)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }

    5.times do
      FileUtils.touch("a.rb", mtime: File.mtime("a.rb") + 42)
      load(file_path)
      load(file_path)
    end

    assert_equal [[:revalidated, "a.rb"], [:hit, "a.rb"]] * 5, calls
  end

  def test_dont_revalidate_when_readonly
    Bootsnap::CompileCache::Native.revalidation = true

    path = Help.set_file("a.rb", "a = a = 3", 100)
    load(path)

    entries = Dir["#{Bootsnap::CompileCache::ISeq.cache_dir}/**/*"].select { |f| File.file?(f) }
    assert_equal 1, entries.size
    cache_entry = entries.first
    old_cache_content = File.binread(cache_entry)

    Bootsnap::CompileCache::Native.readonly = true

    output = RubyVM::InstructionSequence.compile_file(path)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_storage).never
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).once.returns(output)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:input_to_output).never

    FileUtils.touch(path, mtime: File.mtime(path) + 50)

    calls = []
    Bootsnap.instrumentation = ->(event, source_path) { calls << [event, source_path] }
    load(path)

    assert_equal [[:revalidated, "a.rb"]], calls

    new_cache_content = File.binread(cache_entry)
    assert_equal old_cache_content, new_cache_content, "Cache entry was mutated"
  end

  def test_invalid_cache_file
    path = Help.set_file("a.rb", "a = a = 3", 100)
    cp = Help.cache_path("#{@tmp_dir}-iseq", path)
    FileUtils.mkdir_p(File.dirname(cp))
    File.write(cp, "nope")
    load(path)
    assert(File.size(cp) > 32) # cache was overwritten
  end

  def test_fifo_cache_file_is_a_miss
    skip("Requires mkfifo") unless File.respond_to?(:mkfifo)

    path = Help.set_file("a.rb", "a = a = 3", 100)
    cp = Help.cache_path("#{@tmp_dir}-iseq", path)
    FileUtils.mkdir_p(File.dirname(cp))
    File.mkfifo(cp)
    # Unblocks the test should opening the FIFO block.
    unblocker = Process.spawn("sleep 5 && : > #{cp}")

    calls = []
    Bootsnap.instrumentation = ->(event, _path) { calls << event }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    load(path)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 4
    assert_equal [:miss], calls
    assert File.file?(cp)
  ensure
    if unblocker
      Process.kill(:KILL, unblocker)
      Process.wait(unblocker)
    end
  end

  def test_symlinked_cache_file_is_a_miss
    skip("Symlinks are followed on Windows") if /mswin|mingw/.match?(RbConfig::CONFIG["host_os"])

    path = Help.set_file("a.rb", "a = a = 3", 100)
    cp = Help.cache_path("#{@tmp_dir}-iseq", path)
    FileUtils.mkdir_p(File.dirname(cp))
    File.symlink(@tmp_dir, cp)

    calls = []
    Bootsnap.instrumentation = ->(event, _path) { calls << event }
    load(path)
    assert_equal [:miss], calls
    assert File.file?(cp)
    refute File.symlink?(cp)
  end

  def test_instrumentation_hit
    file_path = Help.set_file("a.rb", "a = a = 3", 100)
    load(file_path)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }

    load(file_path)

    assert_equal [[:hit, "a.rb"]], calls
  end

  def test_instrumentation_miss
    file_path = Help.set_file("a.rb", "a = a = 3", 100)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }

    load(file_path)

    assert_equal [[:miss, "a.rb"]], calls
  end

  def test_instrumentation_revalidate
    Bootsnap::CompileCache::Native.revalidation = true

    file_path = Help.set_file("a.rb", "a = a = 3", 100)
    load(file_path)
    FileUtils.touch("a.rb", mtime: File.mtime("a.rb") + 42)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }

    load(file_path)

    assert_equal [[:revalidated, "a.rb"]], calls
  end

  def test_instrumentation_stale
    file_path = Help.set_file("a.rb", "a = a = 3", 100)
    load(file_path)
    file_path = Help.set_file("a.rb", "a = a = 4", 101)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }

    load(file_path)

    assert_equal [[:stale, "a.rb"]], calls
  end

  def test_stale_entry_is_replaced
    load(Help.set_file("a.rb", "a = a = 3", 100))
    file_path = Help.set_file("a.rb", "a = a = 4", 101)
    load(file_path)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }
    load(file_path)

    assert_equal [[:hit, "a.rb"]], calls
    assert_empty Dir.glob("**/*.tmp.*", base: @tmp_dir)
  end

  def test_untrusted_cache_entry_is_ignored_and_warns_once
    pretend_to_be_another_user
    source = "/etc/hosts"
    skip("Requires a source file owned by root") unless File.exist?(source) && File.stat(source).uid == 0

    events = []
    Bootsnap.instrumentation = ->(event, _path) { events << event }

    _, err = capture_io do
      3.times do
        actual = Bootsnap::CompileCache::Native.fetch(@tmp_dir, nil, source, source, TestHandler, nil)
        assert_equal "NEATO #{source.upcase}", actual
      end
    end

    assert_equal %i[miss untrusted untrusted], events
    assert_equal 1, err.scan("[bootsnap] Ignoring cache entry").size
  end

  def test_cache_entry_owned_by_source_owner_is_trusted
    pretend_to_be_another_user
    file_path = Help.set_file("a.rb", "a = a = 3", 100)

    calls = []
    Bootsnap.instrumentation = ->(event, path) { calls << [event, path] }

    load(file_path)
    load(file_path)

    assert_equal [[:miss, "a.rb"], [:hit, "a.rb"]], calls
  end

  def test_instrumentation_does_not_swallow_handler_exception
    file_path = Help.set_file("a.rb", "a = a = 3", 100)
    load(file_path)

    Bootsnap.instrumentation = lambda { |_event, _path|
      begin
        raise "instrumentation internal error"
      rescue StandardError
      end
    }

    klass = Class.new(StandardError)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).raises(klass, "oops")

    assert_raises(klass) { load(file_path) }
  end

  def test_instrumentation_callback_raise_overrides_handler_exception
    file_path = Help.set_file("a.rb", "a = a = 3", 100)
    load(file_path)

    instrumentation_error = Class.new(StandardError)
    Bootsnap.instrumentation = lambda { |_event, _path|
      raise instrumentation_error, "instrumentation failure"
    }

    handler_error = Class.new(StandardError)
    Bootsnap::CompileCache::ISeq::DEFAULT.expects(:storage_to_output).raises(handler_error, "handler failure")

    # When the instrumentation callback raises a new exception (not rescued),
    # the raise escapes via rb_funcall's longjmp — bypassing both
    # rb_set_errinfo and rb_jump_tag. The callback's exception propagates
    # directly to the caller. rb_set_errinfo is never reached, so the fix
    # cannot overwrite the callback's exception with the saved handler one.
    # The last exception raised wins, but the original handler exception is
    # preserved as .cause (Ruby chains ec->errinfo as cause automatically),
    # so neither is lost.
    raised = assert_raises(instrumentation_error) { load(file_path) }
    assert_kind_of(handler_error, raised.cause)
    assert_equal("handler failure", raised.cause.message)
  end
end
