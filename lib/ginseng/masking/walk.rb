# frozen_string_literal: true

module Ginseng
  module Masking
    # `mask` を 1 回呼ぶあいだの、オブジェクトを辿った記録 (#800)。
    #
    # 🔴 **同じ値を二度展開しない。** 親を指す子の配列や、共有の多い値で、辿る道の数だけ時間が掛かる
    # （リリース前レビューで、子が 1,000 個の配列に 3.8 秒）。
    class Walk
      # 展開を続けられない（循環・深すぎる・前に失敗した値）。⚠ `mask` の外へは出さない。
      class Error < StandardError; end

      # ⚠ JSON にできる深さ（実測で 254 段まで）より手前で止める。
      MAX_DEPTH = 200

      def initialize
        @active = {}.compare_by_identity
        @failed = {}.compare_by_identity
        @results = {}.compare_by_identity
        @depth = 0
      end

      # いまオブジェクトの中を辿っているか。
      def inside?
        return @active.any?
      end

      # オブジェクトを 1 つ展開する。⚠ 失敗は、途中のオブジェクト全部に残す（そこからは必ず失敗に行き着く）。
      def expand(object, &)
        return @results[object] if @results.key?(object)
        raise Error if @active.key?(object) || @failed.key?(object)
        @active[object] = true
        begin
          return @results[object] = descend(&)
        ensure
          @active.delete(object)
          @failed[object] = true unless @results.key?(object)
        end
      end

      # 入れ子を 1 段下りる。⚠ オブジェクトの外（素の Hash・配列）では深さで止めない（従来どおり）。
      def descend
        raise Error if inside? && @depth >= MAX_DEPTH
        @depth += 1
        begin
          return yield
        ensure
          @depth -= 1
        end
      end
    end
  end
end
