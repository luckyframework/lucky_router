# An opt-in snapshot for applications that finish registering routes before
# serving requests. Recompile after changing the original Matcher or its trie.
# Payload objects themselves are retained, rather than deep-copied.
class LuckyRouter::CompiledMatcher(T)
  @root : Node(T)
  # One exact-path table per method: choosing the method first lets each probe
  # hash only the path, with no tuple key or seeded hasher.
  @static_routes : MethodMap(StaticTable(T))?
  # Static prefixes that end where a node has a dynamic child or a glob,
  # mapped to that node. With a path's slashes indexed, the end of its first
  # few segments is known without scanning, so one probe of this table
  # replaces the walk from the root down to that node.
  #
  # The flag is true when no node on the way from the root has a dynamic
  # child or a glob. Then nothing else can match a path with that prefix, and
  # a miss below the node is final.
  @jumps : StaticTable(Tuple(Node(T), Bool))?
  # The segment counts of those prefixes, deepest first.
  @jump_depths = [] of Int32
  @kernel : SIMD::Kernel
  # False for the scalar tier, whose lookups go straight to the scalar walk.
  @indexed : Bool

  # The vector tier this snapshot indexes request paths with.
  def simd : SIMD::Tier
    @kernel.tier
  end

  def initialize(root : Fragment(T), *, static_index : Bool = true, simd : SIMD::Tier = SIMD.tier, jump : Bool = true)
    @kernel = SIMD.kernel(simd)
    @indexed = !@kernel.tier.scalar?
    @root = Node(T).new(root)
    if jump && @indexed
      jumps = Hash(String, Tuple(Node(T), Bool)).new
      @root.collect_jumps([] of String, jumps, exclusive: true, root: true)
      unless jumps.empty?
        @jump_depths = jumps.keys.map { |prefix| prefix.count('/') + 1 }.uniq!.sort!.reverse!.first(JUMP_DEPTHS)
        @jumps = StaticTable(Tuple(Node(T), Bool)).new(jumps.select { |prefix, _| @jump_depths.includes?(prefix.count('/') + 1) })
      end
    end
    if static_index
      routes = Hash(String, Hash(String, T)).new
      index_static(root, routes)
      return if routes.empty?
      tables = Hash(String, StaticTable(T)).new
      routes.each { |method, paths| tables[method] = StaticTable(T).new(paths) }
      @static_routes = MethodMap(StaticTable(T)).new(tables)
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
    # A successful terminal initializes the buffer before captures are
    # recorded while unwinding. A miss never needs to initialize it.
    captures = uninitialized CompiledParams
    payload = if @indexed
                descend_match(path, method, pointerof(captures))
              else
                @root.find_path_match(path, 0, method, pointerof(captures))
              end
    CompiledMatch(T).new(payload, captures) if payload
  end

  private def walk_payload(method : String, path : String) : T?
    if @indexed
      descend_payload(path, method)
    else
      @root.find_path_payload(path, 0, method)
    end
  end

  # At most this many prefix depths are probed before the walk from the root.
  JUMP_DEPTHS = 3

  # The walk for a snapshot with a SIMD kernel. Out of line: inlined into
  # `match`, its frame would be set up before the static index probe and slow
  # exact static hits.
  #
  # A jump is tried first. The depth-first walk from the root follows static
  # children before anything else, so it would reach the same node first and
  # search the same subtree first; a match found there is the walk's match.
  # Without one, the walk from the root runs as usual and reuses the index,
  # unless the jump's flag says that nothing else can match.
  {% for captures in [true, false] %}
    @[NoInline]
    private def {{ captures ? "descend_match".id : "descend_payload".id }}(path : String, method : String{% if captures %}, bindings : Pointer(CompiledParams){% end %}) : T?
      slashes = uninitialized SIMD::Index
      use_index = nil
      if (jumps = @jumps) && path.bytesize >= SIMD::MIN_REMAINDER
        use_index = @kernel.index(path, slashes.to_unsafe)
        if use_index
          @jump_depths.each do |depth|
            # The slash that ends the first `depth` segments. Prefixes that
            # run past the index's first word are left to the walk.
            word = slashes[0]
            (depth &- 1).times { word &= word &- 1 }
            next if word == 0
            stop = word.trailing_zeros_count.to_i32!
            if jump = jumps.lookup(path.to_unsafe, stop)
              result = jump[0].{{ captures ? "find_indexed_match".id : "find_indexed_payload".id }}(path, stop &+ 1, method, slashes.to_unsafe{% if captures %}, bindings{% end %})
              return result if result || jump[1]
              break
            end
          end
        end
      end
      @root.{{ captures ? "enter_match".id : "enter_payload".id }}(path, method, @kernel, slashes.to_unsafe, use_index{% if captures %}, bindings{% end %})
    end
  {% end %}

  @[AlwaysInline]
  private def static_payload(method : String, path : String) : T?
    @static_routes.try(&.[method]?).try(&.[path]?)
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

    # Records every node below the root that static edges alone lead to and
    # that has a dynamic child or a glob, under the path that reaches it.
    # `exclusive` is true while no node on the way has had either.
    #
    # A prefix that ends with an empty literal is left out. A path's final
    # slash does not start an empty segment, so a path equal to such a prefix
    # has one segment fewer than the prefix has literals.
    def collect_jumps(chain : Array(String), jumps : Hash(String, Tuple(Node(T), Bool)), exclusive : Bool, root = false) : Nil
      branches = !@dynamics.nil? || !@glob.nil?
      if !root && branches && !chain.last.empty? && chain.none? { |literal| literal.includes?('/') || literal.includes?('%') }
        jumps[chain.join('/')] = {self, exclusive}
      end
      depth = chain.size
      @prefix.try &.each { |literal| chain << literal }
      @static_children.each do |literal, node|
        chain << literal
        node.collect_jumps(chain, jumps, exclusive && !branches)
        chain.pop
      end
      chain.pop(chain.size - depth)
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

    # `root` generates the entry point for snapshots with a SIMD kernel. It
    # handles the root level exactly as the scalar walk does, so a lookup that
    # ends there costs the same, and indexes the path only when it descends
    # with enough bytes left for the index to pay for itself.
    {% for flavor in [{true, false}, {false, false}, {true, true}, {false, true}] %}
      {% captures = flavor[0] %}
      {% root = flavor[1] %}
      {% walk = captures ? "find_path_match".id : "find_path_payload".id %}
      {% indexed = captures ? "find_indexed_match".id : "find_indexed_payload".id %}
      {% if root %}
      # `use_index` is nil until a descent decides whether the index serves
      # this path, or the caller's answer when it has already built it.
      def {{ captures ? "enter_match".id : "enter_payload".id }}(path : String, method : String, kernel : SIMD::Kernel, slashes : UInt64*, use_index : Bool?{% if captures %}, bindings : Pointer(CompiledParams){% end %}) : T?
        offset = 0
        segment_data = nil
      {% else %}
      def {{ walk }}(path : String, offset : Int32, method : String, {% if captures %}bindings : Pointer(CompiledParams), {% end %}segment_data : Tuple(PathSegment, Int32, Bool)? = nil) : T?
      {% end %}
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
            {% if root %}
              if use_index.nil?
                use_index = path.bytesize &- next_offset >= SIMD::MIN_REMAINDER && kernel.index(path, slashes)
              end
              result = if use_index
                         static.{{ indexed }}(path, next_offset, method, slashes{% if captures %}, bindings{% end %})
                       else
                         static.{{ walk }}(path, next_offset, method{% if captures %}, bindings{% end %})
                       end
            {% else %}
              result = static.{{ walk }}(path, next_offset, method{% if captures %}, bindings{% end %})
            {% end %}
            return result if result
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
              {% if root %}
                if use_index.nil?
                  use_index = path.bytesize &- next_offset >= SIMD::MIN_REMAINDER && kernel.index(path, slashes)
                end
                result = if use_index
                           dynamic.{{ indexed }}(path, next_offset, method, slashes{% if captures %}, bindings{% end %})
                         else
                           dynamic.{{ walk }}(path, next_offset, method, {% if captures %}bindings, {% end %}child_data)
                         end
              {% else %}
                result = dynamic.{{ walk }}(path, next_offset, method, {% if captures %}bindings, {% end %}child_data)
              {% end %}
              if result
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

    # The same walk below the root for a path a SIMD kernel has indexed. Such
    # a path has no escapes, so nothing is decoded and a segment can only
    # equal a literal byte for byte. Segment boundaries come from the index.
    {% for captures in [true, false] %}
      {% walk = captures ? "find_indexed_match".id : "find_indexed_payload".id %}
      def {{ walk }}(path : String, offset : Int32, method : String, slashes : UInt64*{% if captures %}, bindings : Pointer(CompiledParams){% end %}) : T?
        bytes = path.to_unsafe
        size = path.bytesize
        if joined = @joined
          # Without escapes, comparing segment by segment cannot succeed
          # where the joined comparison fails.
          length = joined.bytesize
          stop = offset &+ length
          return nil unless stop <= size && PathSegment.same_literal?(bytes + offset, joined.to_unsafe, length) && (stop == size || bytes[stop] == PathSegment::SLASH)
          offset = stop &+ 1
        elsif prefix = @prefix
          prefix.each do |literal|
            return nil if offset >= size
            stop = SIMD.next_slash(slashes, offset)
            length = stop &- offset
            return nil unless literal.bytesize == length && PathSegment.same_literal?(bytes + offset, literal.to_unsafe, length)
            offset = stop &+ 1
          end
        end
        if offset >= size
          payload = @payloads[method]?
          {% if captures %}
            bindings.value = CompiledParams.new(@capture_layout) if payload
          {% end %}
          return payload ? payload : nil
        end

        return nil unless @has_children

        stop = SIMD.next_slash(slashes, offset)
        length = stop &- offset
        next_offset = stop &+ 1
        if @static_list || @static_table
          if static = static_child(bytes + offset, length)
            if result = static.{{ walk }}(path, next_offset, method, slashes{% if captures %}, bindings{% end %})
              return result
            end
          end
        end
        if dynamics = @dynamics.try(&.[method]?)
          if dynamics.size > 1 && (index = @dynamic_indexes.try(&.[method]?))
            dynamics = if next_offset < size
                         index.lookup(bytes + next_offset, SIMD.next_slash(slashes, next_offset) &- next_offset)
                       end
          end
          if dynamics
            dynamics.each do |slot, dynamic|
              if result = dynamic.{{ walk }}(path, next_offset, method, slashes{% if captures %}, bindings{% end %})
                {% if captures %}
                  bindings.value.record(slot, String.new(bytes + offset, length))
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
