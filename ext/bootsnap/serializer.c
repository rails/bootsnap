/*
 * A minimal MessagePack-compatible codec for bootsnap's own caches.
 *
 * Core types use the standard MessagePack wire format, with str for UTF-8 strings
 * and bin for BINARY ones. Ruby specific types are encoded as ext types:
 *
 *   0x00 Symbol    raw UTF-8 bytes (US-ASCII or UTF-8 symbols)
 *   0x01 Date      ext32, nested Date#marshal_dump state [nth, jd, df, sf, of, sg]
 *   0x02 Regexp    ext32, nested [source, options]
 *   0x03 DateTime  ext32, same as Date
 *   0x04 Integer   sign byte + little endian magnitude (only beyond 64 bits)
 *   0x05 Time      ext32, nested [sec, nsec, zone] (zone: nil local, true UTC, Integer fixed offset)
 *   0x06 String    encoding index byte + raw bytes (any other encoding)
 *   0x07 Symbol    encoding index byte + raw bytes (any other encoding)
 *   0x08 Rational  ext32, nested [numerator, denominator]
 *
 * Encoding indexes are only stable for a given Ruby build, which is fine as the
 * Ruby version is part of every cache key.
 */

#include "ruby.h"
#include "ruby/encoding.h"
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <limits.h>

/* rb_len_t was introduced in Ruby 4.1. */
#ifndef HAVE_TYPE_RB_LEN_T
typedef long rb_len_t;
#define NUM2LEN NUM2LONG
#endif

#define BS_MAX_DEPTH 128

enum bs_ext_type {
  EXT_SYMBOL = 0x00,
  EXT_DATE = 0x01,
  EXT_REGEXP = 0x02,
  EXT_DATETIME = 0x03,
  EXT_BIGINT = 0x04,
  EXT_TIME = 0x05,
  EXT_ENCODED_STRING = 0x06,
  EXT_ENCODED_SYMBOL = 0x07,
  EXT_RATIONAL = 0x08,
};

/* https://github.com/msgpack/msgpack/blob/master/spec.md#formats */
enum msgpack_marker {
  MSGPACK_POSITIVE_FIXINT_MAX = 0x7f,
  MSGPACK_FIXMAP = 0x80,
  MSGPACK_FIXARRAY = 0x90,
  MSGPACK_FIXSTR = 0xa0,
  MSGPACK_NIL = 0xc0,
  MSGPACK_FALSE = 0xc2,
  MSGPACK_TRUE = 0xc3,
  MSGPACK_BIN8 = 0xc4,
  MSGPACK_BIN16 = 0xc5,
  MSGPACK_BIN32 = 0xc6,
  MSGPACK_EXT8 = 0xc7,
  MSGPACK_EXT16 = 0xc8,
  MSGPACK_EXT32 = 0xc9,
  MSGPACK_FLOAT32 = 0xca,
  MSGPACK_FLOAT64 = 0xcb,
  MSGPACK_UINT8 = 0xcc,
  MSGPACK_UINT16 = 0xcd,
  MSGPACK_UINT32 = 0xce,
  MSGPACK_UINT64 = 0xcf,
  MSGPACK_INT8 = 0xd0,
  MSGPACK_INT16 = 0xd1,
  MSGPACK_INT32 = 0xd2,
  MSGPACK_INT64 = 0xd3,
  MSGPACK_FIXEXT1 = 0xd4,
  MSGPACK_FIXEXT2 = 0xd5,
  MSGPACK_FIXEXT4 = 0xd6,
  MSGPACK_FIXEXT8 = 0xd7,
  MSGPACK_FIXEXT16 = 0xd8,
  MSGPACK_STR8 = 0xd9,
  MSGPACK_STR16 = 0xda,
  MSGPACK_STR32 = 0xdb,
  MSGPACK_ARRAY16 = 0xdc,
  MSGPACK_ARRAY32 = 0xdd,
  MSGPACK_MAP16 = 0xde,
  MSGPACK_MAP32 = 0xdf,
  MSGPACK_NEGATIVE_FIXINT = 0xe0,
};

enum msgpack_limits {
  MSGPACK_FIXSTR_TYPE_MASK = 0xe0,
  MSGPACK_FIXSTR_LEN_MASK = 0x1f,
  MSGPACK_FIXSTR_MAX_LEN = 31,
  MSGPACK_FIXCOLLECTION_TYPE_MASK = 0xf0,
  MSGPACK_FIXCOLLECTION_LEN_MASK = 0x0f,
  MSGPACK_FIXCOLLECTION_MAX_LEN = 15,
  MSGPACK_NEGATIVE_FIXINT_MIN = -32,
};

/* Arguments to packer_write_header for formats without a fix or 8 bit length variant. */
#define NO_MARKER 0

static VALUE rb_eUnsupportedType, rb_eMalformedError;
static VALUE cDate = Qundef, cDateTime = Qundef;
#define DATE_STATE_SIZE 6

static ID id_marshal_dump, id_marshal_load, id_utc_p, id_zone;
static int utf8_index, binary_index, usascii_index;

static void
bs_load_date_classes(bool require)
{
  if (cDate != Qundef) return;
  if (!rb_const_defined(rb_cObject, rb_intern("DateTime"))) {
    if (!require) return;
    rb_require("date");
  }
  cDate = rb_const_get(rb_cObject, rb_intern("Date"));
  cDateTime = rb_const_get(rb_cObject, rb_intern("DateTime"));
}

/* Packing */

typedef struct {
  VALUE str;
  char *ptr;
  size_t len;
  size_t capa;
  int depth;
} bs_packer_t;

static inline void
packer_ensure(bs_packer_t *pk, size_t n)
{
  if (RB_LIKELY(n <= pk->capa - pk->len)) return;
  rb_str_set_len(pk->str, pk->len);
  rb_str_modify_expand(pk->str, n < pk->capa ? pk->capa : n);
  pk->ptr = RSTRING_PTR(pk->str);
  pk->capa = rb_str_capacity(pk->str);
}

static inline void
packer_write_byte(bs_packer_t *pk, uint8_t b)
{
  packer_ensure(pk, 1);
  pk->ptr[pk->len++] = (char)b;
}

static inline void
packer_write_be(bs_packer_t *pk, uint64_t v, int bytes)
{
  packer_ensure(pk, bytes);
  for (int i = bytes - 1; i >= 0; i--) {
    pk->ptr[pk->len++] = (char)(v >> (i * 8));
  }
}

static inline void
packer_write_bytes(bs_packer_t *pk, const char *bytes, size_t len)
{
  packer_ensure(pk, len);
  memcpy(pk->ptr + pk->len, bytes, len);
  pk->len += len;
}

static void
packer_write_uint(bs_packer_t *pk, uint64_t v)
{
  if (v <= MSGPACK_POSITIVE_FIXINT_MAX) {
    packer_write_byte(pk, (uint8_t)v);
  } else if (v <= UINT8_MAX) {
    packer_write_byte(pk, MSGPACK_UINT8);
    packer_write_be(pk, v, 1);
  } else if (v <= UINT16_MAX) {
    packer_write_byte(pk, MSGPACK_UINT16);
    packer_write_be(pk, v, 2);
  } else if (v <= UINT32_MAX) {
    packer_write_byte(pk, MSGPACK_UINT32);
    packer_write_be(pk, v, 4);
  } else {
    packer_write_byte(pk, MSGPACK_UINT64);
    packer_write_be(pk, v, 8);
  }
}

static void
packer_write_int(bs_packer_t *pk, int64_t v)
{
  if (v >= 0) {
    packer_write_uint(pk, (uint64_t)v);
  } else if (v >= MSGPACK_NEGATIVE_FIXINT_MIN) {
    packer_write_byte(pk, (uint8_t)v);
  } else if (v >= INT8_MIN) {
    packer_write_byte(pk, MSGPACK_INT8);
    packer_write_be(pk, (uint64_t)v, 1);
  } else if (v >= INT16_MIN) {
    packer_write_byte(pk, MSGPACK_INT16);
    packer_write_be(pk, (uint64_t)v, 2);
  } else if (v >= INT32_MIN) {
    packer_write_byte(pk, MSGPACK_INT32);
    packer_write_be(pk, (uint64_t)v, 4);
  } else {
    packer_write_byte(pk, MSGPACK_INT64);
    packer_write_be(pk, (uint64_t)v, 8);
  }
}

static void
packer_write_header(bs_packer_t *pk, size_t len, uint8_t fix, size_t fix_max, uint8_t b8, uint8_t b16, uint8_t b32)
{
  if (fix && len <= fix_max) {
    packer_write_byte(pk, fix | (uint8_t)len);
  } else if (b8 && len <= UINT8_MAX) {
    packer_write_byte(pk, b8);
    packer_write_be(pk, (uint64_t)len, 1);
  } else if (len <= UINT16_MAX) {
    packer_write_byte(pk, b16);
    packer_write_be(pk, (uint64_t)len, 2);
  } else if (len <= UINT32_MAX) {
    packer_write_byte(pk, b32);
    packer_write_be(pk, (uint64_t)len, 4);
  } else {
    rb_raise(rb_eUnsupportedType, "object too large");
  }
}

static void
packer_write_ext_header(bs_packer_t *pk, enum bs_ext_type type, size_t len)
{
  switch (len) {
    case 1: packer_write_byte(pk, MSGPACK_FIXEXT1); break;
    case 2: packer_write_byte(pk, MSGPACK_FIXEXT2); break;
    case 4: packer_write_byte(pk, MSGPACK_FIXEXT4); break;
    case 8: packer_write_byte(pk, MSGPACK_FIXEXT8); break;
    case 16: packer_write_byte(pk, MSGPACK_FIXEXT16); break;
    default:
      packer_write_header(pk, len, NO_MARKER, 0, MSGPACK_EXT8, MSGPACK_EXT16, MSGPACK_EXT32);
      break;
  }
  packer_write_byte(pk, (uint8_t)type);
}

/* Nested ext payloads are always written as ext32 so the length can be patched afterward. */
static size_t
packer_begin_nested_ext(bs_packer_t *pk, enum bs_ext_type type)
{
  packer_write_byte(pk, MSGPACK_EXT32);
  size_t len_offset = pk->len;
  packer_write_be(pk, 0, 4);
  packer_write_byte(pk, (uint8_t)type);
  return len_offset;
}

static void
packer_end_nested_ext(bs_packer_t *pk, size_t len_offset)
{
  size_t payload_len = pk->len - len_offset - 5;
  for (int i = 0; i < 4; i++) {
    pk->ptr[len_offset + i] = (char)(payload_len >> ((3 - i) * 8));
  }
}

static inline int
bs_enc_index(VALUE str)
{
  int index = ENCODING_GET_INLINED(str);
  return index == ENCODING_INLINE_MAX ? rb_enc_get_index(str) : index;
}

static void packer_write_value(bs_packer_t *pk, VALUE obj);

static void
packer_write_encoded(bs_packer_t *pk, enum bs_ext_type type, VALUE str, int index)
{
  if (index > UINT8_MAX) {
    rb_raise(rb_eUnsupportedType, "unsupported encoding: %s", rb_enc_name(rb_enc_from_index(index)));
  }
  packer_write_ext_header(pk, type, RSTRING_LEN(str) + 1);
  packer_write_byte(pk, (uint8_t)index);
  packer_write_bytes(pk, RSTRING_PTR(str), RSTRING_LEN(str));
}

static void
packer_write_string(bs_packer_t *pk, VALUE str)
{
  int index = bs_enc_index(str);
  if (index == utf8_index) {
    packer_write_header(pk, RSTRING_LEN(str), MSGPACK_FIXSTR, MSGPACK_FIXSTR_MAX_LEN, MSGPACK_STR8, MSGPACK_STR16, MSGPACK_STR32);
  } else if (index == binary_index) {
    packer_write_header(pk, RSTRING_LEN(str), NO_MARKER, 0, MSGPACK_BIN8, MSGPACK_BIN16, MSGPACK_BIN32);
  } else {
    packer_write_encoded(pk, EXT_ENCODED_STRING, str, index);
    return;
  }
  packer_write_bytes(pk, RSTRING_PTR(str), RSTRING_LEN(str));
}

static void
packer_write_symbol(bs_packer_t *pk, VALUE sym)
{
  VALUE str = rb_sym2str(sym);
  int index = bs_enc_index(str);
  /* Ruby gives every ASCII-only symbol the US-ASCII encoding, so UTF-8 bytes restore both. */
  if (index == utf8_index || index == usascii_index) {
    packer_write_ext_header(pk, EXT_SYMBOL, RSTRING_LEN(str));
    packer_write_bytes(pk, RSTRING_PTR(str), RSTRING_LEN(str));
  } else {
    packer_write_encoded(pk, EXT_ENCODED_SYMBOL, str, index);
  }
}

static void
packer_write_bignum(bs_packer_t *pk, VALUE num)
{
  uint64_t u64;
  int sign = rb_integer_pack(num, &u64, 1, sizeof(u64), 0, INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_NATIVE_BYTE_ORDER);
  if (sign == 1) {
    packer_write_uint(pk, u64);
    return;
  }
  if (sign == -1 && u64 <= ((uint64_t)INT64_MAX) + 1) {
    packer_write_int(pk, (int64_t)(0 - u64));
    return;
  }

  size_t size = rb_absint_size(num, NULL);
  packer_write_ext_header(pk, EXT_BIGINT, size + 1);
  packer_write_byte(pk, sign < 0 ? 1 : 0);
  packer_ensure(pk, size);
  rb_integer_pack(num, pk->ptr + pk->len, size, 1, 0, INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_LITTLE_ENDIAN);
  pk->len += size;
}

static int
packer_write_hash_pair(VALUE key, VALUE value, VALUE arg)
{
  bs_packer_t *pk = (bs_packer_t *)arg;
  packer_write_value(pk, key);
  packer_write_value(pk, value);
  return ST_CONTINUE;
}

static void
packer_write_time(bs_packer_t *pk, VALUE time)
{
  struct timespec ts = rb_time_timespec(time);
  size_t len_offset = packer_begin_nested_ext(pk, EXT_TIME);
  packer_write_int(pk, ts.tv_sec);
  packer_write_int(pk, ts.tv_nsec);
  if (RTEST(rb_funcall(time, id_utc_p, 0))) {
    packer_write_byte(pk, MSGPACK_TRUE);
  } else if (NIL_P(rb_funcall(time, id_zone, 0))) {
    packer_write_value(pk, rb_time_utc_offset(time));
  } else {
    packer_write_byte(pk, MSGPACK_NIL);
  }
  packer_end_nested_ext(pk, len_offset);
}

static void
packer_write_rational(bs_packer_t *pk, VALUE rational)
{
  size_t len_offset = packer_begin_nested_ext(pk, EXT_RATIONAL);
  packer_write_value(pk, rb_rational_num(rational));
  packer_write_value(pk, rb_rational_den(rational));
  packer_end_nested_ext(pk, len_offset);
}

/* The date gem has no C API, but its marshal state is exact, calendar reform included. */
static void
packer_write_date(bs_packer_t *pk, VALUE date, enum bs_ext_type type)
{
  VALUE state = rb_funcall(date, id_marshal_dump, 0);
  if (!RB_TYPE_P(state, T_ARRAY) || RARRAY_LEN(state) != DATE_STATE_SIZE) {
    rb_raise(rb_eUnsupportedType, "unexpected Date#marshal_dump format");
  }

  size_t len_offset = packer_begin_nested_ext(pk, type);
  for (int i = 0; i < DATE_STATE_SIZE; i++) {
    packer_write_value(pk, RARRAY_AREF(state, i));
  }
  packer_end_nested_ext(pk, len_offset);
  RB_GC_GUARD(state);
}

static void
packer_write_value(bs_packer_t *pk, VALUE obj)
{
  switch (rb_type(obj)) {
    case T_NIL:
      packer_write_byte(pk, MSGPACK_NIL);
      return;
    case T_FALSE:
      packer_write_byte(pk, MSGPACK_FALSE);
      return;
    case T_TRUE:
      packer_write_byte(pk, MSGPACK_TRUE);
      return;
    case T_FIXNUM:
      packer_write_int(pk, FIX2LONG(obj));
      return;
    case T_BIGNUM:
      packer_write_bignum(pk, obj);
      return;
    case T_FLOAT: {
      union { double d; uint64_t u; } cast = { .d = RFLOAT_VALUE(obj) };
      packer_write_byte(pk, MSGPACK_FLOAT64);
      packer_write_be(pk, cast.u, 8);
      return;
    }
    case T_SYMBOL:
      packer_write_symbol(pk, obj);
      return;
    case T_RATIONAL:
      packer_write_rational(pk, obj);
      return;
    default:
      break;
  }

  VALUE klass = rb_obj_class(obj);

  if (++pk->depth > BS_MAX_DEPTH) {
    rb_raise(rb_eUnsupportedType, "nesting too deep");
  }

  if (klass == rb_cString) {
    packer_write_string(pk, obj);
  } else if (klass == rb_cArray) {
    rb_len_t len = RARRAY_LEN(obj);
    packer_write_header(pk, len, MSGPACK_FIXARRAY, MSGPACK_FIXCOLLECTION_MAX_LEN, NO_MARKER, MSGPACK_ARRAY16, MSGPACK_ARRAY32);
    for (rb_len_t i = 0; i < len; i++) {
      packer_write_value(pk, RARRAY_AREF(obj, i));
    }
  } else if (klass == rb_cHash) {
    packer_write_header(pk, RHASH_SIZE(obj), MSGPACK_FIXMAP, MSGPACK_FIXCOLLECTION_MAX_LEN, NO_MARKER, MSGPACK_MAP16, MSGPACK_MAP32);
    rb_hash_foreach(obj, packer_write_hash_pair, (VALUE)pk);
  } else if (klass == rb_cTime) {
    packer_write_time(pk, obj);
  } else if (klass == rb_cRegexp) {
    size_t len_offset = packer_begin_nested_ext(pk, EXT_REGEXP);
    packer_write_string(pk, RREGEXP_SRC(obj));
    packer_write_int(pk, rb_reg_options(obj));
    packer_end_nested_ext(pk, len_offset);
  } else {
    bs_load_date_classes(false);
    if (cDate != Qundef && klass == cDateTime) {
      packer_write_date(pk, obj, EXT_DATETIME);
    } else if (cDate != Qundef && klass == cDate) {
      packer_write_date(pk, obj, EXT_DATE);
    } else {
      rb_raise(rb_eUnsupportedType, "can't serialize %"PRIsVALUE, klass);
    }
  }

  pk->depth--;
}

/*
 * Bootsnap::Serializer.dump(obj, buffer = nil) -> String
 *
 * Appends the serialized obj to buffer (or a new binary String) and returns it.
 */
static VALUE
bs_serializer_dump(int argc, VALUE *argv, VALUE self)
{
  VALUE obj, buffer;
  rb_scan_args(argc, argv, "11", &obj, &buffer);

  if (NIL_P(buffer)) {
    buffer = rb_str_buf_new(4096);
    rb_enc_associate_index(buffer, binary_index);
  } else {
    rb_str_modify(buffer);
  }

  bs_packer_t pk = {
    .str = buffer,
    .ptr = RSTRING_PTR(buffer),
    .len = RSTRING_LEN(buffer),
    .capa = rb_str_capacity(buffer),
    .depth = 0,
  };
  packer_write_value(&pk, obj);
  rb_str_set_len(buffer, pk.len);
  RB_GC_GUARD(buffer);
  return buffer;
}

/* Unpacking */

typedef struct {
  const char *ptr;
  const char *end;
  int depth;
  bool freeze;
  bool symbolize_keys;
} bs_unpacker_t;

NORETURN(static void unpacker_malformed(void));

static void
unpacker_malformed(void)
{
  rb_raise(rb_eMalformedError, "malformed or truncated data");
}

static inline void
unpacker_need(bs_unpacker_t *uk, size_t n)
{
  if (RB_UNLIKELY((size_t)(uk->end - uk->ptr) < n)) unpacker_malformed();
}

static inline uint64_t
unpacker_read_be(bs_unpacker_t *uk, int bytes)
{
  unpacker_need(uk, bytes);
  uint64_t v = 0;
  for (int i = 0; i < bytes; i++) {
    v = (v << 8) | (uint8_t)uk->ptr[i];
  }
  uk->ptr += bytes;
  return v;
}

static inline VALUE
bs_build_string(const char *ptr, size_t len, int enc_index, bool frozen)
{
#ifdef HAVE_RB_ENC_INTERNED_STR
  if (frozen) {
    return rb_enc_interned_str(ptr, len, rb_enc_from_index(enc_index));
  }
#endif
  VALUE str = rb_enc_str_new(ptr, len, rb_enc_from_index(enc_index));
  if (frozen) {
    str = rb_str_freeze(str);
  }
  return str;
}

static VALUE unpacker_read_value(bs_unpacker_t *uk);

static VALUE
unpacker_read_string(bs_unpacker_t *uk, size_t len, int enc_index, bool frozen)
{
  unpacker_need(uk, len);
  VALUE str = bs_build_string(uk->ptr, len, enc_index, frozen);
  uk->ptr += len;
  return str;
}

static VALUE
unpacker_read_array(bs_unpacker_t *uk, size_t len)
{
  /* Each element is at least one byte, so this bounds the allocation on corrupt input. */
  unpacker_need(uk, len);
  VALUE ary = rb_ary_new_capa(len);
  for (size_t i = 0; i < len; i++) {
    rb_ary_push(ary, unpacker_read_value(uk));
  }
  if (uk->freeze) rb_obj_freeze(ary);
  return ary;
}

static VALUE
unpacker_read_hash_key(bs_unpacker_t *uk)
{
  uint8_t b = (uint8_t)*uk->ptr;
  size_t key_len;
  switch (b) {
    case MSGPACK_STR8: uk->ptr++; key_len = unpacker_read_be(uk, 1); break;
    case MSGPACK_STR16: uk->ptr++; key_len = unpacker_read_be(uk, 2); break;
    case MSGPACK_STR32: uk->ptr++; key_len = unpacker_read_be(uk, 4); break;
    default:
      if ((b & MSGPACK_FIXSTR_TYPE_MASK) != MSGPACK_FIXSTR) return unpacker_read_value(uk);
      uk->ptr++;
      key_len = b & MSGPACK_FIXSTR_LEN_MASK;
      break;
  }

  /* String keys get frozen by the Hash anyway, so intern them right away. */
  VALUE key = unpacker_read_string(uk, key_len, utf8_index, true);
  return uk->symbolize_keys ? rb_str_intern(key) : key;
}

static VALUE
unpacker_read_hash(bs_unpacker_t *uk, size_t len)
{
  unpacker_need(uk, len * 2);
#ifdef HAVE_RB_HASH_NEW_CAPA
  VALUE hash = rb_hash_new_capa(len);
#else
  VALUE hash = rb_hash_new();
#endif

#ifdef HAVE_RB_HASH_BULK_INSERT
  if (len) {
    size_t count = len * 2;
    VALUE buffer;
    VALUE *pairs = ALLOCV_N(VALUE, buffer, count);
    for (size_t i = 0; i < count; i += 2) {
      pairs[i] = unpacker_read_hash_key(uk);
      pairs[i + 1] = unpacker_read_value(uk);
    }
    rb_hash_bulk_insert(count, pairs, hash);
    ALLOCV_END(buffer);
  }
#else
  for (size_t i = 0; i < len; i++) {
    VALUE key = unpacker_read_hash_key(uk);
    rb_hash_aset(hash, key, unpacker_read_value(uk));
  }
#endif

  if (uk->freeze) rb_obj_freeze(hash);
  return hash;
}

static int64_t
unpacker_read_int64(bs_unpacker_t *uk)
{
  VALUE v = unpacker_read_value(uk);
  if (!FIXNUM_P(v) && !RB_TYPE_P(v, T_BIGNUM)) unpacker_malformed();
  return NUM2LL(v);
}

static VALUE
unpacker_read_ext(bs_unpacker_t *uk, size_t len)
{
  unpacker_need(uk, len + 1);
  int8_t type = (int8_t)*uk->ptr++;
  const char *payload = uk->ptr;
  const char *payload_end = uk->ptr + len;
  VALUE result;

  switch (type) {
    case EXT_SYMBOL:
      result = rb_str_intern(bs_build_string(payload, len, utf8_index, true));
      uk->ptr = payload_end;
      return result;
    case EXT_ENCODED_STRING:
    case EXT_ENCODED_SYMBOL: {
      if (len < 1) unpacker_malformed();
      int index = (uint8_t)payload[0];
      if (!rb_enc_from_index(index)) unpacker_malformed();
      bool frozen = type == EXT_ENCODED_SYMBOL || uk->freeze;
      result = bs_build_string(payload + 1, len - 1, index, frozen);
      if (type == EXT_ENCODED_SYMBOL) result = rb_str_intern(result);
      uk->ptr = payload_end;
      return result;
    }
    case EXT_BIGINT:
      if (len < 2) unpacker_malformed();
      result = rb_integer_unpack(payload + 1, len - 1, 1, 0,
        INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_LITTLE_ENDIAN | (payload[0] ? INTEGER_PACK_NEGATIVE : 0));
      uk->ptr = payload_end;
      return result;
    case EXT_REGEXP: {
      VALUE source = unpacker_read_value(uk);
      VALUE options = unpacker_read_value(uk);
      if (!RB_TYPE_P(source, T_STRING) || !FIXNUM_P(options)) unpacker_malformed();
      result = rb_reg_new_str(source, FIX2INT(options));
      break;
    }
    case EXT_TIME: {
      struct timespec ts;
      ts.tv_sec = unpacker_read_int64(uk);
      ts.tv_nsec = unpacker_read_int64(uk);
      VALUE zone = unpacker_read_value(uk);
      int offset;
      if (NIL_P(zone)) {
        offset = INT_MAX;
      } else if (zone == Qtrue) {
        offset = INT_MAX - 1;
      } else if (FIXNUM_P(zone)) {
        offset = NUM2INT(zone);
      } else {
        unpacker_malformed();
      }
      result = rb_time_timespec_new(&ts, offset);
      break;
    }
    case EXT_DATE:
    case EXT_DATETIME: {
      bs_load_date_classes(true);
      VALUE state[DATE_STATE_SIZE];
      for (int i = 0; i < DATE_STATE_SIZE; i++) state[i] = unpacker_read_value(uk);
      result = rb_obj_alloc(type == EXT_DATE ? cDate : cDateTime);
      rb_funcall(result, id_marshal_load, 1, rb_ary_new_from_values(DATE_STATE_SIZE, state));
      break;
    }
    case EXT_RATIONAL: {
      VALUE num = unpacker_read_value(uk);
      VALUE den = unpacker_read_value(uk);
      bool positive_den = FIXNUM_P(den) ? FIX2LONG(den) > 0 : RB_TYPE_P(den, T_BIGNUM) && RBIGNUM_SIGN(den);
      if (!RB_INTEGER_TYPE_P(num) || !positive_den) unpacker_malformed();
      result = rb_rational_raw(num, den);
      break;
    }
    default:
      rb_raise(rb_eMalformedError, "unknown ext type: %d", type);
  }

  if (uk->ptr != payload_end) unpacker_malformed();
  if (uk->freeze) rb_obj_freeze(result);
  return result;
}

static VALUE
unpacker_read_value(bs_unpacker_t *uk)
{
  unpacker_need(uk, 1);
  uint8_t b = (uint8_t)*uk->ptr++;

  if (b <= MSGPACK_POSITIVE_FIXINT_MAX) return INT2FIX(b);
  if (b >= MSGPACK_NEGATIVE_FIXINT) return INT2FIX((int8_t)b);

  if (++uk->depth > BS_MAX_DEPTH) unpacker_malformed();
  VALUE result;

  if ((b & MSGPACK_FIXSTR_TYPE_MASK) == MSGPACK_FIXSTR) {
    result = unpacker_read_string(uk, b & MSGPACK_FIXSTR_LEN_MASK, utf8_index, uk->freeze);
  } else if ((b & MSGPACK_FIXCOLLECTION_TYPE_MASK) == MSGPACK_FIXARRAY) {
    result = unpacker_read_array(uk, b & MSGPACK_FIXCOLLECTION_LEN_MASK);
  } else if ((b & MSGPACK_FIXCOLLECTION_TYPE_MASK) == MSGPACK_FIXMAP) {
    result = unpacker_read_hash(uk, b & MSGPACK_FIXCOLLECTION_LEN_MASK);
  } else {
    switch (b) {
      case MSGPACK_NIL: result = Qnil; break;
      case MSGPACK_FALSE: result = Qfalse; break;
      case MSGPACK_TRUE: result = Qtrue; break;
      case MSGPACK_BIN8: result = unpacker_read_string(uk, unpacker_read_be(uk, 1), binary_index, uk->freeze); break;
      case MSGPACK_BIN16: result = unpacker_read_string(uk, unpacker_read_be(uk, 2), binary_index, uk->freeze); break;
      case MSGPACK_BIN32: result = unpacker_read_string(uk, unpacker_read_be(uk, 4), binary_index, uk->freeze); break;
      case MSGPACK_EXT8: result = unpacker_read_ext(uk, unpacker_read_be(uk, 1)); break;
      case MSGPACK_EXT16: result = unpacker_read_ext(uk, unpacker_read_be(uk, 2)); break;
      case MSGPACK_EXT32: result = unpacker_read_ext(uk, unpacker_read_be(uk, 4)); break;
      case MSGPACK_FLOAT32: {
        union { uint32_t u; float f; } cast = { .u = (uint32_t)unpacker_read_be(uk, 4) };
        result = DBL2NUM((double)cast.f);
        break;
      }
      case MSGPACK_FLOAT64: {
        union { uint64_t u; double d; } cast = { .u = unpacker_read_be(uk, 8) };
        result = DBL2NUM(cast.d);
        break;
      }
      case MSGPACK_UINT8: result = INT2FIX(unpacker_read_be(uk, 1)); break;
      case MSGPACK_UINT16: result = INT2FIX(unpacker_read_be(uk, 2)); break;
      case MSGPACK_UINT32: result = ULL2NUM(unpacker_read_be(uk, 4)); break;
      case MSGPACK_UINT64: result = ULL2NUM(unpacker_read_be(uk, 8)); break;
      case MSGPACK_INT8: result = INT2FIX((int8_t)unpacker_read_be(uk, 1)); break;
      case MSGPACK_INT16: result = INT2FIX((int16_t)unpacker_read_be(uk, 2)); break;
      case MSGPACK_INT32: result = LL2NUM((int32_t)unpacker_read_be(uk, 4)); break;
      case MSGPACK_INT64: result = LL2NUM((int64_t)unpacker_read_be(uk, 8)); break;
      case MSGPACK_FIXEXT1: result = unpacker_read_ext(uk, 1); break;
      case MSGPACK_FIXEXT2: result = unpacker_read_ext(uk, 2); break;
      case MSGPACK_FIXEXT4: result = unpacker_read_ext(uk, 4); break;
      case MSGPACK_FIXEXT8: result = unpacker_read_ext(uk, 8); break;
      case MSGPACK_FIXEXT16: result = unpacker_read_ext(uk, 16); break;
      case MSGPACK_STR8: result = unpacker_read_string(uk, unpacker_read_be(uk, 1), utf8_index, uk->freeze); break;
      case MSGPACK_STR16: result = unpacker_read_string(uk, unpacker_read_be(uk, 2), utf8_index, uk->freeze); break;
      case MSGPACK_STR32: result = unpacker_read_string(uk, unpacker_read_be(uk, 4), utf8_index, uk->freeze); break;
      case MSGPACK_ARRAY16: result = unpacker_read_array(uk, unpacker_read_be(uk, 2)); break;
      case MSGPACK_ARRAY32: result = unpacker_read_array(uk, unpacker_read_be(uk, 4)); break;
      case MSGPACK_MAP16: result = unpacker_read_hash(uk, unpacker_read_be(uk, 2)); break;
      case MSGPACK_MAP32: result = unpacker_read_hash(uk, unpacker_read_be(uk, 4)); break;
      default:
        unpacker_malformed();
    }
  }

  uk->depth--;
  return result;
}

/*
 * Bootsnap::Serializer.load(data, offset, freeze, symbolize_keys) -> Object
 *
 * Decodes a single value starting at byte offset; the rest of data must be consumed.
 */
static VALUE
bs_serializer_load(VALUE self, VALUE data, VALUE offset, VALUE freeze, VALUE symbolize_keys)
{
  StringValue(data);
  rb_len_t off = NUM2LEN(offset);
  if (off < 0 || off > RSTRING_LEN(data)) {
    rb_raise(rb_eArgError, "offset out of range");
  }

  bs_unpacker_t uk = {
    .ptr = RSTRING_PTR(data) + off,
    .end = RSTRING_END(data),
    .depth = 0,
    .freeze = RTEST(freeze),
    .symbolize_keys = RTEST(symbolize_keys),
  };
  VALUE result = unpacker_read_value(&uk);
  if (uk.ptr != uk.end) {
    rb_raise(rb_eMalformedError, "extra bytes after the end of the data");
  }
  RB_GC_GUARD(data);
  return result;
}

void
Init_bootsnap_serializer(VALUE rb_mBootsnap)
{
  VALUE rb_mSerializer = rb_define_module_under(rb_mBootsnap, "Serializer");
  VALUE rb_eError = rb_define_class_under(rb_mSerializer, "Error", rb_eStandardError);
  rb_eUnsupportedType = rb_define_class_under(rb_mSerializer, "UnsupportedType", rb_eError);
  rb_eMalformedError = rb_define_class_under(rb_mSerializer, "MalformedError", rb_eError);

  rb_global_variable(&cDate);
  rb_global_variable(&cDateTime);

  utf8_index = rb_utf8_encindex();
  binary_index = rb_ascii8bit_encindex();
  usascii_index = rb_usascii_encindex();

  id_marshal_dump = rb_intern("marshal_dump");
  id_marshal_load = rb_intern("marshal_load");
  id_utc_p = rb_intern("utc?");
  id_zone = rb_intern("zone");

  rb_define_module_function(rb_mSerializer, "dump", bs_serializer_dump, -1);
  rb_define_module_function(rb_mSerializer, "load", bs_serializer_load, 4);
}
