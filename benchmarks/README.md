# Router performance

Run the release harness with a quiet CPU:

```sh
crystal build benchmarks/performance.cr --release -o /tmp/router-performance
/tmp/router-performance > /tmp/router-performance.jsonl
```

The harness warms each case, measures seven samples, and reports median
nanoseconds and GC-allocated bytes per operation. Request cases perform one
lookup per operation; registration cases build an entire 100-route or 20-route
router; enumeration returns all routes in a 100-route router. Checksums consume
results and guard against differences between revisions. `BENCH_ITERATIONS` and
`BENCH_SAMPLES` can override the request count and sample count. Compile and run
the *same harness* against both revisions, then compare:

```sh
python3 benchmarks/compare.py /tmp/base.jsonl /tmp/pr.jsonl
```

CI uses the PR harness for both the base and head. The job summary and downloadable
artifact include all timings and allocation counts, flag time regressions above
15% and allocation increases, and fail comparison when existing result checksums
or benchmark cases differ. Timings from shared CI runners are review signals.

## SIMD path indexing

On x86-64 a compiled snapshot selects a kernel when it is built, from CPUID
and the register state the OS saves: SSE2, AVX2, or AVX-512BW/VL in its
256-bit form. On ARM64 it uses NEON, which every such CPU has. The kernel
scans a whole path once, writes one bit per slash into a 256-bit index and
reports whether the path has a percent sign.

A lookup builds the index for a path of 4 to 255 bytes, after the exact
static index has missed, and only in a snapshot that has a dynamic segment or
a glob. Exact static hits therefore do the same work as before. Shorter and
longer paths take the scalar walk, as do other architectures.

NEON has no instruction that packs a comparison into one bit per byte, so its
kernel keeps one distinct bit of each matching byte and folds neighbouring
bytes together with pairwise adds. It scans in 16, 32 or 64-byte blocks
chosen by the path's length, and the last block overlaps the one before it
instead of reading past the path. A path under 16 bytes is read as the 16
bytes that end where it ends, which starts inside the String's own header.

Compiled walks hand literal comparisons of 64 bytes or more to libc, which
selects a vectorized implementation for the CPU. Shorter literals keep the
inline eight-byte loop.

`LUCKY_ROUTER_SIMD` caps the tier, so one binary can compare them:

```sh
crystal build benchmarks/performance.cr --release -o /tmp/router-performance
LUCKY_ROUTER_SIMD=scalar /tmp/router-performance > /tmp/router-scalar.jsonl
/tmp/router-performance > /tmp/router-simd.jsonl
python3 benchmarks/compare.py /tmp/router-scalar.jsonl /tmp/router-simd.jsonl
```

The x86-64 results below are for the first design, in which the index only
replaced the byte loop that finds the next slash during the trie walk. Shape
tables have not been timed on x86-64 outside the CI benchmark job.

Local results in ns/op on a Ryzen AI 9 HX 375 running Linux with Crystal
1.22.0. "Before" is the previous release. Each figure is the median of six
runs in alternating order on one CPU, with five samples of 100,000 requests
per run. Differences under about 1 ns are within the noise between runs.

| Compiled lookup | Before | SSE2 | AVX2 | AVX-512 |
|---|---:|---:|---:|---:|
| REST route, UUID id, `match_payload` | 54.8 | 44.0 | 43.2 | 42.3 |
| REST route, UUID id, captures | 109.0 | 91.7 | 91.5 | 92.1 |
| REST route, short id, `match_payload` | 49.5 | 45.3 | 45.1 | 44.3 |
| REST route, short id, captures | 86.5 | 75.2 | 76.0 | 76.7 |
| REST miss after the resource | 20.9 | 19.2 | 18.8 | 17.8 |
| REST exact static hit | 8.4 | 8.5 | 8.4 | 8.2 |
| One capture | 34.3 | 34.8 | 35.0 | 34.8 |
| Two captures | 53.7 | 54.4 | 55.5 | 53.7 |
| Encoded capture | 45.5 | 45.3 | 45.7 | 45.4 |
| Encoded glob | 52.6 | 53.3 | 53.6 | 52.9 |
| Early miss | 10.7 | 11.0 | 10.9 | 11.0 |
| 24-byte compressed prefix | 5.6 | 6.0 | 5.8 | 5.9 |
| 256-byte compressed prefix | 14.1 | 6.7 | 6.8 | 6.7 |
| 256-byte indexed path | 44.8 | 34.3 | 34.1 | 34.3 |
| Mixed traffic | 77.6 | 76.2 | 77.6 | 76.2 |

Routes with long or several dynamic segments gain the most, because the
scalar scanner's loop exits are hard to predict when segment lengths vary.
The prefix cases disable the static index to isolate the trie. The wider
tiers add little over SSE2 because most paths fit in a few 16-byte blocks.

### Shape tables

The first design gained little on ARM64 (one capture: 28.9 ns on both sides)
because finding slashes was not what a lookup waits for. A walk from the root
visits one node per segment, and each visit waits on the loads of the one
before: routing the 9-byte `/users/42` took about 17 ns. With every boundary
known before matching starts, a route no longer has to be found one level at
a time.

A snapshot lists its routes in the order the walk would try them: a node's
own payload, its static children, its dynamic children in insertion order,
then its glob. It groups them by shape, which is whether the route ends in a
glob, how many segments it has and which of those are dynamic. Within a
group a route is identified by its static segments and its method, so each
group is one open-addressed table keyed by those bytes. A lookup counts the
path's segments, takes the groups for that count, and for each hashes the
path's bytes at the group's static positions and probes once. The code is in
`src/lucky_router/shape_index.cr`.

- **Priority.** Groups are probed in order and the first hit wins. A route
  joins an earlier group of its shape only when no route in a later group
  could match the same path, so the answer is the walk's.
- **Misses.** A path that matches no group matches no route, so a miss is
  final without a walk.
- **Limits.** A segment count with more than 8 groups, a path with more than
  64 segments, and a snapshot whose routes are all static are left to the
  walk. Static routes stay in the exact static index and are not duplicated.
- **Escapes.** A path with a percent sign is segmented by a scalar pass that
  skips the two bytes after each one, as the walk's scanner does. An escaped
  segment at a static position is compared decoded against the snapshot's
  literals, and only a possible match falls back to the walk. Up to 16
  percent signs are handled this way.
- **Globs.** When the segments before a path's first escape already identify
  a glob that no other route overlaps, the rest of the path is not segmented.

Method names are also compared inline rather than with `String#==`, which
calls libc whenever the request's method is not the same object as the
registered one.

Apple M4 Pro, macOS, Crystal 1.22.1, ns/op. "Before" is the previous release
and "Prefix jumps" is an earlier design of this change, described with the
other alternatives below. Each figure
is the median of nine runs in alternating order, with five samples of
100,000 requests per run. Differences under about 1 ns are within the noise
between runs.

| Compiled lookup | Before | Prefix jumps | Shape tables |
|---|---:|---:|---:|
| REST route, UUID id, `match_payload` | 58.4 | 30.9 | 21.3 |
| REST route, UUID id, captures | 91.0 | 63.2 | 54.5 |
| REST route, short id, `match_payload` | 55.2 | 32.3 | 22.2 |
| REST route, short id, captures | 77.9 | 51.5 | 48.2 |
| REST miss after the resource | 25.5 | 21.9 | 16.4 |
| REST exact static hit | 10.7 | 9.0 | 9.4 |
| One capture | 31.4 | 32.4 | 25.6 |
| Two captures | 47.4 | 42.3 | 38.4 |
| Optional segment | 31.9 | 33.2 | 25.0 |
| Glob | 35.3 | 31.0 | 32.7 |
| Encoded capture | 40.2 | 39.0 | 38.3 |
| Encoded glob | 52.4 | 54.4 | 52.4 |
| Early miss | 11.8 | 12.2 | 11.1 |
| Late miss | 25.0 | 22.1 | 11.6 |
| 20 captures | 455.3 | 448.8 | 389.0 |
| Dynamic backtracking | 36.0 | 36.1 | 33.1 |
| 24-byte compressed prefix | 7.6 | 6.5 | 6.4 |
| 256-byte compressed prefix | 15.7 | 11.3 | 11.5 |
| Mixed traffic | 63.6 | 61.7 | 59.0 |

Outside the harness, an escaped id on a five-segment REST route takes 32 ns
with `match_payload` against 81 before.

What is left on routes with captures is mostly allocation. `match` copies
each capture into a new String, which costs about 0.37 ns per byte
allocated: routing the 20-capture path takes about 27 ns of its 389.

The encoded glob case is level rather than faster. Its route is two segments
deep, and the walk never reads the escaped tail either.

The `/healthz` `match_payload` case reads 8.8 ns against 7.5 in the harness
while its `match` twin improves from 7.9 to 7.1. The lookup is an exact
static hit, which this change does not touch, and with a fixed path string
it measures 5.5 to 6.9 ns against 7.0 to 7.2. Unrelated code in the same
binary moves this case by up to 2 ns, so the harness figure comes from the
loop around the lookup rather than the lookup.

Building a snapshot takes longer, and a large one retains more:

| Routes | Before | Shape tables |
|---:|---:|---:|
| 250 | 0.08 ms | 0.43 ms |
| 2,500 | 0.58 ms | 2.8 ms |
| 10,000 | 2.65 ms, 7 MB | 11 ms, 14 MB |

Alternatives measured and not kept:

- Using the index only to find the next slash during the walk. This was the
  first design, and is what the x86-64 table above measures.
- Prefix jumps: a table of the static prefixes that end where a node has a
  dynamic child or a glob, so that one probe replaces the walk from the root
  to that node, with the indexed walk below it. The middle column above.
  Routes that start with a dynamic segment gained nothing, short and encoded
  paths took the scalar walk through one more branch, and mixed traffic was
  level.
- Sending every path with a percent sign to the walk. Encoded captures and
  globs were then 1 to 4 ns slower than before.
- Recording escapes in the index so encoded paths could use it. The larger
  index slowed every indexed lookup.
- Comparing literals of 16 to 63 bytes with SSE2 inline assembly or 128-bit
  integer compares. Both were slower on exact static hits of varying length.
- An eight-byte SWAR index for targets without a kernel. It was slower than
  the scalar walk.
- Laying the trie out in arrays: node, edge and payload records in
  contiguous runs, methods resolved once to a bit, segments compared as
  eight-byte integers and collision-free probe tables. On its own it was no
  faster than the node objects (37.5 against 36.0 ns on the UUID route).
- Resolving the request's method once to the snapshot's own String object so
  that nodes compare pointers. Dynamic routes gained, but every lookup paid
  for the resolution, and exact static hits lost 0.5 to 1.7 ns.

## Implemented changes

| Audit candidate | Implementation |
|---|---|
| Repeated capture-name allocation | `PathPart#name` is computed once at registration; equality and hashing still depend on the original part. |
| Eager path splitting and 16-segment heap cliff | `Fragment#find_path_match` walks borrowed byte views and copies only successful captures. |
| Single static-child lookup | Compare the sole literal directly, reading the live Hash each time. |
| Repeated scanning during dynamic backtracking | Sibling traversal reuses a parsed lookahead segment without allocating a cache. |
| Glob concatenation | `PathSegment.glob_value` copies or decodes the suffix once. |
| Segment comparison through `Slice#[]` and `memcmp` | `PathSegment` scans with a raw pointer and wrapping arithmetic, and compares literals a word at a time. Profiling showed the sub-slice call and libc `memcmp` at 30–45% of traversal time for short segments. |
| One call frame per static level | `Fragment#find_path_match` loops through levels that have no dynamic siblings or glob, since a static mismatch there is a miss. Levels that could backtrack still recurse, so precedence is unchanged. |
| Encoded intermediate strings | `PathReader.decode_range` writes decoded bytes into one bounded string allocation. Decoding is deferred where no static lookup requires it. |
| Capture-hash resizing | Snapshots preallocate hashes for more than eight known distinct captures; the live matcher keeps mutable-tree compatibility. |
| Empty parameter hashes | Existing `Match` ownership is preserved. The additive `match_payload` API skips parameter hashes and capture strings. |
| Static-route indexing | Opt-in `Matcher#compile` returns a snapshot with an exact static index. |
| Excessive trie objects | Live fragments lazily allocate their mutable containers; snapshots compress literal runs. |
| Unnecessary dynamic branches | Snapshots group siblings by reachable method while keeping insertion order and capture names. |
| Optional-route registration | One ordered scan per variant replaces intermediate index slices and repeated membership tests; routes without optionals have a direct path. |
| Duplicate-key normalization | Canonical parts stream into one string builder, and methods are lowercased once per registration. |
| Route enumeration | `Fragment#each_route` reuses one DFS path stack. `collect_routes` copies only emitted paths and `list_routes` formats directly from the stack. |
| Generic hashing in snapshot lookups | The exact static index is one open-addressed byte table per method instead of a `Hash` keyed by `{method, path}`. Probes hash the borrowed path a word at a time with an unseeded hash, reject unregistered lengths before hashing, and compare 32-bit tags before bytes. Requests cannot insert keys, so probe lengths are fixed when the snapshot is built. |
| Segment-by-segment compressed prefixes | Snapshot prefixes without `/`, `%`, or a final empty literal are joined and matched with one byte comparison and a boundary check. Escaped input that might decode to the literal falls back to segment comparison. |
| Hash probes at snapshot branch levels | Levels with up to eight static children compare literals in order; wider levels use a byte table. Request methods at terminals, dynamic sibling groups, and globs use a short scan, switching to a `Hash` beyond eight methods. |
| Hidden benchmark regressions | Per-case timings, misses, deep paths, encoded paths, mixed traffic, registration, enumeration, allocation counts, and result checksums replace the batch-only CI comparison. |

## Compatibility decisions

An automatic static cache on the live matcher would go stale when callers mutate
`root.static_parts`, `dynamic_parts`, `glob_part`, or `method_to_payload`. Indexing
and compression therefore require an explicitly created snapshot. Snapshots add
an index probe before dynamic traversal and use additional memory; benchmark the
actual workload before choosing them.

Dynamic siblings with different parameter names are not merged. Their order can
change the selected route even when their structural prefixes look identical.
For example, registering `/:a/:tail/x` before `/:b/fixed/:tail` makes the first
route win for `/foo/fixed/x`. Merging those prefixes and applying static precedence
would select the second route. Reusing lookahead and filtering by method preserve
that behavior without rebuilding dispatch priority rules.

Reserving hash capacity for one or two captures increased allocations: Crystal
reserves at least eight entries, whereas incremental growth starts at four.
Snapshots therefore reserve only when more than eight distinct captures are
known. Live matches retain incremental growth because leaves can be shared and
changed through the public route containers.

Two follow-up candidates were measured and rejected. Keying the snapshot's
`Hash` static index by path instead of `{method, path}` halves its entries, which
keeps small route tables under Crystal's 16-entry linear-scan threshold and made
every probe slower. (The later byte tables are a different structure: a table is
selected by method and then probed by path, with no linear-scan threshold.) Splitting the snapshot node walk into the live matcher's
`find_path`/`find_segment` shape was neutral overall, so the snapshot keeps its
single walk.

A shared empty hash or lazy `Match#params` would change mutable ownership or the
aliasing of copied `Match` structs. The existing API retains a fresh hash; callers
that do not need captures can use `match_payload` instead.

Malformed escapes, literal `+`, raw bytes, decoded slashes, internal empty
segments, and the historical percent scanner's delimiter skipping are preserved.
The decoder's output buffer is bounded by the input byte count. A deterministic
spec compares streaming and snapshot traversal with the public segment-array
Fragment API; an additional external run compared 100,000 generated paths with
the unchanged baseline implementation.

## Measurements

The baseline
is upstream `9959945af37f5215b2d3528e9b2525739de93894` (0.6.2), using Crystal 1.21.0
in release mode on an Apple M4 Pro. These numbers describe this workload and
machine, rather than universal performance guarantees.

Existing `Matcher#match` API (nanoseconds and allocated bytes per operation):

| Case | Baseline ns/op | PR ns/op | Baseline bytes | PR bytes |
|---|---:|---:|---:|---:|
| static one | 61.4 | 34.2 | 96 | 64 |
| static five | 120.9 | 42.9 | 144 | 64 |
| one capture | 155.1 | 97.9 | 240 | 192 |
| two captures | 229.4 | 124.5 | 320 | 208 |
| optional | 173.4 | 100.7 | 272 | 192 |
| glob | 323.0 | 109.1 | 560 | 208 |
| encoded capture | 237.1 | 107.3 | 464 | 208 |
| encoded glob | 470.7 | 122.8 | 976 | 208 |
| early miss | 124.9 | 11.8 | 160 | 0 |
| late miss | 120.3 | 27.6 | 128 | 0 |
| 16 segments | 360.0 | 77.9 | 400 | 64 |
| 17 segments | 506.8 | 80.6 | 736 | 64 |
| 100 segments | 3284.7 | 363.3 | 5344 | 64 |
| 20 captures | 1692.7 | 978.5 | 3264 | 2432 |
| wrong method | 98.7 | 25.7 | 96 | 0 |
| mixed | 601.2 | 167.1 | 936 | 283 |
| registration | 97743.8 | 69290.8 | 223511 | 152926 |
| optional registration | 47358.8 | 33397.1 | 101792 | 78560 |
| enumeration | 145340.5 | 21545.8 | 344832 | 60592 |
| dynamic backtracking | 685.9 | 360.4 | 272 | 208 |
| dynamic miss | 435.6 | 256.7 | 64 | 0 |
| method backtracking | 682.5 | 348.3 | 272 | 208 |
| method miss | 608.2 | 299.3 | 64 | 0 |

Optional snapshot compared with the live matcher in the same binary:

| Case | Live ns/op | Snapshot ns/op | Live bytes | Snapshot bytes |
|---|---:|---:|---:|---:|
| static one | 34.2 | 28.2 | 64 | 64 |
| static five | 42.9 | 27.4 | 64 | 64 |
| one capture | 97.9 | 89.0 | 192 | 192 |
| two captures | 124.5 | 113.2 | 208 | 208 |
| glob | 109.1 | 97.9 | 208 | 208 |
| encoded capture | 107.3 | 100.5 | 208 | 208 |
| early miss | 11.8 | 15.3 | 0 | 0 |
| late miss | 27.6 | 31.0 | 0 | 0 |
| 17 segments | 80.6 | 31.8 | 64 | 64 |
| 100 segments | 363.3 | 74.0 | 64 | 64 |
| 20 captures | 978.5 | 838.9 | 2432 | 1664 |
| mixed | 167.1 | 122.1 | 283 | 229 |
| dynamic backtracking | 360.4 | 305.3 | 208 | 208 |
| dynamic miss | 256.7 | 213.2 | 0 | 0 |
| method backtracking | 348.3 | 86.7 | 208 | 208 |
| method miss | 299.3 | 10.7 | 0 | 0 |

The snapshot improves static/deep and method-filtered workloads substantially,
but its early/late miss timings can be slightly slower because of the extra
index probe. The live matcher avoids that tradeoff. The payload-only API
allocated zero bytes in all request fixtures here, including encoded dynamic
and glob paths without competing static children. Encoded static comparisons
can still require a decoded string.

## ActionController integration

ActionController 9.0.0 passed all 274 specs with this branch substituted through
`CRYSTAL_PATH`. These figures were taken before the segment-comparison and
static-chain follow-up above, so they understate the current dynamic dispatch gain. Its existing `warmed_dispatch.cr` harness was built against the
original LuckyRouter baseline and this branch, then run base/PR/PR/base with no
other builds or tests running. Each case uses 15 samples of 100,000 requests
after warmup. The table averages the two per-process medians:

| Handler operation | Baseline ns/request | PR ns/request | Baseline bytes | PR bytes |
|---|---:|---:|---:|---:|
| single static | 343.8 | 343.4 | 976 | 976 |
| single dynamic | 403.6 | 395.9 | 1200 | 1184 |
| single nested | 503.0 | 468.7 | 1408 | 1360 |
| single base accessor | 333.7 | 332.2 | 976 | 976 |
| mounted static | 339.0 | 340.2 | 976 | 976 |
| mounted dynamic | 409.8 | 400.2 | 1200 | 1184 |
| mounted nested | 512.0 | 486.8 | 1424 | 1376 |
| mounted base accessor | 339.5 | 344.6 | 976 | 976 |

Static/base-accessor differences are within about 1.5% in these runs, with
unchanged allocation counts. Dynamic dispatch improves about 2–7% and removes
16–48 bytes per request. These fixtures show no material warmed single-handler
or declarative-mount regression; they do not cover every application workload.

## Snapshot static tables

These figures compare `main` (`c11f382`) with the static-table change, using the
same harness for both, built with Crystal 1.22.0 in release mode on x86-64 Linux
(WSL2). Each value averages two interleaved base/PR runs. The `api_*` fixture
has 25 resources behind `/api/engine/v2`, eight routes each, rotates through
every resource, and uses a method string built at runtime. `trie_*` rows use
`compile(static_index: false)`.

| Case | Base ns/op | PR ns/op | Change |
|---|---:|---:|---:|
| compiled static one | 8.4 | 5.0 | -40% |
| compiled static five | 9.7 | 6.5 | -32% |
| compiled early miss | 21.2 | 12.6 | -41% |
| compiled late miss | 39.1 | 26.0 | -34% |
| compiled 17 segments | 15.1 | 11.0 | -28% |
| compiled one capture | 87.5 | 70.6 | -19% |
| compiled 20 captures | 2757.9 | 2219.4 | -20% |
| compiled mixed | 249.6 | 201.5 | -19% |
| compiled dynamic miss | 25.6 | 12.3 | -52% |
| compiled API static (payload) | 12.9 | 7.9 | -39% |
| compiled API static deep (payload) | 13.9 | 9.6 | -31% |
| compiled API dynamic (payload) | 72.2 | 48.5 | -33% |
| compiled API miss (payload) | 30.8 | 19.9 | -35% |
| compiled API short (payload) | 11.2 | 5.7 | -49% |
| trie API static (payload) | 31.7 | 24.1 | -24% |
| trie API static deep (payload) | 40.5 | 29.7 | -27% |
| trie API dynamic (payload) | 56.7 | 41.6 | -27% |
| trie API miss (payload) | 29.1 | 17.8 | -39% |

Allocations are unchanged in every case. The live matcher does not use these
structures, and its timings stayed within run-to-run noise. The 100-method
snapshot cases were within noise after skipping an empty static index.

Levels with up to eight static children compare literals in order; wider
levels use a byte table. Scanning beats the table for small levels: using a
table at every level cost about 4 ns per lookup. At the 25-resource level the
table wins on misses: scanning all 25 made hits about 2 ns faster but nearly
doubled the cost of a miss. Limits from 4 to 16 were within noise of each
other on this fixture, so eight was picked to match the method lookup's limit.

