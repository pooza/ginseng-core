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

      private

      # ⚠⚠ **展開の失敗を `mask` の外へ出さない。** 利用側は Sentry の `before_send` から呼び、例外になると
      # 通知を丸ごと捨てる。展開できない値は、型だけを残して中身を出さない。
      # ⚠ 守るのはここ（オブジェクトの展開）だけ。自分自身を含む Hash などは、従来どおり例外になる。
      # 🔴 **受けるのは、いちばん外の値の 1 か所だけ。** 深いところで受けて残りを続けると、互いに
      # 参照し合うオブジェクトで、辿る道の数だけ時間が掛かる。
      def mask_object(arg, walk)
        return walk.expand(arg) {mask_value(expand_object(arg), walk)}
      rescue StandardError, SystemStackError, NotImplementedError
        raise if walk.inside?
        return "[#{UNMASKABLE} #{class_of(arg)}]"
      end

      # 値の型。⚠ `class` を持たない値（`BasicObject`）や、`class` という欄を持つ値（`Struct`）がある。
      # 後者は素で呼ぶと、型ではなく中身が出る。
      def class_of(arg)
        return ::Kernel.instance_method(:class).bind_call(arg)
      end

      # `name` を定義しているモジュール。⚠ `method` を上書きしている型がある（`Net::HTTPRequest` など）ので、
      # `Kernel` のものを使う。
      def owner_of(arg, name)
        return ::Kernel.instance_method(:method).bind_call(arg, name).owner
      end

      # ⚠⚠ **1 段だけ展開する。** `as_json` を素で呼ぶと中まで展開され、入れ子の URI が属性に分かれて
      # `mask_uri` に届かない（パスに資格情報を持つ URL が残る）。`as_json` を自分で持つ型には従う。
      # 🔴 **`to_json` を自分で持つ型は、その結果を使う。** 見せる欄を絞っている型があり、インスタンス変数を
      # 展開すると、隠していた中身が出る。⚠ 両方を持つ型では `to_json` が勝つ（JSON にするときの順と同じ）。
      # ⚠ `SimpleDelegator` などは、包んでいる値のほうを伏せる。
      def expand_object(arg)
        return JSON.parse("[#{arg.to_json}]").first if own_json?(arg)
        return arg.__getobj__ if ::Delegator === arg # rubocop:disable Style/CaseEquality
        case owner_of(arg, :as_json).to_s
        in 'Struct' | 'Data'
          return arg.to_h
        in 'Enumerable'
          return arg.to_a
        in 'Object'
          return arg.respond_to?(:to_hash) ? arg.to_hash : arg.instance_values
        else
          value = arg.as_json
          return value.equal?(arg) ? arg.to_s : value
        end
      end

      # ⚠ 素の `SimpleDelegator` は `to_json` を持たず、`method` は自分の型を持ち主として返す。
      def own_json?(arg)
        return false if ::Delegator === arg && !class_of(arg).method_defined?(:to_json) # rubocop:disable Style/CaseEquality
        return owner_of(arg, :to_json) != ActiveSupport::ToJsonWithActiveSupportEncoder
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
          return value.to_s.empty?
        end
      end
    end
  end
end
