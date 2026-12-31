# Security Policy

## Reporting a vulnerability

Please report vulnerabilities privately through
[GitHub security advisories](https://github.com/rails/bootsnap/security/advisories/new), not through public issues.

Before reporting, please check that the issue is in scope according to the security model below.

## Supported versions

Only the latest release receives security fixes.

## Security model

Bootsnap is a cache for files the application loads anyway: Ruby sources, YAML and JSON files, and the
locations of the features in the load path. It trusts the same things the application does, plus the
directory it stores its caches in.

### Trusted inputs

- The source files bootsnap caches, the load path, the Ruby interpreter and the installed gems.
- The environment and the configuration passed to `Bootsnap.setup`, e.g. `BOOTSNAP_CACHE_DIR`.
- **The cache directory and its contents.** Cache entries contain compiled Ruby code and serialized data that
  are executed or deserialized when loaded, and the load path cache decides which file `require` loads.
  Anyone able to write to the cache directory is able to run code as the user running the application.

It is the responsibility of whoever deploys the application to ensure the cache directory isn't writable by
users who couldn't already modify the application. See
[Cache directory permissions](README.md#cache-directory-permissions).

### Ownership check

As a safeguard against misconfigured permissions, bootsnap ignores cache entries that aren't owned by the
current user, root, or the owner of the corresponding source file. This check is defense in depth, not a
security boundary: bootsnap does not attempt to protect against a user who can create, replace, rename or
delete files in the cache directory.

### Out of scope

The following are not considered vulnerabilities:

- Code execution, denial of service (crashes, hangs, exceptions, slow boots) or any other behavior that requires
  write access to the cache directory or any of its subdirectories, whether or not the ownership check applies.
- Issues that require write access to the source files, the load path, the installed gems or the environment.
- Cache directories that are group or world-writable because of the umask or the location chosen by the user.

Bootsnap detects cache entries that are stale, truncated or written by another version, and recompiles them.
It doesn't validate the contents of the cache files it trusts any further: like the compiled code they contain,
they are assumed to be well formed. Crashes or hangs caused by malformed cache files aren't considered bugs.

### In scope

For example:

- Bootsnap writing to files or directories outside of the cache directory.
- Bootsnap creating cache files or directories that are writable by other users despite a restrictive umask.
