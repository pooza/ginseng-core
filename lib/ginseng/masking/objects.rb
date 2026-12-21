# frozen_string_literal: true

require 'bigdecimal'
require 'delegate'

module Ginseng
  module Masking
    # Hash・配列・文字列・URI 以外の値と、Hash のキーを伏せる (#800)。
    # ⚠ `Masking` に混ぜて使う。`mask` と `mask_uri` はあちらに在る。
    #
    # 🔴 **オブジェクトのまま返さない。** JSON にするとき ActiveSupport の `as_json` が中身（`Set` の要素・
    # `Struct` の欄・インスタンス変数）を展開し、マスクを通らずに平文で出ていた。先に展開してから伏せる。
    module Objects
      # 中身を出さずに、型だけを残す印。
      UNMASKABLE = 'UNMASKABLE'

      # `to_json` / `as_json` を、型の持ち主ではなく仕組みの側が定義しているファイル
      # （ActiveSupport の既定と、`Delegator` が作る素通しのメソッド）。
      PROVIDED_JSON_FILES = [
        ActiveSupport::ToJsonWithActiveSupportEncoder.instance_method(:to_json),
        ::Delegator.instance_method(:method_missing),
      ].map {|method| method.source_location.first}.freeze

      # 値がこれらのメソッドを持たない・上書きしていることがあるので、大元のものを使う。
      KERNEL_METHOD = ::Kernel.instance_method(:method)
      KERNEL_CLASS = ::Kernel.instance_method(:class)
      MODULE_TO_S = ::Module.instance_method(:to_s)

      private

      # ⚠⚠ **展開の失敗を `mask` の外へ出さない。** 利用側は Sentry の `before_send` から呼び、例外になると
      # 通知を丸ごと捨てる。展開できない値は、型だけを残して中身を出さない。
      # ⚠ 守るのはここ（オブジェクトの展開）だけ。自分自身を含む Hash などは、従来どおり例外になる。
      # 🔴 **受けるのは、いちばん外の値の 1 か所だけ。** 深いところで受けて残りを続けると、互いに
      # 参照し合うオブジェクトで、辿る道の数だけ時間が掛かる。
      def mask_object(arg, walk)
        name = walk.inside? ? :as_json : :to_json
        # ⚠ `SimpleDelegator` などは、包んでいる値のほうを伏せる。
        return mask_value(arg.__getobj__, walk) if delegator?(arg) && !own_json?(arg, name)
        return walk.object(arg) {mask_value(expand_object(arg, name), walk)}
      rescue StandardError, SystemStackError, NotImplementedError
        raise if walk.inside?
        return "[#{UNMASKABLE} #{class_name_of(arg)}]"
      end

      # 型を見る前に、オブジェクトとして扱う値。
      # - `BasicObject` や `Delegator`（型を見るメソッドを持たないか、包んでいる値へ渡す）
      # - オブジェクトの中にある、`as_json` を自分で持つ Hash・配列・文字列などの派生。⚠ URI は除く。
      #   `as_json` で展開すると属性に分かれるので、必ず URL として伏せる
      def object?(arg, walk)
        return true unless ::Object === arg # rubocop:disable Style/CaseEquality
        return false unless walk.inside?
        return false if arg.is_a?(::Addressable::URI) || arg.is_a?(::URI::Generic)
        return own_json?(arg, :as_json)
      end

      # 値の型の名前。⚠ `class` を持たない値（`BasicObject`）や、`class` という欄を持つ値（`Struct`）がある。
      # 後者は素で呼ぶと、型ではなく中身が出る。型のほうも `to_s` を上書きしていることがある。
      def class_name_of(arg)
        return MODULE_TO_S.bind_call(KERNEL_CLASS.bind_call(arg))
      end

      # ⚠ `method` を上書きしている型がある（`Net::HTTPRequest` など）ので、`Kernel` のものを使う。
      def method_of(arg, name)
        return KERNEL_METHOD.bind_call(arg, name)
      end

      # ⚠ `Delegator` は `is_a?` を包んでいる値へ渡すので、`===` で見る。
      def delegator?(arg)
        return ::Delegator === arg # rubocop:disable Style/CaseEquality
      end

      # 🔴🔴 **これまでログに出ていた中身を、同じ順で取り出してから伏せる。**
      # 独自の順にしない。見せる欄を `to_json` や `as_json` で絞っている型があり、順が違うと、隠していた中身が
      # 新しく出る（リリース前レビューで 2 度出した）。JSON にするときの順は、置き場所で違う。
      # - オブジェクトの外（素の Hash・配列の中）: 自分で持つ `to_json` → `as_json`
      # - オブジェクトの中: `as_json` だけ（自分で持つ `to_json` は見ない）
      #
      # ⚠⚠ **既定の `as_json` は、呼ばずに 1 段だけ展開する。** 素で呼ぶと中まで展開され、入れ子の URI が属性に
      # 分かれて `mask_uri` に届かない（パスに資格情報を持つ URL が残る）。
      def expand_object(arg, name)
        return parse_json(arg) if name == :to_json && own_json?(arg, name)
        case own_json?(arg, :as_json) ? nil : method_of(arg, :as_json).owner.to_s
        in 'Struct' | 'Data'
          return arg.to_h
        in 'Enumerable'
          return arg.to_a
        in 'Object'
          return arg.respond_to?(:to_hash) ? arg.to_hash : arg.instance_values
        else
          value = arg.as_json
          return value unless value.equal?(arg)
          # ⚠ `as_json` が自分自身を返す型（数の派生など）は、中でも `to_json` が使われていた。
          return own_json?(arg, :to_json) ? parse_json(arg) : arg.to_s
        end
      end

      def parse_json(arg)
        return JSON.parse("[#{arg.to_json}]").first
      end

      # `to_json` / `as_json` を自分で持つか。⚠ 特異メソッドや `extend` で足したものも含む。
      def own_json?(arg, name)
        return own_method?(arg, name)
      end

      def own_method?(arg, name)
        file = method_of(arg, name).source_location&.first
        return !PROVIDED_JSON_FILES.include?(file) if file
        # ⚠ `method_missing` で答えている型。素の `Delegator` もここへ来る（包んでいる値へ渡すだけ）。
        return method_of(arg, :method_missing).owner != ::Delegator if delegator?(arg)
        return !(::Object === arg) # rubocop:disable Style/CaseEquality
      end

      # 中身を持たない値。どれでもなければ、オブジェクトとして展開する。
      def mask_scalar(arg, walk)
        case arg
        in Symbol
          return mask_symbol(arg)
        in Integer | Float | BigDecimal | Rational | Complex
          return mask_number(arg)
        in Time | Date
          # ⚠ 中では `as_json` が使われる。そのまま返すと、派生が持つ `to_json` が後から使われる。
          return walk.inside? ? arg.as_json : arg
        in nil | true | false
          return arg
        else
          return mask_object(arg, walk)
        end
      end

      # ⚠ JSON にできない数（`NaN`・無限大・有理数・複素数）は文字列にする。そのままだと JSON にする時点で
      # 例外が上がり、ログを出そうとした側が落ちる (#803)。⚠ `BigDecimal` は JSON にできるので変えない。
      def mask_number(arg)
        return arg if arg.is_a?(Integer) || arg.is_a?(BigDecimal)
        return arg if arg.is_a?(Float) && arg.finite?
        return arg.to_s
      end

      # ⚠ 伏せるものが無ければ、元のシンボルのまま返す。
      def mask_symbol(arg)
        masked = mask(arg.name)
        return masked == arg.name ? arg : masked
      end

      # ⚠ キーも JSON では文字列になって出る。伏せるものが無ければ元のキーのまま返す。
      def mask_key(key)
        return key if key.is_a?(Symbol) && key.name.ascii_only? && !key.name.match?(/\W/)
        uri = key.is_a?(::Addressable::URI) || key.is_a?(::URI::Generic)
        masked = uri ? mask_uri(key) : mask(key.to_s)
        return masked == key.to_s ? key : masked
      end

      # ⚠ 伏せた結果が同じになるキー（パスワードだけ違う URL など）は、番号を付けて全部残す。
      # ⚠ 重なりは JSON に出る文字で見る（シンボルと文字列は別のキーでも、出ると同じになる）。
      def mask_entries(arg, walk)
        entries = arg.symbolize_keys.reject {|k, v| empty_value?(v) || mask_field?(k)}
        names = Set[]
        counts = Hash.new(1)
        return entries.to_h do |k, v|
          base = key = mask_key(k)
          key = "#{base} (#{counts[base.to_s] += 1})" until names.add?(key.to_s)
          [key, mask_value(v, walk)]
        end
      end

      # 行に出さない空の値（`nil`・空文字など、文字列にして空のもの）。
      # ⚠ 中身を持つ値で `to_s` を呼ばない。中身全体の `inspect` になり、段ごとに繰り返すと桁違いに遅い。
      def empty_value?(value)
        case value
        in nil
          return true
        in String | Symbol
          return value.empty?
        in Hash | Array | Struct | Data | Set | Numeric | true | false
          return false
        else
          return empty_value?(value.__getobj__) if delegator?(value) && !own_method?(value, :to_s)
          return value.to_s.empty?
        end
      end
    end
  end
end
