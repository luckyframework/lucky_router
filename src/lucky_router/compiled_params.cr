# Read-only path parameters from a compiled match, in the same iteration order
# as a live match's hash. Use #to_h to obtain an independently mutable copy.
struct LuckyRouter::CompiledParams
  alias Pair = Tuple(String, String)
  include Enumerable(Pair)

  # Eager matches can hold two names inline. Deferred matches use a layout.
  @first_name : String?
  @first_value : String?
  @second_name : String?
  @second_value : String?
  @layout : Hash(String, Int32)?
  # Matches with a layout have one block per request, shared by copies of the
  # result: the source path, then a cached value per slot, then a span per
  # slot. Only unescaped, indexed captures can defer copying a value, and
  # only they have a path and spans. Their byte offsets fit in a pair of
  # bytes (SIMD::MAX_PATH is 255).
  private alias Span = Tuple(UInt8, UInt8)

  @block = Pointer(UInt8).null

  def initialize
  end

  # The layout belongs to the compiled route. Only the values are request-local.
  protected def initialize(@layout : Hash(String, Int32)?)
    if layout = @layout
      @block = GC.malloc(sizeof(String?) + layout.size * sizeof(Atomic(String?))).as(UInt8*)
    end
  end

  protected def initialize(layout : Hash(String, Int32), path : String, bounds : Int16*, route)
    @layout = layout
    count = layout.size
    @block = GC.malloc(sizeof(String?) + count * (sizeof(Atomic(String?)) + sizeof(Span))).as(UInt8*)
    @block.as(Pointer(String?)).value = path
    # Save offsets, never the caller's stack buffer. The outermost capture
    # writes last for a repeated name, just as in record.
    spans = (@block + sizeof(String?) + count * sizeof(Atomic(String?))).as(Pointer(Span))
    if glob = route.glob
      # No escapes, so a final slash is always a delimiter.
      stop = path.bytesize
      stop &-= 1 if path.to_unsafe[stop &- 1] == PathSegment::SLASH
      spans[glob[1]] = {(bounds[route.depth] &+ 1).to_u8!, stop.to_u8!}
    end
    route.captures.each do |segment, slot|
      spans[slot[1]] = {(bounds[segment] &+ 1).to_u8!, bounds[segment &+ 1].to_u8!}
    end
  end

  @[AlwaysInline]
  private def cache(slot : Int32) : Pointer(Atomic(String?))
    (@block + sizeof(String?)).as(Pointer(Atomic(String?))) + slot
  end

  # For one to three bytes, first, middle and last cover the entire
  # capture even when they overlap. Larger copies go to libc.
  @[AlwaysInline]
  protected def self.copy_value(bytes : UInt8*, size : Int32) : String
    return "" if size == 0
    String.new(size) do |target|
      if size <= 3
        target[0] = bytes[0]
        target[size.unsafe_shr(1)] = bytes[size.unsafe_shr(1)]
        target[size &- 1] = bytes[size &- 1]
      else
        target.copy_from(bytes, size)
      end
      {size, 0}
    end
  end

  @[AlwaysInline]
  private def value(slot : Int32) : String
    cache = cache(slot)
    if value = cache.value.get(:acquire)
      return value
    end
    # Two concurrent readers may copy the same immutable string. Publish
    # only fully initialized values to other readers of this result.
    path = @block.as(Pointer(String?)).value || raise "Missing source path for a deferred capture"
    start, stop = (cache(size).as(Pointer(Span)) + slot).value
    value = CompiledParams.copy_value(path.to_unsafe + start, stop.to_i32! &- start.to_i32!)
    cache.value.set(value, :release)
    value
  end

  def []?(name) : String?
    if layout = @layout
      if slot = layout[name]?
        return value(slot)
      end
      return
    end
    return @first_value if @first_name == name
    return @second_value if @second_name == name
    nil
  end

  def [](name) : String
    fetch(name) { raise KeyError.new("Missing hash key: #{name.inspect}") }
  end

  def fetch(name, default)
    self[name]? || default
  end

  def fetch(name, &)
    self[name]? || yield name
  end

  def has_key?(name) : Bool
    if layout = @layout
      return layout.has_key?(name)
    end
    !self[name]?.nil?
  end

  def size : Int32
    if layout = @layout
      return layout.size
    end
    @second_name ? 2 : (@first_name ? 1 : 0)
  end

  def empty? : Bool
    size.zero?
  end

  def each(& : Pair ->) : Nil
    if layout = @layout
      layout.each { |name, slot| yield({name, value(slot)}) }
    else
      if (name = @first_name) && (value = @first_value)
        yield({name, value})
      end
      if (name = @second_name) && (value = @second_value)
        yield({name, value})
      end
    end
  end

  def keys : Array(String)
    if layout = @layout
      return layout.keys
    end
    map(&.[0])
  end

  def values : Array(String)
    map(&.[1])
  end

  def to_h : Hash(String, String)
    capacity = size
    params = Hash(String, String).new(initial_capacity: capacity > 8 ? capacity : 0)
    each { |name, value| params[name] = value }
    params
  end

  def ==(other : CompiledParams | Hash) : Bool
    size == other.size && all? { |key, value| other[key]? == value }
  end

  def hash(hasher)
    # Build the same order-independent hash as the equivalent Hash.
    to_h.hash(hasher)
  end

  # Called only while unwinding a successful match. An outer capture with a
  # repeated name replaces the value in place, just as Hash#[]= does.
  protected def record(slot : Tuple(String, Int32), value : String) : Nil
    name, index = slot
    if @layout
      cache(index).value = Atomic(String?).new(value)
    elsif (first = @first_name) && first != name
      @second_name = name
      @second_value = value
    else
      @first_name = name
      @first_value = value
    end
  end
end
