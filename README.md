# LuckyRouter

[![API Documentation Website](https://img.shields.io/website?down_color=red&down_message=Offline&label=API%20Documentation&up_message=Online&url=https%3A%2F%2Fluckyframework.github.io%2Flucky_router%2F)](https://luckyframework.github.io/lucky_router)

A library for routing HTTP request with Crystal

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  lucky_router:
    github: luckyframework/lucky_router
```

## Usage

```crystal
require "lucky_router"

router = LuckyRouter::Matcher(Symbol).new

router.add("get", "/users", :index)
router.add("delete", "/users/:id", :delete)

router.match("get", "/users").payload # :index
router.match("get", "/users").params # {} of String => String
router.match("delete", "/users/1").payload # :delete
router.match("delete", "/users/1").params # {"id" => "1"}
router.match("get", "/missing_route").payload # nil
```

## Matching without parameters

When only the payload is needed, `match_payload` skips the parameter hash and
capture strings:

```crystal
router.match_payload("delete", "/users/1") # :delete
router.match_payload("get", "/missing")  # nil
```

The live matcher's `match` and `match!` return a separate mutable parameter hash
for every successful request. Matching methods are case-sensitive. Registering
a GET route also registers the lowercase `head` alias.

## Compiling registered routes

Applications that finish registering routes before serving requests can opt into
a compiled snapshot:

```crystal
compiled = router.compile
match = compiled.match!("delete", "/users/1")
match.params["id"]        # "1"
match.params["missing"]?  # nil
match.params.to_h         # {"id" => "1"}
compiled.match_payload("get", "/users") # :index
```

Compiled lookups return a `CompiledMatch` with read-only `CompiledParams`.
Parameters support hash-style lookup, `fetch`, and iteration. Some matches
copy a value only when it is first read, and keep the request path (at most
255 bytes) until then. These are matches on an unescaped indexed path with
two distinct parameters, one of which may be a glob, or with more than two
and no glob. Reading `size`, `keys` or `has_key?` never copies values. Use
`params.to_h` when an API requires a `Hash(String, String)` or you need a
mutable copy.

Snapshots index the exact static paths of every request method in one flat
byte table, compress literal prefixes into single comparisons, probe wide
static levels through the same kind of table, and exclude dynamic siblings
that cannot handle the requested method. They preserve route precedence,
capture names, optional arguments, globs, URI decoding, and trailing slash
behavior. Compilation takes extra time and memory; the original matcher keeps
its live route tree and has no static-index lookup overhead.

A snapshot retains the routes and payload references present when it was built.
Call `router.compile` again after adding routes or mutating the public fragment
containers. Updating a payload object's contents is visible through either
matcher because the payload object is shared.

Frameworks with their own static lookup can use `router.compile(static_index: false)`
to avoid a duplicate index and its probe. All routes, including static and
encoded static paths, remain available through the compact trie. The default
keeps the exact static index enabled.

A snapshot also picks a SIMD kernel for the CPU it is running on (SSE2, AVX2
or AVX-512 on x86-64, NEON on ARM64) and uses it to find every segment
boundary of a request path in one pass. Knowing them, a lookup does not walk
the route tree: routes are grouped by shape (segment count and which segments
are dynamic), and one hash of the path's static segments and one table probe
decide a whole group. Results are the same on every tier, and the same as the
live router's. Other architectures, paths over 255 bytes or 64 segments, and
route tables with many shapes for one segment count use the scalar walk. Set
`LUCKY_ROUTER_SIMD=scalar` (or `sse2`, `avx2` on x86-64) to cap the tier for a
process, or pass `router.compile(simd: :scalar)` for one snapshot;
`snapshot.simd` reports the tier in use.

See [performance measurements and tradeoffs](benchmarks/README.md) for the
benchmark commands and the alternatives evaluated.

## Contributing

1. Fork it ( https://github.com/luckyframework/lucky_router/fork )
2. Create your feature branch (git checkout -b my-new-feature)
3. Make your changes
4. Run `./bin/test` to run the specs, build shards, and check formatting
5. Commit your changes (git commit -am 'Add some feature')
6. Push to the branch (git push origin my-new-feature)
7. Create a new Pull Request

## Contributors

- [paulcsmith](https://github.com/paulcsmith) Paul Smith - creator, maintainer
