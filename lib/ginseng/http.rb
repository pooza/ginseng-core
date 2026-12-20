# frozen_string_literal: true

require 'httparty'
require 'net/http'

module Ginseng
  class HTTP
    include Package
    include ByteLimitMethods
    include HostValidationMethods
    include RetryMethods

    attr_reader :base_uri
    attr_accessor :retry_limit

    # ⚠⚠ **`/http/timeout/seconds` を HTTParty へ渡すのはこの属性経由 (#514)。**
    # 渡していなかった間、get / post / put / delete の実効は **Net::HTTP 既定の
    # 60 秒**で、設定は upload にしか効いていなかった。無人で回るボットでは
    # 再送と掛け算になって滞留する（pooza/makoto2#90 で踏んだ）。
    # ⚠ 呼び出し側が `options[:timeout]` を明示したときは、そちらを優先する。
    attr_accessor :timeout

    # ⚠⚠ **資格情報の経路は、この 3 つをここで 1 度だけ持つ (#653)。**
    # 🔴 `HostValidationMethods`（落として追う）と `RedirectGuard`（追わない）は
    # 判断が違うが、**「何が資格情報か」は同じ**。一覧を 2 つ持つと、次に 1 つ
    # 足したときに片方だけ増えて穴になる（`Masking#mask_query_params` を公開した
    # のと同じ理由）。⚠ どちらの module も `class HTTP` の中に居るので、素の名前で
    # ここへ解決される。
    # ⚠⚠ **オリジンをまたいで持ち出してはいけないヘッダ (#527)。**いずれも
    # 「どのオリジンに対する資格情報か」が値の側に書かれていないので、
    # 撃ち直すと**リダイレクト先に資格情報をそのまま渡すことになる**。
    CREDENTIAL_HEADERS = ['authorization', 'cookie', 'proxy-authorization'].freeze

    # ⚠⚠ **名前に資格情報が現れるヘッダ (#653)。** 🔴 `CREDENTIAL_HEADERS` の 3 つだけ
    # では `X-Api-Key` / `X-Auth-Token` / `Private-Token` / `Authentication` /
    # `X-Amz-Security-Token` のような**慣習的な名前を素通りさせる** — 実測で、これらは
    # **別ホストの 2 段目へそのまま届いた**（`Authorization` と違い、上流の
    # `send_authorization_header?` は素の headers を落とさない）。
    #
    # ⚠⚠ **一覧ではなく名前の形で見る。** `RedirectGuard` の契約は「口ごとに
    # `follow_redirects: false` を書かず、**持っているかどうかで決める**」なので、
    # 🔴 固定の 3 個では**custom auth ヘッダを使う口を足した瞬間に黙って外れる**。
    #
    # ⚠ **外れる向きは安全側。** 誤って資格情報と読んでも「リダイレクトを追わない」
    # だけで、資格情報が落ちるわけではない。⚠⚠ **`key` は単体では入れていない**
    # （`X-Idempotency-Key` のような資格情報でない名前を巻き込むため）。
    # ⚠ 利用側の custom ヘッダは実測で `X-Mulukhiya` / `X-Trace` の 2 つだけで、
    # どちらも当たらない。
    #
    # 🔴 **よく知られた名前を取りこぼしていた (#701)。** `X-Auth-Key`（Cloudflare）/
    # `Ocp-Apim-Subscription-Key`（Azure）/ `X-Hub-Signature` / `X-Session` / `Cookie2` が
    # 当たらず、2.0.0 の時点の実測で `X-Auth-Key` が別ホストの 302 先へ届いた。
    # ⚠ `auth` は `authorization` / `authentication` を含む。`key` は、下の正規表現に並べた語が
    # 前に付くときだけ見る。
    # 🔴 **`X-Functions-Key`（Azure Functions）/ `X-Client-Key` も当たらなかった (#712)。** ⚠ 同じ判断で
    # `app` / `master` / `private` も足した。
    # 🔴 **`X-Admin-Key` なども当たらなかった (#718)。** ⚠ `-key` で終わる名前を広くは読まない（`X-Idempotency-Key`
    # を巻き込む）ので、1 つずつ足す。
    CREDENTIAL_HEADER_PATTERN = /
      auth | cookie | credential | password | pwd | secret | session | signature | token |
      (?:
        access|account|admin|api|app|client|functions|master|private|service|signing|
        subscription|webhook
      )[-_]?key
    /ix

    # ⚠ **オリジンをまたいで持ち出してはいけないヘッダか。** `RedirectGuard`（追わない）
    # と `HostValidationMethods#redirect_options`（落として追う）が同じ判断を使う。
    def self.credential_header?(name)
      key = name.to_s.downcase
      return true if CREDENTIAL_HEADERS.include?(key)
      return CREDENTIAL_HEADER_PATTERN.match?(key)
    end

    # ⚠⚠ **ヘッダ以外の経路で渡された資格情報 (#568)。** HTTParty は
    # `basic_auth:` / `digest_auth:` を options で受けるので、`Authorization`
    # ヘッダを見ているだけでは落としきれない。
    #
    # 🔴 **上流の抑止は、この経路では効かない。** HTTParty は自分でホップを
    # 追ったときだけ `@changed_hosts` を立てて Basic 認証を止めるが、ここは
    # `follow_redirects: false` で**ホップごとに Request を作り直す**ので、
    # 毎回 `@changed_hosts = false` の新品になる。⚠ `digest_auth` に至っては
    # 上流にその抑止すら無い。
    #
    # ⚠ **クライアント証明書 (`:pem` / `:p12`) は落とさない。** 秘密鍵は出て
    # 行かず、提示先はホップごとに `validate_host!` を通ったホストなので、
    # 落としても防げるものが無く相互 TLS が壊れるだけ。
    # 🔴 **この判断は `host_validator` を渡した経路のもの (#653)。** `RedirectGuard`
    # の素の経路には**ホスト検証が 1 つも無い**（`Location` の行き先を信じて追う）ので、
    # そちらでは「意図しないホストへ相互 TLS で認証しに行く」ことになる。
    # ⚠⚠ **6.0.0 から既定の経路（validator 無し）も `redirect_options` を通る (#655)。** そちらでは
    # 検証の無いリダイレクト先へ提示する（5.x で HTTParty が追っていた頃と同じ）。
    # ⚠ `pem` / `p12` を渡す利用側は実測でゼロ。足すときはここを見直す。
    #
    # ⚠⚠ **`cookies:` も同じ経路 (#576)。** `Cookie` ヘッダ自体は
    # `CREDENTIAL_HEADERS` で落ちるが、HTTParty の `process_cookies` は
    # **呼び出しごとに options[:cookies] を headers['cookie'] へ移す**ので、
    # こちらが持ち回る options には `cookies:` が残ったままになり、
    # **ヘッダを見る判定に一度も掛からない**（実測でホップ 2 まで届いていた）。
    CREDENTIAL_OPTIONS = [:basic_auth, :digest_auth, :cookies].freeze

    # ⚠ 3xx に居るがリダイレクトではない。`redirect_location` 参照。
    NOT_MODIFIED = 304

    # 4xx のうち、時間をおけば結果が変わりうるもの。
    RETRYABLE_STATUSES = [408, 425, 429].freeze

    # 追うリダイレクトの上限（`max_redirects:` で変えられる）。⚠ 6.0.0 から既定の経路にも効く
    # (#655。HTTParty の既定は 5)。
    MAX_REDIRECTS = 8

    # `Retry-After` として受け入れる上限（秒）。⚠ `/http/retry/max_seconds` で
    # 上書きできる。これを超える待ちを指定されたら、待たずに諦める (#525)。
    MAX_RETRY_SECONDS = 60

    def initialize
      # ⚠⚠ **自分（アプリ）の cert を見る (#548)。** ここで `Environment` と書くと
      # 字面どおり `Ginseng::Environment` ＝ **gem のルート**に解決される。利用アプリ
      # では `Package` が指す Environment（`Makoto::Environment` 等）が正しい。
      #
      # 🔴 直す前は、**利用アプリが「自分の `Gemfile.lock` が刺した gem リビジョン
      # に同梱された CA バンドル」を使っていた**（実測: makoto2 が 2026-07-30 の版）。
      # ⚠ `Gemfile.lock` を更新するまで古いままで、しかも誰にも見えない。
      #
      # ⚠ **無ければ立てない (#512)。** OS の CA ストアに倒れる。**固定したいなら
      # `rake cert:update` で自分の `cert/cacert.pem` を持つ** — そのほうが状態が
      # 見える。⚠ 同じ値を `ca_file` 相当へ直接渡す利用者
      # (mulukhiya-toot-proxy の Listener#root_cert_file) では、存在しないパスだと
      # `SSL_CTX_load_verify_file` が即座に SSLError で落ちる。
      #
      # ⚠ **立てたことを記録する (#556)。** `with_system_cert_store` が外してよいのは
      # **自分で立てた値だけ**で、運用者が渡した企業内 CA まで外すと TLS ごと壊れる。
      cert_file = environment_class.cert_file
      if ENV.fetch('SSL_CERT_FILE', nil).nil? && File.exist?(cert_file)
        ENV['SSL_CERT_FILE'] = cert_file
        Ginseng.managed_cert_file = cert_file
      end
      @logger = logger_class.new
      @config = config_class.instance
      @retry_limit = @config['/http/retry/limit']
      @timeout = @config['/http/timeout/seconds']
    end

    def base_uri=(uri)
      unless uri.nil?
        uri = URI.parse(uri.to_s) unless uri.is_a?(URI)
        raise 'Invalid base_uri' unless uri.absolute?
      end
      @base_uri = uri
    end

    def create_uri(uri)
      return uri if uri.is_a?(URI)
      uri = URI.parse(uri.to_s)
      return uri if uri.absolute?
      raise 'base_uri undefined' unless @base_uri
      uri.scheme = @base_uri.scheme
      uri.host = @base_uri.host
      uri.port = @base_uri.port
      return uri
    end

    # 資格情報を運ぶ要求のガードを、このインスタンスへ挟む (#653)。
    #
    # ⚠⚠ **`Ginseng::HTTP` の既定にはしない** — `RedirectGuard` は本文を伴う要求の
    # リダイレクトを資格情報の有無を問わず切るので、**相手が正規に 3xx を返す POST の
    # 口まで一律に落ちる**（pooza/ginseng-style#111 の A を採らなかった理由）。
    # ⚠ 宛先が 1 つに決まっている Service（`LineService` / `Slack` ほか）が自分で挟む。
    #
    # ⚠ **挿し先をここへ寄せる。** 呼び出し側が `singleton_class.prepend` を直に
    # 書くと、クラスへ挿す形と混ざったときに二重に走る（実害は無いが読めなくなる）。
    # ⚠⚠ **同じインスタンスへ何度呼んでも 1 個のまま**（Ruby の `prepend` は同じ特異クラスに
    # 同じ module を 2 回挿さない。実測で確認）。
    def guard_redirects!
      singleton_class.prepend(RedirectGuard)
      return self
    end

    # サイズのプリフライト等で GET の前に HEAD を撃つ呼び出し側があり、GET だけを
    # 検証しても HEAD が素通りするなら SSRF 対策として意味を成さないので、head も
    # get と同じく options[:host_validator] を受ける (mulukhiya-toot-proxy#4523)。
    #
    # ⚠ HEAD に応じない相手の 403 / 405 のように、**想定内の失敗のエラー行を止めたい**
    # ときは options[:quiet_statuses] を渡す (#672)。→ `RetryMethods#quiet_failure?`
    def head(uri, options = {})
      return request(:head, uri, options)
    end

    # options[:host_validator] に「ホスト名を受けて真偽値（か接続先の IP アドレス文字列）を返す callable」を渡すと、
    # **各ホップのホストを検証**する。⚠ リダイレクトは渡さなくても自前で追う (#655)。
    # ⚠ 文字列（IP アドレス）を返すとその IP へ接続を固定する。`uri:` キーワードを宣言した
    # callable には、ホップの URI も渡す（scheme / port で比べたいとき。#695）。
    # ⚠ 通さなかったら `GatewayError` で、`rejection` が `:rejected_host`（名前が解決できなかったなら
    # `:unresolvable_host`）。
    # ⚠ `host_validator: false` / `nil` は「渡していない」と同じ（検証しない）。
    #
    # 呼び出し側で初段のホストだけ検証しても、リダイレクト先は素通りになり
    # "見せかけの安全" にしかならない (mulukhiya-toot-proxy#4410)。かといって
    # follow_redirects: false で一律に追従を切ると、正規に 302 を返す相手
    # （Google Apps Script 等）が壊れる。
    def get(uri, options = {})
      return request(:get, uri, options)
    end

    def post(uri, options = {})
      return request_with_body(:post, uri, options)
    end

    def delete(uri, options = {})
      return request_with_body(:delete, uri, options)
    end

    def put(uri, options = {})
      return request_with_body(:put, uri, options)
    end

    # ⚠ options[:host_validator] は get と同じに効く (#795)。リダイレクトは追わないので、見るのは 1 回。
    def mkcol(uri, options = {})
      uri = parse_request_uri(:mkcol, uri)
      address = approve_hop(:mkcol, uri, uri, options[:host_validator])
      repeat(:mkcol, uri, start = Time.now, quiet: options[:quiet_statuses]) do
        net_uri = ::URI.parse(uri.normalize.to_s)
        http = Net::HTTP.new(net_uri.host, net_uri.port)
        http.use_ssl = net_uri.scheme == 'https'
        PinnedAddressAdapter.pin_connection(http, address)
        request = Net::HTTP::Mkcol.new(net_uri.request_uri)
        create_headers(options[:headers]).each {|k, v| request[k] = v}
        response = http.request(request)
        code = response.code.to_i
        log(method: :mkcol, url: uri, status: code, start:)
        bad_response!(response, code) unless code < 400
        return response
      end
    end

    def upload(uri, file, options = {})
      return File.open(file, 'rb') {|f| upload(uri, f, options)} if file.is_a?(String)
      method = options[:method] || :post
      uri = parse_request_uri(method, uri)
      hop_options = upload_options(file, options)
      # ⚠⚠ **ここも validator を黙って捨てていた (#569)。** 利用側は「あれは
      # version / filename を見るリクエストパラメータの hash だから」と解釈して
      # 自分で delete していた (mulukhiya-toot-proxy#4576) — **渡せてしまうのに
      # 効かない**ので、そう読むほかなかった。
      # ⚠ 307 / 308 で body を撃ち直すとき、multipart の IO は
      # `rewind_body!` が巻き戻す。
      # ⚠⚠ **ここは `delete` にしない（#578 の「ついでの所見」）。** `request_with_body`
      # が `delete` なのは**先に `options.dup` しているから**で、こちらは dup して
      # いない（`upload_options` が別の hash を組む）。⚠ 揃えようとして `delete` に
      # すると**呼び出し側の hash から validator が消える** — #528 で踏んだ形。
      # ⚠ `upload_options` は hash を組み直すので、ここで写す (#672)。
      hop_options = hop_options.merge(options.slice(:quiet_statuses))
      # ⚠⚠ **validator が無くても自前で追う (#655)。** → `request`
      return request_validating_hops(method, uri, hop_options, options[:host_validator])
    end

    private

    # `upload` が HTTParty へ渡す options。⚠ **呼び出し側の hash を壊さない
    # (#537)。** `||=` と `[]=` は渡された hash そのものへ書き込むので、
    # 使い回されると次の要求へ持ち越される。
    def upload_options(file, options)
      headers = (options[:headers] || {}).dup
      headers['User-Agent'] ||= user_agent
      body = (options[:payload] || options[:body] || {}).dup
      body[:file] = file if file
      return {headers:, body:, multipart: true, timeout: options[:timeout] || timeout}
    end

    # body を伴うメソッド（POST / DELETE / PUT）の共通経路。
    #
    # 括り出す前は delete が `method: :post` でログし、put が `repeat(:delete, ...)`
    # を呼んでいた（いずれもコピペ由来）。ここに寄せて解消している。
    def request_with_body(method, uri, options)
      # ⚠ 呼び出し側の hash を壊さない (#537)。GET / HEAD の経路は #528 で直したが、
      # こちらは同じ型のまま残っていた。⚠⚠ `create_headers` は**渡された hash
      # そのもの**へ Content-Type を書き込むので、headers を使い回す呼び出しでは、
      # JSON でない次の要求へ持ち越される。
      options = options.dup
      options[:headers] = create_headers((options[:headers] || {}).dup)
      options[:body] = create_body(options[:body], options[:headers])
      options[:timeout] ||= timeout
      # ⚠ **GET と同じく max_bytes を効かせる (#538)。** 取り出さないまま
      # HTTParty へ渡すと**黙って捨てられる**ので、呼び出し側は「上限を付けた」と
      # 思い込んだまま上限なしで受け取っていた。
      max_bytes = options.delete(:max_bytes)
      # ⚠⚠ **GET / HEAD と同じく validator を通す (#569)。** ここに分岐が無かった
      # 間、`options[:host_validator]` は HTTParty へ知らないオプションとして渡り
      # **捨てられていた**。`follow_redirects` は既定の true のままなので、
      # 🔴 **初段すら検証せずリダイレクトを追い、リンクローカルまで到達した**
      # （webmock で実測）。⚠ 黙って無視するのが最悪で、呼び出し側は「渡した
      # つもりで無検証」になる — `#head` のコメントが言っているのと同じ形。
      # ⚠⚠ **validator が無くても自前で追う (#655)。** → `request`
      validator = options.delete(:host_validator)
      uri = parse_request_uri(method, uri)
      return request_validating_hops(method, uri, options, validator, max_bytes)
    end

    # 冪等メソッド（GET / HEAD）の共通経路。⚠ 6.0.0 から validator の有無を問わない (#655)。
    #
    # ⚠⚠ **呼び出し側の hash を壊さないこと (#528)。**以前はここで
    # `options.delete(:host_validator)` していたため、**同じ hash を head と get で
    # 使い回す呼び出しで、2 回目から validator が消えて無検証になっていた**。
    # それは `#head` のコメントがまさに勧めている「サイズのプリフライト」の形で、
    # **プリフライトを足したせいで本命の GET の検証が外れる**という裏返しだった
    # (mulukhiya-toot-proxy#4576 で実際に踏んだ)。
    #
    # ⚠ `headers` も複製する。`||=` と `[]=` は呼び出し側が渡した hash に
    # User-Agent を書き込んでしまう（次の要求へ持ち越される）。
    def request(method, uri, options)
      options = options.dup
      options[:headers] = (options[:headers] || {}).dup
      options[:headers]['User-Agent'] ||= user_agent
      options[:timeout] ||= timeout
      max_bytes = options.delete(:max_bytes)
      # 🔴🔴 **validator が無くても、リダイレクトは HTTParty に任せず自前で追う (#655)。**
      # ⚠⚠ HTTParty の `capture_cookies` は**1 段目の応答の `Set-Cookie` を次のホップの
      # `Cookie` に積み**、ホストが変わっても落とさない — 実測で、**別ホストの 2 段目へ
      # 1 段目の cookie が届いた**。上流が別ホストで外すのは `Authorization` と
      # `basic_auth` だけで、`X-Api-Key` のような名前のヘッダや `cookies:` も素通りする。
      # ⚠ validator を渡した経路は、オリジンをまたいだら資格情報を落としていた
      # （`redirect_options`。#527 / #568 / #576）ので、**既定の経路をそれに揃えた**。
      # ⚠⚠ **変わったこと（6.0.0）:** ホップごとにログが 1 行出る／途中の `Set-Cookie` は
      # 次のホップへ持ち越さない（同じオリジンでも）／上限は `MAX_REDIRECTS`
      # （`max_redirects:` で変えられる。HTTParty の既定は 5）で、超えたら `GatewayError`／
      # 再送はホップごと。⚠ HEAD は HEAD のまま追う（HTTParty も同じ。実測）。
      validator = options.delete(:host_validator)
      uri = parse_request_uri(method, uri)
      return request_validating_hops(method, uri, options, validator, max_bytes)
    end

    # 上流のレスポンスを添えて GatewayError を投げる。
    #
    # ⚠ message の書式は変えない。`source_status` の正規表現フォールバックや、
    # 呼び出し側の文字列マッチ (mulukhiya-toot-proxy の annict_service 等) が
    # これに依存している。**添えるだけ**にとどめる (mulukhiya-toot-proxy#4480)。
    def bad_response!(response, code = nil)
      error = GatewayError.new("Bad response #{code || response.code}")
      error.response = response
      raise error
    end

    # 既に GatewayError ならそのまま投げ直す。包み直すと response（上流ボディ）が
    # 落ちる (mulukhiya-toot-proxy#4480)。
    #
    # ⚠⚠ **包み直したメッセージはログのマスクを通らずに外へ出る (#703)。** 例外は
    # 呼び出し側の `rescue` や Sentry へそのまま渡るので、**ここで URL のマスクを掛ける**
    # （`mask_urls_in`。文字列の `key=value` は伏せない）。
    # ⚠ URI の例外は、ここへ来る前に縮め済み（`redact_uri_error`）。これはその他の例外の分。
    def gateway_error(error)
      return error if error.is_a?(GatewayError)
      message = error.message.to_s
      message = @logger.mask_urls_in(message) if @logger.respond_to?(:mask_urls_in)
      wrapped = GatewayError.new(message)
      wrapped.set_backtrace(error.backtrace)
      return wrapped
    end

    def user_agent
      return package_class.user_agent
    end

    def create_headers(headers)
      headers ||= {}
      headers['User-Agent'] ||= user_agent
      headers['Content-Type'] ||= 'application/json'
      return headers
    end

    def create_body(body, headers)
      return body.to_json if headers['Content-Type'] == 'application/json' && body.is_a?(Hash)
      return body
    end

    def log(message)
      message.deep_symbolize_keys! if message.is_a?(Hash)
      message ||= {message: message.to_s}
      if message[:start]
        message[:seconds] = (Time.now - message[:start]).round(3)
        message.delete(:start)
      end
      message[:method] = message[:method].upcase.to_sym if message[:method]
      message[:url] = message[:url].to_s if message[:url]
      @logger.info(message)
    rescue
      warn message.to_json
    end
  end
end
