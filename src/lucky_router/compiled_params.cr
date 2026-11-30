# Read-only path parameters from a compiled match, in the same iteration order
# as a live match's hash. Use #to_h to obtain an independently mutable copy.
struct LuckyRouter::CompiledParams
  alias Pair = Tuple(String, String)
  include Enumerable(Pair)

  @first : Pair?
  @second : Pair?
  @overflow : Hash(String, String)?

  def []?(name) : String?
    if overflow = @overflow
      return overflow[name]?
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
    if overflow = @overflow
      return overflow.size
    end
    @second ? 2 : (@first ? 1 : 0)
  end

  def empty? : Bool
    size.zero?
  end

  def each(& : Pair ->) : Nil
    if overflow = @overflow
      overflow.each { |pair| yield pair }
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
    if overflow = @overflow
      overflow.dup
    else
      super
    end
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
  protected def record(name : String, value : String, capacity : Int32) : Nil
    if overflow = @overflow
      overflow[name] = value
    elsif (first = @first) && first[0] != name
      if (second = @second) && second[0] != name
        overflow = Hash(String, String).new(initial_capacity: capacity)
        overflow[first[0]] = first[1]
        overflow[second[0]] = second[1]
        overflow[name] = value
        @overflow = overflow
      else
        @second = {name, value}
      end
    else
      @first = {name, value}
    end
  end
end
