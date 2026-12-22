# :nodoc:
# Matches a request path against every dynamic route at once, for a path whose
# slashes a SIMD kernel has indexed.
#
# With every segment boundary known before matching starts, a route no longer
# has to be found one trie level at a time. Routes are grouped by shape: how
# many segments they have and which of those are dynamic. Within a group, a
# route is identified by its static segments alone, so one hash of those bytes
# and one table probe decide whether any route of that shape matches. A REST
# table has a handful of shapes, and most paths have candidates in one or two.
#
# The trie's depth-first walk tries a static child, then dynamic children in
# insertion order, then a glob, and backtracks. Its answer is the first route
# in that order which matches. Groups are probed in an order that preserves
# this: see `plan`.
class LuckyRouter::ShapeIndex(T)
  # Paths with more segments than this take the trie walk.
  MAX_SEGMENTS = 64
  # As do paths whose segment count has more candidate groups than this.
  MAX_GROUPS = 8

  alias Slot = Tuple(String, Int32)
  alias Layout = Hash(String, Int32)
  # Entry `i + 1` is the offset just past segment `i`; entry 0 is -1, so that
  # every segment starts one past the entry before its end.
  alias Bounds = StaticArray(Int16, 66)

  # One method's route through the trie, in the walk's priority order.
  class Route(T)
    # A literal for a static segment, nil for a dynamic one.
    getter parts : Array(String?)
    getter glob : Slot?
    getter method : String
    getter payload : T
    getter layout : Layout?
    getter deferred_layout : Layout?
    # Dynamic segments and their capture slots, deepest first: the order in
    # which the walk records captures while unwinding.
    getter captures : Array(Tuple(Int32, Slot))
    # Whether the route ends in a glob, its segment count, and which of its
    # segments are dynamic.
    getter shape : {Bool, Int32, UInt64}
    # The number of segments before the glob, or in all.
    getter depth : Int32

    def initialize(@parts, slots : Array(Slot), @glob, @method, @payload, @layout)
      dynamic = [] of Int32
      @parts.each_with_index { |part, index| dynamic << index unless part }
      @captures = dynamic.zip(slots).reverse!
      @depth = @parts.size
      @shape = {!@glob.nil?, @parts.size, @parts.size <= MAX_SEGMENTS ? ~statics : 0_u64}
      @deferred_layout = @layout unless @glob
      # A pair can also share one block instead of copying two strings.
      # Keep the names in unwind order, including a terminal glob first.
      if slots.size + (@glob ? 1 : 0) == 2
        first = @glob || slots.last
        second = slots.first
        @deferred_layout = {first[0] => first[1], second[0] => second[1]} if first[1] != second[1]
      end
    end

    def static? : Bool
      @glob.nil? && @captures.empty?
    end

    # A clean path has no escape and its segments have no slash, so a literal
    # with either can only match a path that takes the trie walk.
    def indexable? : Bool
      @parts.size <= MAX_SEGMENTS && @parts.none? { |part| part && (part.includes?('/') || part.includes?('%')) }
    end

    def key : String
      @parts.compact.join('/')
    end

    def statics : UInt64
      mask = 0_u64
      @parts.each_with_index { |part, index| mask |= 1_u64 << index if part }
      mask
    end

    # Whether one path can match both routes.
    def overlaps?(other : Route(T)) : Bool
      Math.min(@parts.size, other.parts.size).times do |index|
        mine = @parts[index]
        theirs = other.parts[index]
        return false if mine && theirs && mine != theirs
      end
      true
    end
  end

  # A group while it is being put together.
  class Draft(T)
    getter routes : Array(Route(T))
    # The literals its routes have at each segment.
    @literals = [] of Set(String)

    def initialize(route : Route(T))
      @routes = [] of Route(T)
      self << route
    end

    def <<(route : Route(T)) : Nil
      @routes << route
      route.parts.each_with_index do |part, index|
        @literals << Set(String).new if index == @literals.size
        @literals[index] << part if part
      end
    end

    # Whether one path can match `route` and a route of this group. Most
    # routes differ from the whole group in some literal, which the sets
    # show without comparing route by route.
    def overlaps?(route : Route(T)) : Bool
      route.parts.each_with_index do |part, index|
        break if index == @literals.size
        literals = @literals[index]
        return false if part && !literals.empty? && !literals.includes?(part) && @routes.first.parts[index]?
      end
      @routes.any?(&.overlaps?(route))
    end
  end

  # An empty slot has a zero tag; the other fields are then never read.
  struct Entry(T)
    getter tag : UInt32
    getter key : String
    getter method : String
    getter payload : T
    getter route : Route(T)

    def initialize(@tag, @key, @method, @payload, @route)
    end
  end

  # Routes of one shape. `runs` holds the first and last segment of each run
  # of consecutive static segments.
  struct Group(T)
    getter entries : Pointer(Entry(T))
    getter mask : Int32
    getter runs : Pointer(UInt8)
    getter run_count : Int32
    # Bit `n` is set when segment `n` is static.
    getter statics : UInt64
    # For each segment, a bit for every length its literals have; bit 63
    # also covers longer ones.
    getter lengths : Pointer(UInt64)
    # The number of segments before the glob, or in all.
    getter depth : Int32

    def initialize(@entries, @mask, @runs, @run_count, @statics, @lengths, @depth)
    end
  end

  # The groups to probe, in order, for one segment count. A negative count
  # sends the path to the trie walk.
  struct Plan(T)
    getter groups : Pointer(Group(T))
    getter count : Int32
    # Bit `n` is set when segment `n` is static in a route that a path with
    # this many segments could match but that is in no group: one the static
    # index answers for.
    getter hidden : UInt64
    # The lengths of those routes' literals, as in a group.
    getter lengths : Pointer(UInt64)

    def initialize(@groups, @count, @hidden, @lengths)
    end
  end

  @plans : Pointer(Plan(T))
  # The last plan holds only globs, and serves every longer path.
  @last : Int32
  # Every static literal in the trie. An escaped segment that decodes to one
  # of them could match a route by a comparison this index does not make.
  @literals : StaticTable(Bool)
  # True when a literal has a slash or an escape of its own. Only an escaped
  # path can match such a route, so escaped paths are left to the walk.
  @strict : Bool

  # Groups of glob routes that no other route overlaps. A path that matches
  # the segments before one of these globs matches nothing else, whatever
  # follows them.
  @lone_globs : Slice(Group(T))
  # A bit for each byte that follows the leading slash of a path one of them
  # can match, so that most other paths never look at them.
  @lone_starts : StaticArray(UInt64, 4)

  def initialize(routes : Array(Route(T)), literals : Enumerable(String), skip_static : Bool)
    {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
      @direct = direct_entries(routes)
    {% end %}
    @literals = StaticTable(Bool).new(literals.map { |literal| {literal, true} })
    @strict = routes.any? { |route| route.parts.size <= MAX_SEGMENTS && !route.indexable? }
    @lone_globs, @lone_starts = lone_globs(routes)
    routes = routes.select(&.indexable?)
    @last = routes.max_of? { |route| route.glob ? route.parts.size : route.parts.size - 1 }.try(&.+ 2) || 0
    @last = Math.min(@last, MAX_SEGMENTS + 1)
    @plans = Pointer(Plan(T)).malloc(@last + 1)
    built = Hash(Array(UInt64), Group(T)).new
    (0..@last).each do |segments|
      candidates = routes.select { |route| route.glob ? route.parts.size < segments : route.parts.size == segments }
      hidden = [] of Route(T)
      hidden, candidates = candidates.partition(&.static?) if skip_static
      @plans[segments] = plan(candidates, hidden, built)
    end
  end

  private def lone_globs(routes : Array(Route(T))) : {Slice(Group(T)), StaticArray(UInt64, 4)}
    lone = routes.select do |glob|
      glob.glob && glob.indexable? && routes.none? do |route|
        # A route that ends at or before the glob's segments cannot match a
        # path that continues past them.
        (route.glob || route.depth > glob.depth) && route.parts != glob.parts && route.overlaps?(glob)
      end
    end
    starts = StaticArray(UInt64, 4).new(0_u64)
    lone.each do |glob|
      first = glob.parts[1]? if glob.parts[0]? == ""
      if first && !first.empty?
        starts[first.to_unsafe[0] >> 6] |= 1_u64 << (first.to_unsafe[0] & 63)
      else
        starts.fill(UInt64::MAX)
      end
    end
    groups = lone.group_by(&.shape).values.map { |group| build(group) }
    {Slice.new(groups.to_unsafe, groups.size), starts}
  end

  # Splits the candidates for one segment count into groups of one shape.
  #
  # Probing the groups in order must find the route the walk would. Two
  # routes only compete when one path can match both, so a route may join an
  # earlier group of its shape as long as no route in a later group overlaps
  # it; otherwise it starts a new group at the end. Routes in one group that
  # overlap have the same static segments and so the same key, where the
  # earlier one is kept.
  private def plan(candidates : Array(Route(T)), hidden : Array(Route(T)), built : Hash(Array(UInt64), Group(T))) : Plan(T)
    drafts = [] of Draft(T)
    candidates.each do |route|
      target = nil
      drafts.reverse_each do |draft|
        if draft.routes.first.shape == route.shape
          target = draft
          break
        end
        break if draft.overlaps?(route)
      end
      if target
        target << route
      else
        drafts << Draft(T).new(route)
      end
    end
    groups = drafts.map(&.routes)
    statics = hidden.reduce(0_u64) { |mask, route| mask | route.statics }
    return Plan(T).new(Pointer(Group(T)).null, -1, statics, lengths(hidden)) if groups.size > MAX_GROUPS

    pointer = Pointer(Group(T)).malloc(groups.size)
    groups.each_with_index do |group, index|
      pointer[index] = built[group.map(&.object_id)] ||= build(group)
    end
    Plan(T).new(pointer, groups.size, statics, lengths(hidden))
  end

  private def lengths(routes : Array(Route(T))) : Pointer(UInt64)
    lengths = Pointer(UInt64).malloc(routes.max_of?(&.parts.size) || 0)
    routes.each do |route|
      route.parts.each_with_index do |part, index|
        lengths[index] |= 1_u64 << Math.min(part.bytesize, 63) if part
      end
    end
    lengths
  end

  private def build(routes : Array(Route(T))) : Group(T)
    parts = routes.first.parts
    runs = [] of UInt8
    parts.each_with_index do |part, index|
      next unless part
      if index > 0 && parts[index - 1]
        runs[-1] = index.to_u8
      else
        runs << index.to_u8 << index.to_u8
      end
    end
    capacity = Math.pw2ceil(Math.max(routes.size * 2, 4))
    group = Group(T).new(Pointer(Entry(T)).malloc(capacity), capacity - 1, runs.to_unsafe, runs.size // 2, routes.first.statics, lengths(routes), routes.first.depth)
    routes.each do |route|
      # Hash a path this route matches, exactly as a lookup would.
      path = route.parts.join('/') { |part| part || "-" }
      bounds = uninitialized Bounds
      bounds[0] = -1_i16
      offset = 0
      route.parts.each_with_index do |part, index|
        offset += part ? part.bytesize : 1
        bounds[index + 1] = offset.to_i16
        offset += 1
      end
      hash, _ = signature(group, path.to_unsafe, bounds.to_unsafe, seed(route.method))
      key = route.key
      index = hash.to_i32! & group.mask
      taken = false
      until group.entries[index].tag == 0
        entry = group.entries[index]
        taken ||= entry.key == key && entry.method == route.method
        index = (index &+ 1) & group.mask
      end
      group.entries[index] = Entry(T).new(tag(hash), key, route.method, route.payload, route) unless taken
    end
    group
  end

  @[AlwaysInline]
  private def tag(hash : UInt64) : UInt32
    (hash >> 32).to_u32! | 1_u32
  end

  # Tells methods apart in a group's table. A match compares the whole name,
  # so this only has to differ between the few methods an application uses.
  @[AlwaysInline]
  private def seed(method : String) : UInt64
    size = method.bytesize
    return 0_u64 if size == 0
    bytes = method.to_unsafe
    bytes[0].to_u64! | bytes[size.unsafe_shr(1)].to_u64!.unsafe_shl(8) | bytes[size &- 1].to_u64!.unsafe_shl(16) | size.to_u64!.unsafe_shl(24)
  end

  # Segments are short, so overlapping reads compare one without a byte loop.
  @[AlwaysInline]
  private def same?(left : UInt8*, right : UInt8*, size : Int32) : Bool
    if size >= 8
      index = 0
      while index &+ 8 < size
        return false unless word(left + index) == word(right + index)
        index &+= 8
      end
      word(left + (size &- 8)) == word(right + (size &- 8))
    elsif size >= 4
      half(left) == half(right) && half(left + (size &- 4)) == half(right + (size &- 4))
    elsif size > 0
      left[0] == right[0] && left[size.unsafe_shr(1)] == right[size.unsafe_shr(1)] && left[size &- 1] == right[size &- 1]
    else
      true
    end
  end

  # Copies rather than casts the pointer: a path's bytes are not aligned.
  @[AlwaysInline]
  private def word(pointer : UInt8*) : UInt64
    word = uninitialized UInt64
    pointerof(word).as(UInt8*).copy_from(pointer, 8)
    word
  end

  @[AlwaysInline]
  private def half(pointer : UInt8*) : UInt32
    half = uninitialized UInt32
    pointerof(half).as(UInt8*).copy_from(pointer, 4)
    half
  end

  # The hash and total length of the path's bytes in the group's static runs.
  @[AlwaysInline]
  private def signature(group : Group(T), bytes : UInt8*, bounds : Int16*, hash : UInt64) : {UInt64, Int32}
    length = 0
    runs = group.runs
    stop = runs + group.run_count.unsafe_shl(1)
    while runs < stop
      start = bounds[runs[0]].to_i32! &+ 1
      size = bounds[runs[1].to_i32! &+ 1].to_i32! &- start
      hash = (hash ^ ByteHash.hash(bytes + start, size)).rotate_left(31) &* ByteHash::K0
      length &+= size
      runs += 2
    end
    {hash, length}
  end

  # Compares each run with the key's bytes at the same position. The key is
  # the route's literals joined by slashes and the caller has checked its
  # length, so the byte skipped between runs must be a slash: the key and the
  # path's runs otherwise have the same number of them.
  @[AlwaysInline]
  private def same_runs?(group : Group(T), bytes : UInt8*, bounds : Int16*, key : UInt8*) : Bool
    runs = group.runs
    stop = runs + group.run_count.unsafe_shl(1)
    while runs < stop
      start = bounds[runs[0]].to_i32! &+ 1
      size = bounds[runs[1].to_i32! &+ 1].to_i32! &- start
      return false unless same?(bytes + start, key, size)
      key += size &+ 1
      runs += 2
    end
    true
  end

  {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
    # A bucket with one terminal capture or glob can answer directly after
    # comparing the literal prefix and method. Empty buckets prove a miss.
    # Collisions and ambiguous prefixes leave the normal shape plan in charge.
    DIRECT_SIZE = 128
    @direct = Pointer(Pointer(Entry(T))).null

    @[AlwaysInline]
    private def bucket(bytes : UInt8*, method : String) : Int32
      (bytes[0].to_i32! &* 37 ^ bytes[1] ^ method.to_unsafe[0]) & (DIRECT_SIZE - 1)
    end

    private def direct_entries(routes : Array(Route(T))) : Pointer(Pointer(Entry(T)))
      empty = Pointer(Pointer(Entry(T))).null
      buckets = Hash(Int32, Array(Route(T))).new { |hash, key| hash[key] = [] of Route(T) }
      # Only consult the table for / followed by two literal bytes.
      # A wildcard in either leading segment could match every bucket.
      routes.each do |route|
        return empty unless route.parts[0]? == ""
        next if route.depth == 1 && !route.glob
        first = route.parts[1]? || return empty
        next if first.bytesize < 2
        buckets[bucket(first.to_unsafe, route.method)] << route
      end
      table = Pointer(Pointer(Entry(T))).malloc(DIRECT_SIZE)
      any = false
      buckets.each do |index, group|
        table[index] = Pointer(Entry(T)).new(UNDECIDED)
        # A single literal can share the bucket. Once we have matched
        # the slash ending the prefix it cannot match the remaining tail.
        group.reject! { |route| route.depth == 2 && !route.glob }
        next unless group.size == 1
        route = group.first
        next unless route.indexable?
        next unless route.glob ? route.captures.empty? : route.captures.size == 1 && route.parts.last.nil?
        table[index] = Pointer(Entry(T)).malloc(1, Entry(T).new(1_u32, route.key + "/", route.method, route.payload, route))
        any = true
      end
      any ? table : empty
    end

    @[AlwaysInline]
    private def direct(path : String, method : String, bounds : Int16*, escaped : UInt64*) : Pointer(Entry(T))
      bytes = path.to_unsafe
      fallback = Pointer(Entry(T)).new(UNDECIDED)
      return fallback unless bytes[0] == PathSegment::SLASH
      return fallback if bytes[1] == PathSegment::SLASH || bytes[2] == PathSegment::SLASH
      return fallback if bytes[1] == PathSegment::PERCENT || bytes[2] == PathSegment::PERCENT
      entry = @direct[bucket(bytes + 1, method)]
      return entry if entry.null? || entry.address == UNDECIDED
      key = entry.value.key
      start = key.bytesize
      return fallback unless start < path.bytesize && same?(bytes, key.to_unsafe, start)
      name = entry.value.method
      return fallback unless name.same?(method) || name == method
      route = entry.value.route
      if route.glob
        bounds[route.depth] = (start &- 1).to_i16!
      else
        length = path.bytesize &- start
        return fallback if length > 16
        slashes, percents = SIMD.tail_masks(path, start)
        # A malformed escape can hide a delimiter from the scalar scanner.
        return fallback if percents != 0 && slashes != 0
        return Pointer(Entry(T)).null unless slashes == 0 || slashes == 1_u32.unsafe_shl(length &- 1)
        bounds[route.depth &- 1] = (start &- 1).to_i16!
        bounds[route.depth] = (slashes == 0 ? path.bytesize : path.bytesize &- 1).to_i16!
        escaped.value = 1_u64.unsafe_shl(route.depth &- 1) if percents != 0
      end
      entry
    end
  {% end %}

  # The address returned when the trie walk has to decide.
  UNDECIDED = 1_u64

  # Returns the matching entry, a null pointer when no route matches, or
  # `UNDECIDED`. Fills `bounds`, and sets in `escaped` the bit of each segment
  # that has an escape, for `capture`.
  @[AlwaysInline]
  def find(kernel : SIMD::Kernel, path : String, method : String, bounds : Int16*, escaped : UInt64*) : Pointer(Entry(T))
    size = path.bytesize
    return Pointer(Entry(T)).new(UNDECIDED) if size > SIMD::MAX_PATH || size < SIMD::MIN_INDEXED
    percents = uninitialized StaticArray(UInt8, MAX_ESCAPES)
    percent_count = 0
    escaped.value = 0_u64
    {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
      unless @direct.null?
        entry = direct(path, method, bounds, escaped)
        return entry unless entry.address == UNDECIDED
      end
    {% end %}
    slashes = uninitialized SIMD::Index
    bounds[0] = -1_i16
    count = indexed_bounds(kernel, path, slashes.to_unsafe, bounds)
    if count == ESCAPED && !@strict
      lone = Pointer(Entry(T)).null
      count = escaped_bounds(path, method, bounds, percents.to_unsafe, pointerof(percent_count), escaped, pointerof(lone))
      return lone unless lone.null?
    end
    return Pointer(Entry(T)).new(UNDECIDED) if count < 0
    # The path's final slash does not start an empty segment.
    count &-= 1 if count > 1 && bounds[count &- 1] == size &- 1
    search(@plans[Math.min(count, @last)], path, method, bounds, percents.to_unsafe, percent_count, escaped.value)
  end

  # Probes the plan's groups in order.
  @[AlwaysInline]
  private def search(plan : Plan(T), path : String, method : String, bounds : Int16*, percents : UInt8*, percent_count : Int32, escapes : UInt64) : Pointer(Entry(T))
    return Pointer(Entry(T)).new(UNDECIDED) if plan.count < 0
    # The bytes of an escaped segment equal no literal, but decoded they
    # might, and only the walk compares decoded segments.
    risky = escapes & plan.hidden
    return Pointer(Entry(T)).new(UNDECIDED) if risky != 0 && literal?(path, bounds, percents, percent_count, risky, plan.lengths)
    seed = seed(method)
    group = plan.groups
    stop = group + plan.count
    while group < stop
      risky = group.value.statics & escapes
      if risky != 0
        return Pointer(Entry(T)).new(UNDECIDED) if literal?(path, bounds, percents, percent_count, risky, group.value.lengths)
      else
        entry = probe(group.value, path.to_unsafe, bounds, method, seed)
        return entry unless entry.null?
      end
      group += 1
    end
    Pointer(Entry(T)).null
  end

  ESCAPED = -2

  # On x86 even the widest tier can use SSE2 loads for a short path.
  # Keep the mask in a register and append the end offset directly.
  @[AlwaysInline]
  private def indexed_bounds(kernel : SIMD::Kernel, path : String, slashes : UInt64*, bounds : Int16*) : Int32
    size = path.bytesize
    {% if flag?(:x86_64) && !flag?(:interpreted) %}
      if size <= 32
        bits, percents = SIMD.short_masks(path)
        return ESCAPED unless percents == 0
        count = 1
        while bits != 0
          bounds[count] = bits.trailing_zeros_count.to_i16!
          bits &= bits &- 1
          count &+= 1
        end
        bounds[count] = size.to_i16!
        return count
      end
    {% end %}
    kernel.index(path, slashes) ? boundaries(slashes, size, bounds) : ESCAPED
  end

  # Fills `bounds` with the offset of every slash and of the path's end, and
  # returns how many there are, or -1 for a path with too many.
  @[AlwaysInline]
  private def boundaries(slashes : UInt64*, size : Int32, bounds : Int16*) : Int32
    count = 0
    word = 0
    last = size.unsafe_shr(6)
    while word <= last
      bits = slashes[word]
      while bits != 0
        return -1 if count == MAX_SEGMENTS
        count &+= 1
        bounds[count] = (word.unsafe_shl(6) &+ bits.trailing_zeros_count).to_i16!
        bits &= bits &- 1
      end
      word &+= 1
    end
    count
  end

  # The entry of a glob that no other route overlaps, for a path whose first
  # `complete` segments end before its first escape, or a null pointer. Those
  # segments are all such a glob looks at, and nothing after them can change
  # the match, so the caller need not segment the rest of the path.
  @[AlwaysInline]
  private def lone_glob(bytes : UInt8*, bounds : Int16*, complete : Int32, method : String) : Pointer(Entry(T))
    return Pointer(Entry(T)).null if @lone_starts[bytes[1].unsafe_shr(6)].unsafe_shr(bytes[1] & 63) & 1 == 0
    lone_glob_among(bytes, bounds, complete, method)
  end

  @[NoInline]
  private def lone_glob_among(bytes : UInt8*, bounds : Int16*, complete : Int32, method : String) : Pointer(Entry(T))
    @lone_globs.each do |group|
      next if group.depth > complete
      entry = group.mask < SCAN_LIMIT ? scan(group, bytes, bounds, method) : probe(group, bytes, bounds, method, seed(method))
      return entry unless entry.null?
    end
    Pointer(Entry(T)).null
  end

  # A table with fewer slots than this is compared entry by entry where a
  # miss is the likely outcome: a differing length or first word settles
  # each entry without hashing the path.
  SCAN_LIMIT = 8

  @[AlwaysInline]
  private def scan(group : Group(T), bytes : UInt8*, bounds : Int16*, method : String) : Pointer(Entry(T))
    length = 0
    runs = group.runs
    stop = runs + group.run_count.unsafe_shl(1)
    while runs < stop
      length &+= bounds[runs[1].to_i32! &+ 1].to_i32! &- bounds[runs[0]].to_i32! &- 1
      runs += 2
    end
    (group.mask &+ 1).times do |index|
      entry = group.entries + index
      return entry if entry.value.tag != 0 && matches?(entry, group, bytes, bounds, method, length)
    end
    Pointer(Entry(T)).null
  end

  @[AlwaysInline]
  private def matches?(entry : Pointer(Entry(T)), group : Group(T), bytes : UInt8*, bounds : Int16*, method : String, length : Int32) : Bool
    key = entry.value.key
    name = entry.value.method
    key.bytesize == length &+ Math.max(group.run_count &- 1, 0) &&
      (name.same?(method) || (name.bytesize == method.bytesize && same?(name.to_unsafe, method.to_unsafe, name.bytesize))) &&
      same_runs?(group, bytes, bounds, key.to_unsafe)
  end

  # The entry of `group` that the path's static segments and the method
  # identify, or a null pointer.
  @[AlwaysInline]
  private def probe(group : Group(T), bytes : UInt8*, bounds : Int16*, method : String, seed : UInt64) : Pointer(Entry(T))
    hash, length = signature(group, bytes, bounds, seed)
    tag = tag(hash)
    index = hash.to_i32! & group.mask
    while (entry = group.entries + index).value.tag != 0
      return entry if entry.value.tag == tag && matches?(entry, group, bytes, bounds, method, length)
      index = (index &+ 1) & group.mask
    end
    Pointer(Entry(T)).null
  end

  # At most this many percent signs are located in a path; one with more
  # takes the walk.
  MAX_ESCAPES = 16

  # Segments a path that has an escape, as the scalar scanner does: it skips
  # the two bytes after a percent sign, even when one of them is a slash or
  # another percent sign. Slashes and percent signs are found eight bytes at
  # a time and visited in order.
  #
  # Fills `bounds` and returns the number of boundaries, as for a clean path,
  # or -1 for a path with too many segments or percent signs. Writes every
  # percent sign's offset to `percents`, and sets in `escapes` the bit of
  # each segment that has one.
  #
  # Stops at the first percent sign, with `lone` set, when the segments
  # before it already identify a glob that nothing else overlaps.
  @[NoInline]
  private def escaped_bounds(path : String, method : String, bounds : Int16*, percents : UInt8*, percent_count : Int32*, escapes : UInt64*, lone : Pointer(Entry(T))*) : Int32
    bytes = path.to_unsafe
    size = path.bytesize
    count = 0
    found = 0
    escaped = 0_u64
    resume = 0
    index = 0
    while index < size
      # The last block ends at the path's last byte, and the bytes it shares
      # with the block before are shifted out. A path shorter than a block
      # starts its block in the String's header instead.
      block = Math.min(index, size &- 8)
      block_bytes = word(bytes + block)
      marks = (zero_bytes(block_bytes ^ 0x2f2f2f2f2f2f2f2f_u64) | zero_bytes(block_bytes ^ 0x2525252525252525_u64)).unsafe_shr((index &- block).unsafe_shl(3))
      while marks != 0
        offset = index &+ marks.trailing_zeros_count.unsafe_shr(3)
        marks &= marks &- 1
        if bytes[offset] == PathSegment::PERCENT
          return -1 if found == MAX_ESCAPES || count == MAX_SEGMENTS
          # At the first escape every slash so far is real: nothing has been
          # skipped yet.
          lone.value = lone_glob(bytes, bounds, count, method) if found == 0
          unless lone.value.null?
            # The glob still needs decoding even though its prefix won.
            escapes.value = 1_u64.unsafe_shl(count)
            return -1
          end
          percents[found] = offset.to_u8!
          found &+= 1
          escaped |= 1_u64.unsafe_shl(count)
          resume = offset &+ 3 if offset >= resume
        elsif offset >= resume
          return -1 if count == MAX_SEGMENTS
          count &+= 1
          bounds[count] = offset.to_i16!
        end
      end
      index &+= 8
    end
    return -1 if count == MAX_SEGMENTS
    count &+= 1
    bounds[count] = size.to_i16!
    percent_count.value = found
    escapes.value = escaped
    count
  end

  # The high bit of every byte of `word` that is zero, exactly: adding to
  # the low seven bits of a byte cannot carry into the next one.
  @[AlwaysInline]
  private def zero_bytes(word : UInt64) : UInt64
    ~(((word & 0x7f7f7f7f7f7f7f7f_u64) &+ 0x7f7f7f7f7f7f7f7f_u64) | word) & 0x8080808080808080_u64
  end

  # Whether any of `segments`, each of which has an escape, could decode to
  # one of the literals whose lengths are in `lengths`. Most cannot: the
  # decoded length rarely fits, and is known without decoding.
  @[AlwaysInline]
  private def literal?(path : String, bounds : Int16*, percents : UInt8*, percent_count : Int32, segments : UInt64, lengths : UInt64*) : Bool
    bytes = path.to_unsafe
    while segments != 0
      segment = segments.trailing_zeros_count
      segments &= segments &- 1
      start = bounds[segment].to_i32 + 1
      stop = bounds[segment + 1].to_i32
      # As PathReader decodes: a percent sign and two hex digits inside the
      # segment become one byte, and anything else stays as it is.
      size = stop - start
      resume = 0
      percent_count.times do |index|
        offset = percents[index].to_i32
        next if offset < start || offset < resume
        break if offset >= stop
        if offset + 2 < stop && hex?(bytes[offset + 1]) && hex?(bytes[offset + 2])
          size -= 2
          resume = offset + 3
        end
      end
      next if lengths[segment].unsafe_shr(Math.min(size, 63)) & 1 == 0
      return true if decodes_to_literal?(path, start, stop - start)
    end
    false
  end

  @[NoInline]
  private def decodes_to_literal?(path : String, offset : Int32, size : Int32) : Bool
    decoded = uninitialized StaticArray(UInt8, 256)
    size = LuckerRouter::PathReader.decode_range(path, offset, size, decoded.to_unsafe)
    !@literals.lookup(decoded.to_unsafe, size).nil?
  end

  @[AlwaysInline]
  private def hex?(byte : UInt8) : Bool
    (byte &- 48 < 10) || ((byte | 0x20) &- 97 < 6)
  end

  # Records the captures of a match `find` returned, as the walk would.
  @[AlwaysInline]
  def capture(bindings : Pointer(CompiledParams), route : Route(T), path : String, bounds : Int16*, escaped : UInt64) : Nil
    if (layout = route.deferred_layout) && escaped == 0
      bindings.value = CompiledParams.new(layout, path, bounds, route)
      return
    end
    bindings.value = CompiledParams.new(route.layout)
    bytes = path.to_unsafe
    if glob = route.glob
      bindings.value.record(glob, PathSegment.glob_value(path, bounds[route.depth].to_i32 + 1))
    end
    route.captures.each do |segment, slot|
      start = bounds[segment].to_i32 + 1
      size = bounds[segment + 1].to_i32 - start
      bindings.value.record(slot, escaped.bit(segment) == 1 ? LuckerRouter::PathReader.decode_range(path, start, size) : CompiledParams.copy_value(bytes + start, size))
    end
  end
end
