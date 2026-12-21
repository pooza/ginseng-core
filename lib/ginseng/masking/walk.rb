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

      # 深すぎて止めた。⚠ 値そのものは壊れていないので、もっと浅い所からなら展開できる。
      class DepthError < Error; end

      # ⚠ JSON にできる深さ（実測で 254 段まで）より手前で止める。
      MAX_DEPTH = 200

      def initialize(max_depth: MAX_DEPTH)
        @max_depth = max_depth
        @active = {}.compare_by_identity
        # 失敗した値 => 失敗したときの深さ（深さのせいでなければ 0。どこから辿っても失敗する）。
        @failed = {}.compare_by_identity
        # 展開した値 => [結果, 結果の中の深さ]。
        @results = {}.compare_by_identity
        @depth = 0
        @deepest = 0
      end

      # いまオブジェクトの中を辿っているか。
      def inside?
        return @active.any?
      end

      # オブジェクトを 1 つ展開する。⚠ 失敗は、途中のオブジェクト全部に残す（そこからは必ず失敗に行き着く）。
      def expand(object, &)
        return reuse(*@results[object]) if @results.key?(object)
        raise Error if @active.key?(object)
        raise_again(@failed[object]) if @failed.key?(object)
        @active[object] = true
        outer = @deepest
        @deepest = @depth
        begin
          result = descend(&)
          @results[object] = [result, @deepest - @depth]
          return result
        rescue DepthError
          @failed[object] = @depth
          raise
        ensure
          @failed[object] ||= 0 unless @results.key?(object)
          @active.delete(object)
          @deepest = [@deepest, outer].max
        end
      end

      # 入れ子を 1 段下りる。⚠ オブジェクトの外（素の Hash・配列）では深さで止めない（従来どおり）。
      def descend
        raise DepthError if inside? && @depth >= @max_depth
        @depth += 1
        @deepest = [@deepest, @depth].max
        begin
          return yield
        ensure
          @depth -= 1
        end
      end

      private

      # ⚠ 深さのせいで失敗した値は、その深さより浅ければやり直す。区別を保って上げる（親も同じ扱いにするため）。
      def raise_again(depth)
        raise Error if depth.zero?
        raise DepthError if depth <= @depth
      end

      # ⚠ 使い回すときも深さを数える。つないだ結果が深くなりすぎると、JSON にできず行ごと落ちる。
      def reuse(result, height)
        raise DepthError if @depth + height > @max_depth
        @deepest = [@deepest, @depth + height].max
        return result
      end
    end
  end
end
