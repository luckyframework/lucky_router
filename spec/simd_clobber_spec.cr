require "./spec_helper"

{% if flag?(:x86_64) && !flag?(:interpreted) %}
  # Keep the inputs unknown to the optimizer while the kernels inline into
  # these callers. Run with --release --mcpu native to exercise wide registers.
  module LuckyRouter::SIMD
    @[NoInline]
    def self.copy_across_masks32(src : UInt64*, dst : UInt64*, bytes : UInt8*)
      a, b, c, d = src[0], src[1], src[2], src[3]
      slash, percent = masks32(bytes)
      dst[0], dst[1], dst[2], dst[3] = a, b, c, d
      slash | percent
    end

    @[NoInline]
    def self.select_across_masked32(bytes : UInt8*, size : Int32, limit : Int32)
      slash, percent = masked32(bytes, size < limit ? size : limit)
      size < limit ? slash : percent
    end
  end

  describe LuckyRouter::SIMD do
    if LuckyRouter::SIMD.available?(:avx2)
      it "preserves a live 256-bit value across VZEROUPPER" do
        src = StaticArray[1_u64, 2_u64, 3_u64, 4_u64]
        dst = StaticArray(UInt64, 4).new(0_u64)
        path = "/" + "a" * 31
        LuckyRouter::SIMD.copy_across_masks32(src.to_unsafe, dst.to_unsafe, path.to_unsafe).should eq(1_u32)
        dst.should eq(src)
      end
    end

    if LuckyRouter::SIMD.available?(:avx512)
      it "preserves the caller's comparison across BZHI" do
        bytes = "/%/%".to_unsafe
        LuckyRouter::SIMD.select_across_masked32(bytes, 3, 4).should eq(5_u32)
        LuckyRouter::SIMD.select_across_masked32(bytes, 4, 3).should eq(2_u32)
      end
    end
  end
{% end %}
