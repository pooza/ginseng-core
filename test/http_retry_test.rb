# frozen_string_literal: true

require 'webmock/test_unit'

module Ginseng
  class HTTPRetryTest < TestCase
    def disable?
      return true if environment_class.win?
      return false
    end

    def setup
      return if disable?
      WebMock.disable_net_connect!
      Config.instance['/http/retry/seconds'] = 0
      @http = HTTP.new
      @http.base_uri = 'https://example.com'
      @url = 'https://example.com/api'
    end

    def teardown
      WebMock.reset!
      WebMock.allow_net_connect!
      Config.instance.reload
    end

    # 一時的な失敗は再送する。
    def test_retry_server_error
      stub_request(:get, @url).to_return(status: 503)

      assert_raise(GatewayError) {@http.get('/api')}
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    def test_retry_too_many_requests
      stub_request(:get, @url).to_return(status: 429)

      assert_raise(GatewayError) {@http.get('/api')}
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    # ⚠ 恒久的な失敗は再送しない。投げ直しても結果は変わらず、待ちと負荷と
    # ログだけが retry_limit 倍になる。
    def test_no_retry_unauthorized
      stub_request(:get, @url).to_return(status: 401)

      assert_raise(GatewayError) {@http.get('/api')}
      assert_requested(:get, @url, times: 1)
    end

    def test_no_retry_unprocessable_entity
      stub_request(:post, @url).to_return(status: 422)

      assert_raise(GatewayError) {@http.post('/api', {body: {}})}
      assert_requested(:post, @url, times: 1)
    end

    def test_no_retry_not_found
      stub_request(:get, @url).to_return(status: 404)

      assert_raise(GatewayError) {@http.get('/api')}
      assert_requested(:get, @url, times: 1)
    end

    # ステータスを取り出せない失敗（接続断など）は再送する。
    def test_retry_connection_error
      stub_request(:get, @url).to_raise(SocketError.new('getaddrinfo'))

      assert_raise(GatewayError) {@http.get('/api')}
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    # 🔴 **`host_validator` を渡した経路でも同じ規則で再送すること (#656)。**
    # ⚠⚠ この経路は `request_hop` が自前で `repeat` を呼ぶ**別の実装**で、上のテストは
    # 1 件も通らない — 「再送しないラッパ」に差し替えても全部緑だった（実測）。
    def test_retry_server_error_with_host_validator
      stub_request(:get, @url).to_return(status: 503)

      assert_raise(GatewayError) {@http.get('/api', {host_validator: ->(_host) {true}})}
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    # ⚠ 恒久的な失敗を再送しないのも同じ。
    def test_no_retry_not_found_with_host_validator
      stub_request(:get, @url).to_return(status: 404)

      assert_raise(GatewayError) {@http.get('/api', {host_validator: ->(_host) {true}})}
      assert_requested(:get, @url, times: 1)
    end

    # 🔴 **`host_validator` を渡した経路でも、400 以上は例外になること (#656)。**
    # ⚠⚠ `bad_response!` の行を消しても全部緑だった（実測）— 上の 2 件は
    # `assert_raise` を持つが、**ここでは「応答を添えること」まで見る**。
    # ⚠ HEAD も同じ経路を通る（サイズのプリフライト）。
    def test_error_status_is_an_error_with_host_validator
      [:get, :head].each do |method|
        stub_request(method, @url).to_return(status: 403)

        error = assert_raise(GatewayError, method.to_s) do
          @http.public_send(method, '/api', {host_validator: ->(_host) {true}})
        end

        assert_equal(403, error.response.code, method.to_s)
      end
    end

    # ⚠⚠ **429 は「いつ再開してよいか」を相手が明示している唯一のステータス**
    # (#525、pooza/makoto2#100)。固定値で叩き直すと、規制されている最中に
    # retry_limit 回連打して規制を長引かせる。
    def test_retry_after_seconds_is_honored
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => '3'})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_equal([3] * (@http.retry_limit - 1), @slept)
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    # ⚠ **HTTP-date の形もある** (RFC 9110)。
    def test_retry_after_http_date_is_honored
      at = (Time.now + 4).httpdate
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => at})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_operator(@slept.first, :<=, 5)
      assert_operator(@slept.first, :>=, 3)
    end

    # ⚠ 過去の日付を返されても負数を sleep しない（ArgumentError になる）。
    def test_retry_after_past_date_waits_zero
      at = (Time.now - 60).httpdate
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => at})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_equal([0] * (@http.retry_limit - 1), @slept)
    end

    # ⚠⚠ **長すぎる待ちを指定されたら、待たずに諦める。** プロセスを何分も
    # 止めるのは呼び出し側の期待を超える。「次の機会に回す」判断は呼ぶ側のもの。
    def test_gives_up_when_retry_after_exceeds_limit
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => '3600'})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_empty(@slept, '待たないこと')
      assert_requested(:get, @url, times: 1)
    end

    def test_retry_after_limit_is_configurable
      Config.instance['/http/retry/max_seconds'] = 7200
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => '3600'})

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}
      assert_equal([3600] * (@http.retry_limit - 1), @slept)
    end

    # ヘッダが無ければ従来どおり固定値（挙動を変えない）。
    def test_retry_after_absent_falls_back_to_configured_seconds
      Config.instance['/http/retry/seconds'] = 2
      stub_request(:get, @url).to_return(status: 429)

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}
      assert_equal([2] * (@http.retry_limit - 1), @slept)
    end

    # ⚠ 読めない値は固定値へ倒す（ここで諦めると再送そのものが消える）。
    def test_unparsable_retry_after_falls_back_to_configured_seconds
      Config.instance['/http/retry/seconds'] = 2
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => 'soon'})

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}
      assert_equal([2] * (@http.retry_limit - 1), @slept)
    end

    # ⚠⚠ **Mastodon は 429 に `Retry-After` を付けず、`X-RateLimit-Reset`（ISO 8601）だけを
    # 返す**（`config/initializers/rack_attack.rb` の `throttled_responder` と
    # `Api::RateLimitHeaders`）。`Retry-After` が無いときはこちらを読む
    # (pooza/makoto2#425)。
    def test_ratelimit_reset_is_honored_without_retry_after
      at = (Time.now + 4).utc.iso8601(6)
      stub_request(:get, @url).to_return(status: 429, headers: {'X-RateLimit-Reset' => at})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_operator(@slept.first, :<=, 5)
      assert_operator(@slept.first, :>=, 3)
    end

    # ⚠ **`Retry-After` があればそちらが勝つ**（RFC 9110 のヘッダが正本）。
    def test_retry_after_wins_over_ratelimit_reset
      at = (Time.now + 30).utc.iso8601(6)
      stub_request(:get, @url).to_return(
        status: 429, headers: {'Retry-After' => '3', 'X-RateLimit-Reset' => at},
      )

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_equal([3] * (@http.retry_limit - 1), @slept)
    end

    # 🔴 **投稿の制限（300 本 / 3 時間）の窓は上限を超えるので、待たずに諦める。**
    # ⚠⚠ **いままでは 1 秒間隔で `retry_limit` 回叩き直し、窓が明ける前に使い切っていた**
    # （規制の最中に連打する形そのもの）。
    def test_gives_up_when_ratelimit_reset_exceeds_limit
      at = (Time.now + 3600).utc.iso8601(6)
      stub_request(:get, @url).to_return(status: 429, headers: {'X-RateLimit-Reset' => at})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_empty(@slept, '待たないこと')
      assert_requested(:get, @url, times: 1)
    end

    # ⚠ 過去の時刻は 0、読めない値は固定値へ倒す（`Retry-After` と同じ扱い）。
    def test_ratelimit_reset_past_or_unparsable
      at = (Time.now - 60).utc.iso8601(6)
      stub_request(:get, @url).to_return(status: 429, headers: {'X-RateLimit-Reset' => at})

      assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}
      assert_equal([0] * (@http.retry_limit - 1), @slept)

      Config.instance['/http/retry/seconds'] = 2
      stub_request(:get, @url).to_return(status: 429, headers: {'X-RateLimit-Reset' => 'soon'})

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}
      assert_equal([2] * (@http.retry_limit - 1), @slept)
    end

    # ⚠ **429 以外では見ない。** 408 / 425 は「相手が意図的に断っている」
    # わけではないので、従来どおり固定値のまま。
    def test_retry_after_is_ignored_for_other_statuses
      Config.instance['/http/retry/seconds'] = 2
      stub_request(:get, @url).to_return(status: 503, headers: {'Retry-After' => '3600'})

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}
      assert_equal([2] * (@http.retry_limit - 1), @slept)
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    # ⚠⚠ **上限は Retry-After 由来の値にだけ掛ける (#549)。** 固定値にも掛けると、
    # `/http/retry/seconds` を上限より大きくしているアプリで、**ヘッダの無い 503 や
    # 接続断まで 1 回で諦める**ようになる（#525 が「ヘッダが無ければ従来どおり」と
    # 約束した挙動に反する）。
    def test_ceiling_does_not_apply_to_fixed_interval
      Config.instance['/http/retry/seconds'] = 120
      stub_request(:get, @url).to_return(status: 503)

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}

      assert_equal([120] * (@http.retry_limit - 1), @slept)
      assert_requested(:get, @url, times: @http.retry_limit)
    end

    def test_ceiling_does_not_apply_to_connection_error
      Config.instance['/http/retry/seconds'] = 120
      stub_request(:get, @url).to_raise(SocketError.new('getaddrinfo'))

      assert_raise(GatewayError) {capture_sleep {HTTP.new.get(@url)}}

      assert_equal([120] * (@http.retry_limit - 1), @slept)
    end

    # ⚠ mkcol は Net::HTTPResponse を添える。**headers を持たない**ので、
    # `response[name]` でも読めること (#549)。
    def test_retry_after_is_read_from_net_http_response
      stub_request(:mkcol, @url).to_return(status: 429, headers: {'Retry-After' => '3'})

      assert_raise(GatewayError) {capture_sleep {@http.mkcol('/api')}}

      assert_equal([3] * (@http.retry_limit - 1), @slept)
    end

    # ⚠⚠ **待ちが長すぎて諦めた回は、それと分かる行を残す (#662)。** `count: 1` の
    # 1 本だけでは `retry_limit` を使い切った回と区別できない。
    def test_log_tells_retry_after_too_long
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => '3600'})

      logged = capture_log {assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}}

      assert_equal(1, logged.size)
      assert_equal(1, logged.first[:count])
      assert_equal(3600, logged.first[:retry_after])
      assert_equal(:retry_after_too_long, logged.first[:gave_up])
      assert_equal(@http.send(:max_retry_seconds), logged.first[:max_seconds])
    end

    # ⚠ `X-RateLimit-Reset` は生の値を残す（規制がいつ解けたはずかを後から追う）。
    def test_log_keeps_ratelimit_reset
      at = (Time.now + 3600).utc.iso8601(6)
      stub_request(:get, @url).to_return(status: 429, headers: {'X-RateLimit-Reset' => at})

      logged = capture_log {assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}}

      assert_equal(1, logged.size)
      assert_equal(at, logged.first[:ratelimit_reset])
      assert_equal(:retry_after_too_long, logged.first[:gave_up])
      assert_operator(logged.first[:retry_after], :>, 3500)
    end

    # 待って再送した回は `gave_up` を持たず、使い切った最後の 1 回だけが持つ。
    # ⚠ 行は従来どおり落ちた試行 1 回につき 1 本（利用側が `count` の行を数えている）。
    def test_log_tells_retry_limit
      stub_request(:get, @url).to_return(status: 429, headers: {'Retry-After' => '3'})

      logged = capture_log {assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}}

      assert_equal((1..@http.retry_limit).to_a, logged.map {|v| v[:count]})
      assert_equal([3] * @http.retry_limit, logged.map {|v| v[:retry_after]})
      assert_equal(([nil] * (@http.retry_limit - 1)) + [:retry_limit], logged.map {|v| v[:gave_up]})
      assert_not_include(logged.last.keys, :max_seconds)
    end

    def test_log_tells_not_retryable
      stub_request(:get, @url).to_return(status: 401)

      logged = capture_log {assert_raise(GatewayError) {@http.get('/api')}}

      assert_equal(1, logged.size)
      assert_equal(:not_retryable, logged.first[:gave_up])
    end

    # ⚠ 429 以外は待ちのキーを足さない（固定値で待つので、読んだ値が無い）。
    def test_log_has_no_wait_keys_for_other_statuses
      stub_request(:get, @url).to_return(
        status: 503, headers: {'Retry-After' => '3', 'X-RateLimit-Reset' => Time.now.utc.iso8601},
      )

      logged = capture_log {assert_raise(GatewayError) {capture_sleep {@http.get('/api')}}}

      assert_equal(@http.retry_limit, logged.size)
      logged.each do |entry|
        assert_not_include(entry.keys, :retry_after)
        assert_not_include(entry.keys, :ratelimit_reset)
      end
    end

    # ⚠ **想定内の状態コードで落ちた試行は、行を出さない (#672)。** 例外は投げる。
    def test_quiet_statuses_silences_the_line_but_still_raises
      stub_request(:head, @url).to_return(status: 403)

      error = nil
      logged = capture_log do
        error = assert_raise(GatewayError) {@http.head('/api', quiet_statuses: [403, 405])}
      end

      assert_equal(403, error.source_status)
      assert_empty(logged)
      assert_requested(:head, @url, times: 1)
    end

    # ⚠⚠ **指定が無ければ、行の形は従来どおり**（1 試行 1 行・`count` を持つ）。
    def test_quiet_statuses_is_optional
      stub_request(:head, @url).to_return(status: 403)

      logged = capture_log {assert_raise(GatewayError) {@http.head('/api')}}

      assert_equal([1], logged.map {|entry| entry[:count]})
      assert_equal([:not_retryable], logged.map {|entry| entry[:gave_up]})
    end

    # ⚠ 挙げていない状態は出す。
    def test_quiet_statuses_keeps_other_statuses
      stub_request(:get, @url).to_return(status: 404)

      logged = capture_log {assert_raise(GatewayError) {@http.get('/api', quiet_statuses: [403])}}

      assert_equal(1, logged.size)
    end

    # 🔴 **再送する状態は、指定されても黙らせない (#672)。** あの行は「なぜ待った・
    # 諦めたか」を運び、利用側が落ちた試行として数えている（#662）。
    def test_quiet_statuses_does_not_silence_retried_statuses
      stub_request(:get, @url).to_return(status: 503)

      logged = capture_log {assert_raise(GatewayError) {@http.get('/api', quiet_statuses: [503])}}

      assert_equal(@http.retry_limit, logged.size)
      assert_equal(:retry_limit, logged.last[:gave_up])
    end

    # ⚠ body を伴うメソッドにも効く。⚠⚠ **呼び出し側の hash は壊さない**（#528 / #537）。
    def test_quiet_statuses_on_request_with_body
      stub_request(:post, @url).to_return(status: 403)
      options = {body: {}, quiet_statuses: [403]}

      logged = capture_log {assert_raise(GatewayError) {@http.post('/api', options)}}

      assert_empty(logged)
      assert_equal({body: {}, quiet_statuses: [403]}, options)
    end

    # 🔴 **`host_validator` の経路にも効く (#672)。** ⚠⚠ プリフライトの HEAD は validator と
    # 一緒に使われる（pooza/mulukhiya-toot-proxy#4523）ので、**こちらに届かないと依頼の形で効かない**。
    # ⚠ リダイレクトの先の答えにも効く。
    def test_quiet_statuses_on_validating_hops
      stub_request(:head, @url).to_return(status: 302, headers: {'Location' => 'https://example.org/x'})
      stub_request(:head, 'https://example.org/x').to_return(status: 405)

      logged = capture_log do
        assert_raise(GatewayError) do
          @http.head('/api', quiet_statuses: [403, 405], host_validator: ->(_host) {true})
        end
      end

      assert_empty(logged)
      assert_requested(:head, 'https://example.org/x', times: 1)
    end

    # 🔴 **終端の無い `Range` でも、本来の例外を置き換えない（リリース前レビュー）。**
    # ⚠⚠ `Array(400..)` は `RangeError` を上げ、`rescue GatewayError` を素通りする。
    def test_quiet_statuses_accepts_ranges
      stub_request(:get, @url).to_return(status: 404)

      logged = capture_log {assert_raise(GatewayError) {@http.get('/api', quiet_statuses: (400..))}}

      assert_empty(logged)
    end

    # ⚠ `mkcol` にも効く（応答は `Net::HTTPResponse` で、状態コードは文字列）。
    def test_quiet_statuses_on_mkcol
      stub_request(:mkcol, @url).to_return(status: 405)

      logged = capture_log {assert_raise(GatewayError) {@http.mkcol('/api', quiet_statuses: [405])}}

      assert_empty(logged)
    end

    # ⚠ `upload` は options を組み直すので、validator の経路へ写していることを固定する。
    def test_quiet_statuses_on_upload_with_validator
      stub_request(:post, @url).to_return(status: 403)

      logged = capture_log do
        assert_raise(GatewayError) do
          @http.upload('/api', StringIO.new('x'), quiet_statuses: [403],
            host_validator: ->(_host) {true})
        end
      end

      assert_empty(logged)
    end

    # ⚠⚠ **HTTParty へは渡さない。** 知らないオプションは黙って捨てられるので、
    # 渡っていないことを直に見る。
    def test_quiet_statuses_is_not_passed_to_httparty
      stub_request(:get, @url).to_return(status: 200)
      seen = []
      @http.define_singleton_method(:execute) do |method, uri, options, max_bytes = nil|
        seen.push(options.keys)
        super(method, uri, options, max_bytes)
      end

      stub_request(:post, @url).to_return(status: 200)

      @http.get('/api', quiet_statuses: [403])
      @http.get('/api', quiet_statuses: [403], host_validator: ->(_host) {true})
      @http.post('/api', body: {}, quiet_statuses: [403])

      assert_equal(3, seen.size)
      assert_false(seen.flatten.include?(:quiet_statuses))
    end

    # 🔴 **応答を持たない失敗は黙らせない (#672)。** ⚠⚠ `TooLargeError` も
    # `:not_retryable` で、応答を持たない例外の `source_status` は 502 へ倒れる —
    # `response` を見ないと「502 は想定内」の指定でこの行まで消える。
    def test_quiet_statuses_does_not_silence_errors_without_a_response
      stub_request(:get, @url).to_return(status: 200, body: 'x' * 64)

      error = nil
      logged = capture_log do
        error = assert_raise(TooLargeError) {@http.get('/api', max_bytes: 8, quiet_statuses: [502])}
      end

      assert_equal(502, error.source_status)
      assert_equal(1, logged.size)
    end

    # 🔴🔴 **URI の例外は、メッセージに URL を丸ごと載せる (#703)。** ログのマスクは
    # `scheme://` の形で読める URL しか伏せないので、**ログの行にも、包み直した例外にも**
    # 秘密が平文で出ていた。⚠ 3 つの形を、ログの行（実際に書き出す形）と例外の両方で見る。
    def test_uri_errors_do_not_carry_the_url
      stub_request(:get, @url).to_return(status: 302, headers: {'Location' => 'myapp:/callback?code=SECRET'})
      {
        'ftp://h.example/a?sig=SECRET' => "'ftp://h.example[FILTERED]' Must be HTTP, HTTPS or Generic",
        # ⚠ addressable 2.10.0（床）は `create_uri` の段階で弾くので、文言は Addressable のもの (#770)。
        'https://[::1/a?sig=SECRET' => "Brackets in a host must enclose an IPv6 address or an IPvFuture literal: '[FILTERED]'",
        # ⚠ 6.0.0 から、送れないスキームへのリダイレクトは追う前に止める（`redirect_uri`）。
        '/api' => "Unsupported redirect to 'myapp:[FILTERED]'",
      }.each do |url, expected|
        error = nil
        logged = capture_log {error = assert_raise(GatewayError, url) {@http.get(url)}}

        assert_equal(expected, error.message, url)
        assert_not_empty(logged, url)
        # 🔴🔴 **行全体を見る（6.0.0 のリリース前レビュー）。** `:error` 欄だけ見ていた間、`url:` 欄に
        # `myapp:/callback?code=SECRET` が平文で出ていたのを捕まえられなかった。
        logged.each do |entry|
          assert_not_include(@http.instance_variable_get(:@logger).create_message(entry).to_json, 'SECRET', url)
        end
      end
    end

    # 🔴🔴 **追えない `Location` は `GatewayError` にする (#785)。** 行き先は相手が選ぶので、
    # 包み漏れると、`GatewayError` だけを受ける利用側が処理ごと落ちる。
    # ⚠ 追わず、撃ち直しもせず、行は 1 本。例外・`cause` の連鎖・行のどこにも行き先の中身を出さない。
    def test_broken_location_is_wrapped
      {
        'mailto:SECRET' => ::URI::InvalidComponentError,
        "https://b.example/\xFFSECRET" => ::URI::InvalidURIError,
        "https://b.example/\xFFSECRET".b => ::URI::InvalidURIError,
        'https://b.example/あSECRET' => ::URI::InvalidURIError,
        'https:SECRET' => NilClass,
        'https:/SECRET' => NilClass,
        'https:///SECRET' => NilClass,
        'http://:8080/SECRET' => NilClass,
        'http://?SECRET' => NilClass,
        'HTTP:SECRET' => NilClass,
      }.each do |location, cause|
        label = location.b.inspect
        stub = stub_request(:get, @url).to_return(status: 302, headers: {'Location' => location})
        [{}, {host_validator: ->(_host) {true}}].each do |options|
          WebMock.reset_executed_requests!
          error = nil
          logged = capture_log {error = assert_raise(GatewayError, label) {@http.get('/api', options)}}
          lines = logged.map {|v| @http.instance_variable_get(:@logger).create_message(v).to_json}.join

          assert_instance_of(cause, error.cause, label)
          assert_requested(stub, times: 1)
          assert_equal([:invalid_location], logged.filter_map {|v| v[:gave_up]}, label)
          [error.message, error.cause&.message.to_s, lines].each {|text| assert_not_include(text, 'SECRET', label)}
        end
      end
    end

    # 🔴🔴 **読めない要求先の URL も `GatewayError` に包む (#770)。** addressable 2.10.0 は
    # `create_uri`（`repeat` の外）で弾くので、素の `InvalidURIError` が抜けていた。
    # ⚠ 入口は 4 つ（`request` / `request_with_body` / `upload` / `mkcol`）。行も 1 本残し、
    # 例外・`cause` の連鎖・行のどこにも秘密もホストも出さない。
    def test_unparsable_request_uri_is_wrapped
      urls = ['https://ho st.example/?token=SECRET', 'https://user:SECRET@ho st/', 'http://h.example:99999/?k=SECRET']
      urls.product(request_calls.to_a).each do |url, (name, call)|
        label = "#{name} #{url}"
        error = nil
        logged = capture_log {error = assert_raise(GatewayError, label) {call.call(url)}}
        chain = []
        while error
          chain.push("#{error.class}: #{error.message}")
          error = error.cause
        end

        assert_equal(1, logged.size, label)
        assert_equal([1, :not_retryable], logged.first.values_at(:count, :gave_up), label)
        [chain.join("\n"), logged.map {|v| @http.instance_variable_get(:@logger).create_message(v).to_json}.join].each do |text|
          assert_not_include(text, 'SECRET', label)
          assert_not_include(text, 'ho st', label)
        end
      end
    end

    # 入口は 4 つ（`request` / `request_with_body` / `upload` / `mkcol`）。
    def request_calls
      return {
        get: ->(url) {@http.get(url)},
        post: ->(url) {@http.post(url, body: {})},
        upload: ->(url) {@http.upload(url, StringIO.new('x'))},
        mkcol: ->(url) {@http.mkcol(url)},
      }
    end

    # 🔴🔴 **送れない URL は、送らずに `GatewayError` にする (#792)。** 撃ち直さず、行は 1 本。
    # 例外・`cause`・行のどこにも中身を出さない。⚠ ホストの無い形は、空のホスト＝自分自身へ送っていた。
    def test_unsendable_request_uri_is_refused
      anything = stub_request(:any, /.*/)
      unsupported = HTTParty::UnsupportedURIScheme
      invalid = Addressable::URI::InvalidURIError
      {
        'mailto:SECRET' => [unsupported, 'mailto:[FILTERED]'],
        'myapp:/callback?code=SECRET' => [unsupported, 'myapp:[FILTERED]'],
        'ftp://h.example/SECRET' => [unsupported, 'ftp://h.example[FILTERED]'],
        'https:SECRET' => [invalid, 'https:[FILTERED]'],
        'https:/SECRET' => [invalid, 'https:[FILTERED]'],
        'https:///SECRET' => [invalid, 'https:[FILTERED]'],
        'http://:8080/SECRET' => [invalid, 'http:[FILTERED]'],
        "https://b.example/\xFFSECRET" => [invalid, 'https://b.example[FILTERED]'],
        "/\xFFSECRET" => [invalid, '[FILTERED]'],
        "ftp://h.example/\xFFSECRET".b => [unsupported, 'ftp://h.example[FILTERED]'],
        "http:///\xFFSECRET".b => [invalid, 'http:[FILTERED]'],
      }.to_a.product(request_calls.to_a).each do |(url, (cause, shown)), (name, call)|
        label = "#{name} #{url.b.inspect}"
        error = nil
        logged = capture_log {error = assert_raise(GatewayError, label) {call.call(url)}}
        line = logged.map {|v| @http.instance_variable_get(:@logger).create_message(v).to_json}.join

        assert_include(line, 'retry_methods.rb', label)
        assert_instance_of(cause, error.cause, label)
        assert_include(error.message, shown, label)
        assert_equal([[1, :not_retryable, shown]], logged.map {|v| v.values_at(:count, :gave_up, :url)}, label)
        [error.message, error.cause.message, line].each {|text| assert_not_include(text, 'SECRET', label)}
      end

      assert_not_requested(anything)
    end

    # ⚠ **`host_validator` の拒否が先に効くこと (#792)。** 利用側は `rejection` と `Rejected host` で
    # 再送や通知を分けている。通した場合は、こちらが止める。拒否の行にも中身を出さない。
    def test_host_validator_comes_before_the_sendable_check
      anything = stub_request(:any, /.*/)
      cases = {false => :rejected_host, true => nil}
      ['http://:8080/SECRET', 'mailto:SECRET', "ftp://h.example/\xFFSECRET".b].each do |url|
        cases.each do |allowed, rejection|
          error = nil
          logged = capture_log do
            error = assert_raise(GatewayError, url) {@http.get(url, host_validator: ->(_host) {allowed})}
          end

          assert_equal(rejection, error.rejection, url)
          assert_equal(1, logged.size, url)
          assert_not_include(@http.instance_variable_get(:@logger).create_message(logged.first).to_json, 'SECRET', url)
        end
      end

      assert_not_requested(anything)
    end

    # ⚠ **送れるものは止めないこと (#792)。** `webcal` は HTTParty が受け付け、利用側が使う。
    def test_sendable_request_uri_is_sent
      anything = stub_request(:get, /.*/).to_return(status: 200, body: 'ok')
      urls = ['HTTPS://h.example/a', 'webcal://h.example/a.ics', 'http://[::1]:8080/', 'https://h.example/あ', '/api']

      urls.each {|url| assert_equal(200, @http.get(url).code, url)}

      assert_requested(anything, times: urls.size)
    end

    # ⚠ **不正なバイト列を持つ URI オブジェクトも送れること (#792)。** リダイレクト先（バイナリの
    # `Location`）を URI にして渡す利用側がある。文字列のバイナリと同じく、エンコードして送る。
    def test_binary_request_uri_is_sent
      sent = stub_request(:get, 'https://h.example/%FF').to_return(status: 200, body: 'ok')
      url = "https://h.example/\xFF".b

      [url, URI.parse(url)].each {|uri| assert_equal(200, @http.get(uri).code)}

      assert_requested(sent, times: 2)
    end

    # ⚠ **`host_validator` を渡した経路も `repeat` を通る**ので、同じく縮める。
    # ⚠⚠ 読めない URL で見ること — ftp の形は `gateway_error` のマスクでも伏せられるので、
    # 縮める処理を外しても緑のままだった（実測）。
    def test_uri_errors_do_not_carry_the_url_with_host_validator
      error = assert_raise(GatewayError) do
        @http.get('https://[::1/a?sig=SECRET', {host_validator: ->(_host) {true}})
      end

      assert_not_include(error.message, 'SECRET')
    end

    # ⚠ 残すのはスキームと、ホストの形をしたものだけ。🔴 区切りの崩れた userinfo の断片を
    # ホストとして出さないこと。
    def test_uri_origin
      {
        'ftp://h.example/a?sig=SECRET' => 'ftp://h.example[FILTERED]',
        'ftp://h.example:21' => 'ftp://h.example:21',
        'ftp://user:pass@h.example/a' => 'ftp://h.example[FILTERED]',
        'ftp://user:pa/ss@h.example/a' => 'ftp:[FILTERED]',
        'myapp:/callback?code=SECRET' => 'myapp:[FILTERED]',
        'https://[::1]/a' => 'https://[::1][FILTERED]',
        'not a uri' => '[FILTERED]',
      }.each do |src, expected|
        assert_equal(expected, @http.send(:uri_origin, src), src)
      end
    end

    # ⚠⚠ **URI 以外の例外も、包み直したメッセージにログと同じマスクを掛ける (#703)。**
    # 例外は呼び出し側の `rescue` や Sentry へ、ログのマスクを通らずに渡る。
    def test_wrapped_error_message_is_masked
      stub_request(:get, @url).to_raise(SocketError.new('failed https://h.example/a?access_token=SECRET'))

      error = assert_raise(GatewayError) {@http.get('/api')}

      assert_not_include(error.message, 'SECRET')
      assert_include(error.message, 'https://h.example/a?access_token=[FILTERED]')
    end

    # 🔴🔴 **`cause` にも平文を残さない (#703 Codex P1)。** `rescue` の中の `raise` は元の例外を
    # 自動で `cause` に付けるので、メッセージを伏せても `cause` から読めた（Sentry は辿る）。
    def test_cause_chain_does_not_carry_the_secret
      stub_request(:get, @url).to_return(status: 302, headers: {'Location' => 'myapp:/callback?code=SECRET'})
      stub_request(:get, 'https://example.com/socket').to_raise(SocketError.new('failed https://h.example/?access_token=SECRET'))
      ['ftp://h.example/a?sig=SECRET', 'https://[::1/a?sig=SECRET', '/api', '/socket'].each do |url|
        error = assert_raise(GatewayError, url) {@http.get(url)}
        chain = []
        while error
          chain.push(error)
          error = error.cause
        end

        chain.each {|e| assert_not_include(e.message, 'SECRET', "#{url}: #{e.class}")}
      end
    end

    # 🔴🔴 **入れ子になった `cause` も見る（Codex P1・2 巡目）。** 外側のメッセージが無害でも、
    # その `cause` が URL を丸ごと持つ URI の例外なら、連鎖ごと残さない。
    def test_nested_cause_does_not_carry_the_secret
      nested = begin
        begin
          raise ::URI::InvalidURIError, 'bad URI (is not URI?): "https://[::1/a?sig=SECRET"'
        rescue ::URI::InvalidURIError
          raise SocketError, 'connection failed'
        end
      rescue SocketError => e
        e
      end
      stub_request(:get, @url).to_raise(nested)

      error = assert_raise(GatewayError) {@http.get('/api')}
      chain = []
      while error
        chain.push(error)
        error = error.cause
      end

      chain.each {|e| assert_not_include(e.message, 'SECRET', e.class.to_s)}
    end

    # 🔴 **名前が不正な UTF-8 の URL でも `GatewayError` に包み、`cause` に平文を残さない**
    # （3.0.0 リリース前レビュー）。以前は `Encoding::CompatibilityError` がすり抜けていた。
    def test_undecodable_query_name_in_the_message
      stub_request(:get, @url).to_raise(IOError.new('fail https://h.example/?a%FF=1&token=SECRET'))

      error = assert_raise(GatewayError) {@http.get('/api')}

      assert_not_include(error.message, 'SECRET')
      assert_nil(error.cause)
    end

    # ⚠ **伏せるものが無ければ、`cause` は従来どおり元の例外**（診断に要る）。
    def test_cause_is_kept_when_nothing_is_masked
      stub_request(:get, @url).to_raise(SocketError.new('getaddrinfo'))

      error = assert_raise(GatewayError) {@http.get('/api')}

      assert_kind_of(SocketError, error.cause)
      assert_equal('getaddrinfo', error.cause.message)
    end

    private

    # sleep を捕まえる。⚠ 実際に待つとテストが retry_limit 倍の時間を食う。
    def capture_sleep
      @slept = []
      slept = @slept
      HTTP.define_method(:sleep) do |seconds|
        slept.push(seconds)
        return 0
      end
      yield
    ensure
      HTTP.remove_method(:sleep)
    end

    # ログの行を捕まえる。
    def capture_log
      logged = []
      @http.instance_variable_get(:@logger).define_singleton_method(:error) {|entry| logged.push(entry)}
      yield
      return logged
    end
  end
end
