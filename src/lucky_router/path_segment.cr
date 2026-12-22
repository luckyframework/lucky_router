# A borrowed byte view. Keeping the source String alive makes the view safe
# throughout traversal, including dynamic backtracking.
struct LuckyRouter::PathSegment
  SLASH   = '/'.ord.to_u8
  PERCENT = '%'.ord.to_u8

  getter path : String
  getter offset : Int32
  getter length : Int32

  def initialize(@path, @offset, @length)
  end

  # Scans with a raw pointer and wrapping arithmetic: the loop condition
  # already bounds `index`, so per-byte bounds and overflow checks only add
  # branches to the hottest loop in the router.
  @[AlwaysInline]
  def self.read(path : String, offset : Int32) : Tuple(PathSegment, Int32, Bool)
    bytes = path.to_unsafe
    size = path.bytesize
    index = offset
    encoded = false
    while index < size
      byte = bytes[index]
      if byte == SLASH
        break
      elsif byte == PERCENT
        # Keep PathReader's segmentation even for malformed escapes.
        encoded = true
        index &+= 3
      else
        index &+= 1
      end
    end
    length = Math.min(index, size) &- offset
    {new(path, offset, length), index &+ 1, encoded}
  end

  @[AlwaysInline]
  def to_unsafe : UInt8*
    path.to_unsafe + offset
  end

  def to_slice : Bytes
    Slice.new(to_unsafe, length, read_only: true)
  end

  def value : String
    String.new(to_unsafe, length)
  end

  @[AlwaysInline]
  def ==(other : String) : Bool
    length == other.bytesize && PathSegment.same_bytes?(to_unsafe, other.to_unsafe, length)
  end

  # Route literals are short, so a word-at-a-time compare beats a libc call.
  # Reads stay inside both buffers because `length` bytes remain in each.
  @[AlwaysInline]
  def self.same_bytes?(left : UInt8*, right : UInt8*, length : Int32) : Bool
    while length >= 8
      return false unless read_word(left) == read_word(right)
      left += 8
      right += 8
      length &-= 8
    end
    if length >= 4
      return false unless read_half(left) == read_half(right)
      left += 4
      right += 4
      length &-= 4
    end
    while length > 0
      return false unless left.value == right.value
      left += 1
      right += 1
      length &-= 1
    end
    true
  end

  # Compiled walks compare their literals here. From 64 bytes libc wins: it
  # selects the widest vector comparison the CPU supports.
  @[AlwaysInline]
  def self.same_literal?(left : UInt8*, right : UInt8*, length : Int32) : Bool
    length >= LONG ? same_long?(left, right, length) : same_bytes?(left, right, length)
  end

  LONG = 64

  # Out of line, so that callers comparing short literals keep their values
  # in registers.
  @[NoInline]
  def self.same_long?(left : UInt8*, right : UInt8*, length : Int32) : Bool
    left.memcmp(right, length).zero?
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

  def hash(hasher)
    hasher.bytes(to_slice)
  end

  def self.glob_value(path : String, offset : Int32) : String
    suffix = path.to_slice + offset
    length = suffix.size
    length -= 1 if suffix.last? == SLASH && trailing_delimiter?(suffix)
    if suffix.includes?(PERCENT)
      LuckerRouter::PathReader.decode_range(path, offset, length)
    else
      path.byte_slice(offset, length)
    end
  end

  # Only a percent in the two bytes before a final slash can hide it
  # from the segment scanner. In that case replay the scan because an
  # earlier malformed escape might itself have skipped that percent.
  private def self.trailing_delimiter?(suffix : Bytes) : Bool
    last = suffix.size - 1
    return true unless (last >= 1 && suffix[last - 1] == PERCENT) ||
                       (last >= 2 && suffix[last - 2] == PERCENT)

    index = 0
    while index < last
      index += suffix[index] == PERCENT ? 3 : 1
    end
    index == last
  end
end

class String
  # Hash(String, ...) compares its stored key to the borrowed lookup key.
  @[AlwaysInline]
  def ==(other : LuckyRouter::PathSegment) : Bool
    other == self
  end
end
