# :nodoc:
# An unseeded multiply-fold hash over every byte, for tables whose keys are
# fixed when a snapshot is built. Short keys use overlapping reads; longer keys
# fold eight bytes at a time and finish with the final, possibly overlapping,
# word. The length is mixed in so overlapping reads cannot alias across lengths.
module LuckyRouter::ByteHash
  K0 = 0x9E3779B97F4A7C15_u64
  K1 = 0xD6E8FEB86659FD93_u64

  # `key` replaces the constant every word is combined with, for a table that
  # wants a different arrangement of the same keys.
  @[AlwaysInline]
  def self.hash(pointer : UInt8*, length : Int32, key : UInt64 = K0) : UInt64
    if length >= 8
      hash = K1 &* length.to_u64!
      index = 0
      while index &+ 8 < length
        hash = mix(read_word(pointer + index) ^ key, hash ^ K1)
        index &+= 8
      end
      mix(read_word(pointer + (length &- 8)) ^ key, hash ^ K1)
    else
      word = if length >= 4
               read_half(pointer).to_u64! | (read_half(pointer + (length &- 4)).to_u64! << 32)
             elsif length > 0
               pointer[0].to_u64! | (pointer[length >> 1].to_u64! << 8) | (pointer[length &- 1].to_u64! << 16)
             else
               0_u64
             end
      mix(word ^ key, K1 &* (length.to_u64! &+ 1))
    end
  end

  # A hash of a length alone, for a table in which it identifies a key.
  @[AlwaysInline]
  def self.hash(length : Int32, key : UInt64) : UInt64
    mix(length.to_u64! ^ key, K1)
  end

  # A hash of a length and four of a key's bytes. The length sits above the
  # sample, so two keys share an input only when they share both.
  @[AlwaysInline]
  def self.hash(length : Int32, sample : UInt32, key : UInt64) : UInt64
    mix((length.to_u64!.unsafe_shl(32) | sample) ^ key, K1)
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

# :nodoc:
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
  @unique_long_lengths = true
  getter size : Int32

  # Later duplicates replace earlier values, as with Hash#[]=.
  def initialize(pairs : Enumerable(Tuple(String, V)))
    unique = Hash(String, V).new
    # A long length can stand in for the hash if it picks out at most
    # one key. Track lengths modulo 64 without allocating another table.
    # An alias just keeps the full byte hash for all long keys.
    seen = 0_u64
    pairs.each do |key, value|
      if key.bytesize >= PathSegment::LONG
        bit = 1_u64 << (key.bytesize & 63)
        @unique_long_lengths = false if seen & bit != 0
        seen |= bit
      end
      unique[key] = value
    end
    @size = unique.size
    capacity = Math.pw2ceil(Math.max(@size * 2, 4))
    @mask = capacity - 1
    @entries = Array(Entry(V)?).new(capacity, nil)
    unique.each do |key, value|
      length = key.bytesize
      hash = length >= PathSegment::LONG ? long_hash(key.to_unsafe, length) : ByteHash.hash(key.to_unsafe, length)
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

  @[AlwaysInline]
  private def long_hash(pointer : UInt8*, length : Int32) : UInt64
    # The probe still checks the length and compares every byte.
    @unique_long_lengths ? (length.to_u64! &* ByteHash::K0).rotate_left(32) : ByteHash.hash(pointer, length)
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
      {% if long %}
        hash = long_hash(pointer, length)
      {% else %}
        hash = ByteHash.hash(pointer, length)
      {% end %}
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

# :nodoc:
# The exact-path index of a snapshot: the static routes of every method in one
# table, held inline by the matcher.
#
# A hit is decided by loads that depend on one another, not by the hashing,
# so the table keeps that chain short: the matcher's own fields give the slot
# array, a slot holds the tag, length, key and method, and the key's bytes are
# the last load. The method is folded into the hash instead of selecting a
# table first.
#
# Requests cannot insert, so the arrangement of the keys is chosen once: the
# table is laid out with several salts and keeps the one that leaves the
# fewest keys away from their first slot.
struct LuckyRouter::StaticIndex(T)
  # `word` is the method's last eight bytes, or all of a shorter one, so that
  # most methods compare as one integer.
  private record Entry(T), tag : UInt32, method_size : Int32, key : String, word : UInt64, method : String, payload : T

  # Salts tried for a table of up to `SALT_BUDGET / SALTS` keys; a larger
  # table tries fewer, down to one, so that building it stays linear.
  SALTS       =     16
  SALT_BUDGET = 65_536

  # A slot with a zero tag is empty.
  @entries : Pointer(Entry(T))
  @mask = 0
  @max_length = -1
  @unique_long_lengths = true
  @salt = ByteHash::K0
  # One four-byte sample offset per short key length, or a sentinel.
  ABSENT   = -2_i8
  FULL_KEY = -1_i8
  @offsets = StaticArray(Int8, PathSegment::LONG).new(ABSENT)

  def initialize
    @entries = Pointer(Entry(T)).malloc(1)
  end

  def initialize(routes : Hash(String, Hash(String, T)))
    count = routes.sum(&.[1].size)
    choose_offsets(routes)
    # A long length can stand in for the hash when it picks out one path.
    lengths = Hash(Int32, String).new
    routes.each_value do |paths|
      paths.each_key do |path|
        next if path.bytesize < PathSegment::LONG
        other = lengths.put_if_absent(path.bytesize & 63, path)
        @unique_long_lengths = false unless other == path
      end
    end
    @mask = Math.pw2ceil(Math.max(count * 2, 4)) - 1
    @salt = best_salt(routes, count)
    @entries = Pointer(Entry(T)).malloc(@mask + 1)
    routes.each do |method, paths|
      paths.each do |path, payload|
        length = path.bytesize
        hash = hash(word(method), path.to_unsafe, length)
        index = hash.to_i32! & @mask
        while @entries[index].tag != 0
          index = (index &+ 1) & @mask
        end
        @entries[index] = Entry(T).new(tag(hash), method.bytesize, path, word(method), method, payload)
        @max_length = length if length > @max_length
      end
    end
  end

  # Pick a window that distinguishes all distinct paths of a given
  # length. Start at the end since routes often share a prefix. A sample
  # chooses a slot only, and lookup always compares the complete path.
  private def choose_offsets(routes) : Nil
    groups = Hash(Int32, Set(String)).new { |hash, length| hash[length] = Set(String).new }
    routes.each_value do |paths|
      paths.each_key do |path|
        length = path.bytesize
        if length < PathSegment::LONG
          @offsets[length] = FULL_KEY
          groups[length] << path if length >= 4
        end
      end
    end
    groups.each do |length, paths|
      seen = Set(UInt32).new
      (length - 4).downto(0) do |offset|
        seen.clear
        if paths.all? { |path| seen.add?(read(path.to_unsafe + offset, UInt32)) }
          @offsets[length] = offset.to_i8
          break
        end
      end
    end
  end

  private def best_salt(routes : Hash(String, Hash(String, T)), count : Int32) : UInt64
    used = Bytes.new(@mask + 1)
    best = @salt
    fewest = Int32::MAX
    (SALT_BUDGET // Math.max(count, 1)).clamp(1, SALTS).times do
      displaced = displaced(routes, used)
      best, fewest = @salt, displaced if displaced < fewest
      break if fewest == 0
      @salt = (@salt ^ (@salt >> 29)) &* ByteHash::K1 &+ ByteHash::K0
    end
    best
  end

  # How many slots the keys' probes pass over, in all, with the current salt.
  private def displaced(routes : Hash(String, Hash(String, T)), used : Bytes) : Int32
    used.fill(0_u8)
    total = 0
    routes.each do |method, paths|
      paths.each_key do |path|
        index = hash(word(method), path.to_unsafe, path.bytesize).to_i32! & @mask
        while used[index] == 1
          index = (index &+ 1) & @mask
          total += 1
        end
        used[index] = 1_u8
      end
    end
    total
  end

  @[AlwaysInline]
  def lookup(method : String, path : String | Bytes) : T?
    length = path.bytesize
    return if length > @max_length
    return lookup_long(method, path) if length >= PathSegment::LONG
    return if @offsets.unsafe_fetch(length) == ABSENT
    word = word(method)
    hash = short_hash(word, path.to_unsafe, length)
    index = hash.to_i32! & @mask
    while (entry = @entries + index).value.tag != 0
      if entry.value.tag == tag(hash) && same_method?(entry, method, word) && entry.value.key.bytesize == length &&
         same?(entry.value.key.to_unsafe, path.to_unsafe, length)
        return entry.value.payload
      end
      index = (index &+ 1) & @mask
    end
    nil
  end

  # Long keys compare through libc out of line, so that call does not cost
  # the short path its registers.
  @[NoInline]
  protected def lookup_long(method : String, path : String | Bytes) : T?
    length = path.bytesize
    word = word(method)
    hash = hash(word, path.to_unsafe, length)
    index = hash.to_i32! & @mask
    while (entry = @entries + index).value.tag != 0
      if entry.value.tag == tag(hash) && same_method?(entry, method, word) && entry.value.key.bytesize == length &&
         PathSegment.same_long?(entry.value.key.to_unsafe, path.to_unsafe, length)
        return entry.value.payload
      end
      index = (index &+ 1) & @mask
    end
    nil
  end

  # The probe still checks the length and compares every byte of a long key.
  @[AlwaysInline]
  private def hash(word : UInt64, pointer : UInt8*, length : Int32) : UInt64
    if length < PathSegment::LONG
      short_hash(word, pointer, length)
    elsif @unique_long_lengths
      ByteHash.hash(length, key(word))
    else
      ByteHash.hash(pointer, length, key(word))
    end
  end

  @[AlwaysInline]
  private def short_hash(word : UInt64, pointer : UInt8*, length : Int32) : UInt64
    offset = @offsets.unsafe_fetch(length)
    if offset >= 0
      sample = read(pointer + offset, UInt32)
      return ByteHash.hash(length, sample, key(word))
    end
    ByteHash.hash(pointer, length, key(word))
  end

  @[AlwaysInline]
  private def tag(hash : UInt64) : UInt32
    (hash >> 32).to_u32! | 1_u32
  end

  # The last eight bytes of a method, or all of a shorter one. The load ends
  # at the method's last byte, so for a short method it starts inside the
  # String's own header, and those bytes are shifted out.
  @[AlwaysInline]
  private def word(method : String) : UInt64
    size = method.bytesize
    word = uninitialized UInt64
    pointerof(word).as(UInt8*).copy_from(method.to_unsafe + size - 8, 8)
    size >= 8 ? word : word.unsafe_shr(8).unsafe_shr(56 &- size.unsafe_shl(3))
  end

  # The salt, changed by the method. It is ready before the path's bytes
  # are, so it adds nothing to a lookup's wait.
  @[AlwaysInline]
  private def key(word : UInt64) : UInt64
    @salt ^ (word &* ByteHash::K1)
  end

  @[AlwaysInline]
  private def same_method?(entry : Pointer(Entry(T)), method : String, word : UInt64) : Bool
    entry.value.word == word && entry.value.method_size == method.bytesize && (method.bytesize <= 8 || same_long_method?(entry.value.method, method))
  end

  @[NoInline]
  private def same_long_method?(name : String, method : String) : Bool
    name == method
  end

  # Whole words, the last of which overlaps the one before, so that a path
  # compares without a byte loop.
  @[AlwaysInline]
  private def same?(left : UInt8*, right : UInt8*, size : Int32) : Bool
    if size >= 8
      index = 0
      while index &+ 8 < size
        return false unless read(left + index, UInt64) == read(right + index, UInt64)
        index &+= 8
      end
      read(left + (size &- 8), UInt64) == read(right + (size &- 8), UInt64)
    elsif size >= 4
      read(left, UInt32) == read(right, UInt32) && read(left + (size &- 4), UInt32) == read(right + (size &- 4), UInt32)
    elsif size > 0
      left[0] == right[0] && left[size.unsafe_shr(1)] == right[size.unsafe_shr(1)] && left[size &- 1] == right[size &- 1]
    else
      true
    end
  end

  @[AlwaysInline]
  private def read(pointer : UInt8*, type : U.class) : U forall U
    value = uninitialized U
    pointerof(value).as(UInt8*).copy_from(pointer, sizeof(U))
    value
  end
end

# :nodoc:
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
