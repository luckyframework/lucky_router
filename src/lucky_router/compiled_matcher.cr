# An opt-in snapshot for applications that finish registering routes before
# serving requests. Recompile after changing the original Matcher or its trie.
# Payload objects themselves are retained, rather than deep-copied.
class LuckyRouter::CompiledMatcher(T)
  @root : Node(T)
  # Every exact static path of every method. Empty when the index is off.
  @static = StaticIndex(T).new
  # Every route with a dynamic segment or a glob, grouped by shape, for paths
  # a SIMD kernel can index. Absent for the scalar tier and for a snapshot
  # with only static routes, whose literals compare without segment
  # boundaries.
  @shapes : ShapeIndex(T)?
  @kernel : SIMD::Kernel

  {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
    @suffixes : SuffixIndex(T)?
  {% end %}

  # The vector tier this snapshot indexes request paths with.
  def simd : SIMD::Tier
    @kernel.tier
  end

  def initialize(root : Fragment(T), *, static_index : Bool = true, simd : SIMD::Tier = SIMD.tier)
    @kernel = SIMD.kernel(simd)
    @root = Node(T).new(root)
    if !@kernel.tier.scalar? && @root.branches?
      routes = [] of ShapeIndex::Route(T)
      literals = Set(String).new
      @root.collect_routes([] of String?, [] of Node::Slot, routes, literals)
      {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
        @suffixes = SuffixIndex(T).build(routes, static_index)
      {% end %}
      @shapes = ShapeIndex(T).new(routes, literals, skip_static: static_index)
    end
    if static_index
      routes = Hash(String, Hash(String, T)).new
      index_static(root, routes)
      @static = StaticIndex(T).new(routes) unless routes.empty?
    end
  end

  private def index_static(fragment : Fragment(T), routes : Hash(String, Hash(String, T)), parts = [] of String) : Nil
    # Use actual static edges, not PathPart metadata: callers can insert
    # fragments under different keys through the public mutable containers.
    unless parts.any? { |part| part.includes?('%') || part.includes?('/') }
      path = parts.join('/')
      fragment.method_to_payload.each do |method, payload|
        next unless payload
        paths = routes[method] ||= Hash(String, T).new
        if parts.empty?
          paths[""] = payload
        elsif parts.last.empty?
          paths[path + "/"] = payload
        else
          paths[path] = payload
          paths[path + "/"] = payload
        end
      end
    end
    fragment.static_parts.each do |literal, child|
      parts << literal
      index_static(child, routes, parts)
      parts.pop
    end
  end

  def match(method : String, path : String) : CompiledMatch(T)?
    if payload = static_payload(method, path)
      return CompiledMatch(T).new(payload)
    end
    walk_match(method, path)
  end

  def match!(method : String, path : String) : CompiledMatch(T)
    match(method, path) || raise "No matching route found for: #{path}"
  end

  def match_payload(method : String, path : String) : T?
    if payload = static_payload(method, path)
      return payload
    end
    walk_payload(method, path)
  end

  private def walk_match(method : String, path : String) : CompiledMatch(T)?
    if (shapes = @shapes) && path.bytesize >= SIMD::MIN_INDEXED
      {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
        if (suffixes = @suffixes) && path.bytesize <= SuffixIndex::MAX_PATH
          return suffix_match(suffixes, shapes, method, path)
        end
      {% end %}
      return shape_match(shapes, method, path)
    end
    trie_match(method, path)
  end

  private def walk_payload(method : String, path : String) : T?
    if (shapes = @shapes) && path.bytesize >= SIMD::MIN_INDEXED
      {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
        if (suffixes = @suffixes) && path.bytesize <= SuffixIndex::MAX_PATH
          return suffix_payload(suffixes, shapes, method, path)
        end
      {% end %}
      return shape_payload(shapes, method, path)
    end
    @root.find_path_payload(path, 0, method)
  end

  {% if (flag?(:x86_64) || flag?(:aarch64)) && !flag?(:interpreted) %}
    {% begin %}
      # A method that yields is always inlined into its caller, so these
      # decide where the suffix probe lands. x86-64 was tuned with the
      # probe inline. On ARM64 that costs exact static hits up to 1 ns,
      # so the probe stays out of the callers that every lookup shares.
      {% inlining = flag?(:aarch64) ? "NoInline" : "AlwaysInline" %}

      @[{{ inlining.id }}]
      private def suffix_match(suffixes : SuffixIndex(T), shapes : ShapeIndex(T), method : String, path : String) : CompiledMatch(T)?
        suffixes.match(method, path) { shape_match(shapes, method, path) }
      end

      @[{{ inlining.id }}]
      private def suffix_payload(suffixes : SuffixIndex(T), shapes : ShapeIndex(T), method : String, path : String) : T?
        suffixes.match_payload(method, path) { shape_payload(shapes, method, path) }
      end
    {% end %}
  {% end %}

  # For tables of /:capture/literal/... routes, the method and the entire
  # suffix identify the winner. A slash mask locates the end of the
  # capture. The remaining slashes are part of the key.
  private class SuffixIndex(T)
    MAX_PATH = 32

    def self.build(routes : Array(ShapeIndex::Route(T)), skip_static : Bool) : self?
      entries = Hash(String, Hash(String, Tuple(String, T))).new
      single_segment_only = false
      has_static = false
      routes.each do |route|
        # Exact static hits have already returned before this lookup.
        if skip_static && route.static?
          has_static = true
          next
        end
        unless literal_suffix?(route)
          # A route requiring another segment cannot compete for /:id/foo.
          if route.depth > 3 || (route.glob && route.depth == 3)
            single_segment_only = true
            next
          end
          return
        end

        # Removing the capture leaves the slash that starts the suffix.
        # At least the initial slash precedes it, even for an empty value.
        key = route.key
        next if key.bytesize >= MAX_PATH
        paths = entries[route.method] ||= Hash(String, Tuple(String, T)).new
        # Routes are in trie priority order. Keep the first capture name.
        paths[key] ||= {route.captures.first[1][0], route.payload}
      end
      if single_segment_only
        # Longer suffixes go through the shape tables in mixed snapshots.
        entries.each_value { |paths| paths.reject! { |key, _| key.index('/', 1) } }
        entries.reject! { |_, paths| paths.empty? }
      end
      new(StaticIndex(Tuple(String, T)).new(entries), single_segment_only, has_static) unless entries.empty?
    end

    # We strip one trailing delimiter. A final empty literal would require one.
    private def self.literal_suffix?(route) : Bool
      !route.glob && route.depth >= 3 && route.captures.size == 1 &&
        route.parts[0] == "" && route.parts[1].nil? && route.parts.last != "" && route.indexable?
    end

    def initialize(@table : StaticIndex(Tuple(String, T)), @single_segment_only : Bool, @has_static : Bool)
    end

    @[AlwaysInline]
    private def lookup(method : String, path : String, & : -> NoReturn) : Tuple(String, T, Int32, Bool)?
      slashes = 0_u32
      last_escape = -1
      escaped = false
      bytes = path.to_unsafe
      {% if flag?(:x86_64) %}
        slashes, percents = SIMD.short_masks(path)
        escaped = percents != 0
      {% else %}
        slashes, last_escape = SIMD.short_marks(path)
        escaped = last_escape >= 0
      {% end %}
      yield unless slashes & 1 == 1
      slashes >>= 1
      # A zero mask gives 32, past the end of any eligible path.
      length = slashes.trailing_zeros_count
      start = length &+ 1
      size = path.bytesize
      size &-= 1 if bytes[size &- 1] == PathSegment::SLASH
      # An escape in the capture is harmless unless a static route could
      # win after decoding or the scanner could skip the slash itself.
      if escaped
        {% if flag?(:x86_64) %}
          last_escape = 31 &- percents.leading_zeros_count
        {% end %}
        yield if @has_static || last_escape &+ 3 > start
      end
      if @single_segment_only
        # Ignore a trailing delimiter, which is already outside size.
        rest = slashes & (slashes &- 1)
        yield if rest.trailing_zeros_count &+ 1 < size
      end
      return if start >= size
      suffix = Bytes.new(bytes + start, size &- start, read_only: true)
      if hit = @table.lookup(method, suffix)
        {hit[0], hit[1], length, escaped}
      end
    end

    @[NoInline]
    def match(method : String, path : String, &) : CompiledMatch(T)?
      hit = lookup(method, path) { return yield }
      return unless hit
      name, payload, length, escaped = hit
      params = CompiledParams.new
      value = escaped ? LuckerRouter::PathReader.decode_range(path, 1, length) : CompiledParams.copy_value(path.to_unsafe + 1, length)
      params.record({name, 0}, value)
      CompiledMatch(T).new(payload, params)
    end

    @[NoInline]
    def match_payload(method : String, path : String, &) : T?
      hit = lookup(method, path) { return yield }
      hit[1] if hit
    end
  end

  private def trie_match(method : String, path : String) : CompiledMatch(T)?
    # A successful terminal initializes the buffer before captures are
    # recorded while unwinding. A miss never needs to initialize it.
    captures = uninitialized CompiledParams
    payload = @root.find_path_match(path, 0, method, pointerof(captures))
    CompiledMatch(T).new(payload, captures) if payload
  end

  # Out of line: inlined into `match`, their frames would be set up before
  # the static index probe and slow exact static hits.
  @[NoInline]
  private def shape_match(shapes : ShapeIndex(T), method : String, path : String) : CompiledMatch(T)?
    bounds = uninitialized ShapeIndex::Bounds
    escaped = 0_u64
    entry = shapes.find(@kernel, path, method, bounds.to_unsafe, pointerof(escaped))
    return trie_match(method, path) if entry.address == ShapeIndex::UNDECIDED
    return if entry.null?
    captures = uninitialized CompiledParams
    shapes.capture(pointerof(captures), entry.value.route, path, bounds.to_unsafe, escaped)
    CompiledMatch(T).new(entry.value.payload, captures)
  end

  @[NoInline]
  private def shape_payload(shapes : ShapeIndex(T), method : String, path : String) : T?
    bounds = uninitialized ShapeIndex::Bounds
    escaped = 0_u64
    entry = shapes.find(@kernel, path, method, bounds.to_unsafe, pointerof(escaped))
    return @root.find_path_payload(path, 0, method) if entry.address == ShapeIndex::UNDECIDED
    return if entry.null?
    entry.value.payload
  end

  @[AlwaysInline]
  private def static_payload(method : String, path : String) : T?
    @static.lookup(method, path)
  end

  private class Node(T)
    # Up to this many static children are compared in order; wider levels
    # probe a byte table instead of hashing a borrowed segment.
    STATIC_SCAN_LIMIT = 8

    alias Slot = Tuple(String, Int32)
    alias Layout = Hash(String, Int32)

    @prefix : Array(String)?
    # The prefix literals joined with '/', when one byte comparison and a
    # boundary check are equivalent to comparing segment by segment.
    @joined : String?
    @static_list : Array(Tuple(String, Node(T)))?
    @static_table : StaticTable(Node(T))?
    @dynamics : MethodMap(Array(Tuple(Slot, Node(T))))?
    @dynamic_indexes : MethodMap(StaticTable(Array(Tuple(Slot, Node(T)))))?
    @glob : Tuple(Slot, MethodMap(T), Layout?)?
    @payloads : MethodMap(T)
    @capture_layout : Layout?
    @has_children : Bool
    getter methods : Array(String)
    @static_children = [] of Tuple(String, Node(T))
    @dynamic_children = [] of Tuple(Slot, Node(T))

    def initialize(fragment : Fragment(T), capture_slots = [] of Slot)
      # Collapse runs with no terminal, dynamic sibling, or glob. Such nodes
      # cannot affect precedence, and literal comparisons replace hash probes.
      while fragment.method_to_payload.empty? && fragment.dynamic_parts.empty? && fragment.glob_part.nil? && fragment.static_parts.size == 1
        prefix_literal, prefix_child = fragment.static_parts.first
        (@prefix ||= [] of String) << prefix_literal
        fragment = prefix_child
      end
      if (prefix = @prefix) && joinable?(prefix)
        @joined = prefix.join('/')
      end
      @payloads = MethodMap(T).new(fragment.method_to_payload)
      @capture_layout = capture_layout(capture_slots) unless fragment.method_to_payload.empty?
      @methods = fragment.method_to_payload.keys
      has_statics = build_statics(fragment, capture_slots)
      has_dynamics = build_dynamics(fragment, capture_slots)
      if glob = fragment.glob_part
        slots, slot = add_capture(capture_slots, glob.path_part.name)
        @glob = {slot, MethodMap(T).new(glob.method_to_payload), capture_layout(slots)}
        @methods.concat(glob.method_to_payload.keys)
      end
      @has_children = has_statics || has_dynamics || !@glob.nil?
      @methods.uniq!
    end

    private def build_statics(fragment : Fragment(T), capture_slots : Array(Slot)) : Bool
      statics = [] of Tuple(String, Node(T))
      fragment.static_parts.each do |literal, child|
        node = Node(T).new(child, capture_slots)
        statics << {literal, node}
        @methods.concat(node.methods)
      end
      return false if statics.empty?

      @static_children = statics
      if statics.size <= STATIC_SCAN_LIMIT
        @static_list = statics
      else
        @static_table = StaticTable(Node(T)).new(statics)
      end
      true
    end

    # Siblings are grouped by the methods they can reach, keeping insertion
    # order within each group.
    private def build_dynamics(fragment : Fragment(T), capture_slots : Array(Slot)) : Bool
      dynamics = Hash(String, Array(Tuple(Slot, Node(T)))).new
      fragment.dynamic_parts.each do |child|
        slots, slot = add_capture(capture_slots, child.path_part.name)
        node = Node(T).new(child, slots)
        @dynamic_children << {slot, node}
        node.methods.each do |method|
          (dynamics[method] ||= [] of Tuple(Slot, Node(T))) << {slot, node}
        end
        @methods.concat(node.methods)
      end
      return false if dynamics.empty?

      @dynamics = MethodMap(Array(Tuple(Slot, Node(T)))).new(dynamics)
      indexes = Hash(String, StaticTable(Array(Tuple(Slot, Node(T))))).new
      dynamics.each do |method, siblings|
        if index = index_dynamic_prefixes(siblings)
          indexes[method] = index
        end
      end
      @dynamic_indexes = MethodMap(StaticTable(Array(Tuple(Slot, Node(T))))).new(indexes) unless indexes.empty?
      true
    end

    # Segment-by-segment matching stops at '/' and decodes escapes, so the
    # joined form is only equivalent for literals with neither byte. A final
    # empty literal must also be followed by another segment, which a joined
    # comparison ending at the path's end would not require.
    private def joinable?(prefix : Array(String)) : Bool
      !prefix.last.empty? && prefix.none? { |literal| literal.includes?('/') || literal.includes?('%') }
    end

    # Whether this subtree has a dynamic child or a glob.
    def branches? : Bool
      !@dynamics.nil? || !@glob.nil? || @static_children.any? { |_, node| node.branches? }
    end

    # Lists every route below this node in the order the walk prefers them:
    # static children, then dynamic children as inserted, then the glob.
    # A falsey payload is no match to the walk, so it is no route here.
    def collect_routes(parts : Array(String?), slots : Array(Slot), routes : Array(ShapeIndex::Route(T)), literals : Set(String)) : Nil
      depth = parts.size
      @prefix.try &.each { |literal| parts << literal }
      @prefix.try &.each { |literal| literals << literal }
      @payloads.each do |method, payload|
        routes << ShapeIndex::Route(T).new(parts.dup, slots.dup, nil, method, payload, @capture_layout) if payload
      end
      @static_children.each do |literal, node|
        parts << literal
        literals << literal
        node.collect_routes(parts, slots, routes, literals)
        parts.pop
      end
      @dynamic_children.each do |slot, node|
        parts << nil
        slots << slot
        node.collect_routes(parts, slots, routes, literals)
        slots.pop
        parts.pop
      end
      if glob = @glob
        glob[1].each do |method, payload|
          routes << ShapeIndex::Route(T).new(parts.dup, slots.dup, glob[0], method, payload, glob[2]) if payload
        end
      end
      parts.truncate(0, depth)
    end

    @[AlwaysInline]
    private def static_child(pointer : UInt8*, length : Int32) : Node(T)?
      if list = @static_list
        list.each do |literal, node|
          return node if literal.bytesize == length && PathSegment.same_literal?(literal.to_unsafe, pointer, length)
        end
        nil
      elsif table = @static_table
        table.lookup(pointer, length)
      end
    end

    # Slot indices stay stable as we move repeated names to the end. Reversing
    # this order at the terminal gives the same iteration order as unwinding.
    private def add_capture(capture_slots : Array(Slot), name : String) : {Array(Slot), Slot}
      slots = capture_slots.dup
      previous = slots.index { |slot| slot[0] == name }
      slot = previous ? slots.delete_at(previous) : {name, slots.size}
      slots << slot
      {slots, slot}
    end

    private def capture_layout(slots : Array(Slot)) : Layout?
      return if slots.size <= 2

      layout = Layout.new(initial_capacity: slots.size > 8 ? slots.size : 0)
      slots.reverse_each { |name, index| layout[name] = index }
      layout
    end

    protected def first_literal : String?
      @prefix.try(&.first?)
    end

    # A wide group can choose candidates by the next literal when every
    # branch requires one. Keep the original priority within each bucket.
    private def index_dynamic_prefixes(siblings : Array(Tuple(Slot, Node(T)))) : StaticTable(Array(Tuple(Slot, Node(T))))?
      return if siblings.size < 8

      index = Hash(String, Array(Tuple(Slot, Node(T)))).new
      siblings.each do |branch|
        return unless literal = branch[1].first_literal
        (index[literal] ||= [] of Tuple(Slot, Node(T))) << branch
      end
      StaticTable(Array(Tuple(Slot, Node(T)))).new(index) if index.size > 1
    end

    {% for captures in [true, false] %}
      {% walk = captures ? "find_path_match".id : "find_path_payload".id %}
      def {{ walk }}(path : String, offset : Int32, method : String, {% if captures %}bindings : Pointer(CompiledParams), {% end %}segment_data : Tuple(PathSegment, Int32, Bool)? = nil) : T?
        joined_match = false
        if joined = @joined
          length = joined.bytesize
          stop = offset &+ length
          size = path.bytesize
          if stop <= size && PathSegment.same_literal?(path.to_unsafe + offset, joined.to_unsafe, length) && (stop == size || path.to_unsafe[stop] == PathSegment::SLASH)
            offset = stop &+ 1
            segment_data = nil
            joined_match = true
          end
        end
        # Without a joined match, an escaped segment can still decode to the
        # literal, so compare segment by segment.
        if !joined_match && (prefix = @prefix)
          prefix.each do |literal|
            return nil if offset >= path.bytesize
            segment, next_offset, encoded = segment_data || PathSegment.read(path, offset)
            equal = encoded ? LuckerRouter::PathReader.decode_range(path, offset, segment.length) == literal : segment == literal
            return nil unless equal
            offset = next_offset
            segment_data = nil
          end
        end
        if offset >= path.bytesize
          payload = @payloads[method]?
          {% if captures %}
            bindings.value = CompiledParams.new(@capture_layout) if payload
          {% end %}
          return payload ? payload : nil
        end

        return nil unless @has_children

        segment, next_offset, encoded = segment_data || PathSegment.read(path, offset)
        decoded = nil
        if @static_list || @static_table
          decoded = LuckerRouter::PathReader.decode_range(path, offset, segment.length) if encoded
          static = decoded ? static_child(decoded.to_unsafe, decoded.bytesize) : static_child(segment.to_unsafe, segment.length)
          if static
            if result = static.{{ walk }}(path, next_offset, method{% if captures %}, bindings{% end %})
              return result
            end
          end
        end
        if dynamics = @dynamics.try(&.[method]?)
          if dynamics.size > 1
            child_data = PathSegment.read(path, next_offset) if next_offset < path.bytesize
            if index = @dynamic_indexes.try(&.[method]?)
              dynamics = if child_data
                           suffix = child_data[0]
                           key = child_data[2] ? LuckerRouter::PathReader.decode_range(path, suffix.offset, suffix.length) : suffix
                           index[key]?
                         end
            end
          end
          if dynamics
            dynamics.each do |slot, dynamic|
              if result = dynamic.{{ walk }}(path, next_offset, method, {% if captures %}bindings, {% end %}child_data)
                {% if captures %}
                  bindings.value.record(slot, decoded || (encoded ? LuckerRouter::PathReader.decode_range(path, offset, segment.length) : segment.value))
                {% end %}
                return result
              end
            end
          end
        end
        if glob = @glob
          payload = glob[1][method]?
          if payload
            {% if captures %}
              bindings.value = CompiledParams.new(glob[2])
              bindings.value.record(glob[0], PathSegment.glob_value(path, offset))
            {% end %}
            return payload
          end
        end
        nil
      end
    {% end %}
  end
end
