# frozen_string_literal: true

module Ginseng
  module Masking
    # Hash・配列を辿ることと、Hash のキー・数を扱う (#800 / #803)。
    # ⚠ `Masking` に混ぜて使う。`mask` と `mask_uri` はあちらに在る。
    #
    # 🔴 **`Set`・`Struct`・任意のオブジェクトには触らず、そのまま返す。** 中身は JSON にするときに、その型の
    # `to_json` / `as_json` が選んで出す。ここで取り出すと、型が隠している欄が新しく出る
    # （リリース前レビューで 3 度出した）。
    module Containers
      # 自分自身を含む Hash・配列。
      class CircularError < StandardError; end

      PLAIN_CONTAINERS = [::Hash, ::Array].freeze
      CLASS_OF = ::Kernel.instance_method(:class)

      private

      # ⚠ `path` は辿っている途中の Hash・配列。同じ値の繰り返しは循環ではないので、抜けたら外す。
      # ⚠ 1 周で止める。スタックが尽きるまで回ると、大きな Hash でログの出口が十数秒止まる。
      def descend(container, path)
        raise CircularError, 'circular reference' if path.key?(container)
        path[container] = true
        begin
          return yield
        ensure
          path.delete(container)
        end
      end

      def mask_value(arg, path)
        case arg
        in ::Ginseng::Config
          return arg.as_json
        in Hash
          return descend(arg, path) {mask_entries(arg, path)}
        in Array
          return descend(arg, path) {arg.reject {|v| empty_value?(v)}.map {|v| mask_value(v, path)}}
        in String
          return mask_fields_in(mask_urls_in(arg))
        in ::Addressable::URI | ::URI::Generic
          return mask_uri(arg)
        in Float | Rational | Complex
          return mask_number(arg)
        else
          return arg
        end
      end

      # ⚠ JSON にできない数（`NaN`・無限大・有理数・複素数）は文字列にする。そのままだと JSON にする時点で
      # 例外が上がり、ログを出そうとした側が落ちる (#803)。⚠ `BigDecimal` は JSON にできるので変えない。
      def mask_number(arg)
        return arg if arg.is_a?(Float) && arg.finite?
        return arg.to_s
      end

      def mask_entries(arg, path)
        entries = arg.symbolize_keys.reject {|k, v| empty_value?(v) || mask_field?(k)}
        names = mask_keys(entries)
        values = entries.transform_values {|v| mask_value(v, path)}
        return values unless names
        # 🔴 `transform_keys(names)` を使わない。`Sinatra::IndifferentHash`・`Hashie::Mash`・`Rack::Headers`
        # は引数を取らない形で上書きしており、例外になって行の中身が全部消える（リリース前レビューの赤）。
        return values.each_with_object({}) {|(k, v), result| result[names.fetch(k, k)] = v}
      end

      # 伏せるもののあるキーだけの、元のキー => 伏せたキー。キーに入れた URL も伏せるため (#800)。
      # ⚠ 伏せた結果が同じになるキー（パスワードだけ違う URL など）は、番号を付けて全部残す。
      # ⚠ 無ければ nil。普通の行はここで終わるので、何も作らない。
      def mask_keys(entries)
        masked = nil
        entries.each_key do |key|
          name = mask_key(key)
          (masked ||= {})[key] = name unless name.equal?(key)
        end
        return nil unless masked
        names = entries.keys.reject {|k| masked.key?(k)}.to_set(&:to_s)
        counts = Hash.new(1)
        return masked.transform_values do |base|
          name = base
          name = "#{base} (#{counts[base] += 1})" until names.add?(name)
          name
        end
      end

      def mask_key(key)
        # ⚠ 普通の名前のキーで、毎行の負荷を増やさない。`=` も `:` も無ければ、伏せるものは無い。
        # ⚠ UTF-16 などの名前に `include?` を使うと例外になるので、先に ASCII かを見る。
        return key if key.is_a?(Integer)
        return key if key.is_a?(Symbol) && key.name.ascii_only? && !key.name.match?(/[=:]/)
        uri = key.is_a?(::Addressable::URI) || key.is_a?(::URI::Generic)
        masked = uri ? mask_uri(key) : mask(key.to_s)
        return masked == utf8_compatible(key.to_s) ? key : masked
      end

      # 行に出さない空の値。⚠ 素の Hash・配列では `to_s` を呼ばない。中身全体の文字列を段ごとに作ることになる。
      def empty_value?(value)
        # ⚠ 値の側のメソッドを呼ばずに見る。`BasicObject` は `instance_of?` を持たない。
        return false if PLAIN_CONTAINERS.include?(CLASS_OF.bind_call(value))
        return value.to_s.empty?
      end
    end
  end
end
