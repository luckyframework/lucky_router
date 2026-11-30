# Read-only path parameters from a compiled match, in the same iteration order
# as a live match's hash. Use #to_h to obtain an independently mutable copy.
struct LuckyRouter::CompiledParams
  alias Pair = Tuple(String, String)
  include Enumerable(Pair)

  @first : Pair?
  @second : Pair?
  @indexed : Tuple(Hash(String, Int32), Array(String))?

  def initialize
  end

  # The layout belongs to the compiled route. Only the values are request-local.
  protected def initialize(layout : Hash(String, Int32)?)
    if layout
      @indexed = {layout, Array(String).new(layout.size, "")}
    end
  end

  def []?(name) : String?
    if indexed = @indexed
      layout, values = indexed
      if slot = layout[name]?
        return values[slot]
      end
      return nil
    end
    if (first = @first) && first[0] == name
      return first[1]
    end
    if (second = @second) && second[0] == name
      return second[1]
    end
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
    !self[name]?.nil?
  end

  def size : Int32
    if indexed = @indexed
      return indexed[0].size
    end
    @second ? 2 : (@first ? 1 : 0)
  end

  def empty? : Bool
    size.zero?
  end

  def each(& : Pair ->) : Nil
    if indexed = @indexed
      layout, values = indexed
      layout.each { |name, slot| yield({name, values[slot]}) }
    else
      if first = @first
        yield first
      end
      if second = @second
        yield second
      end
    end
  end

  def keys : Array(String)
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
    if indexed = @indexed
      indexed[1][index] = value
    elsif (first = @first) && first[0] != name
      @second = {name, value}
    else
      @first = {name, value}
    end
  end
end
