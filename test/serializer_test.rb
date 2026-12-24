# frozen_string_literal: true

require "test_helper"
require "date"

class SerializerTest < Minitest::Test
  def setup
    skip("Unsupported platform") unless Bootsnap::CompileCache.supported?
  end

  def skip_on_truffleruby
    skip("Crashes or raises NotImplementedError on TruffleRuby") if RUBY_ENGINE == "truffleruby"
  end

  def roundtrip(obj, freeze: false, symbolize_keys: false)
    Bootsnap::Serializer.load(Bootsnap::Serializer.dump(obj), 0, freeze, symbolize_keys)
  end

  def test_scalars
    [
      nil, true, false, 0, 1, -1, 127, 128, -32, -33, 255, 256, 65_535, 65_536, 2**32, (2**63) - 1, (2**64) - 1,
      -(2**31), -(2**63), 1.5, -0.0, Float::INFINITY, "", "a" * 31, "a" * 32, "a" * 70_000, :sym, :utf8_fée
    ].each do |obj|
      loaded = roundtrip(obj)
      if obj.nil?
        assert_nil loaded
      else
        assert_equal obj, loaded, "roundtrip of #{obj.inspect[0, 40]}"
      end
    end
    assert_predicate roundtrip(Float::NAN), :nan?
  end

  def test_bigint
    skip_on_truffleruby
    [2**64, 2**150, -(2**63) - 1, -(2**150)].each do |int|
      assert_equal int, roundtrip(int)
    end
  end

  def test_string_encodings
    assert_equal Encoding::UTF_8, roundtrip("fée").encoding
    assert_equal Encoding::BINARY, roundtrip("\xFF".b).encoding
    assert_equal :ascii.encoding, roundtrip(:ascii).encoding
    assert_equal :utf8_fée.encoding, roundtrip(:utf8_fée).encoding

    [
      "abc".encode(Encoding::US_ASCII),
      (+"\xFF").force_encoding(Encoding::US_ASCII),
      "壁に耳".encode(Encoding::EUC_JP),
      "壁に耳".encode(Encoding::Shift_JIS),
      "été".encode(Encoding::ISO_8859_1),
      "été".encode(Encoding::UTF_16LE),
      "été".encode(Encoding::UTF_16),
      (+"\xFF").force_encoding(Encoding::UTF_8),
    ].each do |str|
      loaded = roundtrip(str)
      assert_equal str.b, loaded.b
      assert_equal str.encoding, loaded.encoding
      assert_equal str.valid_encoding?, loaded.valid_encoding?
      assert_equal str, roundtrip({str => 1}).keys.first
      assert_predicate roundtrip(str, freeze: true), :frozen?
    end

    sym = "壁に耳".encode(Encoding::EUC_JP).to_sym
    assert_same sym, roundtrip(sym)
    assert_same sym, roundtrip({sym => 1}).keys.first
  end

  def test_collections
    obj = {"a" => [1, {b: "c"}], 1 => nil, ["k"] => 2.0}
    assert_equal obj, roundtrip(obj)
    assert_equal({a: 1, 2 => 3}, roundtrip({"a" => 1, 2 => 3}, symbolize_keys: true))
    big = Array.new(70_000) { |i| i }
    assert_equal big, roundtrip(big)
  end

  def test_freeze
    obj = roundtrip({"a" => ["b", {"c" => "d"}]}, freeze: true)
    assert_predicate obj, :frozen?
    assert_predicate obj["a"], :frozen?
    assert_predicate obj["a"][0], :frozen?
    assert_predicate obj["a"][1], :frozen?
    refute_predicate roundtrip(["b"])[0], :frozen?
  end

  def test_time
    skip_on_truffleruby
    local = Time.at(1_700_000_000, 123_456_789, :nsec)
    utc = local.getutc
    fixed = local.getlocal("+09:00")
    [local, utc, fixed].each do |time|
      loaded = roundtrip(time)
      assert_equal time, loaded
      assert_equal time.nsec, loaded.nsec
      assert_equal time.utc?, loaded.utc?
      assert_equal time.utc_offset, loaded.utc_offset
      time.zone.nil? ? assert_nil(loaded.zone) : assert_equal(time.zone, loaded.zone)
    end
  end

  def test_date_and_datetime
    [
      Date.new(2026, 12, 23),
      Date.new(1500, 1, 1, Date::GREGORIAN),
      Date.new(1500, 1, 1, Date::JULIAN),
      DateTime.new(2026, 12, 23, 10, 11, Rational(1234, 100), Rational(2, 24)),
      DateTime.new(2026, 12, 23, 10, 11, Rational(1, 3), Rational(-5, 24)),
      DateTime.now,
    ].each do |date|
      loaded = roundtrip(date)
      assert_equal date, loaded
      assert_instance_of date.class, loaded
      assert_equal date.start, loaded.start
      assert_equal date.marshal_dump, loaded.marshal_dump
    end
    assert_predicate roundtrip(Date.today, freeze: true), :frozen?
  end

  def test_rational
    skip_on_truffleruby
    [1r, Rational(-1, 3), Rational(2**70, 3), Rational(1, 2**70), Rational(0)].each do |rational|
      assert_equal rational, roundtrip(rational)
    end
  end

  def test_regexp
    skip_on_truffleruby
    [/fo+o/imx, /fée/, /a/u, /\xff/n, Regexp.new("bar"), Regexp.new("(?<name>x)")].each do |regexp|
      loaded = roundtrip(regexp)
      assert_equal regexp, loaded
      assert_equal regexp.encoding, loaded.encoding
      assert_equal regexp.options, loaded.options
      assert_equal regexp.fixed_encoding?, loaded.fixed_encoding?
    end
    euc = Regexp.new("壁".encode(Encoding::EUC_JP))
    assert_equal euc, roundtrip(euc)
    assert_equal Encoding::EUC_JP, roundtrip(euc).encoding
  end

  def test_unsupported
    [Object.new, Class.new(String).new("a"), Class.new(Hash).new, 1i, Struct.new(:a).new(1)].each do |obj|
      assert_raises(Bootsnap::Serializer::UnsupportedType) { Bootsnap::Serializer.dump([obj]) }
    end
  end

  def test_max_depth
    nest = ->(levels, leaf) { (levels - 1).times.inject(leaf) { |obj, _| [obj] } }

    assert_equal nest.call(128, []), roundtrip(nest.call(128, []))
    assert_raises(Bootsnap::Serializer::UnsupportedType) { Bootsnap::Serializer.dump(nest.call(129, [])) }

    deep_hash = 127.times.inject({}) { |obj, i| Array.new(64) { |j| ["k#{j}", j] }.to_h.merge("next#{i}" => obj) }
    assert_equal deep_hash, roundtrip(deep_hash)

    assert_equal nest.call(128, []), Bootsnap::Serializer.load("#{"\x91" * 127}\x90".b, 0, false, false)
    assert_raises(Bootsnap::Serializer::MalformedError) do
      Bootsnap::Serializer.load("#{"\x91" * 128}\x90".b, 0, false, false)
    end
  end

  def test_malformed
    data = Bootsnap::Serializer.dump({"a" => [1, 2, "foo"], b: Time.now})
    (0...data.bytesize).each do |len|
      assert_raises(Bootsnap::Serializer::MalformedError) do
        Bootsnap::Serializer.load(data.byteslice(0, len), 0, false, false)
      end
    end
    assert_raises(Bootsnap::Serializer::MalformedError) do
      Bootsnap::Serializer.load("#{data}\x00", 0, false, false)
    end
    assert_raises(Bootsnap::Serializer::MalformedError) do
      Bootsnap::Serializer.load("\xdd\xff\xff\xff\xff".b, 0, false, false)
    end
  end

  def test_dump_appends_to_buffer
    buffer = +"\x01".b
    Bootsnap::Serializer.dump([1], buffer)
    assert_equal [1], Bootsnap::Serializer.load(buffer, 1, false, false)
  end
end
