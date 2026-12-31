# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"

module Bootsnap
  module LoadPathCache
    class StoreTest < Minitest::Test
      include LoadPathCacheHelper

      def setup
        super
        @dir = Dir.mktmpdir
        @path = "#{@dir}/store"
        @store = Store.new(@path)
      end

      def teardown
        FileUtils.rm_rf(@dir)
        Bootsnap.instance_variable_set(:@untrusted_cache_warned, nil)
      end

      attr_reader(:store)

      def test_persistence
        store.transaction { store.set("a", "b") }

        store2 = Store.new(@path)
        assert_equal("b", store2.get("a"))
      end

      def test_modification
        store.transaction { store.set("a", "b") }

        store2 = Store.new(@path)
        assert_equal("b", store2.get("a"))
        store.transaction { store.set("a", "c") }

        store3 = Store.new(@path)
        assert_equal("c", store3.get("a"))
      end

      def test_store_owned_by_another_user_is_ignored
        skip("File ownership isn't checked on Windows") if Gem.win_platform?
        skip("Files owned by root are always trusted") if Process.euid == 0

        store.transaction { store.set("a", "b") }
        other_uid = Process.euid + 1
        Process.stubs(:euid).returns(other_uid)

        assert_output(nil, /\[bootsnap\] Ignoring cache entry #{Regexp.escape(@path)}/) do
          assert_nil Store.new(@path).get("a")
        end
      end

      def test_modification_of_loaded_store
        store.transaction { store.set("a", "b") }
        store = Store.new(@path)
        store.transaction { store.set("c", "d") }
      end

      def test_stores_arrays
        store.transaction { store.set("a", [1234, %w(a b)]) }

        store2 = Store.new(@path)
        assert_equal([1234, %w(a b)], store2.get("a"))
      end

      def test_transaction_required_to_set
        assert_raises(Store::SetOutsideTransactionNotAllowed) do
          store.set("a", "b")
        end
        assert_raises(Store::SetOutsideTransactionNotAllowed) do
          store.fetch("a") { 1 + 1 }
        end
      end

      def test_nested_transaction_fails
        assert_raises(Store::NestedTransactionError) do
          store.transaction { store.transaction }
        end
      end

      def test_no_commit_unless_dirty
        store.transaction { store.set("a", nil) }
        refute(File.exist?(@path))
        store.transaction { store.set("a", 1) }
        assert(File.exist?(@path))
      end

      def test_retry_on_collision
        retries = sequence("retries")

        Bootsnap::Serializer.expects(:dump).in_sequence(retries).raises(Errno::EEXIST.new("File exists @ rb_sysopen"))
        Bootsnap::Serializer.expects(:dump).in_sequence(retries).returns(1)
        File.expects(:rename).in_sequence(retries)

        store.transaction { store.set("a", 1) }
      end

      def test_with_broken_symlink
        FileUtils.ln_s(@path, "#{@dir}/store_broken")
        store = Store.new("#{@dir}/store_broken/store")

        store.transaction { store.set("a", "b") }
      end

      def test_ignores_fifo
        skip("Requires mkfifo") unless File.respond_to?(:mkfifo)

        File.mkfifo(@path)
        # Unblocks the test should opening the FIFO block.
        unblocker = Process.spawn("sleep 5 && : > #{@path}")
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_nil Store.new(@path).get("a")
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 4
      ensure
        if unblocker
          Process.kill(:KILL, unblocker)
          Process.wait(unblocker)
        end
      end

      def test_ignores_symlinks
        skip_unless_nofollow_is_honored

        store.transaction { store.set("a", "b") }
        File.rename(@path, "#{@path}.real")
        File.symlink("#{@path}.real", @path)
        assert_nil Store.new(@path).get("a")

        File.unlink(@path)
        Dir.mkdir(@path)
        assert_nil Store.new(@path).get("a")
      end

      def test_ignore_read_only_filesystem
        Bootsnap::Serializer.expects(:dump).raises(Errno::EROFS.new("Read-only file system @ rb_sysopen"))
        store.transaction { store.set("a", 1) }
        refute(File.exist?(@path))
      end

      def test_bust_cache_on_ruby_change
        store.transaction { store.set("a", "b") }

        assert_equal "b", Store.new(@path).get("a")

        stub_const(Store, :CURRENT_VERSION, "foobar") do
          assert_nil Store.new(@path).get("a")
        end
      end

      private

      def skip_unless_nofollow_is_honored
        File.write("#{@dir}/target", "")
        File.symlink("#{@dir}/target", "#{@dir}/link")
        File.open("#{@dir}/link", Store::READ_FLAGS) { nil }
        skip("File.open follows symlinks on this platform")
      rescue Errno::ELOOP, Errno::EMLINK
        nil
      rescue NotImplementedError, SystemCallError
        skip("Symlinks aren't supported on this platform")
      ensure
        FileUtils.rm_f(["#{@dir}/target", "#{@dir}/link"])
      end
    end
  end
end
