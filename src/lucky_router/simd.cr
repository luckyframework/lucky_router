# Vector kernels for compiled snapshots, chosen once from the CPU's features.
#
# A kernel indexes a request path in one pass: bit `n` of the index is set
# when byte `n` is a slash, and the scan reports whether the path contains an
# escape. With every segment boundary known up front, a compiled snapshot
# matches a path against whole routes at once rather than one trie level at a
# time: see `ShapeIndex`.
#
# The kernels are inline assembly because Crystal has no vector types. The
# assembler accepts AVX instructions in any function, so a kernel must only be
# reached after `detect` has confirmed that the CPU and the OS support it.
# NEON is part of the AArch64 baseline and needs no detection.
module LuckyRouter::SIMD
  enum Tier : UInt8
    Scalar
    SSE2
    AVX2
    AVX512
    NEON
  end

  # :nodoc:
  # The index covers this many path bytes plus one sentinel bit at the end.
  MAX_PATH = 255

  # :nodoc:
  alias Index = StaticArray(UInt64, 4)

  # :nodoc:
  # The shortest path a kernel indexes: its final block is the 16 bytes that
  # end at the path's last byte, and for a path this long that load starts no
  # earlier than the String's 12-byte header.
  MIN_INDEXED = 4

  # :nodoc:
  SLASHES = 0x2f2f2f2f_u32
  # :nodoc:
  PERCENTS = 0x25252525_u32

  # The widest tier this CPU and OS can run.
  class_getter(detected : Tier) { detect }

  # The tier new snapshots use: the detected one, unless `LUCKY_ROUTER_SIMD`
  # names another tier this CPU can run (`scalar`, `sse2`, `avx2`, `avx512`
  # or `neon`).
  class_getter(tier : Tier) do
    requested = ENV["LUCKY_ROUTER_SIMD"]?.try { |name| Tier.parse?(name) }
    requested && available?(requested) ? requested : detected
  end

  # Whether this CPU and OS can run `tier`. The x86-64 tiers are ordered, so
  # each one implies those below it; NEON is the only AArch64 kernel.
  def self.available?(tier : Tier) : Bool
    {% if flag?(:x86_64) && !flag?(:interpreted) %}
      !tier.neon? && tier <= detected
    {% else %}
      tier.scalar? || tier == detected
    {% end %}
  end

  # :nodoc:
  # A tier the CPU cannot run falls back to the widest one it can.
  def self.kernel(tier : Tier = self.tier) : Kernel
    tier = detected unless available?(tier)
    {% if flag?(:x86_64) && !flag?(:interpreted) %}
      case tier
      in .avx512?         then AVX512.new
      in .avx2?           then AVX2.new
      in .sse2?           then SSE2.new
      in .scalar?, .neon? then Scalar.new
      end
    {% elsif flag?(:aarch64) && !flag?(:interpreted) %}
      tier.neon? ? NEON.new : Scalar.new
    {% else %}
      Scalar.new
    {% end %}
  end

  # :nodoc:
  abstract struct Kernel
    abstract def tier : Tier

    # Fills `slashes` and returns true for a path with no escape. For a path
    # with one it still fills `slashes`, and returns false. A path shorter
    # than `MIN_INDEXED` or longer than `MAX_PATH` is not indexed: the kernel
    # returns false and leaves `slashes` unspecified.
    abstract def index(path : String, slashes : UInt64*) : Bool
  end

  # :nodoc:
  struct Scalar < Kernel
    def tier : Tier
      Tier::Scalar
    end

    @[AlwaysInline]
    def index(path : String, slashes : UInt64*) : Bool
      false
    end
  end

  {% if flag?(:x86_64) && !flag?(:interpreted) %}
    # :nodoc:
    # Up to 32 bytes in one or two SSE2 loads. For 17–31 bytes the
    # blocks overlap, and both copies of each mark land on the same bit.
    @[AlwaysInline]
    def self.short_masks(path : String) : {UInt32, UInt32}
      size = path.bytesize
      return tail_masks(path, 0) if size <= 16
      raise ArgumentError.new("Invalid SIMD path") if size > 32
      shift = size &- 16
      low, percent_low = masks16(path.to_unsafe)
      high, percent_high = masks16(path.to_unsafe + shift)
      {low | high.unsafe_shl(shift), percent_low | percent_high.unsafe_shl(shift)}
    end

    # :nodoc:
    # Scan a terminal capture in a single SSE2 load. As in finish16, the
    # block ends at the last path byte and starts at or after the String
    # header. Ignore all marks before the capture.
    @[AlwaysInline]
    def self.tail_masks(path : String, start : Int32) : {UInt32, UInt32}
      size = path.bytesize
      raise ArgumentError.new("Invalid SIMD tail") unless size >= MIN_INDEXED && 0 <= start < size && size &- start <= 16
      slash, percent = masks16(path.to_unsafe + size - 16)
      shift = 16 &- (size &- start)
      {slash.unsafe_shr(shift), percent.unsafe_shr(shift)}
    end

    # :nodoc:
    # SSE2 is part of the x86-64 baseline.
    struct SSE2 < Kernel
      def tier : Tier
        Tier::SSE2
      end

      def index(path : String, slashes : UInt64*) : Bool
        size = path.bytesize
        return false if size > MAX_PATH || size < MIN_INDEXED
        bytes = path.to_unsafe
        percents = 0_u32
        done = 0
        while size &- done >= 64
          word = 0_u64
          {0, 16, 32, 48}.each do |bit|
            slash, percent = SIMD.masks16(bytes + done + bit)
            word |= slash.to_u64!.unsafe_shl(bit)
            percents |= percent
          end
          slashes[done >> 6] = word
          done &+= 64
        end
        SIMD.finish16(bytes, size, done, 0, 0_u64, slashes, percents)
      end
    end

    # :nodoc:
    struct AVX2 < Kernel
      def tier : Tier
        Tier::AVX2
      end

      def index(path : String, slashes : UInt64*) : Bool
        size = path.bytesize
        return false if size > MAX_PATH || size < MIN_INDEXED
        bytes = path.to_unsafe
        percents = 0_u32
        done = 0
        while size &- done >= 64
          low, percent_low = SIMD.masks32(bytes + done)
          high, percent_high = SIMD.masks32(bytes + done + 32)
          slashes[done >> 6] = low.to_u64! | high.to_u64!.unsafe_shl(32)
          percents |= percent_low | percent_high
          done &+= 64
        end
        word = 0_u64
        bit = 0
        if size &- done >= 32
          slash, percent = SIMD.masks32(bytes + done)
          word = slash.to_u64!
          percents |= percent
          bit = 32
        end
        SIMD.finish16(bytes, size, done, bit, word, slashes, percents)
      end
    end

    # :nodoc:
    # Uses the 256-bit forms of AVX-512BW/VL. Masked loads read exactly the
    # path's bytes, and staying off the 512-bit registers avoids the frequency
    # drop that even light use of them causes on older Intel server CPUs.
    struct AVX512 < Kernel
      def tier : Tier
        Tier::AVX512
      end

      def index(path : String, slashes : UInt64*) : Bool
        size = path.bytesize
        return false if size > MAX_PATH
        bytes = path.to_unsafe
        percents = 0_u32
        done = 0
        # The last word holds the sentinel, even when no path bytes remain.
        loop do
          remaining = size &- done
          slash, percent = SIMD.masked32(bytes + done, remaining)
          word = slash.to_u64!
          percents |= percent
          if remaining > 32
            slash, percent = SIMD.masked32(bytes + done + 32, remaining &- 32)
            word |= slash.to_u64!.unsafe_shl(32)
            percents |= percent
          end
          if remaining < 64
            slashes[done >> 6] = word | 1_u64.unsafe_shl(remaining)
            break
          end
          slashes[done >> 6] = word
          done &+= 64
        end
        percents == 0
      end
    end

    # Completes the index's last word, which starts at byte `done` and whose
    # first `bit` bytes are already in `word`, in 16-byte blocks. The final
    # partial block is read as the 16 bytes that end at the path's last byte
    # (see `MIN_INDEXED`). The word is built in a register and stored once,
    # with the sentinel.
    @[AlwaysInline]
    protected def self.finish16(bytes : UInt8*, size : Int32, done : Int32, bit : Int32, word : UInt64, slashes : UInt64*, percents : UInt32) : Bool
      remaining = size &- done
      while bit &+ 16 <= remaining
        slash, percent = masks16(bytes + done + bit)
        word |= slash.to_u64!.unsafe_shl(bit)
        percents |= percent
        bit &+= 16
      end
      if bit < remaining
        # Drop the bits of the bytes before this block: earlier blocks
        # covered them, or they belong to the String header.
        overlap = bit &+ 16 &- remaining
        slash, percent = masks16(bytes + size - 16)
        word |= slash.unsafe_shr(overlap).to_u64!.unsafe_shl(bit)
        percents |= percent.unsafe_shr(overlap)
      end
      slashes[done >> 6] = word | 1_u64.unsafe_shl(remaining)
      percents == 0
    end

    # One bit per byte of a 16-byte block: slashes, then percent signs.
    @[AlwaysInline]
    protected def self.masks16(pointer : UInt8*) : {UInt32, UInt32}
      slash = uninitialized UInt32
      percent = uninitialized UInt32
      asm(
        "movdqu ($2), %xmm0
         movd $3, %xmm1
         pshufd $$0, %xmm1, %xmm1
         movd $4, %xmm2
         pshufd $$0, %xmm2, %xmm2
         pcmpeqb %xmm0, %xmm1
         pcmpeqb %xmm0, %xmm2
         pmovmskb %xmm1, $0
         pmovmskb %xmm2, $1"
              : "=&r"(slash), "=&r"(percent)
              : "r"(pointer), "r"(SLASHES), "r"(PERCENTS)
              : "xmm0", "xmm1", "xmm2", "memory"
      )
      {slash, percent}
    end

    # VZEROUPPER clears the upper lanes of registers 0–15, including any
    # wide values the caller keeps live across this block. Use xmm names
    # because LLVM silently drops ymm clobbers in builds without AVX.
    @[AlwaysInline]
    protected def self.masks32(pointer : UInt8*) : {UInt32, UInt32}
      slash = uninitialized UInt32
      percent = uninitialized UInt32
      asm(
        "vmovdqu ($2), %ymm0
         vmovd $3, %xmm1
         vpbroadcastb %xmm1, %ymm1
         vmovd $4, %xmm2
         vpbroadcastb %xmm2, %ymm2
         vpcmpeqb %ymm0, %ymm1, %ymm1
         vpcmpeqb %ymm0, %ymm2, %ymm2
         vpmovmskb %ymm1, $0
         vpmovmskb %ymm2, $1
         vzeroupper"
              : "=&r"(slash), "=&r"(percent)
              : "r"(pointer), "r"(SLASHES), "r"(PERCENTS)
              : "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7",
                "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15", "memory"
      )
      {slash, percent}
    end

    # As `masks32`, for the first `remaining` bytes of a block that may run
    # past the end of the path. BZHI saturates, so any count of 32 or more
    # selects the whole block; masked-out bytes are neither read nor matched.
    # BZHI changes EFLAGS. LLVM's x86 clobber name for it is "flags".
    # The space in `{ %k1}` keeps the mask from reading as a macro tag.
    @[AlwaysInline]
    protected def self.masked32(pointer : UInt8*, remaining : Int32) : {UInt32, UInt32}
      slash = uninitialized UInt32
      percent = uninitialized UInt32
      asm(
        "bzhil $3, $4, %eax
         kmovd %eax, %k1
         vmovdqu8 ($2), %ymm16{ %k1}{z}
         vpbroadcastb $5, %ymm17
         vpcmpeqb %ymm16, %ymm17, %k2
         vpbroadcastb $6, %ymm17
         vpcmpeqb %ymm16, %ymm17, %k3
         kmovd %k2, $0
         kmovd %k3, $1"
              : "=&r"(slash), "=&r"(percent)
              : "r"(pointer), "r"(remaining), "r"(UInt32::MAX), "r"(SLASHES), "r"(PERCENTS)
              : "eax", "k1", "k2", "k3", "ymm16", "ymm17", "flags", "memory"
      )
      {slash, percent}
    end

    private XCR0_AVX    = 0x06_u64
    private XCR0_AVX512 = 0xe6_u64

    private def self.detect : Tier
      max_leaf, _, _, _ = cpuid(0_u32)
      _, _, ecx1, _ = cpuid(1_u32)
      # OSXSAVE and AVX: without both, XGETBV is not available to ask whether
      # the OS preserves the wider registers.
      return Tier::SSE2 unless max_leaf >= 7 && ecx1.bit(27) == 1 && ecx1.bit(28) == 1
      xcr0 = xgetbv
      return Tier::SSE2 unless xcr0 & XCR0_AVX == XCR0_AVX
      _, ebx7, _, _ = cpuid(7_u32)
      return Tier::SSE2 unless ebx7.bit(5) == 1
      # AVX-512F, BW and VL, with BMI2 for the masked kernel's BZHI.
      wide = ebx7.bit(16) == 1 && ebx7.bit(30) == 1 && ebx7.bit(31) == 1 && ebx7.bit(8) == 1
      wide && xcr0 & XCR0_AVX512 == XCR0_AVX512 ? Tier::AVX512 : Tier::AVX2
    end

    private def self.cpuid(leaf : UInt32) : {UInt32, UInt32, UInt32, UInt32}
      eax = uninitialized UInt32
      ebx = uninitialized UInt32
      ecx = uninitialized UInt32
      edx = uninitialized UInt32
      asm("cpuid"
              : "={eax}"(eax), "={ebx}"(ebx), "={ecx}"(ecx), "={edx}"(edx)
              : "{eax}"(leaf), "{ecx}"(0_u32))
      {eax, ebx, ecx, edx}
    end

    private def self.xgetbv : UInt64
      low = uninitialized UInt32
      high = uninitialized UInt32
      asm("xgetbv" : "={eax}"(low), "={edx}"(high) : "{ecx}"(0_u32))
      (high.to_u64 << 32) | low.to_u64
    end
  {% elsif flag?(:aarch64) && !flag?(:interpreted) %}
    # :nodoc:
    # NEON has no instruction that packs a comparison into one bit per byte.
    # Each kernel block keeps one distinct bit of every matching byte and
    # folds neighbours together with pairwise adds until a block's bits fill
    # the low end of the register.
    #
    # Blocks overlap rather than read past the path: the last block of each
    # size class ends at the path's last byte, and the bits it shares with an
    # earlier block agree. For a path under 16 bytes that block starts inside
    # the String's header, whose bits are shifted out.
    struct NEON < Kernel
      def tier : Tier
        Tier::NEON
      end

      def index(path : String, slashes : UInt64*) : Bool
        size = path.bytesize
        return false if size > MAX_PATH || size < MIN_INDEXED
        bytes = path.to_unsafe
        sentinel = 1_u64.unsafe_shl(size & 63)
        if size < 16
          # The block's first bytes belong to the String header. Each byte
          # has one bit in the slash mask and four in the percent mask.
          slash, percent = SIMD.masks16(bytes + size - 16)
          slashes[0] = slash.unsafe_shr(16 &- size) | sentinel
          return percent.unsafe_shr((16 &- size).unsafe_shl(2)) == 0
        end
        if size < 32
          low, percent_low = SIMD.masks16(bytes)
          high, percent_high = SIMD.masks16(bytes + size - 16)
          slashes[0] = low | high.unsafe_shl(size &- 16) | sentinel
          return (percent_low | percent_high) == 0
        end
        if size < 64
          low, percent_low = SIMD.masks32(bytes)
          high, percent_high = SIMD.masks32(bytes + size - 32)
          slashes[0] = low | high.unsafe_shl(size &- 32) | sentinel
          return (percent_low | percent_high) == 0
        end
        percents = 0_u64
        done = 0
        while size &- done >= 64
          word, percent = SIMD.masks64(bytes + done)
          slashes[done >> 6] = word
          percents |= percent
          done &+= 64
        end
        # The last word holds the path's final `size & 63` bytes, which are
        # the top bits of the block that ends at the last byte. The split
        # shift leaves nothing when the path ends on a word boundary.
        word, percent = SIMD.masks64(bytes + size - 64)
        slashes[done >> 6] = word.unsafe_shr(1).unsafe_shr(63 &- (size & 63)) | sentinel
        (percents | percent) == 0
      end
    end

    # :nodoc:
    # Scans the last bytes of a path, from `start`, in a single load. As in
    # the kernel, the block ends at the last path byte and starts at or after
    # the String header. Returns a bit per slash and a value that is non-zero
    # when there is a percent sign.
    @[AlwaysInline]
    def self.tail_masks(path : String, start : Int32) : {UInt32, UInt32}
      size = path.bytesize
      raise ArgumentError.new("Invalid SIMD tail") unless size >= MIN_INDEXED && 0 <= start < size && size &- start <= 16
      slash, percent = masks16(path.to_unsafe + size - 16)
      shift = 16 &- (size &- start)
      {slash.unsafe_shr(shift).to_u32!, percent.unsafe_shr(shift.unsafe_shl(2)) == 0 ? 0_u32 : 1_u32}
    end

    # :nodoc:
    # A bit per slash in a path of 4 to 32 bytes, and the offset of its last
    # percent sign, or -1 without one. Up to 16 bytes take one load, as in
    # `tail_masks`. Longer paths take two, one at each end, and both copies
    # of a mark in the overlap land on the same bit.
    @[AlwaysInline]
    def self.short_marks(path : String) : {UInt32, Int32}
      size = path.bytesize
      raise ArgumentError.new("Invalid SIMD path") unless MIN_INDEXED <= size <= 32
      bytes = path.to_unsafe
      if size <= 16
        slash, percent = masks16(bytes + size - 16)
        shift = 16 &- size
        {slash.unsafe_shr(shift).to_u32!, last_mark(percent.unsafe_shr(shift.unsafe_shl(2)))}
      else
        shift = size &- 16
        low, percent_low = masks16(bytes)
        high, percent_high = masks16(bytes + shift)
        last = percent_high == 0 ? last_mark(percent_low) : last_mark(percent_high) &+ shift
        {(low | high.unsafe_shl(shift)).to_u32!, last}
      end
    end

    # The offset of the last marked byte in a mask of four bits per byte, or
    # -1 for an empty mask.
    @[AlwaysInline]
    private def self.last_mark(marks : UInt64) : Int32
      (63 &- marks.leading_zeros_count).unsafe_shr(2)
    end

    # :nodoc:
    # 0x01 to 0x80 in each eight bytes: the bit a matching byte keeps.
    BITS = 0x8040201008040201_u64

    # One bit per byte of a 16-byte block that is a slash, and a value that
    # is non-zero when the block holds a percent sign.
    @[AlwaysInline]
    protected def self.masks16(pointer : UInt8*) : {UInt64, UInt64}
      slash = uninitialized UInt64
      percent = uninitialized UInt64
      asm(
        "ldr q0, [$2]
         movi v4.16b, #0x2f
         movi v5.16b, #0x25
         dup v6.2d, $3
         cmeq v16.16b, v0.16b, v5.16b
         cmeq v0.16b, v0.16b, v4.16b
         and v0.16b, v0.16b, v6.16b
         addp v0.16b, v0.16b, v0.16b
         addp v0.16b, v0.16b, v0.16b
         addp v0.16b, v0.16b, v0.16b
         umov ${0:w}, v0.h[0]
         shrn v16.8b, v16.8h, #4
         fmov $1, d16"
              : "=&r"(slash), "=&r"(percent)
              : "r"(pointer), "r"(BITS)
              : "v0", "v4", "v5", "v6", "v16", "memory"
      )
      {slash, percent}
    end

    @[AlwaysInline]
    protected def self.masks32(pointer : UInt8*) : {UInt64, UInt64}
      slash = uninitialized UInt64
      percent = uninitialized UInt64
      asm(
        "ldp q0, q1, [$2]
         movi v4.16b, #0x2f
         movi v5.16b, #0x25
         dup v6.2d, $3
         cmeq v16.16b, v0.16b, v5.16b
         cmeq v17.16b, v1.16b, v5.16b
         cmeq v0.16b, v0.16b, v4.16b
         cmeq v1.16b, v1.16b, v4.16b
         orr v16.16b, v16.16b, v17.16b
         and v0.16b, v0.16b, v6.16b
         and v1.16b, v1.16b, v6.16b
         addp v0.16b, v0.16b, v1.16b
         addp v0.16b, v0.16b, v0.16b
         addp v0.16b, v0.16b, v0.16b
         fmov ${0:w}, s0
         shrn v16.8b, v16.8h, #4
         fmov $1, d16"
              : "=&r"(slash), "=&r"(percent)
              : "r"(pointer), "r"(BITS)
              : "v0", "v1", "v4", "v5", "v6", "v16", "v17", "memory"
      )
      {slash, percent}
    end

    @[AlwaysInline]
    protected def self.masks64(pointer : UInt8*) : {UInt64, UInt64}
      slash = uninitialized UInt64
      percent = uninitialized UInt64
      asm(
        "ldp q0, q1, [$2]
         ldp q2, q3, [$2, #32]
         movi v4.16b, #0x2f
         movi v5.16b, #0x25
         dup v6.2d, $3
         cmeq v16.16b, v0.16b, v5.16b
         cmeq v17.16b, v1.16b, v5.16b
         cmeq v18.16b, v2.16b, v5.16b
         cmeq v19.16b, v3.16b, v5.16b
         cmeq v0.16b, v0.16b, v4.16b
         cmeq v1.16b, v1.16b, v4.16b
         cmeq v2.16b, v2.16b, v4.16b
         cmeq v3.16b, v3.16b, v4.16b
         orr v16.16b, v16.16b, v17.16b
         orr v18.16b, v18.16b, v19.16b
         orr v16.16b, v16.16b, v18.16b
         and v0.16b, v0.16b, v6.16b
         and v1.16b, v1.16b, v6.16b
         and v2.16b, v2.16b, v6.16b
         and v3.16b, v3.16b, v6.16b
         addp v0.16b, v0.16b, v1.16b
         addp v2.16b, v2.16b, v3.16b
         addp v0.16b, v0.16b, v2.16b
         addp v0.16b, v0.16b, v0.16b
         fmov $0, d0
         shrn v16.8b, v16.8h, #4
         fmov $1, d16"
              : "=&r"(slash), "=&r"(percent)
              : "r"(pointer), "r"(BITS)
              : "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v16", "v17", "v18", "v19", "memory"
      )
      {slash, percent}
    end

    private def self.detect : Tier
      Tier::NEON
    end
  {% else %}
    private def self.detect : Tier
      Tier::Scalar
    end
  {% end %}
end
