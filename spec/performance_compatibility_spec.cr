require "./spec_helper"

# Every kind of snapshot must agree with the live router on the payload, the
# captures and their order.
private def expect_live_matches(router, paths)
  snapshots = {router.compile, router.compile(static_index: false), router.compile(simd: :scalar)}
  paths.each do |path|
    {"get", "post", "head"}.each do |method|
      live = router.match(method, path)
      snapshots.each do |snapshot|
        snapshot.match_payload(method, path).should eq(live.try(&.payload)), "#{method} #{path}"
        found = snapshot.match(method, path)
        found.try(&.payload).should eq(live.try(&.payload)), "#{method} #{path}"
        found.try(&.params.to_a).should eq(live.try(&.params.to_a)), "#{method} #{path}"
      end
    end
  end
end

describe "allocation-conscious matching" do
  it "preserves branch insertion priority across different capture names" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/:a/:tail/x", :first)
    router.add("get", "/:b/fixed/:tail", :second)
    result = router.match!("get", "/foo/fixed/x")
    result.payload.should eq(:first)
    result.params.should eq({"a" => "foo", "tail" => "fixed"})
    router.match_payload("get", "/foo/fixed/x").should eq(:first)
  end

  it "retains outermost captures when names repeat" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/:id/:id", :show)
    router.match!("get", "/outer/inner").params.should eq({"id" => "outer"})
  end

  it "observes mutations through all public route containers" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/fixed", :original)
    leaf = router.root.static_parts[""].static_parts["fixed"]
    leaf.method_to_payload["get"] = :changed
    router.match_payload("get", "/fixed").should eq(:changed)
    router.match!("get", "/fixed").payload.should eq(:changed)
    router.root.static_parts[""].static_parts.delete("fixed")
    router.match("get", "/fixed").should be_nil
    router.root.process_parts(LuckyRouter::PathPart.split_path("/:id"), "get", :dynamic)
    router.match!("get", "/new").params.should eq({"id" => "new"})
    router.root.static_parts[""].dynamic_parts.clear
    router.match_payload("get", "/new").should be_nil
  end

  it "keeps each match's mutable parameter hash independent" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/fixed", :show)
    first = router.match!("get", "/fixed")
    copy = first
    copy.params["extra"] = "value"
    first.params["extra"].should eq("value")
    router.match!("get", "/fixed").params.should be_empty
  end

  it "preserves decoded-after-split and malformed escape behavior" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/users/:id", :show)
    {"a%2Fb" => "a/b", "%FF" => String.new(Bytes[255]), "%00" => "\u0000", "%A%20" => "%A ", "a+b" => "a+b", "%/" => "%/", "%2" => "%2"}.each do |input, expected|
      router.match!("get", "/users/#{input}").params["id"].should eq(expected)
    end
    router.add("get", "/static/a%2Fb", :encoded)
    router.match_payload("get", "/static/a%2fb").should eq(:encoded)
  end

  it "compares unaligned literals through the last byte of each block" do
    {0, 1, 7, 8, 15, 16, 31, 32, 63, 64, 65, 127, 128, 129, 256}.each do |length|
      left = "x" + "a" * length
      right = Bytes.new(length + 3, 'a'.ord.to_u8)
      a = left.to_unsafe + 1
      b = right.to_unsafe + 3
      LuckyRouter::PathSegment.same_bytes?(a, b, length).should be_true
      LuckyRouter::PathSegment.same_literal?(a, b, length).should be_true
      length.times do |index|
        b[index] = 0_u8
        LuckyRouter::PathSegment.same_bytes?(a, b, length).should be_false
        LuckyRouter::PathSegment.same_literal?(a, b, length).should be_false
        b[index] = 'a'.ord.to_u8
      end
    end
  end

  LuckyRouter::SIMD::Tier.each do |tier|
    next unless LuckyRouter::SIMD.available?(tier)

    describe "#{tier} path index" do
      it "reports the requested tier" do
        LuckyRouter::Matcher(Symbol).new.compile(simd: tier).simd.should eq(tier)
      end

      it "marks every slash and the end of the path, and rejects escapes" do
        kernel = LuckyRouter::SIMD.kernel(tier)
        random = Random.new(tier.value.to_u64)
        (0..300).each do |size|
          4.times do
            path = String.build do |io|
              size.times { io << (random.rand(5).zero? ? '/' : ('a'.ord + random.rand(26)).chr) }
            end
            slashes = uninitialized LuckyRouter::SIMD::Index
            unless kernel.index(path, slashes.to_unsafe)
              # Only the scalar tier and out-of-range sizes may decline.
              shortest = tier.avx512? ? 0 : 4
              (tier.scalar? || size > LuckyRouter::SIMD::MAX_PATH || size < shortest).should be_true
              next
            end
            expected = (0...size).select { |index| path.to_unsafe[index] === '/' } << size
            found = (0..size).select { |index| slashes[index >> 6].bit(index & 63) == 1 }
            found.should eq(expected)

            next if size.zero?
            escaped = path.sub(random.rand(size), '%')
            kernel.index(escaped, slashes.to_unsafe).should be_false
            # An escaped path's slashes are still indexed.
            next if tier.scalar? || size > LuckyRouter::SIMD::MAX_PATH || size < LuckyRouter::SIMD::MIN_INDEXED
            expected = (0...size).select { |index| escaped.to_unsafe[index] === '/' } << size
            (0..size).select { |index| slashes[index >> 6].bit(index & 63) == 1 }.should eq(expected)
          end
        end
      end

      it "selects leading captures by method and suffix without changing priority" do
        router = LuckyRouter::Matcher(Int32).new
        100.times { |i| router.add("get", "/:param#{i}/end#{i}", i + 1) }
        router.add("post", "/:other/end99", 101)
        router.add("get", "/:item/a//b", 102)
        router.add("get", "/:item/longer-than-a-block", 103)
        router.add("get", "/fixed/end99", 104)
        # Bypass the duplicate route check to exercise sibling priority.
        router.root.process_parts(LuckyRouter::PathPart.split_path("/:later/end99"), "get", 105)
        compiled = router.compile(simd: tier)
        paths = [
          "/value/end99", "/value/end99/", "/value/end99//", "//end99", "/end99",
          "value/end99", "/value/", "/missing", "/value/end98", "/value/end100",
          "/x/a//b", "/x/a/b", "/x/longer-than-a-block", "/é/end99",
          "/fixed/end99", "/%66ixed/end99", "/a%2Fb/end99", "/a%/b/end99",
          "/x/%65nd99", "/x/end%39%39", "/x/end99%/", "/x/END99",
        ]
        (0..18).each { |size| paths << "/" + "x" * size + "/end99" }
        paths.each do |path|
          ["get".dup, "head", "post", "delete"].each do |method|
            expected = router.match(method, path)
            actual = compiled.match(method, path)
            actual.try(&.payload).should eq(expected.try(&.payload)), "#{method} #{path}"
            actual.try(&.params.to_a).should eq(expected.try(&.params.to_a)), "#{method} #{path}"
            compiled.match_payload(method, path).should eq(expected.try(&.payload)), "#{method} #{path}"
          end
        end
      end

      it "distinguishes literal suffixes from deeper captures and globs across scan blocks" do
        router = LuckyRouter::Matcher(Symbol).new
        router.add("get", "/:user/edit", :edit)
        router.add("get", "/:locale/edit/:id", :id)
        router.add("get", "/:locale/files/*:rest", :files)
        router.add("post", "/:user/edit", :post)
        snapshot = router.compile(simd: tier)
        {"", "x", "%41", "%2F", "x%", "x%2", "%/x", "%%/", "猫"}.each do |value|
          (0..28).each do |length|
            prefix = "/" + "x" * length + value
            {"/edit", "/edit/", "/edit//", "/edit/42", "/%65dit", "/files/a/b/", "/files/%2F", "/miss"}.each do |tail|
              path = prefix + tail
              {"get", "post"}.each do |method|
                live = router.match(method, path)
                found = snapshot.match(method, path)
                found.try(&.params.to_a).should eq(live.try(&.params.to_a)), path
                found.try(&.payload).should eq(live.try(&.payload)), path
                snapshot.match_payload(method, path).should eq(live.try(&.payload)), path
              end
            end
          end
        end
      end

      it "finds captures across unaligned scan blocks" do
        router = LuckyRouter::Matcher(Symbol).new
        router.add("get", "/users/:id/details", :show)
        compiled = router.compile(simd: tier)
        (1..300).each do |length|
          prefix = "x" * length
          {"", "%2F", "%/a", "é"}.each do |suffix|
            path = "/users/#{prefix}#{suffix}/details"
            expected = suffix == "%2F" ? "/" : suffix
            compiled.match!("get", path).params["id"].should eq(prefix + expected)
            compiled.match_payload("get", path).should eq(:show)
          end
        end
      end

      it "matches exactly as the live router does" do
        random = Random.new(42_u64 + tier.value)
        words = ["", "a", "b", "users", "accounts", "a-literal-longer-than-sixteen-bytes", "x" * 40, "a%2Fb", "é"]
        20.times do
          router = LuckyRouter::Matcher(Int32).new
          payload = 0
          40.times do
            parts = Array.new(random.rand(1..6)) do |depth|
              case random.rand(10)
              when 0..5 then words.sample(random)
              when 6..7 then ":p#{depth}"
              when 8    then "?:o#{depth}"
              else           words.sample(random)
              end
            end
            parts << "*:rest" if random.rand(8).zero?
            begin
              payload += 1
              router.add({"get", "post", "put"}.sample(random), "/" + parts.join('/'), payload)
            rescue LuckyRouter::DuplicateRouteError | LuckyRouter::InvalidPathError
            end
          end
          snapshots = {router.compile(simd: tier), router.compile(simd: tier, static_index: false)}
          400.times do
            segments = Array.new(random.rand(0..7)) do
              random.rand(3).zero? ? {"1", "value", "%41", "%", "a%", "%2", "users%", "%75sers", "long-" * random.rand(1..12)}.sample(random) : words.sample(random)
            end
            path = "/" + segments.join('/') + (random.rand(4).zero? ? "/" : "")
            {"get", "head", "post", "put", "delete"}.each do |method|
              live = router.match(method, path)
              snapshots.each do |snapshot|
                snapshot.match_payload(method, path).should eq(live.try(&.payload)), "#{method} #{path}"
                compiled = snapshot.match(method, path)
                compiled.try(&.payload).should eq(live.try(&.payload)), "#{method} #{path}"
                compiled.try(&.params.to_h).should eq(live.try(&.params)), "#{method} #{path}"
              end
            end
          end
        end
      end
    end
  end

  it "checks terminal prefixes, methods and escaped boundaries before taking a shortcut" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/users/?:id", :user)
    router.add("post", "/users/:id", :update)
    router.add("get", "/files/*:rest", :files)
    router.add("get", "/in/box/:id", :mail)
    router.add("get", "/a/:id", :short)
    expect_live_matches(router, {
      "/users", "/users/", "/users//", "/users/42/", "/users/42/details",
      "/users/a%2Fb", "/users/%/x", "/users/a%/", "/users/%//b/c",
      "/users/" + "x" * 16, "/users/" + "x" * 17, "/users/" + "x" * 200,
      "/%75sers/42", "/u%73ers/42", "/us%65rs/42", "/useless/42",
      "/files/", "/files//", "/files/a/b/", "/files/a%2Fb/c%20d/",
      "/in/box/7", "/in/box/7/8", "/a/7", "users/42", "/missing/path",
    })

    tails = (1..17).flat_map do |size|
      (0...size).flat_map do |index|
        ["/", "%"].map { |mark| "/users/" + "x" * index + mark + "y" * (size - index - 1) }
      end
    end
    expect_live_matches(router, tails)

    # Sharing a prefix must preserve static precedence, including when
    # the competing literal only matches after decoding.
    router.add("get", "/users/new", :new)
    router.add("get", "/files/public/:id", :public)
    expect_live_matches(router, {
      "/users/new", "/users/n%65w", "/users/42", "/files/public/7",
      "/files/p%75blic/7", "/files/other/7", "/in/box/7",
    })
  end

  it "matches whole routes by shape exactly where the walk would" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/api/v2/users/:id", :user)
    router.add("get", "/api/v2/users/:id/details", :details)
    router.add("post", "/api/v2/users/:id/details", :update)
    router.add("get", "/api/v2/users/new", :new)
    # Reached only by backing out of the static segments above.
    router.add("get", "/api/:version/users/:id/archive", :archive)
    # A route that ends with an empty segment.
    router.add("get", "/files/directory-tree/", :tree)
    router.add("get", "/files/directory-tree//:name", :empty)
    router.add("get", "/files/*:rest", :files)
    expect_live_matches(router, {
      "/api/v2/users/0123456789abcdef",
      "/api/v2/users/0123456789abcdef/",
      "/api/v2/users/0123456789abcdef/details",
      "/api/v2/users/0123456789abcdef/archive",
      "/api/v2/users/0123456789abcdef/missing",
      "/api/v2/users/",
      "/api/v2/users/new",
      "/api/v2/users//",
      "/api/v2/accounts/0123456789abcdef",
      "api/v2/users/1",
      "/files/directory-tree//readme",
      "/files/directory-tree/",
      "/files/directory-tree//",
      "/files/a/b/",
      "/files//",
      "/files/",
      "/files",
    })
    compiled = router.compile
    compiled.match!("get", "/api/v2/users/0123456789abcdef/archive").params["version"].should eq("v2")
    compiled.match_payload("get", "/files/directory-tree/").should eq(:tree)
  end

  it "keeps the priority of sibling captures whose routes differ in shape" do
    {true, false}.each do |reversed|
      router = LuckyRouter::Matcher(Symbol).new
      routes = [{"/:b/:z/w", :static_last}, {"/:a/x/:y", :static_middle}, {"/:a/:y/:z", :dynamic}]
      routes.reverse! if reversed
      routes.each { |route, payload| router.add("get", route, payload) }
      router.add("post", "/:c/x/w", :post)
      expect_live_matches(router, {"/1/x/w", "/1/x/2", "/1/2/w", "/1/2/3", "/1/x/w/", "/1/x"})
    end

    # The first and last routes have one shape, but a path both the second
    # and the last match belongs to the second.
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/:a/k/:y", :first)
    router.add("get", "/:b/:z/w", :second)
    router.add("get", "/:c/x/:y", :last)
    expect_live_matches(router, {"/1/x/w", "/1/k/w", "/1/x/2", "/1/2/w", "/1/k/2"})
    router.compile.match_payload("get", "/1/x/w").should eq(:second)
  end

  it "segments and decodes escaped paths as the walk does" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/users/:id", :user)
    router.add("get", "/users/new", :new)
    router.add("get", "/users/:id/posts/:post", :post)
    router.add("get", "/teams/:team/users/list", :list)
    router.add("get", "/files/*:rest", :files)
    expect_live_matches(router, {
      # Escapes in captures, including ones the scanner treats as malformed.
      "/users/a%2Fb", "/users/a%20b/posts/c%2Fd", "/users/%", "/users/a%", "/users/a%2", "/users/%%41", "/users/a%/posts/b",
      # A slash the scanner skips after a percent sign.
      "/users/a%/b", "/users/a%2/posts/b", "/users/%/1/posts/2", "/users/1/posts%/2",
      # Escapes that decode to a literal, in a group and in the static index.
      "/us%65rs/1", "/users/n%65w", "/users/%6eew", "/users/1/p%6fsts/2", "/teams/a%20b/users/l%69st", "/teams/a/us%65rs/list",
      # Escapes whose decoded length matches a literal without being one.
      "/users/a%20b", "/users/1/po%20s/2", "/teams/1/users/l%20st",
      "/files/a%2Fb/c%20d/e/", "/files/%", "/fil%65s/a", "/files/a%/",
    })
  end

  it "matches an escaped path under a glob without reading past the glob, unless another route could match" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/assets/*:file", :assets)
    router.add("post", "/assets/*:file", :upload)
    router.add("get", "/files/*:rest", :files)
    router.add("get", "/files/:owner/shared", :shared)
    router.add("get", "/:tenant/docs/*:rest", :docs)
    router.add("get", "/media/:kind/*:rest", :media)
    router.add("get", "/media/:kind/large/original", :original)
    router.add("get", "/:tenant/pages/*:rest", :pages)
    router.add("get", "/public/*:rest", :public)
    expect_live_matches(router, {
      "/assets/My%20Report.pdf", "/assets/a/b%2Fc/", "/assets/%", "/assets%2F/a", "/ass%65ts/a%20b", "/assets/", "/assets/a%",
      # Another route overlaps these globs.
      "/files/a%20b", "/files/a%20b/shared", "/files/docs/a%20b", "/media/image/a%20b", "/media/a%20b", "/media/a%20b/c", "/media/image/large/origin%61l", "/media/image/large/a%20b",
      "/public/docs/a%20b", "/public/pages/a%20b", "/acme/pages/a%20b", "/acme/docs/a%20b/",
    })
    router.compile.match!("get", "/assets/My%20Report.pdf").params["file"].should eq("My Report.pdf")

    # A shallower glob wins where its static segment matches, and a capture
    # before a glob may hold the first escape.
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/public/*:rest", :public)
    router.add("get", "/:tenant/docs/*:rest", :docs)
    expect_live_matches(router, {"/public/docs/a%20b", "/acme/docs/a%20b", "/public/a%20b"})

    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/x/:id/*:rest", :files)
    expect_live_matches(router, {"/x/a%20b/c", "/x/a%20b/c%20d", "/x/1/c%20d", "/%78/1/c", "/x/a%2Fb/c/d"})
    router.compile.match!("get", "/x/a%20b/c%20d").params.to_h.should eq({"id" => "a b", "rest" => "c d"})
  end

  it "leaves segment counts with too many shapes, and very deep paths, to the walk" do
    router = LuckyRouter::Matcher(Int32).new
    # Every mix of static and dynamic segments, four deep: sixteen shapes.
    16.times do |mask|
      parts = Array.new(4) { |index| mask.bit(index) == 1 ? ":p#{index}" : "s#{index}" }
      router.add("get", "/" + parts.join('/'), mask)
    end
    deep = Array.new(70) { |index| index % 7 == 3 ? ":d#{index}" : "d" }
    router.add("get", "/" + deep.join('/'), 16)
    router.add("get", "/d/d/*:rest", 17)
    paths = Array.new(16) { |mask| "/" + Array.new(4) { |index| mask.bit(index) == 1 ? "x" : "s#{index}" }.join('/') }
    paths << "/" + Array.new(70) { "d" }.join('/')
    paths << "/" + Array.new(69) { "d" }.join('/')
    paths << "/d/d/" + Array.new(80) { "e" }.join('/')
    expect_live_matches(router, paths)
  end

  it "copies glob suffixes with exactly the reader's trailing slash semantics" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/files/*:rest", :files)
    compiled = router.compile
    ["a//b/", "a//", "%/", "%A/", "%2F/", "%/a/", "%25/a+b/", "%%/", "%%%/", "%%%%/", "%a%/", "x%a%z/", "a%2Fb"].each do |suffix|
      expected = LuckerRouter::PathReader.new(suffix).to_a.join('/')
      router.match!("get", "/files/#{suffix}").params["rest"].should eq(expected)
      compiled.match!("get", "/files/#{suffix}").params["rest"].should eq(expected)
    end
  end

  it "handles paths well beyond the old stack buffer" do
    router = LuckyRouter::Matcher(Symbol).new
    route = "/" + (1..100).map { |i| "s#{i}" }.join('/')
    router.add("get", route, :deep)
    router.match!("get", route).payload.should eq(:deep)
    router.match_payload("head", route + "/").should eq(:deep)
    router.match_payload("GET", route).should be_nil
  end

  it "keeps route collection order and independent retained path arrays" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/a/:id", :dynamic)
    router.add("post", "/a/fixed", :static)
    router.add("put", "/a/*", :glob)
    routes = router.root.collect_routes
    routes.map { |parts, method, payload| {"/" + parts.reject(&.part.empty?).map(&.part).join('/'), method, payload} }.should eq(router.list_routes)
    routes[0][0].clear
    routes[1][0].should_not be_empty
  end
end

describe LuckerRouter::PathReader do
  it "decodes all single-byte values like URI.decode" do
    256.times do |byte|
      encoded = "%#{byte.to_s(16).rjust(2, '0')}"
      LuckerRouter::PathReader.new(encoded).to_a.should eq([URI.decode(encoded)])
    end
  end
end

describe LuckyRouter::CompiledMatcher do
  it "retains a snapshot until explicitly recompiled" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/fixed", :original)
    compiled = router.compile
    router.root.static_parts[""].static_parts["fixed"].method_to_payload["get"] = :changed
    router.add("get", "/new/:id", :new)
    compiled.match!("get", "/fixed").payload.should eq(:original)
    compiled.match_payload("get", "/new/value").should be_nil
    router.compile.match_payload("get", "/new/value").should eq(:new)
  end

  it "preserves root, empty-segment, slash and encoded literal semantics" do
    ["", "/", "/a", "/a//", "///", "a/b", "/a%2Fb", "/%25ab"].each do |route|
      router = LuckyRouter::Matcher(Symbol).new
      router.add("get", route, :static)
      compiled = router.compile
      ["", "/", "/a", "/a/", "/a//", "/a///", "//", "///", "////", "a/b", "a/b/", "/a/b", "/a%2Fb", "/%25ab", "/%ab"].each do |path|
        expected = router.match("get", path)
        actual = compiled.match("get", path)
        {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
        compiled.match_payload("get", path).should eq(expected.try(&.payload))
      end
    end
  end

  it "preserves named sibling priority and method fallback through compressed prefixes" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/api/v1/:a/:tail/x", :first)
    router.add("get", "/api/v1/:b/fixed/:tail", :second)
    router.add("post", "/api/v1/:b/fixed/:tail", :post)
    router.add("get", "/api/v1/fixed/fixed/x", :static)
    router.add("put", "/api/v1/*:rest", :glob)
    compiled = router.compile
    ["get", "post", "put", "head", "GET"].each do |method|
      ["/api/v1/foo/fixed/x", "/api/v1/fixed/fixed/x", "/api/v1/a%2Fb/fixed/x", "/api/v1//fixed/x", "/api/v1/other/path/", "/api/v1"].each do |path|
        expected = router.match(method, path)
        actual = compiled.match(method, path)
        {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
      end
    end
  end

  it "indexes wide named sibling groups while preserving decoded prefix and glob fallback" do
    router = LuckyRouter::Matcher(Symbol).new
    8.times { |i| router.add("get", "/:capture#{i}/end#{i}", :numbered) }
    router.add("get", "/:first/shared", :first)
    router.add("get", "/:second/shared/:tail", :second)
    router.add("get", "/:encoded/a%2Fb/done", :encoded)
    router.add("get", "/*:rest", :glob)
    router.add("post", "/:capture7/end7", :post)
    compiled = router.compile

    ["/value/end7", "/value/shared", "/value/shared/tail", "/value/a%2fb/done", "/value/miss", "/value", "/value/%/"].each do |path|
      ["get", "head", "post", "delete"].each do |method|
        expected = router.match(method, path)
        actual = compiled.match(method, path)
        {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
        compiled.match_payload(method, path).should eq(expected.try(&.payload))
      end
    end
  end

  it "provides fresh mutable copies of compiled params, including empty ones" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/fixed", :fixed)
    router.add("get", "/users/:id", :user)
    router.add("get", "/accounts/:account/users/:id/:view", :view)
    compiled = router.compile

    ["/fixed", "/users/7", "/accounts/42/users/7/full"].each do |path|
      params = compiled.match!("get", path).params
      original = router.match!("get", path).params
      copy = params.to_h
      copy.should eq(original)
      copy["extra"] = "value"
      copy["id"] = "changed"
      params.to_h.should eq(original)
      compiled.match!("get", path).params.should eq(original)
    end
  end

  it "supports hash-style reads and preserves order for repeated names" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/inline/:id/:user/:id", :inline)
    router.add("get", "/second/:id/:id/:user", :second)
    router.add("get", "/overflow/:id/:user/:id/:view", :overflow)
    compiled = router.compile

    ["/inline/outer/user/inner", "/second/outer/inner/user", "/overflow/outer/user/inner/full"].each do |path|
      live = router.match!("get", path).params
      params = compiled.match!("get", path).params
      params["id"].should eq("outer")
      params["missing"]?.should be_nil
      expect_raises(KeyError) { params["missing"] }
      params.fetch("missing", "default").should eq("default")
      params.fetch("missing") { |name| name }.should eq("missing")
      params.has_key?("user").should be_true
      params.has_key?("missing").should be_false
      params.size.should eq(live.size)
      params.empty?.should be_false
      params.keys.should eq(live.keys)
      params.values.should eq(live.values)
      params.to_a.should eq(live.to_a)
      params.hash.should eq(live.hash)
    end
    compiled.match!("get", "/inline/outer/user/inner").params.should eq({"user" => "user", "id" => "outer"})
  end
end

describe "streaming and compiled traversal compatibility" do
  it "agrees with the segment-array Fragment API on generated paths" do
    random = Random.new(731)
    router = LuckyRouter::Matcher(Int32).new
    ["/", "/fixed", "/a/b/c", "/users/:id", "/users/:id/edit", "/files/*:rest", "/optional/?:id/?:tail", "/:a/:tail/x", "/:b/fixed/:tail", "/unicode/é", "/space/a b", "/repeat/:id/:id"].each_with_index do |route, i|
      router.add("get", route, i + 1)
    end
    compiled = router.compile
    segments = ["", "users", "files", "optional", "a", "b", "x", "fixed", "unicode", "é", "space", "a b", "%", "%2", "%2F", "%20", "%FF", "%00", "%zz", "%/", "%A/", "%25", "%A%20", "+", "repeat"]
    10_000.times do
      path = Array.new(random.rand(0..8)) { segments.sample(random) }.join('/')
      method = ["get", "head", "delete", "GET"].sample(random)
      expected = router.root.find_match(LuckerRouter::PathReader.new(path).to_a, method)
      [router.match(method, path), compiled.match(method, path)].each do |actual|
        {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
      end
      router.match_payload(method, path).should eq(expected.try(&.payload))
      compiled.match_payload(method, path).should eq(expected.try(&.payload))
    end
  end

  it "retains the existing false and nil payload behavior" do
    router = LuckyRouter::Matcher(Bool?).new
    router.add("get", "/false", false)
    router.add("get", "/nil", nil)
    router.add("get", "/true/:id", true)
    compiled = router.compile
    ["/false", "/nil"].each do |path|
      router.match("get", path).should be_nil
      router.match_payload("get", path).should be_nil
      compiled.match("get", path).should be_nil
      compiled.match_payload("get", path).should be_nil
    end
    compiled.match!("get", "/true/value").params.should eq({"id" => "value"})
    router.match_payload("get", "/true/value").should be_true
  end
end

describe "bounded percent decoding" do
  it "agrees with URI.decode for generated raw byte ranges" do
    random = Random.new(918)
    1_000.times do
      value = String.new(Bytes.new(random.rand(0..64)) { random.rand(0..255).to_u8 })
      path = "prefix" + value + "suffix"
      LuckerRouter::PathReader.decode_range(path, 6, value.bytesize).should eq(URI.decode(value))
    end
  end
end

describe "compiled capture capacity" do
  it "keeps both values in order across copies, including a terminal glob" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/:locale/users/:id", :user)
    router.add("get", "/:locale/files/*:rest", :files)
    router.add("get", "/:locale/repeat/*:locale", :repeat)
    snapshot = router.compile
    paths = ["/en/users/42", "/en/users//", "/en/files//", "/en/files/a//b/", "/en/files/%2F",
             "/en/files/%/", "/en/repeat/ignored", "/en/files/" + "x" * 245]
    expect_live_matches(router, paths)
    paths.each do |path|
      params = snapshot.match!("get", path).params
      copy = params
      expected = router.match!("get", path).params
      params.keys.should eq(expected.keys)
      params.values.should eq(expected.values)
      params["locale"].same?(copy["locale"]).should be_true
      copy.to_h.should eq(expected)
    end
  end

  it "retains the right byte ranges and reuses values across copies and later matches" do
    router = LuckyRouter::Matcher(Symbol).new
    router.add("get", "/items/:id/:empty/:word/:id/:end", :items)
    compiled = router.compile
    prefix = "/items/42//猫/ignored/"
    path = prefix + "x" * (255 - prefix.bytesize)
    params = compiled.match!("get", path).params
    copy = params
    expected = router.match!("get", path).params
    params.size.should eq(4)
    params.has_key?("id").should be_true
    params.has_key?("missing").should be_false
    params.keys.should eq(expected.keys)
    other = compiled.match!("get", "/items/a/b/c/d/e").params
    other["id"].should eq("a")
    params["id"].should eq("42")
    params["empty"].should eq("")
    params["word"].should eq("猫")
    copy.fetch("end", "").same?(params["end"]).should be_true
    copy.to_a.should eq(expected.to_a)
    params.to_h.should eq(expected)
    params.hash.should eq(expected.hash)
    expect_live_matches(router, {path + "y", prefix + "z/", "/items/%2F/b/c/d/e"})
  end

  it "preserves bindings for many captures and repeated names" do
    router = LuckyRouter::Matcher(Symbol).new
    route = "/many/" + (1..80).map { |i| ":p#{i}" }.join('/')
    path = "/many/" + (1..80).map { |i| "v#{i}" }.join('/')
    router.add("get", route, :many)
    router.add("get", "/repeat/:id/:id/*:id", :repeated)
    router.add("get", "/glob/:id/:group/:id/*:rest", :glob)
    compiled = router.compile
    compiled.match!("get", path).params.should eq(router.match!("get", path).params)
    compiled.match!("get", "/repeat/first/second/third/fourth").params.should eq({"id" => "first"})
    glob_path = "/glob/first/group/second/a%2Fb/c"
    compiled.match!("get", glob_path).params.to_a.should eq(router.match!("get", glob_path).params.to_a)
  end
end

describe "snapshot indexing of manually constructed fragments" do
  it "uses static edge keys and branch kinds rather than PathPart metadata" do
    router = LuckyRouter::Matcher(Symbol).new
    static = LuckyRouter::Fragment(Symbol).new(LuckyRouter::PathPart.new("display"))
    static.method_to_payload["get"] = :static
    router.root.static_parts["actual"] = static
    glob = LuckyRouter::Fragment(Symbol).new(LuckyRouter::PathPart.new("wildcard"))
    glob.method_to_payload["get"] = :glob
    router.root.glob_part = glob
    compiled = router.compile
    ["actual", "actual/", "display", "display/", "wildcard", ""].each do |path|
      expected = router.match("get", path)
      actual = compiled.match("get", path)
      {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
    end
  end
end

describe "snapshots without the exact static index" do
  it "preserves routes, precedence, method filtering, captures and slash aliases" do
    router = LuckyRouter::Matcher(Symbol).new
    ["/", "/a//", "/fixed", "/encoded/a%2Fb", "/optional/?:id", "/files/*:rest", "/:a/:tail/x", "/:b/fixed/:tail"].each do |route|
      router.add("get", route, :get)
      router.add("post", route, :post)
    end
    indexed = router.compile
    trie = router.compile(static_index: false)
    random = Random.new(921)
    paths = ["", "/", "/a/", "/a//", "/a///", "/fixed", "/fixed/", "/fixed//", "/encoded/a%2Fb", "/optional", "/optional/7", "/files/a%2Fb/c/", "/foo/fixed/x"]
    tokens = ["", "fixed", "optional", "files", "x", "a%2Fb", "%/", "%FF"]
    1_000.times { paths << "/#{Array.new(random.rand(0..6)) { tokens.sample(random) }.join('/')}" }
    paths.each do |path|
      ["get", "post", "head", "HEAD", "delete"].each do |method|
        expected = indexed.match(method, path)
        actual = trie.match(method, path)
        {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
        trie.match_payload(method, path).should eq(indexed.match_payload(method, path))
      end
    end
  end
end

private def compiled_should_agree(router, paths, methods)
  indexed = router.compile
  trie = router.compile(static_index: false)
  paths.each do |path|
    methods.each do |method|
      expected = router.match(method, path)
      [indexed, trie].each do |compiled|
        actual = compiled.match(method, path)
        {actual.try(&.payload), actual.try(&.params)}.should eq({expected.try(&.payload), expected.try(&.params)})
        compiled.match_payload(method, path).should eq(expected.try(&.payload))
      end
    end
  end
end

describe LuckyRouter::StaticIndex do
  it "compares the entire path even when a four-byte sample selects the slot" do
    first = "/one/common/end"
    second = "/two/common/end"
    [{first => :one}, {first => :one, second => :two}].each do |paths|
      index = LuckyRouter::StaticIndex(Symbol).new({"get" => paths, "post" => {first => :post}})
      index.lookup("get", first).should eq(:one)
      index.lookup("get", second.to_slice).should eq(paths[second]?)
      index.lookup("post", first).should eq(:post)
      index.lookup("post", second).should be_nil
      index.lookup("get", "/bad/common/end").should be_nil
    end
  end

  it "finds keys whose lengths and sampled bytes differ by the same bits" do
    # 5 ^ 6 is 3, and so is 'a' ^ 'b': hashing length ^ sample would give
    # these two keys one hash whatever the salt.
    paths = {"/aend" => 1, "/xbend" => 2, "/bend" => 3, "/xaend" => 4}
    index = LuckyRouter::StaticIndex(Int32).new({"get" => paths})
    paths.each do |path, payload|
      index.lookup("get", path.dup).should eq(payload)
      index.lookup("get", path.to_slice).should eq(payload)
    end
    index.lookup("get", "/cend").should be_nil
    index.lookup("get", "/xcend").should be_nil
  end

  it "falls back to the full hash when no four-byte window distinguishes the paths" do
    paths = {"/a/shared/x" => 1, "/a/shared/y" => 2, "/b/shared/x" => 3}
    index = LuckyRouter::StaticIndex(Int32).new({"get" => paths})
    paths.each do |path, payload|
      index.lookup("get", path.dup).should eq(payload)
    end
    index.lookup("get", "/b/shared/y").should be_nil
  end

  it "finds every path of every method and rejects near misses" do
    random = Random.new(2024)
    methods = ["get", "post", "put", "patch", "delete", "GET", "", "g", "teg"]
    [1, 2, 3, 5, 8, 17, 64, 500, 5000].each do |count|
      routes = Hash(String, Hash(String, Int32)).new
      count.times do |number|
        # Lengths on both sides of every hashing and comparison boundary.
        length = {0, 1, 3, 4, 7, 8, 9, 16, 31, 63, 64, 65, 130, 200}.sample(random)
        path = String.build { |io| length.times { io << {'a', 'b', '/', 's'}.sample(random) } }
        (routes[methods.sample(random)] ||= Hash(String, Int32).new)[path] = number
      end
      index = LuckyRouter::StaticIndex(Int32).new(routes)
      routes.each do |method, paths|
        paths.each do |path, number|
          index.lookup(method.dup, path.dup).should eq(number)
          methods.each { |other| index.lookup(other, path).should eq(routes[other]?.try(&.[path]?)) }
          unless path.empty?
            changed = path.sub(path.size - 1, path[-1] == 'a' ? 'b' : 'a')
            index.lookup(method, changed).should eq(paths[changed]?)
            index.lookup(method, path + "a").should eq(paths[path + "a"]?)
          end
        end
      end
    end
  end

  it "tells long paths apart whether or not their lengths are distinct" do
    first = "/" + "a" * 70
    {first + "x", first.sub(40, 'b'), first + first}.each do |second|
      index = LuckyRouter::StaticIndex(Symbol).new({"get" => {first => :first, second => :second}, "post" => {first => :posted}})
      index.lookup("get", first.dup).should eq(:first)
      index.lookup("get", second.dup).should eq(:second)
      index.lookup("post", first.dup).should eq(:posted)
      index.lookup("post", second.dup).should be_nil
      index.lookup("get", "/" + "b" * 70).should be_nil
      index.lookup("put", first).should be_nil
    end
  end

  it "compares whole method names, not only the bytes that are hashed" do
    index = LuckyRouter::StaticIndex(Symbol).new({"abcde" => {"/a" => :first, "/b" => :only}, "axcye" => {"/a" => :second}})
    index.lookup("abcde", "/a").should eq(:first)
    index.lookup("axcye", "/a").should eq(:second)
    index.lookup("axcye", "/b").should be_nil
    index.lookup("azcze", "/a").should be_nil

    # Methods longer than a word that end alike, and one that differs from a
    # shorter one only by a leading zero byte.
    index = LuckyRouter::StaticIndex(Symbol).new({
      "A-LONGMETHOD" => {"/a" => :first}, "B-LONGMETHOD" => {"/a" => :second},
      "get" => {"/a" => :get}, "12345678" => {"/a" => :word}, "" => {"/a" => :empty},
    })
    index.lookup("A-LONGMETHOD".dup, "/a").should eq(:first)
    index.lookup("B-LONGMETHOD".dup, "/a").should eq(:second)
    index.lookup("C-LONGMETHOD", "/a").should be_nil
    index.lookup("LONGMETHOD", "/a").should be_nil
    index.lookup("get".dup, "/a").should eq(:get)
    index.lookup("\0get", "/a").should be_nil
    index.lookup("et", "/a").should be_nil
    index.lookup("12345678".dup, "/a").should eq(:word)
    index.lookup("2345678", "/a").should be_nil
    index.lookup("012345678", "/a").should be_nil
    index.lookup("", "/a").should eq(:empty)
    index.lookup("\0", "/a").should be_nil
  end

  it "finds nothing when empty" do
    LuckyRouter::StaticIndex(Symbol).new.lookup("get", "").should be_nil
    LuckyRouter::StaticIndex(Symbol).new.lookup("get", "/a").should be_nil
  end
end

describe LuckyRouter::StaticTable do
  it "checks all long bytes with distinct, shared and aliased lengths" do
    first = "a" * 64
    other = "a" * 31 + "b" + "a" * 32
    {first + "x", other, first + first}.each do |second|
      table = LuckyRouter::StaticTable(Int32).new([{first, 1}, {second, 2}])
      table[first.dup]?.should eq(1)
      table[second.dup]?.should eq(2)
      table["b" * first.bytesize]?.should be_nil
      table["b" * second.bytesize]?.should be_nil
    end
  end

  it "finds every key and rejects near misses across lengths and capacities" do
    random = Random.new(4242)
    [1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33, 1000].each do |count|
      keys = Array.new(count) do
        String.new(Bytes.new(random.rand(0..130)) { random.rand(0..255).to_u8 })
      end
      expected = Hash(String, Int32).new
      keys.each_with_index { |key, i| expected[key] = i }
      table = LuckyRouter::StaticTable(Int32).new(keys.each_with_index.map { |key, i| {key, i} })
      table.size.should eq(expected.size)
      expected.each { |key, value| table[key]?.should eq(value) }
      keys.each do |key|
        candidates = [key + "x", "x" + key]
        candidates << key.byte_slice(0, key.bytesize - 1) << key.byte_slice(1) unless key.empty?
        unless key.empty?
          bytes = key.to_slice.dup
          bytes[random.rand(bytes.size)] &+= 1
          candidates << String.new(bytes)
        end
        candidates.each { |candidate| table[candidate]?.should eq(expected[candidate]?) }
      end
    end
  end

  it "looks up borrowed segments and keeps the last duplicate" do
    table = LuckyRouter::StaticTable(Symbol).new([{"users", :first}, {"", :empty}, {"users", :last}])
    path = "/users/"
    table[LuckyRouter::PathSegment.new(path, 1, 5)]?.should eq(:last)
    table[LuckyRouter::PathSegment.new(path, 1, 4)]?.should be_nil
    table[LuckyRouter::PathSegment.new(path, 7, 0)]?.should eq(:empty)
    table.size.should eq(2)
  end
end

describe "compiled static tables and joined prefixes" do
  it "matches joined prefixes only at segment boundaries" do
    router = LuckyRouter::Matcher(String).new
    ["/x/y/z", "/x//y/z", "/x/y//", "/x/yy/:id", "/deep/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/w/x/y/z/end"].each_with_index do |route, i|
      router.add("get", route, "route#{i}")
    end
    paths = ["/x/y/z", "/x/y/z/", "/x/y/z//", "/x/y/zz", "/x/y", "/x/y/", "/x/y//", "/x/y///", "/x//y/z", "/x//y/z/",
             "/x/%79/z", "/x/y%2Fz", "/x/y/%7A", "/x/yy/1", "/x/y/y/1", "x/y/z", "/x/y/z%",
             "/deep/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/w/x/y/z/end", "/deep/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/w/x/y/z/en",
             "/deep/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/w/x/y/z/end/"]
    compiled_should_agree(router, paths, ["get", "head", "post"])
  end

  it "keeps precedence, decoding and misses through wide static levels" do
    router = LuckyRouter::Matcher(Symbol).new
    names = (1..40).map { |i| "resource#{i}" } + ["a", "ab", "a b", "é", "long-literal-name-beyond-sixty-four-bytes-to-wrap-the-length-bitmap-filter"]
    names.each do |name|
      router.add("get", "/api/#{name}", :index)
      router.add("post", "/api/#{name}/:id", :update)
    end
    router.add("get", "/api/:other/extra", :dynamic)
    router.add("get", "/api/*:rest", :glob)
    paths = names.flat_map { |name| ["/api/#{name}", "/api/#{name}/", "/api/#{name}/7", "/api/#{name}x", "/api/#{name}/extra"] }
    paths.concat(["/api/resource%31", "/api/a%20b", "/api/%C3%A9", "/api/resource41", "/api", "/api/", "/api//", "/api/%", "/api/resource1/%"])
    compiled_should_agree(router, paths, ["get", "head", "post", "put"])
  end

  it "resolves methods beyond the linear scan limit" do
    router = LuckyRouter::Matcher(Symbol).new
    12.times do |i|
      router.add("method#{i}", "/fixed", :"fixed#{i}")
      router.add("method#{i}", "/users/:id", :"user#{i}")
      router.add("method#{i}", "/files/*:rest", :"files#{i}")
    end
    compiled_should_agree(router, ["/fixed", "/fixed/", "/users/1", "/files/a/b", "/missing"], (0..12).map { |i| "method#{i}" } + ["METHOD1"])
  end

  it "skips falsey payloads in wide levels and the static table" do
    router = LuckyRouter::Matcher(Bool?).new
    20.times do |i|
      router.add("get", "/flag#{i}", i.even? ? false : nil)
      router.add("post", "/flag#{i}", true)
    end
    compiled_should_agree(router, (0..20).map { |i| "/flag#{i}" }, ["get", "post", "head"])
  end
end
