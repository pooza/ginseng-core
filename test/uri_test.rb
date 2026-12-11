# frozen_string_literal: true

module Ginseng
  class URITest < TestCase
    def setup
      @cjk = URI.parse('https://whattosay.net/2018/11/27/【nhk】ネット利用だけでも契約すべきなのか？/')
      @local = URI.parse('http://localhost:3000/hoge')
    end

    def test_normalized_path
      assert_equal('/2018/11/27/%E3%80%90nhk%E3%80%91%E3%83%8D%E3%83%83%E3%83%88%E5%88%A9%E7%94%A8%E3%81%A0%E3%81%91%E3%81%A7%E3%82%82%E5%A5%91%E7%B4%84%E3%81%99%E3%81%B9%E3%81%8D%E3%81%AA%E3%81%AE%E3%81%8B%EF%BC%9F/', @cjk.normalized_path)
    end

    # frozen な文字列を渡すと force_encoding が FrozenError になり、rescue に
    # 飲まれて「Can't convert String into String.」という無関係な TypeError に
    # 化けていた。Ruby 4 ではリテラルが frozen になりうるため踏みやすい。
    def test_normalize_component_accepts_frozen_string
      frozen = 'あ'.dup.freeze

      assert_equal('%E3%81%82', URI.normalize_component(frozen))
    end

    def test_scan
      text = 'https://www.google.co.jp https://mstdn.b-shock.co.jp'
      URI.scan(text) do |uri|
        assert_kind_of(URI, uri)
        assert_predicate(uri, :absolute?)
      end
    end

    # 🔴 **読めない候補があっても、残りを拾って例外にしない (#779)。**
    def test_scan_skips_unparsable_candidates
      ['https://example.com:99999/a', 'https://[example.com]/a', 'https://evil.example\\@good.example/'].each do |bad|
        assert_raises(Addressable::URI::InvalidURIError) {URI.parse(bad)}
        assert_equal(['https://example.com/a', 'https://example.com/b'],
          URI.scan("見て https://example.com/a と #{bad} と https://example.com/b").map(&:to_s))
      end
      assert_empty(URI.scan('https://example.com:99999/a').to_a)

      # ⚠ 利用側のブロックが上げたものは飲まない。
      assert_raises(Addressable::URI::InvalidURIError) do
        URI.scan('https://example.com/a') {|_| raise Addressable::URI::InvalidURIError}
      end
    end

    # 🔴 **URL の直後の全角の句読点・括弧から先を含めない (#721)。**
    def test_scan_stops_at_fullwidth_punctuation
      assert_equal(['https://example.com/a'], URI.scan('見て https://example.com/a。次の文').map(&:to_s))
      assert_equal(['https://example.com/a'], URI.scan('（https://example.com/a）').map(&:to_s))
      assert_equal(['https://example.com/a', 'https://example.com/b'],
        URI.scan('「https://example.com/a」と『https://example.com/b』、').map(&:to_s))
      assert_equal(['https://example.com/a'], URI.scan('【https://example.com/a】').map(&:to_s))
    end

    # ⚠ **生の日本語を含む URL は従来どおり拾う (#721)。** 非 ASCII 全体では切らない。
    def test_scan_keeps_non_ascii_paths
      assert_equal(['https://ja.wikipedia.org/wiki/日本語'],
        URI.scan('https://ja.wikipedia.org/wiki/日本語 を見て').map {|uri| Ginseng::URI.decode(uri.to_s)})
    end

    # 🔴 **UTF-8 以外の本文でも落ちない (#721)。** 終端を UTF-8 の正規表現で書くと、BINARY /
    # Shift_JIS の本文で `Encoding::CompatibilityError` になった（それまでは拾えていた）。
    def test_scan_handles_other_encodings
      text = '見て https://example.com/a。次の文'

      assert_equal(['https://example.com/a'], URI.scan(text.b).map(&:to_s))
      assert_equal(['https://example.com/a'], URI.scan(text.encode('Shift_JIS')).map(&:to_s))
      assert_equal(['https://example.com/a'], URI.scan(text.encode('EUC-JP')).map(&:to_s))
      # ⚠ BINARY は先読みで止める。文字クラスにすると、終端と先頭バイトが同じ文字（ひらがななど）で切れる。
      assert_equal(['https://example.com/あいう'],
        URI.scan('https://example.com/あいう。次'.b).map {|uri| Ginseng::URI.decode(uri.to_s)})
      # ⚠ 終端を表せない符号化でも落ちない（表せない文字は飛ばす）。
      assert_equal(['https://a.example/x'], URI.scan('https://a.example/x y'.encode('ISO-8859-1')).map(&:to_s))
    end

    def test_local?
      assert_false(@cjk.local?)
      assert_predicate(@local, :local?)
    end

    def test_decode
      assert_equal('あ い', Ginseng::URI.decode('%E3%81%82+%E3%81%84'))
      assert_equal('あ い', Ginseng::URI.decode('%E3%81%82%20%E3%81%84'))
    end

    def test_fix
      assert_equal('https://hoge.example.com', URI.fix('https://www.example.com', 'https://hoge.example.com').to_s)
      assert_equal('https://www.example.com', URI.fix('https://www.example.com', '').to_s)
      assert_equal('https://www.example.com/', URI.fix('https://www.example.com', '/').to_s)
      assert_equal('https://www.example.com/fuga', URI.fix('https://www.example.com', 'fuga').to_s)
      assert_equal('https://www.example.com/hoge/fuga', URI.fix('https://www.example.com/hoge', 'fuga').to_s)
      assert_equal('https://www.example.com/hoge/fuga/fugafuga', URI.fix('https://www.example.com/hoge', 'fuga/fugafuga').to_s)
      assert_equal('https://www.example.com/fuga/fugafuga', URI.fix('https://www.example.com/hoge', '/fuga/fugafuga').to_s)
    end
  end
end
