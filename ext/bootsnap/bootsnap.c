/*
 * Suggested reading order:
 * 1. Skim Init_bootsnap
 * 2. Skim bs_fetch
 * 3. The rest of everything
 *
 * Init_bootsnap sets up the ruby objects and binds bs_fetch to
 * Bootsnap::CompileCache::Native.fetch.
 *
 * bs_fetch is the ultimate caller for for just about every other function in
 * here.
 */

#include "ruby.h"
#include "ruby/encoding.h"
#include <stdint.h>
#include <stdbool.h>
#include <sys/types.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <dirent.h>
#include <limits.h>
#include <stdlib.h>

#ifdef __APPLE__
  // The symbol is present, however not in the headers
  // See: https://github.com/rails/bootsnap/issues/470
  extern int fdatasync(int);
#endif

#ifndef O_NOATIME
#define O_NOATIME 0
#endif
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif
#ifndef O_NONBLOCK
#define O_NONBLOCK 0
#endif

/* Opening a FIFO would block, and a symlink could point to any file owned by a
 * trusted user, so cache files are only read from regular files at their path. */
#ifdef _WIN32
#define BS_CACHE_OPEN_FLAGS 0
#else
#define BS_CACHE_OPEN_FLAGS (O_NONBLOCK | O_NOFOLLOW)
#endif

#ifdef _WIN32
/* Ruby only maps rename to rb_w32_urename for its own sources. Unlike the C runtime's
 * rename, it replaces an existing file. */
#define bs_rename(from, to) rb_w32_urename(from, to)
#else
#define bs_rename(from, to) rename(from, to)
#endif

/* rb_len_t was introduced in Ruby 4.1. */
#ifndef HAVE_TYPE_RB_LEN_T
typedef long rb_len_t;
#endif

#ifndef HAVE_RB_HASH_NEW_CAPA
#define rb_hash_new_capa(capa) rb_hash_new()
#endif

#ifndef HAVE_RUBY_XFREE_SIZED
#define ruby_xfree_sized(ptr, size) ruby_xfree(ptr)
#endif

/* 1000 is an arbitrary limit; FNV64 plus some slashes brings the cap down to
 * 981 for the cache dir */
#define MAX_CACHEPATH_SIZE 1000
#define MAX_CACHEDIR_SIZE  981

#define KEY_SIZE 32

#define MAX_CREATE_TEMPFILE_ATTEMPT 3

/*
 * An instance of this key is written as the first `KEY_SIZE` bytes of each cache file.
 * The mtime and size members track whether the file contents have changed, and
 * the ruby_version_digest (bootsnap_cache_version + RUBY_DESCRIPTION) and compile_option
 * members track changes to the environment that could invalidate compile results without
 * file contents having changed. The data_size member is not truly part of the
 * "key". Really, this could be called a "header" with the first six members
 * being an embedded "key" struct and an additional data_size member.
 *
 * The data_size indicates the remaining number of bytes in the cache file
 * after the header (the size of the cached artifact).
 */
struct bs_cache_key {
  uint64_t ruby_version_digest;
  uint64_t mtime;
  uint64_t digest;
  uint32_t size;
  uint32_t data_size;
} __attribute__((packed));

/*
 * If the struct padding isn't correct to pad the key to `KEY_SIZE` bytes, refuse to
 * compile.
 */
#define STATIC_ASSERT(X)            STATIC_ASSERT2(X,__LINE__)
#define STATIC_ASSERT2(X,L)         STATIC_ASSERT3(X,L)
#define STATIC_ASSERT3(X,L)         STATIC_ASSERT_MSG(X,at_line_##L)
#define STATIC_ASSERT_MSG(COND,MSG) typedef char static_assertion_##MSG[(!!(COND))*2-1]
STATIC_ASSERT(sizeof(struct bs_cache_key) == KEY_SIZE);

/* Effectively a schema version. Bumping invalidates all previous caches */
static const uint32_t bootsnap_cache_version = 10;

/* Invalidates cache when switching ruby version, platform or ABI */
static uint64_t base_ruby_version_digest = 0;

// `base_ruby_version_digest` combined with RubyVM::InstructionSequence.compile_option
// Invalidates cache when RubyVM::InstructionSequence.compile_option changes
static uint64_t current_ruby_version_digest = 0;

/* Current umask */
static mode_t current_umask;

#ifndef _WIN32
/* Cached to save a syscall per entry, it's refreshed before rejecting one. */
static uid_t current_euid;
#endif

/* Bootsnap::CompileCache::{Native, Uncompilable} */
static VALUE rb_mBootsnap;
static VALUE rb_mBootsnap_CompileCache_Native;
static VALUE rb_cBootsnap_CompileCache_UNCOMPILABLE;
static ID instrumentation_method;
static ID warn_untrusted_cache_method;
static VALUE sym_hit, sym_miss, sym_stale, sym_revalidated, sym_untrusted;
static bool instrumentation_enabled = false;
static bool readonly = false;
static bool revalidation = false;
static bool perm_issue = false;

static ID id_storage_to_output, id_input_to_output, id_input_to_storage;
#ifdef _WIN32
static ID id_realpath;
#endif

/* Functions exposed as module functions on Bootsnap::CompileCache::Native */
static VALUE bs_instrumentation_enabled_set(VALUE self, VALUE enabled);
static VALUE bs_readonly_set(VALUE self, VALUE enabled);
static VALUE bs_revalidation_set(VALUE self, VALUE enabled);
#ifndef _WIN32
static VALUE bs_test_euid_set(VALUE self, VALUE uid);
#endif
static VALUE bs_compile_option_set(VALUE self, VALUE compile_option_v);
static VALUE bs_rb_fetch(VALUE self, VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler, VALUE args);
static VALUE bs_rb_fetch_iseq(VALUE self, VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler, VALUE args);
static VALUE bs_release_iseq_buffer(VALUE self);
static VALUE bs_rb_precompile(VALUE self, VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler);
static void bs_archives_init(VALUE compile_cache, VALUE native);

/* Helpers */
enum cache_status {
  miss,
  hit,
  stale,
};
static void bs_cache_path(VALUE cachedir_v, VALUE namespace_v, VALUE key_v, char (* cache_path)[MAX_CACHEPATH_SIZE]);
static int bs_read_key(int fd, struct bs_cache_key *key);
static enum cache_status cache_key_equal_fast_path(struct bs_cache_key *k1, struct bs_cache_key *k2);
static int cache_key_equal_slow_path(struct bs_cache_key *current_key, struct bs_cache_key *cached_key, const VALUE input_data);
static int update_cache_key(struct bs_cache_key *current_key, struct bs_cache_key *old_key, int cache_fd, const char **errno_provenance);

static void bs_cache_key_digest(struct bs_cache_key *key, const VALUE input_data);
static VALUE bs_fetch(char *path, VALUE path_v, char *cache_path, VALUE handler, VALUE args, bool direct_iseq);
static VALUE bs_precompile(char *path, VALUE path_v, char *cache_path, VALUE handler);
static int stat_current_file(const char *path, struct bs_cache_key *key, struct stat *statbuf, const char **errno_provenance);
static int open_current_file(const char *path, struct bs_cache_key *key, struct stat *statbuf, const char **errno_provenance);
static int fetch_cached_data(int fd, ssize_t data_size, VALUE handler, VALUE args, VALUE *output_data, int *exception_tag, const char **errno_provenance, bool direct_iseq);
static uint64_t get_ruby_version_digest(void);

/*
 * Helper functions to call ruby methods on handler object without crashing on
 * exception.
 */
static int bs_storage_to_output(VALUE handler, VALUE args, VALUE storage_data, VALUE *output_data);
static VALUE prot_input_to_output(VALUE arg);
static void bs_input_to_output(VALUE handler, VALUE args, VALUE input_data, VALUE pathval, VALUE *output_data, int *exception_tag);
static int bs_input_to_storage(VALUE handler, VALUE args, VALUE input_data, VALUE pathval, VALUE *storage_data);
struct s2o_data;
struct i2o_data;
struct i2s_data;

static VALUE
bs_rb_get_path(VALUE self, VALUE fname)
{
    return rb_get_path(fname);
}

#if defined(HAVE_FSTATAT) && defined(HAVE_STRUCT_DIRENT_D_TYPE)

RBIMPL_ATTR_NORETURN()
static void
bs_syserr_fail_path(const char *func_name, int n, VALUE path)
{
    rb_syserr_fail_str(n, rb_sprintf("%s @ %s", func_name, RSTRING_PTR(path)));
}

RBIMPL_ATTR_NORETURN()
static void
bs_syserr_fail_dir_entry(const char *func_name, int n, VALUE dir, const char *d_name)
{
    rb_syserr_fail_str(n, rb_sprintf("%s @ %s/%s", func_name, RSTRING_PTR(dir), d_name));
}

static VALUE
bs_rb_scan_dir(VALUE self, VALUE abspath)
{
    Check_Type(abspath, T_STRING);

    VALUE dirs = rb_ary_new();
    VALUE requirables = rb_ary_new();
    VALUE result = rb_ary_new_from_args(2, requirables, dirs);

    DIR *dirp = opendir(RSTRING_PTR(abspath));
    if (dirp == NULL) {
        if (errno == ENOTDIR || errno == ENOENT) {
            return result;
        }

        bs_syserr_fail_path("opendir", errno, abspath);
        return Qundef;
    }

    struct dirent *entry;
    struct stat st;
    int dfd = -1;

    while (1) {
        errno = 0;

        entry = readdir(dirp);
        if (entry == NULL) break;

        if (entry->d_name[0] == '.') continue;

        if (RB_UNLIKELY(entry->d_type == DT_UNKNOWN || entry->d_type == DT_LNK)) {
            // Note: the original implementation of LoadPathCache did follow symlink.
            // So this is replicated here, but I'm not sure it's a good idea.
            if (dfd < 0) {
                dfd = dirfd(dirp);
                if (dfd < 0) {
                    int err = errno;
                    closedir(dirp);
                    bs_syserr_fail_path("dirfd", err, abspath);
                    return Qundef;
                }
            }

            if (fstatat(dfd, entry->d_name, &st, 0)) {
                if (errno == ENOENT) continue; // Broken symlink

                int err = errno;
                closedir(dirp);
                bs_syserr_fail_dir_entry("fstatat", err, abspath, entry->d_name);
                return Qundef;
            }

            if (S_ISREG(st.st_mode)) {
                entry->d_type = DT_REG;
            } else if (S_ISDIR(st.st_mode)) {
                entry->d_type = DT_DIR;
            }
        }

        if (entry->d_type == DT_DIR) {
            rb_ary_push(dirs, rb_utf8_str_new_cstr(entry->d_name));
            continue;
        } else if (entry->d_type == DT_REG) {
            size_t len = strlen(entry->d_name);
            bool is_requirable = (
                // Comparing 4B allows compiler to optimize this into a single 32b integer comparison.
                (len > 3 && memcmp(entry->d_name + (len - 3), ".rb", 4) == 0)
                || (len > DLEXT_MAXLEN && memcmp(entry->d_name + (len - DLEXT_MAXLEN), DLEXT, DLEXT_MAXLEN + 1) == 0)
#ifdef DLEXT2
                || (len > DLEXT2_MAXLEN && memcmp(entry->d_name + (len - DLEXT2_MAXLEN), DLEXT2, DLEXT2_MAXLEN + 1) == 0)
#endif
            );
            if (is_requirable) {
                rb_ary_push(requirables, rb_utf8_str_new(entry->d_name, len));
            }
        }
    }

    if (errno) {
      int err = errno;
      closedir(dirp);
      bs_syserr_fail_path("readdir", err, abspath);
    } else if (closedir(dirp)) {
        bs_syserr_fail_path("closedir", errno, abspath);
        return Qundef;
    }

    return result;
}
#endif

/*
 * Ruby C extensions are initialized by calling Init_<extname>.
 *
 * This sets up the module hierarchy and attaches functions as methods.
 *
 * We also populate some semi-static information about the current OS and so on.
 */
void Init_bootsnap_serializer(VALUE rb_mBootsnap);

void
Init_bootsnap(void)
{
  rb_mBootsnap = rb_define_module("Bootsnap");
  Init_bootsnap_serializer(rb_mBootsnap);

  id_storage_to_output = rb_intern("storage_to_output");
  id_input_to_output = rb_intern("input_to_output");
  id_input_to_storage = rb_intern("input_to_storage");
#ifdef _WIN32
  id_realpath = rb_intern("realpath");
#endif

  rb_define_singleton_method(rb_mBootsnap, "rb_get_path", bs_rb_get_path, 1);

#if defined(HAVE_FSTATAT) && defined(HAVE_STRUCT_DIRENT_D_TYPE)
  VALUE rb_mBootsnap_LoadPathCache = rb_define_module_under(rb_mBootsnap, "LoadPathCache");
  VALUE rb_mBootsnap_LoadPathCache_Native = rb_define_module_under(rb_mBootsnap_LoadPathCache, "Native");

  rb_define_singleton_method(rb_mBootsnap_LoadPathCache_Native, "scan_dir", bs_rb_scan_dir, 1);
#endif

  VALUE rb_mBootsnap_CompileCache = rb_define_module_under(rb_mBootsnap, "CompileCache");
  rb_mBootsnap_CompileCache_Native = rb_define_module_under(rb_mBootsnap_CompileCache, "Native");
  rb_cBootsnap_CompileCache_UNCOMPILABLE = rb_const_get(rb_mBootsnap_CompileCache, rb_intern("UNCOMPILABLE"));
  rb_global_variable(&rb_cBootsnap_CompileCache_UNCOMPILABLE);
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
  rb_define_const(rb_mBootsnap_CompileCache_Native, "DIRECT_ISEQ_LOAD", Qtrue);
#else
  rb_define_const(rb_mBootsnap_CompileCache_Native, "DIRECT_ISEQ_LOAD", Qfalse);
#endif

  base_ruby_version_digest = get_ruby_version_digest();

  instrumentation_method = rb_intern("_instrument");
  warn_untrusted_cache_method = rb_intern("_warn_untrusted_cache");

  sym_hit = ID2SYM(rb_intern("hit"));
  sym_miss = ID2SYM(rb_intern("miss"));
  sym_stale = ID2SYM(rb_intern("stale"));
  sym_revalidated = ID2SYM(rb_intern("revalidated"));
  sym_untrusted = ID2SYM(rb_intern("untrusted"));

  rb_define_module_function(rb_mBootsnap, "instrumentation_enabled=", bs_instrumentation_enabled_set, 1);
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "readonly=", bs_readonly_set, 1);
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "revalidation=", bs_revalidation_set, 1);
#ifndef _WIN32
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "_test_euid=", bs_test_euid_set, 1);
#endif
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "fetch", bs_rb_fetch, 6);
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "fetch_iseq", bs_rb_fetch_iseq, 6);
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "release_iseq_buffer", bs_release_iseq_buffer, 0);
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "precompile", bs_rb_precompile, 5);
  rb_define_module_function(rb_mBootsnap_CompileCache_Native, "compile_option=", bs_compile_option_set, 1);
  bs_archives_init(rb_mBootsnap_CompileCache, rb_mBootsnap_CompileCache_Native);

#ifndef _WIN32
  current_euid = geteuid();
#endif

  current_umask = umask(0777);
  umask(current_umask);
}

static VALUE
bs_instrumentation_enabled_set(VALUE self, VALUE enabled)
{
  instrumentation_enabled = RTEST(enabled);
  return enabled;
}

static inline void
bs_instrumentation(VALUE event, VALUE path)
{
    if (RB_UNLIKELY(instrumentation_enabled)) {
       // If the funcall raises and rescues an error we will lose the errinfo
       // that exists now so we save it before and restore it after.
       VALUE saved_errinfo = rb_errinfo();
       rb_funcall(rb_mBootsnap, instrumentation_method, 2, event, path);
       // If the ruby code in instrumentation_method raised we won't reach this point.
       // If it didn't raise it _might_ have rescued so we should restore errinfo.
       rb_set_errinfo(saved_errinfo);
    }
}

static VALUE
try_warn_untrusted_cache(VALUE cache_path)
{
  return rb_funcall(rb_mBootsnap, warn_untrusted_cache_method, 1, cache_path);
}

static int
bs_warn_untrusted_cache(const char *cache_path)
{
  int exception_tag = 0;
  VALUE saved_errinfo = rb_errinfo();
  rb_protect(try_warn_untrusted_cache, rb_str_new_cstr(cache_path), &exception_tag);
  if (exception_tag == 0) {
    rb_set_errinfo(saved_errinfo);
  }
  return exception_tag;
}

static VALUE
bs_readonly_set(VALUE self, VALUE enabled)
{
  readonly = RTEST(enabled);
  return enabled;
}

static VALUE
bs_revalidation_set(VALUE self, VALUE enabled)
{
  revalidation = RTEST(enabled);
  return enabled;
}

static const uint64_t fnv1a_64_offset_basis = 0xcbf29ce484222325ULL;

static uint64_t
fnv1a_64_iter(uint64_t h, const unsigned char *s, size_t len)
{
  const unsigned char *str_end = s + len;

  while (s < str_end) {
    h ^= (uint64_t)*s++;
    h += (h << 1) + (h << 4) + (h << 5) + (h << 7) + (h << 8) + (h << 40);
  }

  return h;
}

static uint64_t
fnv1a_64_iter_str(uint64_t h, const VALUE str)
{
  Check_Type(str, T_STRING);
  return fnv1a_64_iter(h, (unsigned char *)RSTRING_PTR(str), RSTRING_LEN(str));
}

static uint64_t
fnv1a_64_str(const VALUE str)
{
  return fnv1a_64_iter_str(fnv1a_64_offset_basis, str);
}

/*
 * Bootsnap's ruby code registers a hook that notifies us via this function
 * when compile_option changes. These changes invalidate all existing caches.
 */
static VALUE
bs_compile_option_set(VALUE self, VALUE compile_option_v)
{
  current_ruby_version_digest = fnv1a_64_iter_str(base_ruby_version_digest, compile_option_v);
  return Qnil;
}

static uint64_t
get_ruby_version_digest(void)
{
  uint64_t hash = fnv1a_64_str(rb_const_get(rb_mBootsnap, rb_intern("RUBY_CACHE_KEY")));
  hash = fnv1a_64_iter(hash, (unsigned char *)&bootsnap_cache_version, sizeof(bootsnap_cache_version));
  return hash;
}

/*
 * Given a cache root directory and the *normalized* path to a file being cached,
 * generate a path under the cache directory at which the cached artifact will
 * be stored.
 *
 * The path will look something like: <cachedir>/12/34567890abcdef
 *
 * `key_v` must already have been through FilePathValue(): the conversion has
 * to happen in the frame that owns the variable.
 */
static void
bs_cache_path(VALUE cachedir_v, VALUE namespace_v, VALUE key_v, char (* cache_path)[MAX_CACHEPATH_SIZE])
{
  Check_Type(cachedir_v, T_STRING);
  Check_Type(key_v, T_STRING);

  long namespace_len = 0;
  if (!NIL_P(namespace_v)) {
    Check_Type(namespace_v, T_STRING);
    namespace_len = RSTRING_LEN(namespace_v);
  }

  if (RSTRING_LEN(cachedir_v) + namespace_len > MAX_CACHEDIR_SIZE) {
    rb_raise(rb_eArgError, "cachedir too long");
  }

  const char *cachedir = RSTRING_PTR(cachedir_v);
  const char *namespace = NIL_P(namespace_v) ? "" : RSTRING_PTR(namespace_v);

  uint64_t hash = fnv1a_64_str(key_v);
  uint8_t first_byte = (hash >> (64 - 8));
  uint64_t remainder = hash & 0x00ffffffffffffff;

  sprintf(*cache_path, "%s%s/%02"PRIx8"/%014"PRIx64, cachedir, namespace, first_byte, remainder);
}

/*
 * Test whether a newly-generated cache key based on the file as it exists on
 * disk matches the one that was generated when the file was cached (or really
 * compare any two keys).
 *
 * The data_size member is not compared, as it serves more of a "header"
 * function.
 */
static enum cache_status cache_key_equal_fast_path(struct bs_cache_key *k1,
                                     struct bs_cache_key *k2) {
  if (k1->ruby_version_digest == k2->ruby_version_digest &&
          k1->size == k2->size) {
      if (k1->mtime == k2->mtime) {
        return hit;
      }
      if (revalidation) {
        return stale;
      }
  }
  return miss;
}

static int cache_key_equal_slow_path(struct bs_cache_key *current_key,
                                     struct bs_cache_key *cached_key,
                                     const VALUE input_data)
{
  bs_cache_key_digest(current_key, input_data);
  return current_key->digest == cached_key->digest;
}

static ssize_t
resumable_write(int fd, const void *buf, size_t count)
{
  size_t total_written = 0;
  const char *ptr = buf;

  while (count > 0) {
    ssize_t res = write(fd, ptr, count);

    if (res < 0) {
      if (errno == EINTR) {
        continue; // Interrupted by signal, try again
      }
      return -1; // Real error
    }

    ptr += res;
    count -= res;
    total_written += res;
  }
  return total_written;
}

static int update_cache_key(struct bs_cache_key *current_key, struct bs_cache_key *old_key, int cache_fd, const char **errno_provenance)
{
  old_key->mtime = current_key->mtime;
  lseek(cache_fd, 0, SEEK_SET);
  ssize_t nwrite = resumable_write(cache_fd, old_key, KEY_SIZE);
  if (nwrite < 0) {
      *errno_provenance = "update_cache_key:write";
      return -1;
  }

#ifdef HAVE_FDATASYNC
  if (fdatasync(cache_fd) < 0) {
      *errno_provenance = "update_cache_key:fdatasync";
      return -1;
  }
#endif

  return 0;
}

/*
 * Fills the cache key digest.
 */
static void bs_cache_key_digest(struct bs_cache_key *key,
                                const VALUE input_data) {
  if (key->digest)
    return;
  key->digest = fnv1a_64_str(input_data);
}

/*
 * Entrypoint for Bootsnap::CompileCache::Native.fetch. The real work is done
 * in bs_fetch; this function just performs some basic typechecks and
 * conversions on the ruby VALUE arguments before passing them along.
 */
static VALUE
bs_rb_fetch_impl(VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler, VALUE args, bool direct_iseq)
{
  FilePathValue(path_v);
  FilePathValue(key_v);

  char cache_path[MAX_CACHEPATH_SIZE];

  /* generate cache path to cache_path */
  bs_cache_path(cachedir_v, namespace_v, key_v, &cache_path);

  return bs_fetch(RSTRING_PTR(path_v), path_v, cache_path, handler, args, direct_iseq);
}

static VALUE
bs_rb_fetch(VALUE self, VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler, VALUE args)
{
  return bs_rb_fetch_impl(cachedir_v, namespace_v, path_v, key_v, handler, args, false);
}

static VALUE
bs_rb_fetch_iseq(VALUE self, VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler, VALUE args)
{
  Check_Type(args, T_STRING);
  return bs_rb_fetch_impl(cachedir_v, namespace_v, path_v, key_v, handler, args, true);
}

/*
 * Entrypoint for Bootsnap::CompileCache::Native.precompile.
 * Similar to fetch, but it only generate the cache if missing
 * and doesn't return the content.
 */
static VALUE
bs_rb_precompile(VALUE self, VALUE cachedir_v, VALUE namespace_v, VALUE path_v, VALUE key_v, VALUE handler)
{
  FilePathValue(path_v);
  FilePathValue(key_v);

  char cache_path[MAX_CACHEPATH_SIZE];
  /* generate cache path to cache_path */
  bs_cache_path(cachedir_v, namespace_v, key_v, &cache_path);

  return bs_precompile(RSTRING_PTR(path_v), path_v, cache_path, handler);
}

static int bs_open_noatime(const char *path, int flags) {
  int fd = 1;
  if (!perm_issue) {
    fd = open(path, flags | O_NOATIME);
    if (fd < 0 && errno == EPERM) {
      errno = 0;
      perm_issue = true;
    }
  }

  if (perm_issue) {
    fd = open(path, flags);
  }
  return fd;
}

static int
bs_fill_current_key(const struct stat *statbuf, struct bs_cache_key *key)
{
  // We're limited to file of 4GiB or less. Hopefully that's enough for everyone.
  if (statbuf->st_size > (uint32_t)-1) {
    errno = EFBIG;
    return -1;
  }

  key->ruby_version_digest = current_ruby_version_digest;
  key->size = (uint32_t)statbuf->st_size;
  key->mtime = (uint64_t)statbuf->st_mtime;
  key->digest = 0;
  return 0;
}

/*
 * Generate a cache key for the file we want to load/cache without opening it:
 * on a cache hit its contents are never needed.
 */
static int
stat_current_file(const char *path, struct bs_cache_key *key, struct stat *statbuf, const char **errno_provenance)
{
  if (stat(path, statbuf) < 0) {
    *errno_provenance = "bs_fetch:stat_current_file:stat";
    return -1;
  }

  if (bs_fill_current_key(statbuf, key) < 0) {
    *errno_provenance = "bs_fetch:stat_current_file:file_too_big";
    return -1;
  }

  return 0;
}

/*
 * Open the file we want to load/cache and generate a cache key for it if it
 * was loaded.
 */
static int
open_current_file(const char *path, struct bs_cache_key *key, struct stat *statbuf, const char **errno_provenance)
{
  int fd;

  fd = bs_open_noatime(path, O_RDONLY);
  if (fd < 0) {
    *errno_provenance = "bs_fetch:open_current_file:open";
    return fd;
  }
  #ifdef _WIN32
  setmode(fd, O_BINARY);
  #endif

  if (fstat(fd, statbuf) < 0) {
    *errno_provenance = "bs_fetch:open_current_file:fstat";
    int previous_errno = errno;
    close(fd);
    errno = previous_errno;
    return -1;
  }

  if (bs_fill_current_key(statbuf, key) < 0) {
    *errno_provenance = "bs_fetch:open_current_file:file_too_big";
    close(fd);
    errno = EFBIG;
    return -1;
  }

  return fd;
}

#define ERROR_WITH_ERRNO -1
#define CACHE_MISS -2
#define CACHE_STALE -3
#define CACHE_UNCOMPILABLE -4
#define CACHE_UNTRUSTED -5

#ifndef _WIN32
/* Only meant for tests, as creating files owned by another user requires root. */
static bool test_euid_set = false;

static uid_t
bs_geteuid(void)
{
  return test_euid_set ? current_euid : geteuid();
}

static VALUE
bs_test_euid_set(VALUE self, VALUE uid)
{
  test_euid_set = !NIL_P(uid);
  current_euid = test_euid_set ? NUM2UIDT(uid) : geteuid();
  return uid;
}
#endif

/*
 * Cache entries are executed or deserialized without further validation, so we only
 * trust entries written by ourselves, root, or the owner of the source file, who could
 * just as well modify the source directly.
 */
#ifndef _WIN32
static bool
bs_trusted_cache_owner_p(uid_t cache_owner, const struct stat *source_stat)
{
  if (cache_owner == current_euid || cache_owner == 0) {
    return true;
  }

  /* The process may have switched user since, e.g. a server dropping privileges after boot. */
  uid_t euid = bs_geteuid();
  if (euid != current_euid) {
    current_euid = euid;
    if (cache_owner == euid) {
      return true;
    }
  }

  return cache_owner == source_stat->st_uid;
}
#endif

static bool
bs_trusted_owner_p(const struct stat *cache_stat, const struct stat *source_stat)
{
#ifdef _WIN32
  return true;
#else
  return bs_trusted_cache_owner_p(cache_stat->st_uid, source_stat);
#endif
}

/*
 * Read the cache key from the given fd, which must have position 0 (e.g.
 * freshly opened file).
 *
 * Possible return values:
 *   - 0 (OK, key was loaded)
 *   - ERROR_WITH_ERRNO (-1, errno is set)
 *   - CACHE_MISS (-2)
 *   - CACHE_STALE (-3)
 */
static int
bs_read_key(int fd, struct bs_cache_key *key)
{
  ssize_t nread = read(fd, key, KEY_SIZE);
  if (nread < 0)        return ERROR_WITH_ERRNO;
  if (nread < KEY_SIZE) return CACHE_STALE;
  return 0;
}

/*
 * Open the cache file at a given path, if it exists, and read its key into the
 * struct.
 *
 * Possible return values:
 *   - 0 (OK, key was loaded)
 *   - CACHE_MISS (-2)
 *   - CACHE_STALE (-3)
 *   - CACHE_UNTRUSTED (-5)
 *   - ERROR_WITH_ERRNO (-1, errno is set)
 */
static int
open_cache_file(const char *path, struct bs_cache_key *key, const struct stat *source_stat, const char **errno_provenance)
{
  int fd, res;

  if (readonly || !revalidation) {
    fd = bs_open_noatime(path, O_RDONLY | BS_CACHE_OPEN_FLAGS);
  } else {
    fd = bs_open_noatime(path, O_RDWR | BS_CACHE_OPEN_FLAGS);
  }

  if (fd < 0) {
    *errno_provenance = "bs_fetch:open_cache_file:open";
    return CACHE_MISS;
  }
  #ifdef _WIN32
  setmode(fd, O_BINARY);
  #endif

  struct stat cache_stat;
  if (fstat(fd, &cache_stat) < 0 || !S_ISREG(cache_stat.st_mode)) {
    close(fd);
    return CACHE_MISS;
  }

  if (!bs_trusted_owner_p(&cache_stat, source_stat)) {
    close(fd);
    return CACHE_UNTRUSTED;
  }

  res = bs_read_key(fd, key);
  if (res < 0) {
    *errno_provenance = "bs_fetch:open_cache_file:read";
    close(fd);
    return res;
  }

  return fd;
}

/*
 * The cache file is laid out like:
 *   0...`KEY_SIZE` : bs_cache_key
 *   `KEY_SIZE`..-1 : cached artifact
 *
 * This function takes a file descriptor whose position is pre-set to `KEY_SIZE`, and
 * the data_size (corresponding to the remaining number of bytes) listed in the
 * cache header.
 *
 * We load the text from this file into a buffer, and pass it to the ruby-land
 * handler with exception handling via the exception_tag param.
 *
 * Data is returned via the output_data parameter, which, if there's no error
 * or exception, will be the final data returnable to the user.
 */
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
struct iseq_load_data {
  const char *buffer;
  size_t size;
  VALUE path;
  bool resolve_realpath;
};

static VALUE
bs_realpath(VALUE path)
{
#ifdef _WIN32
  /* Like Ruby's File.realpath, don't use realpath(3) on Windows, it mishandles drive letters. */
  return rb_funcall(rb_cFile, id_realpath, 1, path);
#else
  char resolved[PATH_MAX];
  if (!realpath(StringValueCStr(path), resolved)) {
    return path;
  }
  VALUE realpath_v = rb_str_new_cstr(resolved);
  rb_enc_associate(realpath_v, rb_filesystem_encoding());
  return realpath_v;
#endif
}

static VALUE
try_iseq_load_from_binary(VALUE arg)
{
  struct iseq_load_data *data = (struct iseq_load_data *)arg;
  VALUE realpath = data->resolve_realpath ? bs_realpath(data->path) : data->path;
  return rb_iseq_load_from_binary(data->buffer, data->size, data->path, realpath);
}

#define ISEQ_BUFFER_MIN_CAPA (4 * 1024)
#define ISEQ_BUFFER_MAX_CAPA (64 * 1024)

/* Reused across fetches during boot, released by Bootsnap.unload_cache!.
 * Larger payloads, or a re-entrant fetch, get their own allocation. */
static char *iseq_buffer = NULL;
static size_t iseq_buffer_capa = 0;
static bool iseq_buffer_in_use = false;

static char *
iseq_buffer_acquire(size_t size)
{
  if (iseq_buffer_in_use || size > ISEQ_BUFFER_MAX_CAPA) {
    return ruby_xmalloc(size);
  }

  if (iseq_buffer_capa < size) {
    size_t capa = iseq_buffer_capa ? iseq_buffer_capa : ISEQ_BUFFER_MIN_CAPA;
    while (capa < size) capa *= 2;

    if (iseq_buffer) ruby_xfree_sized(iseq_buffer, iseq_buffer_capa);
    iseq_buffer = NULL;
    iseq_buffer_capa = 0;
    iseq_buffer = ruby_xmalloc(capa);
    iseq_buffer_capa = capa;
  }

  iseq_buffer_in_use = true;
  return iseq_buffer;
}

static void
iseq_buffer_release(char *buffer, size_t size)
{
  if (buffer == iseq_buffer) {
    iseq_buffer_in_use = false;
  } else {
    ruby_xfree_sized(buffer, size);
  }
}
#endif

static VALUE
bs_release_iseq_buffer(VALUE self)
{
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
  if (iseq_buffer && !iseq_buffer_in_use) {
    ruby_xfree_sized(iseq_buffer, iseq_buffer_capa);
    iseq_buffer = NULL;
    iseq_buffer_capa = 0;
  }
#endif
  return Qnil;
}

#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
static int
fetch_cached_iseq(int fd, ssize_t data_size, VALUE handler, VALUE args, VALUE *output_data, int *exception_tag, const char **errno_provenance)
{
  char *buffer = iseq_buffer_acquire(data_size);
  ssize_t nread = read(fd, buffer, data_size);
  if (nread < 0) {
    int err = errno;
    iseq_buffer_release(buffer, data_size);
    errno = err;
    *errno_provenance = "bs_fetch:fetch_cached_iseq:read";
    return ERROR_WITH_ERRNO;
  }
  if (nread != data_size || nread == 0) {
    iseq_buffer_release(buffer, data_size);
    return CACHE_STALE;
  }

  /* The trailing byte is set by ISeq::Compiler#input_to_storage. */
  struct iseq_load_data data = {
    .buffer = buffer,
    .size = (size_t)nread - 1,
    .path = args,
    .resolve_realpath = buffer[nread - 1] != 0,
  };
  int state;
  *output_data = rb_protect(try_iseq_load_from_binary, (VALUE)&data, &state);

  if (state && rb_obj_is_kind_of(rb_errinfo(), rb_eRuntimeError)) {
    /* Let the Ruby handler report and reject the broken binary. */
    rb_set_errinfo(Qnil);
    VALUE storage_data = rb_str_new(buffer, nread);
    iseq_buffer_release(buffer, data_size);
    *exception_tag = bs_storage_to_output(handler, args, storage_data, output_data);
  } else {
    iseq_buffer_release(buffer, data_size);
    *exception_tag = state;
  }

  if (*output_data == rb_cBootsnap_CompileCache_UNCOMPILABLE) {
    return CACHE_UNCOMPILABLE;
  }
  return 0;
}
#endif

static int
fetch_cached_data(int fd, ssize_t data_size, VALUE handler, VALUE args, VALUE *output_data, int *exception_tag, const char **errno_provenance, bool direct_iseq)
{
  ssize_t nread;
  int ret;

  VALUE storage_data;

  if (data_size > 100000000000) {
    *errno_provenance = "bs_fetch:fetch_cached_data:datasize";
    errno = EINVAL; /* because wtf? */
    ret = ERROR_WITH_ERRNO;
    goto done;
  }

#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
  if (direct_iseq) {
    return fetch_cached_iseq(fd, data_size, handler, args, output_data, exception_tag, errno_provenance);
  }
#endif

  storage_data = rb_str_buf_new(data_size);
  nread = read(fd, RSTRING_PTR(storage_data), data_size);
  if (nread < 0) {
    *errno_provenance = "bs_fetch:fetch_cached_data:read";
    ret = ERROR_WITH_ERRNO;
    goto done;
  }
  if (nread != data_size) {
    ret = CACHE_STALE;
    goto done;
  }

  rb_str_set_len(storage_data, nread);

  *exception_tag = bs_storage_to_output(handler, args, storage_data, output_data);
  if (*output_data == rb_cBootsnap_CompileCache_UNCOMPILABLE) {
    ret = CACHE_UNCOMPILABLE;
    goto done;
  }
  ret = 0;
done:
  return ret;
}

/*
 * Like mkdir -p, this recursively creates directory parents of a file. e.g.
 * given /a/b/c, creates /a and /a/b.
 */
static int
mkpath(char *file_path, mode_t mode)
{
  /* It would likely be more efficient to count back until we
   * find a component that *does* exist, but this will only run
   * at most 256 times, so it seems not worthwhile to change. */
  char *p;
  for (p = strchr(file_path + 1, '/'); p; p = strchr(p + 1, '/')) {
    *p = '\0';
    #ifdef _WIN32
    if (mkdir(file_path) == -1) {
    #else
    if (mkdir(file_path, mode) == -1) {
    #endif
      if (errno != EEXIST) {
        *p = '/';
        return -1;
      }
    }
    *p = '/';
  }
  return 0;
}

static int
bs_fchmod(int fd, const char *path, mode_t mode)
{
#ifdef _WIN32
  setmode(fd, O_BINARY);
  return chmod(path, mode);
#else
  return fchmod(fd, mode);
#endif
}

/*
 * Write a cache header/key and a compiled artifact to a given cache path by
 * writing to a tmpfile and then renaming the tmpfile over top of the final
 * path.
 */
static int
atomic_write_cache_file(char *path, struct bs_cache_key *key, VALUE data, const char **errno_provenance)
{
  char template[MAX_CACHEPATH_SIZE + 20];
  char *tmp_path;
  int fd, ret, attempt;
  ssize_t nwrite;

  uint64_t data_size = RSTRING_LEN(data);
  if (data_size > (uint32_t)-1) {
    return 0; // Don't cache.
  }

  for (attempt = 0; attempt < MAX_CREATE_TEMPFILE_ATTEMPT; ++attempt) {
    tmp_path = strncpy(template, path, MAX_CACHEPATH_SIZE);
    strcat(tmp_path, ".tmp.XXXXXX");

    // mkstemp modifies the template to be the actual created path
    fd = mkstemp(tmp_path);
    if (fd >= 0) break;

    if (attempt == 0 && mkpath(tmp_path, 0775) < 0) {
      *errno_provenance = "bs_fetch:atomic_write_cache_file:mkpath";
      return -1;
    }
  }
  if (fd < 0) {
    *errno_provenance = "bs_fetch:atomic_write_cache_file:mkstemp";
    return -1;
  }

  if (bs_fchmod(fd, tmp_path, 0644 & ~current_umask) < 0) {
    close(fd);
    *errno_provenance = "bs_fetch:atomic_write_cache_file:chmod";
    return -1;
  }

  key->data_size = (uint32_t)data_size;
  nwrite = resumable_write(fd, key, KEY_SIZE);
  if (nwrite < 0) {
    close(fd);
    *errno_provenance = "bs_fetch:atomic_write_cache_file:write";
    return -1;
  }
  if (nwrite != KEY_SIZE) {
    close(fd);
    *errno_provenance = "bs_fetch:atomic_write_cache_file:keysize";
    errno = EIO; /* Lies but whatever */
    return -1;
  }

  nwrite = resumable_write(fd, RSTRING_PTR(data), RSTRING_LEN(data));
  if (nwrite < 0) return -1;
  if (nwrite != RSTRING_LEN(data)) {
    close(fd);
    *errno_provenance = "bs_fetch:atomic_write_cache_file:writelength";
    errno = EIO; /* Lies but whatever */
    return -1;
  }

  close(fd);

  ret = bs_rename(tmp_path, path);
  if (ret < 0) {
    int previous_errno = errno;
    unlink(tmp_path);
    errno = previous_errno;
    *errno_provenance = "bs_fetch:atomic_write_cache_file:rename";
    return -1;
  }
  return ret;
}


/* Read contents from an fd, whose contents are asserted to be +size+ bytes
 * long, returning a Ruby string on success and Qfalse on failure */
static VALUE
bs_read_contents(int fd, size_t size, const char **errno_provenance)
{
  VALUE contents;
  ssize_t nread;
  contents = rb_str_buf_new(size);
  nread = read(fd, RSTRING_PTR(contents), size);

  if (nread < 0) {
    *errno_provenance = "bs_fetch:bs_read_contents:read";
    return Qfalse;
  } else {
    rb_str_set_len(contents, nread);
    return contents;
  }
}

/*
 * Lazily open the source file and read it. The key is rebuilt from the fd so
 * that if the file changed since it was stat'ed, the key we may write still
 * describes the contents we read.
 */
static VALUE
bs_read_current_contents(const char *path, int *current_fd, struct bs_cache_key *current_key, const char **errno_provenance)
{
  if (*current_fd < 0) {
    struct stat statbuf;
    *current_fd = open_current_file(path, current_key, &statbuf, errno_provenance);
    if (*current_fd < 0) return Qfalse;
  }
  return bs_read_contents(*current_fd, current_key->size, errno_provenance);
}

/*
 * This is the meat of the extension. bs_fetch is
 * Bootsnap::CompileCache::Native.fetch.
 *
 * There are three "formats" in use here:
 *   1. "input" format, which is what we load from the source file;
 *   2. "storage" format, which we write to the cache;
 *   3. "output" format, which is what we return.
 *
 * E.g., For ISeq compilation:
 *   input:   ruby source, as text
 *   storage: binary string (RubyVM::InstructionSequence#to_binary)
 *   output:  Instance of RubyVM::InstructionSequence
 *
 * And for YAML:
 *   input:   yaml as text
 *   storage: MessagePack or Marshal text
 *   output:  ruby object, loaded from yaml/messagepack/marshal
 *
 * A handler<I,S,O> passed in must support three messages:
 *   * storage_to_output(S) -> O
 *   * input_to_output(I)   -> O
 *   * input_to_storage(I)  -> S
 *     (input_to_storage may raise Bootsnap::CompileCache::Uncompilable, which
 *     will prevent caching and cause output to be generated with
 *     input_to_output)
 *
 * The semantics of this function are basically:
 *
 *   return storage_to_output(cache[path]) if cache[path]
 *   storage = input_to_storage(input)
 *   cache[path] = storage
 *   return storage_to_output(storage)
 *
 * Or expanded a bit:
 *
 *   - Check if the cache file exists and is up to date.
 *   - If it is, load this data to storage_data.
 *   - return storage_to_output(storage_data)
 *   - Read the file to input_data
 *   - Generate storage_data using input_to_storage(input_data)
 *   - Write storage_data data, with a cache key, to the cache file.
 *   - Return storage_to_output(storage_data)
 */
static VALUE
bs_fetch(char *path, VALUE path_v, char *cache_path, VALUE handler, VALUE args, bool direct_iseq)
{
  struct bs_cache_key cached_key, current_key;
  struct stat current_stat;
  int cache_fd = -1, current_fd = -1;
  int res, valid_cache = 0, exception_tag = 0;
  const char *errno_provenance = NULL;

  VALUE status = Qfalse;
  VALUE input_data = Qfalse;   /* data read from source file, e.g. YAML or ruby source */
  VALUE storage_data; /* compiled data, e.g. serialized YAML / binary iseq */
  VALUE output_data;  /* return data, e.g. ruby hash or loaded iseq */

  VALUE exception; /* ruby exception object to raise instead of returning */
  VALUE exception_message; /* ruby exception string to use instead of errno_provenance */

  /* Generate a cache key for the source file */
  if (stat_current_file(path, &current_key, &current_stat, &errno_provenance) < 0) {
    exception_message = path_v;
    goto fail_errno;
  }

  /* Open the cache key if it exists, and read its cache key in */
  cache_fd = open_cache_file(cache_path, &cached_key, &current_stat, &errno_provenance);
  if (cache_fd == CACHE_MISS || cache_fd == CACHE_STALE || cache_fd == CACHE_UNTRUSTED) {
    /* This is ok: valid_cache remains false, we re-populate it. */
    VALUE event;
    if (cache_fd == CACHE_STALE) {
      event = sym_stale;
    } else if (cache_fd == CACHE_UNTRUSTED) {
      event = sym_untrusted;
    } else {
      event = sym_miss;
    }
    bs_instrumentation(event, path_v);
    if (cache_fd == CACHE_UNTRUSTED && (exception_tag = bs_warn_untrusted_cache(cache_path)) != 0) {
      goto raise;
    }
  } else if (cache_fd < 0) {
    exception_message = rb_str_new_cstr(cache_path);
    goto fail_errno;
  } else {
    /* True if the cache existed and no invalidating changes have occurred since
     * it was generated. */

    switch(cache_key_equal_fast_path(&current_key, &cached_key)) {
    case hit:
      status = sym_hit;
      valid_cache = true;
      break;
    case miss:
      valid_cache = false;
      break;
    case stale:
      valid_cache = false;
      if ((input_data = bs_read_current_contents(path, &current_fd, &current_key,
                                     &errno_provenance)) == Qfalse) {
        exception_message = path_v;
        goto fail_errno;
      }
      valid_cache = cache_key_equal_slow_path(&current_key, &cached_key, input_data);
      if (valid_cache) {
        if (!readonly) {
          if (update_cache_key(&current_key, &cached_key, cache_fd, &errno_provenance)) {
              exception_message = path_v;
              goto fail_errno;
          }
        }
        status = sym_revalidated;
      }
      break;
    };

    if (!valid_cache) {
      status = sym_stale;
    }
  }

  if (valid_cache) {
    /* Fetch the cache data and return it if we're able to load it successfully */
    res = fetch_cached_data(
      cache_fd, (ssize_t)cached_key.data_size, handler, args,
      &output_data, &exception_tag, &errno_provenance, direct_iseq
    );
    if (exception_tag != 0) goto raise;
    else if (res == CACHE_UNCOMPILABLE) {
      /* If fetch_cached_data returned `Uncompilable` we fallback to `input_to_output`
        This happens if we have say, an unsafe YAML cache, but try to load it in safe mode */
      if (input_data == Qfalse && (input_data = bs_read_current_contents(path, &current_fd, &current_key, &errno_provenance)) == Qfalse) {
        exception_message = path_v;
        goto fail_errno;
      }
      bs_input_to_output(handler, args, input_data, path_v, &output_data, &exception_tag);
      if (exception_tag != 0) goto raise;
      goto succeed;
    } else if (res == CACHE_MISS || res == CACHE_STALE) valid_cache = 0;
    else if (res == ERROR_WITH_ERRNO){
      exception_message = rb_str_new_cstr(cache_path);
      goto fail_errno;
    }
    else if (!NIL_P(output_data)) goto succeed; /* fast-path, goal */
  }
  close(cache_fd);
  cache_fd = -1;
  /* Cache is stale, invalid, or missing. Regenerate and write it out. */

  /* Read the contents of the source file into a buffer */
  if (input_data == Qfalse && (input_data = bs_read_current_contents(path, &current_fd, &current_key, &errno_provenance)) == Qfalse) {
    exception_message = path_v;
    goto fail_errno;
  }

  /* Try to compile the input_data using input_to_storage(input_data) */
  exception_tag = bs_input_to_storage(handler, args, input_data, path_v, &storage_data);
  if (exception_tag != 0) goto raise;
  /* If input_to_storage raised Bootsnap::CompileCache::Uncompilable, don't try
   * to cache anything; just return input_to_output(input_data) */
  if (storage_data == rb_cBootsnap_CompileCache_UNCOMPILABLE) {
    bs_input_to_output(handler, args, input_data, path_v, &output_data, &exception_tag);
    if (exception_tag != 0) goto raise;
    goto succeed;
  }
  /* If storage_data isn't a string, we can't cache it */
  if (!RB_TYPE_P(storage_data, T_STRING)) goto invalid_type_storage_data;

  /* Attempt to write the cache key and storage_data to the cache directory.
   * We do however ignore any failures to persist the cache, as it's better
   * to move along, than to interrupt the process.
   */
  bs_cache_key_digest(&current_key, input_data);
  atomic_write_cache_file(cache_path, &current_key, storage_data, &errno_provenance);

  /* Having written the cache, now convert storage_data to output_data */
  exception_tag = bs_storage_to_output(handler, args, storage_data, &output_data);
  if (exception_tag != 0) goto raise;

  if (output_data == rb_cBootsnap_CompileCache_UNCOMPILABLE) {
    /* If storage_to_output returned `Uncompilable` we fallback to `input_to_output` */
    bs_input_to_output(handler, args, input_data, path_v, &output_data, &exception_tag);
    if (exception_tag != 0) goto raise;
  } else if (NIL_P(output_data)) {
    /* If output_data is nil, delete the cache entry and generate the output
     * using input_to_output */
    if (unlink(cache_path) < 0) {
      /* If the cache was already deleted, it might be that another process did it before us.
      * No point raising an error */
      if (errno != ENOENT) {
        errno_provenance = "bs_fetch:unlink";
        exception_message = rb_str_new_cstr(cache_path);
        goto fail_errno;
      }
    }
    bs_input_to_output(handler, args, input_data, path_v, &output_data, &exception_tag);
    if (exception_tag != 0) goto raise;
  }

  goto succeed; /* output_data is now the correct return. */

#define CLEANUP \
  if (current_fd >= 0)  close(current_fd); \
  if (cache_fd >= 0)    close(cache_fd); \
  if (status != Qfalse) bs_instrumentation(status, path_v);

succeed:
  CLEANUP;
  return output_data;
fail_errno:
  CLEANUP;
  if (errno_provenance) {
    exception_message = rb_str_concat(
      rb_str_new_cstr(errno_provenance),
      rb_str_concat(rb_str_new_cstr(": "), exception_message)
    );
  }
  exception = rb_syserr_new_str(errno, exception_message);
  rb_exc_raise(exception);
  __builtin_unreachable();
raise:
  CLEANUP;
  rb_jump_tag(exception_tag);
  __builtin_unreachable();
invalid_type_storage_data:
  CLEANUP;
  Check_Type(storage_data, T_STRING);
  __builtin_unreachable();

#undef CLEANUP
}

static VALUE
bs_precompile(char *path, VALUE path_v, char *cache_path, VALUE handler)
{
  if (readonly) {
    return Qfalse;
  }

  struct bs_cache_key cached_key, current_key;
  struct stat current_stat;
  int cache_fd = -1, current_fd = -1;
  int res, valid_cache = 0, exception_tag = 0;
  const char *errno_provenance = NULL;

  VALUE input_data = Qfalse;   /* data read from source file, e.g. YAML or ruby source */
  VALUE storage_data; /* compiled data, e.g. serialized YAML / binary iseq */

  /* Open the source file and generate a cache key for it */
  current_fd = open_current_file(path, &current_key, &current_stat, &errno_provenance);
  if (current_fd < 0) goto fail;

  /* Open the cache key if it exists, and read its cache key in */
  cache_fd = open_cache_file(cache_path, &cached_key, &current_stat, &errno_provenance);
  if (cache_fd == CACHE_MISS || cache_fd == CACHE_STALE || cache_fd == CACHE_UNTRUSTED) {
    /* This is ok: valid_cache remains false, we re-populate it. */
  } else if (cache_fd < 0) {
    goto fail;
  } else {
    /* True if the cache existed and no invalidating changes have occurred since
     * it was generated. */
    switch(cache_key_equal_fast_path(&current_key, &cached_key)) {
    case hit:
      valid_cache = true;
      break;
    case miss:
      valid_cache = false;
      break;
    case stale:
      valid_cache = false;
      if ((input_data = bs_read_contents(current_fd, current_key.size, &errno_provenance)) == Qfalse) {
        goto fail;
      }
      valid_cache = cache_key_equal_slow_path(&current_key, &cached_key, input_data);
       if (valid_cache) {
         if (update_cache_key(&current_key, &cached_key, cache_fd, &errno_provenance)) {
             goto fail;
         }
      }
      break;
    };
  }

  if (valid_cache) {
    goto succeed;
  }

  close(cache_fd);
  cache_fd = -1;
  /* Cache is stale, invalid, or missing. Regenerate and write it out. */

  /* Read the contents of the source file into a buffer */
  if (input_data == Qfalse && (input_data = bs_read_contents(current_fd, current_key.size, &errno_provenance)) == Qfalse) goto fail;

  /* Try to compile the input_data using input_to_storage(input_data) */
  exception_tag = bs_input_to_storage(handler, Qnil, input_data, path_v, &storage_data);
  if (exception_tag != 0) goto fail;

  /* If input_to_storage raised Bootsnap::CompileCache::Uncompilable, don't try
   * to cache anything; just return false */
  if (storage_data == rb_cBootsnap_CompileCache_UNCOMPILABLE) {
    goto fail;
  }
  /* If storage_data isn't a string, we can't cache it */
  if (!RB_TYPE_P(storage_data, T_STRING)) goto fail;

  /* Write the cache key and storage_data to the cache directory */
  bs_cache_key_digest(&current_key, input_data);
  res = atomic_write_cache_file(cache_path, &current_key, storage_data, &errno_provenance);
  if (res < 0) goto fail;

  goto succeed;

#define CLEANUP \
  if (current_fd >= 0)  close(current_fd); \
  if (cache_fd >= 0)    close(cache_fd);

succeed:
  CLEANUP;
  return Qtrue;
fail:
  CLEANUP;
  return Qfalse;
#undef CLEANUP
}


/*****************************************************************************/
/********************* Handler Wrappers **************************************/
/*****************************************************************************
 * Everything after this point in the file is just wrappers to deal with ruby's
 * clunky method of handling exceptions from ruby methods invoked from C:
 *
 * In order to call a ruby method from C, while protecting against crashing in
 * the event of an exception, we must call the method with rb_protect().
 *
 * rb_protect takes a C function and precisely one argument; however, we want
 * to pass multiple arguments, so we must create structs to wrap them up.
 *
 * These functions return an exception_tag, which, if non-zero, indicates an
 * exception that should be jumped to with rb_jump_tag after cleaning up
 * allocated resources.
 */

struct s2o_data {
  VALUE handler;
  VALUE args;
  VALUE storage_data;
};

struct i2o_data {
  VALUE handler;
  VALUE args;
  VALUE input_data;
  VALUE pathval;
};

struct i2s_data {
  VALUE handler;
  VALUE input_data;
  VALUE pathval;
};

static VALUE
try_storage_to_output(VALUE arg)
{
  struct s2o_data *data = (struct s2o_data *)arg;
  return rb_funcall(data->handler, id_storage_to_output, 2, data->storage_data, data->args);
}

static int
bs_storage_to_output(VALUE handler, VALUE args, VALUE storage_data, VALUE *output_data)
{
  int state;
  struct s2o_data s2o_data = {
    .handler      = handler,
    .args         = args,
    .storage_data = storage_data,
  };
  *output_data = rb_protect(try_storage_to_output, (VALUE)&s2o_data, &state);
  return state;
}

static void
bs_input_to_output(VALUE handler, VALUE args, VALUE input_data, VALUE path_v, VALUE *output_data, int *exception_tag)
{
  struct i2o_data i2o_data = {
    .handler    = handler,
    .args       = args,
    .input_data = input_data,
    .pathval    = path_v,
  };
  *output_data = rb_protect(prot_input_to_output, (VALUE)&i2o_data, exception_tag);
}

static VALUE
prot_input_to_output(VALUE arg)
{
  struct i2o_data *data = (struct i2o_data *)arg;
  return rb_funcall(data->handler, id_input_to_output, 3, data->input_data, data->pathval, data->args);
}

static VALUE
try_input_to_storage(VALUE arg)
{
  struct i2s_data *data = (struct i2s_data *)arg;
  return rb_funcall(data->handler, id_input_to_storage, 2, data->input_data, data->pathval);
}

static int
bs_input_to_storage(VALUE handler, VALUE args, VALUE input_data, VALUE pathval, VALUE *storage_data)
{
  if (readonly) {
    *storage_data = rb_cBootsnap_CompileCache_UNCOMPILABLE;
    return 0;
  } else {
    int state;
    struct i2s_data i2s_data = {
      .handler    = handler,
      .input_data = input_data,
      .pathval    = pathval,
    };
    *storage_data = rb_protect(try_input_to_storage, (VALUE)&i2s_data, &state);
    return state;
  }
}

/* Archives pack the cache entries of a gem (or of the app) in one file. Only the
 * directory (header, index and paths) of the most recently used ones is mapped, or
 * read on Windows, and entries are read on demand, so that memory usage stays low. */
#ifdef _WIN32
/* Like rename, Ruby only maps open, close, etc. to its win32 layer for its own sources.
 * Unlike the C runtime, it can open with FILE_SHARE_DELETE, so that other processes can
 * replace an archive this one has open. */
#define bs_archive_open(path) rb_w32_uopen(path, O_RDONLY | O_BINARY | O_SHARE_DELETE)
#define bs_archive_close_fd(fd) rb_w32_close(fd)
#else
#include <sys/mman.h>
#define bs_archive_open(path) open(path, O_RDONLY | O_CLOEXEC | BS_CACHE_OPEN_FLAGS)
#define bs_archive_close_fd(fd) close(fd)
#endif

#define ARCHIVE_RECENT 8

struct bs_archive_header {
  uint32_t version;
  uint32_t count;
  uint64_t entries_offset;
  uint64_t size;
};
STATIC_ASSERT(sizeof(struct bs_archive_header) == 24);

struct bs_archive_index_entry {
  uint64_t hash;
  uint64_t entry_offset;
  uint64_t entry_size;
  uint32_t path_offset;
  uint32_t path_len;
};
STATIC_ASSERT(sizeof(struct bs_archive_index_entry) == 32);

struct bs_archive {
  VALUE path;
  /* Length of the root directory and its trailing slash, stripped from source paths. */
  rb_len_t prefix_len;
  int fd;
  char *directory;
  size_t directory_size;
  uint64_t size;
#ifndef _WIN32
  uid_t owner;
#endif
  bool missing;
  /* Some entries were found fresh only after comparing their contents, so a
   * rebuild would record their new mtime. */
  bool revalidated;
};

/* RUBY_TYPED_EMBEDDABLE is an enum constant, so it is detected by extconf.rb. */
#ifdef HAVE_CONST_RUBY_TYPED_EMBEDDABLE
#define BS_ARCHIVE_EMBEDDED 1
#else
#define BS_ARCHIVE_EMBEDDED 0
#define RUBY_TYPED_EMBEDDABLE 0
#endif
/* Since Ruby 4.1, a type with its own dfree is only embedded if that dfree is
 * thread-safe, which ours is as it only releases what the archive owns. */
#ifndef RUBY_TYPED_THREAD_SAFE_FREE
#define RUBY_TYPED_THREAD_SAFE_FREE 0
#endif

static VALUE rb_cArchive;
/* The most recently used archives, most recent first. Only these
 * keep their directory mapped and their file open. */
static VALUE recent_archives;

/* Releases the directory and closes the file. */
static void
bs_archive_close(struct bs_archive *archive)
{
  if (archive->directory) {
#ifdef _WIN32
    ruby_xfree(archive->directory);
#else
    munmap(archive->directory, archive->directory_size);
#endif
    archive->directory = NULL;
    archive->directory_size = 0;
  }
  if (archive->fd >= 0) {
    bs_archive_close_fd(archive->fd);
    archive->fd = -1;
  }
}

static bool
bs_archive_pread(int fd, void *buffer, size_t size, uint64_t offset)
{
#ifdef _WIN32
  /* rb_w32_pread needs Ruby 3.3. Each archive has its own fd, so moving its offset is safe. */
  if (rb_w32_lseek(fd, offset, SEEK_SET) < 0) return false;
  return rb_w32_read(fd, buffer, size) == (ssize_t)size;
#else
  return pread(fd, buffer, size, offset) == (ssize_t)size;
#endif
}

static bool
bs_archive_trusted_p(const struct bs_archive *archive, const struct stat *source_stat)
{
#ifdef _WIN32
  return true;
#else
  return bs_trusted_cache_owner_p(archive->owner, source_stat);
#endif
}

static void
bs_archive_mark(void *ptr)
{
  struct bs_archive *archive = ptr;
  rb_gc_mark_movable(archive->path);
}

static void
bs_archive_free(void *ptr)
{
  struct bs_archive *archive = ptr;
  bs_archive_close(archive);
#if !BS_ARCHIVE_EMBEDDED
  ruby_xfree(archive);
#endif
}

static size_t
bs_archive_memsize(const void *ptr)
{
  return BS_ARCHIVE_EMBEDDED ? 0 : sizeof(struct bs_archive);
}

static void
bs_archive_compact(void *ptr)
{
  struct bs_archive *archive = ptr;
  archive->path = rb_gc_location(archive->path);
}

static const rb_data_type_t bs_archive_type = {
  .wrap_struct_name = "Bootsnap::CompileCache::Archive",
  .function = {
    .dmark = bs_archive_mark,
    .dfree = bs_archive_free,
    .dsize = bs_archive_memsize,
    .dcompact = bs_archive_compact,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY | RUBY_TYPED_THREAD_SAFE_FREE | RUBY_TYPED_WB_PROTECTED | RUBY_TYPED_EMBEDDABLE,
};

static VALUE
bs_archive_alloc(VALUE klass)
{
  struct bs_archive *archive;
  VALUE self = TypedData_Make_Struct(klass, struct bs_archive, &bs_archive_type, archive);
  archive->fd = -1;
  return self;
}

static struct bs_archive *
bs_archive_get(VALUE self)
{
  struct bs_archive *archive;
  TypedData_Get_Struct(self, struct bs_archive, &bs_archive_type, archive);
  if (!RTEST(archive->path)) rb_raise(rb_eArgError, "uninitialized archive");
  return archive;
}

/* Private, called once by Archive#initialize. */
static VALUE
bs_archive_setup(VALUE self, VALUE path_v, VALUE root_v)
{
  struct bs_archive *archive;
  TypedData_Get_Struct(self, struct bs_archive, &bs_archive_type, archive);
  if (RTEST(archive->path)) rb_raise(rb_eArgError, "already initialized");
  Check_Type(root_v, T_STRING);
  RB_OBJ_WRITE(self, &archive->path, rb_str_new_frozen(rb_get_path(path_v)));
  archive->prefix_len = RSTRING_LEN(root_v) + 1;
  return Qnil;
}

static void
bs_archive_forget_recent(VALUE self)
{
  rb_len_t len = RARRAY_LEN(recent_archives);
  for (rb_len_t index = 0; index < len; index++) {
    if (RARRAY_AREF(recent_archives, index) == self) {
      rb_ary_delete_at(recent_archives, index);
      return;
    }
  }
}

/* Moves the archive to the front of the recently used list. The archive that
 * falls off the end is unmapped and closed, which bounds what is kept open. */
static void
bs_archive_touch(VALUE self)
{
  if (RARRAY_LEN(recent_archives) > 0 && RARRAY_AREF(recent_archives, 0) == self) return;

  bs_archive_forget_recent(self);
  rb_ary_unshift(recent_archives, self);
  if (RARRAY_LEN(recent_archives) > ARCHIVE_RECENT) {
    bs_archive_close(bs_archive_get(rb_ary_pop(recent_archives)));
  }
}

static bool
bs_archive_header_valid_p(const struct bs_archive_header *header, uint64_t size)
{
  if (header->version != bootsnap_cache_version) return false;
  if (header->size != size || header->entries_offset > size) return false;

  uint64_t strings_offset = sizeof(struct bs_archive_header) + (uint64_t)header->count * sizeof(struct bs_archive_index_entry);
  return strings_offset <= header->entries_offset;
}

static const struct bs_archive_header *
bs_archive_header(const struct bs_archive *archive)
{
  return (const struct bs_archive_header *)archive->directory;
}

static const struct bs_archive_index_entry *
bs_archive_index(const struct bs_archive *archive)
{
  return (const struct bs_archive_index_entry *)(archive->directory + sizeof(struct bs_archive_header));
}

static const char *
bs_archive_strings(const struct bs_archive *archive)
{
  return (const char *)(bs_archive_index(archive) + bs_archive_header(archive)->count);
}

/* Forgets the mapping and what was revalidated. A `missing` archive isn't opened
 * again until it is invalidated. */
static bool
bs_archive_reset(VALUE self, struct bs_archive *archive, bool missing)
{
  bs_archive_close(archive);
  bs_archive_forget_recent(self);
  archive->missing = missing;
  archive->revalidated = false;
  return false;
}

static bool
bs_archive_map(VALUE self, struct bs_archive *archive)
{
  if (archive->directory) return true;
  if (archive->missing) return false;

  if (archive->fd < 0) {
    archive->fd = bs_archive_open(RSTRING_PTR(archive->path));
    if (archive->fd < 0) return bs_archive_reset(self, archive, true);
  }

  struct stat statbuf;
  struct bs_archive_header header;
  if (fstat(archive->fd, &statbuf) != 0 || !S_ISREG(statbuf.st_mode) || !bs_archive_pread(archive->fd, &header, sizeof(header), 0) ||
      !bs_archive_header_valid_p(&header, (uint64_t)statbuf.st_size)) {
    return bs_archive_reset(self, archive, true);
  }

#ifdef _WIN32
  char *directory = ruby_xmalloc(header.entries_offset);
  if (!bs_archive_pread(archive->fd, directory, header.entries_offset, 0)) {
    ruby_xfree(directory);
    return bs_archive_reset(self, archive, true);
  }
#else
  void *directory = mmap(NULL, header.entries_offset, PROT_READ, MAP_SHARED, archive->fd, 0);
  if (directory == MAP_FAILED) return bs_archive_reset(self, archive, true);
  archive->owner = statbuf.st_uid;
#endif

  archive->directory = directory;
  archive->directory_size = header.entries_offset;
  archive->size = header.size;
  return true;
}

static const struct bs_archive_index_entry *
bs_archive_lookup(const struct bs_archive *archive, const char *rel, size_t rel_len)
{
  uint32_t count = bs_archive_header(archive)->count;
  const struct bs_archive_index_entry *index = bs_archive_index(archive);
  const char *strings = bs_archive_strings(archive);

  uint64_t hash = fnv1a_64_iter(fnv1a_64_offset_basis, (const unsigned char *)rel, rel_len);
  uint32_t low = 0, high = count;
  while (low < high) {
    uint32_t mid = low + (high - low) / 2;
    if (index[mid].hash < hash) low = mid + 1;
    else high = mid;
  }

  for (; low < count && index[low].hash == hash; low++) {
    if (index[low].path_len == rel_len && memcmp(strings + index[low].path_offset, rel, rel_len) == 0) {
      return &index[low];
    }
  }
  return NULL;
}

/* Maps the archive and finds the entry for `path`, a file under its root. Like any
 * cache file, the archive is assumed to be well formed once trusted, so its index
 * isn't read before that. */
static const struct bs_archive_index_entry *
bs_archive_find(VALUE self, struct bs_archive *archive, VALUE path_v, struct bs_cache_key *current_key, struct stat *current_stat, bool *untrusted)
{
  *untrusted = false;
  if (RSTRING_LEN(path_v) <= archive->prefix_len) return NULL;
  if (!bs_archive_map(self, archive)) return NULL;
  bs_archive_touch(self);

  const char *errno_provenance = NULL;
  if (stat_current_file(RSTRING_PTR(path_v), current_key, current_stat, &errno_provenance) < 0) return NULL;
  if (!bs_archive_trusted_p(archive, current_stat)) {
    *untrusted = true;
    return NULL;
  }
  return bs_archive_lookup(archive, RSTRING_PTR(path_v) + archive->prefix_len, RSTRING_LEN(path_v) - archive->prefix_len);
}

/* Archives replace the per-file entries, so a stale entry is revalidated here
 * rather than through them. */
static bool
bs_archive_key_valid(const char *path, struct bs_cache_key *current_key, struct bs_cache_key *cached_key, bool *revalidated)
{
  switch (cache_key_equal_fast_path(current_key, cached_key)) {
  case hit:
    return true;
  case stale: {
    int fd = -1;
    const char *errno_provenance = NULL;
    VALUE input_data = bs_read_current_contents(path, &fd, current_key, &errno_provenance);
    if (fd >= 0) close(fd);
    if (input_data == Qfalse) return false;
    *revalidated = cache_key_equal_slow_path(current_key, cached_key, input_data);
    RB_GC_GUARD(input_data);
    return *revalidated;
  }
  default:
    return false;
  }
}

/* Reads the whole entry into `buffer`, and returns whether its cache key is up to date. */
static bool
bs_archive_read_valid_entry(const struct bs_archive *archive, const struct bs_archive_index_entry *entry, const char *path, struct bs_cache_key *current_key, char *buffer, bool *revalidated)
{
  if (!bs_archive_pread(archive->fd, buffer, entry->entry_size, entry->entry_offset)) return false;

  struct bs_cache_key cached_key;
  memcpy(&cached_key, buffer, KEY_SIZE);
  if (cached_key.data_size != entry->entry_size - KEY_SIZE) return false;
  return bs_archive_key_valid(path, current_key, &cached_key, revalidated);
}

/* Loads the entry for `path` when the archive holds an up to date one, otherwise
 * returns nil. Returns UNCOMPILABLE when the entry records that the file can't be
 * cached, or when the handler can't use it. */
static VALUE
bs_archive_fetch(VALUE self, VALUE path_v, VALUE handler, VALUE args, VALUE direct_iseq_v)
{
  FilePathValue(path_v);

  struct bs_archive *archive = bs_archive_get(self);
  const char *path = RSTRING_PTR(path_v);
  struct bs_cache_key current_key;
  struct stat current_stat;
  bool untrusted;
  const struct bs_archive_index_entry *entry = bs_archive_find(self, archive, path_v, &current_key, &current_stat, &untrusted);
  if (untrusted) {
    bs_instrumentation(sym_untrusted, path_v);
    int exception_tag = bs_warn_untrusted_cache(RSTRING_PTR(archive->path));
    if (exception_tag) rb_jump_tag(exception_tag);
    return Qnil;
  }
  if (!entry) return Qnil;

  /* Handlers run Ruby code that may unmap the archive, so `entry` isn't used after. */
  size_t entry_size = entry->entry_size;
  size_t data_size = entry_size - KEY_SIZE;
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
  bool direct_iseq = RTEST(direct_iseq_v);
#else
  bool direct_iseq = false;
#endif
  VALUE storage_data = Qnil;
  char *buffer = NULL;
  if (direct_iseq) {
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
    buffer = iseq_buffer_acquire(entry_size);
#endif
  } else {
    storage_data = rb_str_buf_new(entry_size);
    buffer = RSTRING_PTR(storage_data);
  }

  VALUE output_data = Qnil;
  int exception_tag = 0;
  bool revalidated = false;
  if (bs_archive_read_valid_entry(archive, entry, path, &current_key, buffer, &revalidated)) {
    if (data_size == 0) {
      output_data = rb_cBootsnap_CompileCache_UNCOMPILABLE;
    } else if (direct_iseq) {
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
      struct iseq_load_data load_data = {
        .buffer = buffer + KEY_SIZE,
        .size = data_size - 1,
        .path = args,
        .resolve_realpath = buffer[entry_size - 1] != 0,
      };
      output_data = rb_protect(try_iseq_load_from_binary, (VALUE)&load_data, &exception_tag);
      if (exception_tag && rb_obj_is_kind_of(rb_errinfo(), rb_eRuntimeError)) {
        rb_set_errinfo(Qnil);
        exception_tag = 0;
        output_data = Qnil;
      }
#endif
    } else {
      memmove(buffer, buffer + KEY_SIZE, data_size);
      rb_str_set_len(storage_data, data_size);
      exception_tag = bs_storage_to_output(handler, args, storage_data, &output_data);
      /* The handler deems the entry stale, e.g. an unsafe YAML entry loaded safely. */
      if (!exception_tag && NIL_P(output_data)) output_data = rb_cBootsnap_CompileCache_UNCOMPILABLE;
    }
  }
#ifdef HAVE_RB_ISEQ_LOAD_FROM_BINARY
  if (direct_iseq) iseq_buffer_release(buffer, entry_size);
#endif

  if (exception_tag) rb_jump_tag(exception_tag);
  if (!NIL_P(output_data)) {
    if (revalidated) {
      archive->revalidated = true;
      bs_instrumentation(sym_revalidated, path_v);
    } else {
      bs_instrumentation(sym_hit, path_v);
    }
  }
  /* `archive` may be embedded in `self`, so it must not move while handlers run. */
  RB_GC_GUARD(self);
  RB_GC_GUARD(storage_data);
  return output_data;
}

/* The entry for `path` if the archive holds an up to date one, with the current mtime
 * of its source if it had to be revalidated, otherwise nil. */
static VALUE
bs_archive_fresh_entry(VALUE self, VALUE path_v)
{
  FilePathValue(path_v);

  struct bs_archive *archive = bs_archive_get(self);
  const char *path = RSTRING_PTR(path_v);
  struct bs_cache_key current_key;
  struct stat current_stat;
  bool untrusted;
  const struct bs_archive_index_entry *entry = bs_archive_find(self, archive, path_v, &current_key, &current_stat, &untrusted);
  if (!entry) return Qnil;

  size_t entry_size = entry->entry_size;
  VALUE entry_v = rb_str_buf_new(entry_size);
  char *buffer = RSTRING_PTR(entry_v);
  bool revalidated = false;
  if (!bs_archive_read_valid_entry(archive, entry, path, &current_key, buffer, &revalidated)) return Qnil;
  if (revalidated) {
    struct bs_cache_key key;
    memcpy(&key, buffer, KEY_SIZE);
    key.mtime = current_key.mtime;
    memcpy(buffer, &key, KEY_SIZE);
    archive->revalidated = true;
  }
  rb_str_set_len(entry_v, entry_size);
  RB_GC_GUARD(self);
  return entry_v;
}

static VALUE
bs_archive_entry_count(VALUE self)
{
  struct bs_archive *archive = bs_archive_get(self);
  if (!bs_archive_map(self, archive)) return INT2FIX(0);
  bs_archive_touch(self);
  return UINT2NUM(bs_archive_header(archive)->count);
}

/* The entries of the archive by relative path, each a cache key followed by its data. */
static VALUE
bs_archive_entries(VALUE self)
{
  struct bs_archive *archive = bs_archive_get(self);
  if (!bs_archive_map(self, archive)) return rb_hash_new();
  bs_archive_touch(self);

  VALUE entries = rb_hash_new_capa(bs_archive_header(archive)->count);
  const struct bs_archive_index_entry *index = bs_archive_index(archive);
  const char *strings = bs_archive_strings(archive);
  for (uint32_t i = 0; i < bs_archive_header(archive)->count; i++) {
    const struct bs_archive_index_entry *entry = &index[i];
    VALUE rel_v = rb_enc_str_new(strings + entry->path_offset, entry->path_len, rb_filesystem_encoding());
    VALUE data_v = rb_str_buf_new(entry->entry_size);
    if (!bs_archive_pread(archive->fd, RSTRING_PTR(data_v), entry->entry_size, entry->entry_offset)) {
      return rb_hash_new();
    }
    rb_str_set_len(data_v, entry->entry_size);
    rb_hash_aset(entries, rel_v, data_v);
  }
  RB_GC_GUARD(self);
  return entries;
}

struct bs_archive_write_entry {
  const char *rel;
  rb_len_t rel_len;
  VALUE data;
  uint64_t hash;
};

struct bs_archive_write_state {
  struct bs_archive_write_entry *entries;
  rb_len_t prefix_len;
  size_t count;
  uint64_t strings_size;
  uint64_t data_size;
};

static int
bs_archive_size_i(VALUE path_v, VALUE data_v, VALUE arg)
{
  struct bs_archive_write_state *state = (struct bs_archive_write_state *)arg;
  Check_Type(path_v, T_STRING);
  Check_Type(data_v, T_STRING);
  if (RSTRING_LEN(path_v) <= state->prefix_len) rb_raise(rb_eArgError, "archive entries are keyed by paths under the archive root");
  if (RSTRING_LEN(data_v) < KEY_SIZE) rb_raise(rb_eArgError, "archive entries start with a cache key");
  state->strings_size += RSTRING_LEN(path_v) - state->prefix_len;
  state->data_size += RSTRING_LEN(data_v);
  return ST_CONTINUE;
}

static int
bs_archive_collect_i(VALUE path_v, VALUE data_v, VALUE arg)
{
  struct bs_archive_write_state *state = (struct bs_archive_write_state *)arg;
  struct bs_archive_write_entry *entry = &state->entries[state->count++];
  entry->rel = RSTRING_PTR(path_v) + state->prefix_len;
  entry->rel_len = RSTRING_LEN(path_v) - state->prefix_len;
  entry->data = data_v;
  entry->hash = fnv1a_64_iter(fnv1a_64_offset_basis, (const unsigned char *)entry->rel, entry->rel_len);
  return ST_CONTINUE;
}

static int
bs_archive_write_entry_cmp(const void *a, const void *b)
{
  uint64_t hash_a = ((const struct bs_archive_write_entry *)a)->hash;
  uint64_t hash_b = ((const struct bs_archive_write_entry *)b)->hash;
  return (hash_a > hash_b) - (hash_a < hash_b);
}

static bool
bs_archive_write_file(char *tmp_path, const char *path, const char *buffer, size_t size)
{
  size_t tmp_path_len = strlen(tmp_path);
  int fd = -1;
  for (int attempt = 0; attempt < MAX_CREATE_TEMPFILE_ATTEMPT; attempt++) {
    memcpy(tmp_path + tmp_path_len - 6, "XXXXXX", 6);
    fd = mkstemp(tmp_path);
    if (fd >= 0) break;
    if (attempt == 0 && mkpath(tmp_path, 0775) < 0) return false;
  }
  if (fd < 0) return false;

  bool written = bs_fchmod(fd, tmp_path, 0644 & ~current_umask) == 0 && resumable_write(fd, buffer, size) == (ssize_t)size;
  if (close(fd) == 0 && written && bs_rename(tmp_path, path) == 0) return true;
  unlink(tmp_path);
  return false;
}

static VALUE bs_archive_invalidate(VALUE self);

#ifdef _WIN32
/* Windows can't replace a file this process still has open, even with FILE_SHARE_DELETE.
 * Closed archives are mapped again on their next use. */
static void
bs_archive_release_path(struct bs_archive *archive)
{
  bs_archive_close(archive);
  rb_len_t len = RARRAY_LEN(recent_archives);
  for (rb_len_t index = 0; index < len; index++) {
    struct bs_archive *other = bs_archive_get(RARRAY_AREF(recent_archives, index));
    if (RTEST(rb_str_equal(other->path, archive->path))) bs_archive_close(other);
  }
}
#endif

/* Atomically replaces the archive with `entries`, a Hash of source path to entry
 * (a cache key followed by its data). Returns whether it was written. */
static VALUE
bs_archive_write(VALUE self, VALUE entries_v)
{
  Check_Type(entries_v, T_HASH);
  struct bs_archive *archive = bs_archive_get(self);

  struct bs_archive_write_state state = {.prefix_len = archive->prefix_len};
  rb_hash_foreach(entries_v, bs_archive_size_i, (VALUE)&state);
  size_t count = RHASH_SIZE(entries_v);
  if (state.strings_size > UINT32_MAX) return Qfalse;

  uint64_t index_offset = sizeof(struct bs_archive_header);
  uint64_t strings_offset = index_offset + count * sizeof(struct bs_archive_index_entry);
  uint64_t entries_offset = strings_offset + state.strings_size;
  uint64_t size = entries_offset + state.data_size;

  VALUE tmp_path_v = rb_str_plus(archive->path, rb_str_new_cstr(".tmp.XXXXXX"));
  VALUE buffer_v = rb_str_buf_new(size);
  VALUE sorted_v;
  state.entries = ALLOCV_N(struct bs_archive_write_entry, sorted_v, count);

  /* Nothing is allocated from here on, so the collected strings can't be moved by GC. */
  rb_hash_foreach(entries_v, bs_archive_collect_i, (VALUE)&state);
  qsort(state.entries, count, sizeof(struct bs_archive_write_entry), bs_archive_write_entry_cmp);

  char *buffer = RSTRING_PTR(buffer_v);
  struct bs_archive_header header = {
    .version = bootsnap_cache_version,
    .count = (uint32_t)count,
    .entries_offset = entries_offset,
    .size = size,
  };
  memcpy(buffer, &header, sizeof(header));

  uint32_t path_offset = 0;
  uint64_t entry_offset = entries_offset;
  for (size_t i = 0; i < count; i++) {
    const struct bs_archive_write_entry *entry = &state.entries[i];
    uint32_t path_len = (uint32_t)entry->rel_len;
    uint64_t entry_size = RSTRING_LEN(entry->data);
    struct bs_archive_index_entry index_entry = {
      .hash = entry->hash,
      .entry_offset = entry_offset,
      .entry_size = entry_size,
      .path_offset = path_offset,
      .path_len = path_len,
    };
    memcpy(buffer + index_offset + i * sizeof(index_entry), &index_entry, sizeof(index_entry));
    memcpy(buffer + strings_offset + path_offset, entry->rel, path_len);
    memcpy(buffer + entry_offset, RSTRING_PTR(entry->data), entry_size);
    path_offset += path_len;
    entry_offset += entry_size;
  }
  ALLOCV_END(sorted_v);
  rb_str_set_len(buffer_v, size);
  RB_GC_GUARD(entries_v);

#ifdef _WIN32
  bs_archive_release_path(archive);
#endif
  if (!bs_archive_write_file(RSTRING_PTR(tmp_path_v), RSTRING_PTR(archive->path), buffer, size)) return Qfalse;
  bs_archive_invalidate(self);
  return Qtrue;
}

/* Compiles `path` into an archive entry (cache key followed by the data), or nil
 * when it can't be read. Files that can't be cached get an entry without data, so
 * that the archive isn't rebuilt every time they're loaded. */
static VALUE
bs_rb_compile_entry(VALUE self, VALUE path_v, VALUE handler)
{
  FilePathValue(path_v);

  struct bs_cache_key key;
  struct stat statbuf;
  const char *errno_provenance = NULL;
  int fd = open_current_file(RSTRING_PTR(path_v), &key, &statbuf, &errno_provenance);
  if (fd < 0) return Qnil;
  VALUE input_data = bs_read_contents(fd, key.size, &errno_provenance);
  close(fd);
  if (input_data == Qfalse) return Qnil;

  VALUE storage_data;
  if (bs_input_to_storage(handler, Qnil, input_data, path_v, &storage_data)) {
    rb_set_errinfo(Qnil);
    storage_data = Qnil;
  }
  rb_len_t data_size = RB_TYPE_P(storage_data, T_STRING) ? RSTRING_LEN(storage_data) : 0;

  bs_cache_key_digest(&key, input_data);
  key.data_size = (uint32_t)data_size;
  VALUE entry = rb_str_buf_new(KEY_SIZE + data_size);
  rb_str_cat(entry, (const char *)&key, KEY_SIZE);
  if (data_size) rb_str_cat(entry, RSTRING_PTR(storage_data), data_size);
  bs_instrumentation(sym_miss, path_v);
  return entry;
}

static VALUE
bs_rb_archive_hash(VALUE self, VALUE str)
{
  Check_Type(str, T_STRING);
  return ULL2NUM(fnv1a_64_str(str));
}

/* Makes the archive be read again on next use. */
static VALUE
bs_archive_invalidate(VALUE self)
{
  bs_archive_reset(self, bs_archive_get(self), false);
  return Qnil;
}

static VALUE
bs_archive_revalidated_p(VALUE self)
{
  return bs_archive_get(self)->revalidated ? Qtrue : Qfalse;
}

static VALUE
bs_archive_release_all(VALUE klass)
{
  rb_len_t len = RARRAY_LEN(recent_archives);
  for (rb_len_t index = 0; index < len; index++) {
    bs_archive_close(bs_archive_get(RARRAY_AREF(recent_archives, index)));
  }
  rb_ary_clear(recent_archives);
  return Qnil;
}

static void
bs_archives_init(VALUE compile_cache, VALUE native)
{
  recent_archives = rb_ary_new_capa(ARCHIVE_RECENT + 1);
  rb_gc_register_mark_object(recent_archives);

  rb_cArchive = rb_define_class_under(compile_cache, "Archive", rb_cObject);
  rb_define_alloc_func(rb_cArchive, bs_archive_alloc);
  rb_define_private_method(rb_cArchive, "setup", bs_archive_setup, 2);
  rb_define_method(rb_cArchive, "fetch", bs_archive_fetch, 4);
  rb_define_private_method(rb_cArchive, "fresh_entry", bs_archive_fresh_entry, 1);
  rb_define_private_method(rb_cArchive, "entry_count", bs_archive_entry_count, 0);
  rb_define_private_method(rb_cArchive, "entries", bs_archive_entries, 0);
  rb_define_method(rb_cArchive, "write", bs_archive_write, 1);
  rb_define_method(rb_cArchive, "invalidate", bs_archive_invalidate, 0);
  rb_define_method(rb_cArchive, "revalidated?", bs_archive_revalidated_p, 0);
  rb_define_singleton_method(rb_cArchive, "release_all", bs_archive_release_all, 0);

  rb_define_module_function(native, "archive_hash", bs_rb_archive_hash, 1);
  rb_define_module_function(native, "compile_entry", bs_rb_compile_entry, 2);
}
