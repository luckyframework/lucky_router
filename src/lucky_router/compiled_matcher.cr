# An opt-in snapshot for applications that finish registering routes before
# serving requests. Recompile after changing the original Matcher or its trie.
# Payload objects themselves are retained, rather than deep-copied.
class LuckyRouter::CompiledMatcher(T)
  @root : Node(T)
  @static_routes : Hash(Tuple(String, String), T)?

  def initialize(root : Fragment(T), *, static_index : Bool = true)
    @root = Node(T).new(root)
    if static_index
      routes = Hash(Tuple(String, String), T).new
      @static_routes = routes
      index_static(root, routes)
    end
  end

  private def index_static(fragment : Fragment(T), routes : Hash(Tuple(String, String), T), parts = [] of String) : Nil
    # Use actual static edges, not PathPart metadata: callers can insert
    # fragments under different keys through the public mutable containers.
    unless parts.any? { |part| part.includes?('%') || part.includes?('/') }
      path = parts.join('/')
      fragment.method_to_payload.each do |method, payload|
        next unless payload
        if parts.empty?
          routes[{method, ""}] = payload
        elsif parts.last.empty?
          routes[{method, path + "/"}] = payload
        else
          routes[{method, path}] = payload
          routes[{method, path + "/"}] = payload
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
    if routes = @static_routes
      if payload = routes[{method, path}]?
        return CompiledMatch(T).new(payload)
      end
    end
    # A successful terminal initializes the buffer before captures are
    # recorded while unwinding. A miss never needs to initialize it.
    captures = uninitialized CompiledParams
    if payload = @root.find_path_match(path, 0, method, pointerof(captures))
      CompiledMatch(T).new(payload, captures)
    end
  end

  def match!(method : String, path : String) : CompiledMatch(T)
    match(method, path) || raise "No matching route found for: #{path}"
  end

  def match_payload(method : String, path : String) : T?
    if routes = @static_routes
      if payload = routes[{method, path}]?
        return payload
      end
    end
    @root.find_path_payload(path, 0, method)
  end

  private class Node(T)
    alias Slot = Tuple(String, Int32)
    alias Layout = Hash(String, Int32)

    @prefix : Array(String)?
    @statics : Hash(String, Node(T))?
    @dynamics : Hash(String, Array(Tuple(Slot, Node(T))))?
    @dynamic_indexes : Hash(String, Hash(String, Array(Tuple(Slot, Node(T)))))?
    @glob : Tuple(Slot, Hash(String, T), Layout?)?
    @payloads : Hash(String, T)
    @capture_layout : Layout?
    @has_children : Bool
    getter methods : Array(String)

    def initialize(fragment : Fragment(T), capture_slots = [] of Slot)
      # Collapse runs with no terminal, dynamic sibling, or glob. Such nodes
      # cannot affect precedence, and literal comparisons replace hash probes.
      while fragment.method_to_payload.empty? && fragment.dynamic_parts.empty? && fragment.glob_part.nil? && fragment.static_parts.size == 1
        prefix_literal, prefix_child = fragment.static_parts.first
        (@prefix ||= [] of String) << prefix_literal
        fragment = prefix_child
      end
      @payloads = fragment.method_to_payload.dup
      @capture_layout = capture_layout(capture_slots) unless @payloads.empty?
      @methods = @payloads.keys
      fragment.static_parts.each do |literal, child|
        node = Node(T).new(child, capture_slots)
        (@statics ||= Hash(String, Node(T)).new)[literal] = node
        @methods.concat(node.methods)
      end
      fragment.dynamic_parts.each do |child|
        slots, slot = add_capture(capture_slots, child.path_part.name)
        node = Node(T).new(child, slots)
        node.methods.each do |method|
          siblings = (@dynamics ||= Hash(String, Array(Tuple(Slot, Node(T)))).new)
          (siblings[method] ||= [] of Tuple(Slot, Node(T))) << {slot, node}
        end
        @methods.concat(node.methods)
      end
      if dynamics = @dynamics
        dynamics.each do |method, siblings|
          if index = index_dynamic_prefixes(siblings)
            (@dynamic_indexes ||= Hash(String, Hash(String, Array(Tuple(Slot, Node(T))))).new)[method] = index
          end
        end
      end
      if glob = fragment.glob_part
        slots, slot = add_capture(capture_slots, glob.path_part.name)
        @glob = {slot, glob.method_to_payload.dup, capture_layout(slots)}
        @methods.concat(glob.method_to_payload.keys)
      end
      @has_children = !(@statics.nil? && @dynamics.nil? && @glob.nil?)
      @methods.uniq!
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
      return nil if slots.size <= 2

      layout = Layout.new(initial_capacity: slots.size > 8 ? slots.size : 0)
      slots.reverse_each { |name, index| layout[name] = index }
      layout
    end

    protected def first_literal : String?
      @prefix.try(&.first?)
    end

    # A wide group can choose candidates by the next literal when every
    # branch requires one. Keep the original priority within each bucket.
    private def index_dynamic_prefixes(siblings : Array(Tuple(Slot, Node(T)))) : Hash(String, Array(Tuple(Slot, Node(T))))?
      return nil if siblings.size < 8

      index = Hash(String, Array(Tuple(Slot, Node(T)))).new
      siblings.each do |branch|
        return nil unless literal = branch[1].first_literal
        (index[literal] ||= [] of Tuple(Slot, Node(T))) << branch
      end
      index if index.size > 1
    end

    {% for captures in [true, false] %}
      {% walk = captures ? "find_path_match".id : "find_path_payload".id %}
      def {{ walk }}(path : String, offset : Int32, method : String, {% if captures %}bindings : Pointer(CompiledParams), {% end %}segment_data : Tuple(PathSegment, Int32, Bool)? = nil) : T?
        if prefix = @prefix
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
        if statics = @statics
          decoded = LuckerRouter::PathReader.decode_range(path, offset, segment.length) if encoded
          static = decoded ? statics[decoded]? : statics[segment]?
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
