# frozen_string_literal: true

module Ginseng
  module Masking
    # `mask` を 1 回呼ぶあいだの、値を辿った記録 (#800)。
    #
    # 🔴 **オブジェクトの中では、同じ値を二度辿らない。** 親を指す子の配列や、共有の多い値で、辿る道の数だけ
    # 時間が掛かる（リリース前レビューで、子が 1,000 個の配列に 3.8 秒）。
    # ⚠ 値の異同は `equal?` で見る（`==` が真の別の値の結果を使い回さない）。
    class Walk
      # 辿り続けられない（循環・深すぎる・前に失敗した値）。
      class Error < StandardError; end

      # 深すぎて止めた。⚠ 値そのものは壊れていないので、もっと浅い所からなら辿れる。
      class DepthError < Error; end

      # Hash・配列の入れ子の上限。⚠ JSON にできる深さ（実測で 254 段まで）より手前で止める。
      MAX_DEPTH = 250

      # 辿っている途中の値の数の上限。⚠ `as_json` が毎回新しいオブジェクトを返す型は、入れ子が深くならない。
      # スタックが尽きても受けるが、1 つに時間が掛かる。
      # ⚠ 入れ子 1 段で、オブジェクトと展開した Hash の 2 つを数える。`MAX_DEPTH` より先に効かせない。
      MAX_ACTIVE = MAX_DEPTH * 3

      # 失敗に終わった展開で、辿ってよい値の数の合計。⚠ 失敗に時間が掛かる値が並ぶと、個数に比例してログの
      # 出口で止まる。超えたら、残りのオブジェクトは試さずに印にする。
      # ⚠ 失敗の個数では数えない。軽い失敗が並んだだけで、出せる値まで消える。
      MAX_WASTED = MAX_DEPTH * 30

      def initialize(max_depth: MAX_DEPTH)
        @max_depth = max_depth
        @active = {}.compare_by_identity
        # ⚠ 同じ値でも、オブジェクトの中と外では取り出し方が違う（`Objects#expand_object`）ので、分けて覚える。
        @outer = new_records
        @inner = new_records
        @inside = 0
        @depth = 0
        @deepest = 0
        @visits = 0
        @wasted = 0
      end

      # いまオブジェクトの中を辿っているか。
      def inside?
        return @inside.positive?
      end

      # オブジェクトを 1 つ辿る。
      def object(value, &block)
        records = inside? ? @inner : @outer
        return visit(value, records) {enter(&block)} if inside? || records[:results].key?(value)
        raise Error if @wasted >= MAX_WASTED
        return count_wasted {visit(value, records) {enter(&block)}}
      end

      # Hash・配列を 1 つ辿る。⚠ オブジェクトの外では、深さで止めず、結果も使い回さない（従来どおり）。
      def container(value, &)
        return visit(value, @inner) {descend(&)} if inside?
        return activate(value) {descend(&)}
      end

      private

      # `failed` は、失敗した値 => 失敗したときの深さ（深さのせいでなければ 0。どこから辿っても失敗する）。
      # `results` は、辿り終えた値 => [結果, 結果の中の深さ]。
      def new_records
        return {failed: {}.compare_by_identity, results: {}.compare_by_identity}
      end

      # ⚠ スタックが尽きた失敗は、辿った数に表れない（`to_json` の中で起きる）ので、上限まで辿ったとみなす。
      def count_wasted
        visits = @visits
        return yield
      rescue SystemStackError
        @wasted += MAX_ACTIVE
        raise
      rescue StandardError, NotImplementedError
        @wasted += @visits - visits
        raise
      end

      def enter
        @inside += 1
        return yield
      ensure
        @inside -= 1
      end

      # ⚠ 失敗は、途中の値全部に残す（そこからは必ず失敗に行き着く）。
      def visit(value, records, &)
        failed, results = records.values_at(:failed, :results)
        return reuse(*results[value]) if results.key?(value)
        raise_again(failed[value]) if failed.key?(value)
        outer = @deepest
        @deepest = @depth
        begin
          result = activate(value, &)
          results[value] = [result, @deepest - @depth]
          return result
        rescue DepthError
          failed[value] = @depth
          raise
        ensure
          failed[value] ||= 0 unless results.key?(value)
          @deepest = [@deepest, outer].max
        end
      end

      def activate(value)
        raise Error if @active.key?(value)
        raise DepthError if @active.size >= MAX_ACTIVE
        @visits += 1
        @active[value] = true
        begin
          return yield
        ensure
          @active.delete(value)
        end
      end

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
