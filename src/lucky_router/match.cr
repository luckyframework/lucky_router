struct LuckyRouter::Match(T)
  getter payload : T
  getter params : Hash(String, String)

  def initialize(@payload, @params)
  end
end

# A successful match against a compiled route snapshot.
struct LuckyRouter::CompiledMatch(T)
  getter payload : T
  getter params : CompiledParams

  def initialize(@payload, @params = CompiledParams.new)
  end
end
