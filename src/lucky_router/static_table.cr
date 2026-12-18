# An unseeded multiply-fold hash over every byte, for tables whose keys are
# fixed when a snapshot is built. Short keys use overlapping reads; longer keys
# fold eight bytes at a time and finish with the final, possibly overlapping,
# word. The length is mixed in so overlapping reads cannot alias across lengths.
module LuckyRouter::ByteHash
  K0 = 0x9E3779B97F4A7C15_u64
  K1 = 0xD6E8FEB86659FD93_u64

  @[AlwaysInline]
  def self.hash(pointer : UInt8*, length : Int32) : UInt64
    if length >= 8
      hash = K1 &* length.to_u64!
      index = 0
      while index &+ 8 < length
        hash = mix(read_word(pointer + index) ^ K0, hash ^ K1)
        index &+= 8
      end
      mix(read_word(pointer + (length &- 8)) ^ K0, hash ^ K1)
    else
      word = if length >= 4
               read_half(pointer).to_u64! | (read_half(pointer + (length &- 4)).to_u64! << 32)
             elsif length > 0
               pointer[0].to_u64! | (pointer[length >> 1].to_u64! << 8) | (pointer[length &- 1].to_u64! << 16)
             else
               0_u64
             end
      mix(word ^ K0, K1 &* (length.to_u64! &+ 1))
    end
  end

  @[AlwaysInline]
  private def self.mix(left : UInt64, right : UInt64) : UInt64
    product = left.to_u128! &* right.to_u128!
    (product >> 64).to_u64! ^ product.to_u64!
  end

  @[AlwaysInline]
  private def self.read_word(pointer : UInt8*) : UInt64
    word = uninitialized UInt64
    pointerof(word).as(UInt8*).copy_from(pointer, 8)
    word
  end

  @[AlwaysInline]
  private def self.read_half(pointer : UInt8*) : UInt32
    half = uninitialized UInt32
    pointerof(half).as(UInt8*).copy_from(pointer, 4)
    half
  end
end

# A read-only byte-string table for compiled snapshots. Lookups take a borrowed
# pointer and length, so a path or a path segment is probed without building a
# String or tuple key, or running the seeded general-purpose hasher.
#
# The table uses open addressing with a load factor of at most one half and a
# 32-bit tag per slot. Keys are fixed when the snapshot is built and requests
# cannot insert, so every probe sequence, including a miss, ends within a
# cluster whose length is known at build time.
class LuckyRouter::StaticTable(V)
  private record Entry(V), tag : UInt32, key : String, value : V

  @entries : Array(Entry(V)?)
  @mask : Int32
  # Bit n is set when a key of n bytes exists; bit 63 also covers longer keys.
  @lengths = 0_u64
  @max_length = 0
  getter size : Int32

  # Later duplicates replace earlier values, as with Hash#[]=.
  def initialize(pairs : Enumerable(Tuple(String, V)))
    unique = Hash(String, V).new
    pairs.each { |key, value| unique[key] = value }
    @size = unique.size
    capacity = Math.pw2ceil(Math.max(@size * 2, 4))
    @mask = capacity - 1
    @entries = Array(Entry(V)?).new(capacity, nil)
    unique.each do |key, value|
      length = key.bytesize
      hash = ByteHash.hash(key.to_unsafe, length)
      index = hash.to_i32! & @mask
      while @entries[index]
        index = (index &+ 1) & @mask
      end
      @entries[index] = Entry(V).new((hash >> 32).to_u32!, key, value)
      @lengths |= 1_u64 << Math.min(length, 63)
      @max_length = length if length > @max_length
    end
  end

  @[AlwaysInline]
  def []?(key : String) : V?
    lookup(key.to_unsafe, key.bytesize)
  end

  @[AlwaysInline]
  def []?(segment : PathSegment) : V?
    lookup(segment.to_unsafe, segment.length)
  end

  # Long keys leave before the probe and compare through libc out of line, so
  # that call does not cost the short path its registers.
  {% for long in [false, true] %}
    {% if long %}
      @[NoInline]
      protected def lookup_long(pointer : UInt8*, length : Int32) : V?
    {% else %}
      @[AlwaysInline]
      def lookup(pointer : UInt8*, length : Int32) : V?
        return if length > @max_length || (@lengths >> Math.min(length, 63)) & 1 == 0
        return lookup_long(pointer, length) if length >= PathSegment::LONG

    {% end %}
      hash = ByteHash.hash(pointer, length)
      tag = (hash >> 32).to_u32!
      entries = @entries.to_unsafe
      index = hash.to_i32! & @mask
      while entry = entries[index]
        key = entry.key
        if entry.tag == tag && key.bytesize == length && PathSegment.{{ long ? "same_long?".id : "same_bytes?".id }}(key.to_unsafe, pointer, length)
          return entry.value
        end
        index = (index &+ 1) & @mask
      end
      nil
    end
  {% end %}
end

# A request-method lookup for compiled snapshots. Applications register few
# methods, so a short scan beats hashing the method string; String#== checks
# identity first, which servers that reuse method strings will hit.
struct LuckyRouter::MethodMap(V)
  LINEAR_LIMIT = 8

  @entries : Array(Tuple(String, V))
  @hash : Hash(String, V)?

  def initialize(source : Hash(String, V))
    @entries = source.to_a
    @hash = source.dup if @entries.size > LINEAR_LIMIT
  end

  @[AlwaysInline]
  def []?(method : String) : V?
    if hash = @hash
      return hash[method]?
    end
    @entries.each do |name, value|
      return value if MethodMap.same?(name, method)
    end
    nil
  end

  # Method names are a few bytes, so comparing them inline beats String#==,
  # which calls libc whenever the two are not the same object.
  @[AlwaysInline]
  protected def self.same?(name : String, method : String) : Bool
    name.same?(method) || (name.bytesize == method.bytesize && PathSegment.same_bytes?(name.to_unsafe, method.to_unsafe, name.bytesize))
  end

  def each(& : String, V ->) : Nil
    @entries.each { |name, value| yield name, value }
  end

  def keys : Array(String)
    @entries.map(&.[0])
  end
end
