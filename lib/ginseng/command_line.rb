# frozen_string_literal: true

require 'open3'
require 'securerandom'
require 'shellwords'
require 'timeout'
require 'facets/time'

module Ginseng
  class CommandLine
    include Package

    # ⚠ 締切つきの `exec` の中身は別ファイル (#684)。→ `Deadline`
    include Deadline

    # ⚠ 実行しながら出力を流す `exec(io:)` の中身も別ファイル (#745)。→ `Stream`
    include Stream

    # ⚠ 出力の上限つきの `exec(max_bytes:)` の中身も別ファイル (#772)。→ `ByteLimit`
    include ByteLimit

    # サブプロセスへ引き継がせない環境変数。詳細は child_env のコメント (#480)。
    UNSET_ENV_KEYS = ['RBENV_VERSION'].freeze

    # shellescape した伏字（`\[FILTERED\]`）。ログでは読める形へ戻す (#702)。
    FILTERED_ESCAPED = Masking::FILTERED.shellescape.freeze

    attr_reader :args, :stdout, :stderr, :status, :pid, :env, :secrets
    attr_accessor :dir, :user

    def initialize(args = [])
      @logger = logger_class.new
      @env = {}
      @user = nil
      @dir = environment_class.dir
      # ⚠ **既定は空** (#642)。渡さなければ振る舞いは従来と変わらない。
      @secrets = [].freeze
      self.args = args
    end

    # ログに出す前に伏せる値 (#642)。
    #
    # 🔴🔴 **引数そのものが資格情報になることがある** — webhook URL、Uptime Kuma の
    # push URL（**トークンがパスに入る**）など。⚠⚠ `Masking#mask` は**キー名**で判定するので
    # `command:` という 1 つの文字列には効かず、`mask_url` が見るのは userinfo とクエリなので
    # **パスに埋まったトークンは素通り**する。この口が無いと、🔴 **利用側が
    # `log_exec`（private）を写経する**ことになる（THE-POWERNEWS/writersbase-tools#82）。
    #
    # ⚠ **空文字・`nil` は落とす** — 🔴 空文字で `gsub` すると**全文字の隙間に
    # `[FILTERED]` が入る**。
    #
    # ⚠⚠ **長いものから伏せる** — 🔴 短い秘密が長い秘密の一部だと、先に短いほうを
    # 置換して `[FILTERED]def` のような中途半端な形になる。
    # 🔴🔴 **渡された値は複写して凍らせる (#642 Codex P1)。**
    #
    # ⚠⚠ `attr_reader` で配列をそのまま渡すと、**`secrets << value` でここの正規化を
    # 迂回できる** — 🔴 空文字を足されれば全文字の隙間に印が入り、順番が崩れれば
    # `[FILTERED]def` のように**資格情報の一部が残る**。凍らせておけば `FrozenError` で止まる。
    #
    # ⚠ **文字列も複写する** — 🔴 `to_s` は String に対して**自分を返す**ので、
    # 呼び出し側があとから書き換えると**伏せる値がずれて黙って漏れる**。
    #
    # 🔴 **Hash は受けない (#702)。** `to_a` が `[[キー, 値]]` になり、`"[:push_url, \"…\"]"` という
    # 本文に現れない文字列を伏せる値にして、**何も伏せずに黙って通っていた**。⚠ 文字列 1 つは
    # 1 要素として受ける。
    # 🔴 **対の配列（`[['k', 'SECRET']]`）も受けない (#713)。** Hash と同じ誤用で、要素の `to_s` が
    # `'["k", "SECRET"]'` になり、同じく何も伏せずに通っていた。⚠ 要素は平らな値だけ。
    def secrets=(values)
      raise ArgumentError, 'secrets must be an Array of strings, not a Hash' if values.is_a?(Hash)
      values = Array(values)
      if values.any?(Enumerable)
        raise ArgumentError, 'secrets must be a flat Array of strings, not nested pairs'
      end
      @secrets = values.compact.map {|value| value.to_s.dup.freeze}
        .reject(&:blank?).uniq.sort_by {|secret| -secret.length}.freeze
    end

    # 文字列の中の資格情報を伏せる (#642)。
    #
    # ⚠ **public にしてある** — 利用側は**例外メッセージ**を伏せるのにも使う
    # （stderr にも資格情報が載りうる）。
    #
    # ⚠⚠ **shellescape した形も伏せる** — `to_s` はエスケープ済みの文字列を返すので、
    # 生の形だけ見ていると**クォートされたときに黙って漏れる**。
    # ⚠ 伏字は `Masking::FILTERED` — 🔴 **利用側で同じ文字列を定義し直さない**ため。
    def masked(text, marker = Masking::FILTERED)
      return secrets.inject(text.to_s) do |dest, secret|
        mask_patterns(secret, dest.encoding).inject(dest) do |masked, pattern|
          # ⚠ **ブロック形式で渡す**。置換文字列にすると `\\1` などが
          # 後方参照として食われる。
          masked.gsub(pattern) {marker}
        end
      end
    end

    def args=(args)
      @args = args.to_a
      @stdout = nil
      @stderr = nil
      @status = nil
    end

    def env=(env)
      @env = env.to_h
      @stdout = nil
      @stderr = nil
      @status = nil
    end

    # ⚠⚠ **`secrets` は出さない (#702)。** 既定の `#inspect` は ivar を並べるので、`p command` や
    # 例外のダンプで `@secrets=["s3cret"]` がそのまま出ていた。
    def inspect
      detail = "dir=#{masked_dir.inspect} user=#{user.inspect} secrets=#{secrets.size}"
      return "#<#{self.class} #{masked_to_s} #{detail}>"
    end

    # 🔴🔴 **JSON にするときも `masked_to_s` の形にする (#713)。** ActiveSupport の既定の
    # `as_json` は ivar を並べるので、`command.to_json` も `logger.info(command: command)` も
    # `secrets` / `env` / 生の引数を、⚠ 中の Logger の config（`/crypt/password`）ごと出していた。
    # ⚠ `inspect` を伏せた #702 とは別の経路。
    def as_json(*)
      return masked_to_s
    end

    def to_json(*)
      return as_json.to_json(*)
    end

    # ログに出す形のコマンド行 (#702)。`secrets` と、**引数の中の URL の資格情報**を伏せる。
    #
    # 🔴 **`to_s` を丸ごと伏せるだけでは URL のクエリに届かない。** `to_s` は shellescape するので
    # `?token=X` が `\?token\=X` になり、`Logger` の URL のマスクが読めなかった（`secrets=` を
    # 渡していない利用側の話）。⚠ **エスケープする前に、引数 1 つずつに掛ける。**
    # ⚠ 複数の引数にまたがる秘密もあるので、最後に全体へも `masked` を掛ける。
    def masked_to_s
      line = args.map do |arg|
        next arg if arg.is_a?(Symbol)
        masked_arg(arg.to_s).shellescape.gsub(FILTERED_ESCAPED, Masking::FILTERED)
      end
      return masked(line.join(' '))
    end

    def to_s
      return args.map do |arg|
        arg.is_a?(Symbol) ? arg : arg.to_s.shellescape
      end.join(' ')
    end

    # 🔴🔴 **締切が来たら、子プロセスを止めてから `Timeout::Error` を上げる (#684)。**
    #
    # ⚠⚠ 以前は `Timeout.timeout { Open3.capture3(...) }` の形で、締切が来ても `capture3` の
    # 後始末が**子プロセスの終了を待つ**ので、例外が上がるのは子が終わった後だった
    # （`sleep 5` に 1 秒の締切で 5.0 秒後。Linux と FreeBSD 15.1 で実測）。
    # 🔴 **締切は一度も効いておらず**、超えた子は孤児のまま完走していた
    # （pooza/mulukhiya-toot-proxy#4794）。
    #
    # ⚠ 締切が来たら、プロセスグループへ TERM → 2 秒の猶予 → KILL。**締切までに出ていた
    # 出力は `stdout` / `stderr` に残り**、`status` は nil、error を 1 行残す。
    #
    # 🔴 **止められない相手がいる。**
    # - 別のユーザーへ降りた子（`user=` の `sudo` 経由、権限を落とす補助コマンド）。こちらから
    #   シグナルを送れない（`EPERM`）
    # - プロセスグループを抜けた子孫（`setsid` など）。グループ宛てのシグナルが届かない
    # ⚠⚠ **そのときも締切で戻る**（`Timeout::Error`。文言に `still running` が入る）—
    # 🔴 **相手は動き続ける**（出力へ書けば `SIGPIPE` を受ける）。止めたい利用側は、
    # 止める手段を自分で持つこと。⚠ 戻るまでの上限は、締切 ＋ 3 秒（猶予 2 ＋ 見切り 1）。
    # 🔴 **残っていると分かるのは、出力のパイプを握っている相手だけ。**
    #
    # ⚠ **締切つきの子は、別のプロセスグループになる。** 端末の Ctrl-C は届かず、
    # 端末からの入力も読めない。
    # ⚠ Windows はプロセスグループへのシグナルが使えないので、従来の形のまま（締切は効かない）。
    # ⚠ **0 と nil は「締切なし」。** 負の数は従来どおり `Timeout.timeout` の `ArgumentError`。
    # ⚠ 前の実行の結果は、始める前に消す（締切で抜けたときに、前回の成功が残らないように）。
    #
    # ⚠ **`io:` を渡すと、実行しながら出力を 1 行ずつそこへ流す (#745)。** `write` を持つもの
    # （`$stderr` など）。`stdout` / `stderr` は流さないときと同じ値を持つ。締切とも併せて使える。
    # ⚠ 流す行は `secrets=` の値を伏せる。詳細は `Stream`。
    #
    # ⚠ **`max_bytes:` を渡すと、出力に上限を付ける (#772)。** stdout / stderr のどちらかが超えたら、
    # 子をプロセスグループごと止めて `TooLargeError`。締切・`io:` と併せて使える。詳細は `ByteLimit`。
    def exec(timeout: nil, io: nil, max_bytes: nil)
      sink = stream_sink(io)
      max_bytes = byte_limit(max_bytes, timeout)
      @stdout, @stderr, @status, @pid = nil
      secs = Time.elapse do
        if (deadline?(timeout) || max_bytes) && !environment_class.win?
          capture_until(timeout, sink, max_bytes)
        else
          block = proc {capture(sink)}
          timeout ? Timeout.timeout(timeout, &block) : block.call
        end
      end
      @pid = @status.pid
      @status = @status.to_i
      log_exec(secs, success: @status.zero?)
      return @status
    end

    def bundle_install
      return system(spawn_env, 'bundle', 'install', **spawn_options)
    end

    def exec_system
      start = Time.now
      result = system(*spawn_args, **spawn_options)
      log_exec(Time.now - start, success: result)
    end

    # サブプロセスへ渡す環境変数の、**親の環境に重ねる分**。Bundler.unbundled_env が剥がすのは
    # BUNDLE_* / GEM_* / RUBYLIB / RUBYOPT 等「Bundler が設定したもの」だけで、
    # rbenv は管轄外なので RBENV_VERSION は残る。Ruby のパッチアップを跨ぐ
    # デプロイの瞬間、旧 Ruby で稼働中の親（sidekiq 等）から RBENV_VERSION を
    # 引き継いだ子が旧 Ruby で起動し、新 SHA の git gem が materialize されて
    # いない側の gems を見て Bundler::PathError で落ちる (#480)。明示的に unset
    # し、子は .ruby-version / rbenv の通常解決に任せる。
    # 呼び出し側が env で明示指定した場合はそちらを優先する。
    #
    # ⚠⚠ **公開の口 (#720)。** 組み直すと、外すキーが増えたときに追随できない。
    # ⚠ 利用側が同じ環境で別のコマンド（`bundle check` など）を走らせるときは、これを重ねた全体の
    # `spawn_env` を使う (#710)。
    # ⚠ 値が `nil` のキーは「その環境変数を外す」の意味（`Kernel#spawn` の env と同じ）。空文字に変えない。
    # ⚠ 値は伏せていない。ログに出すなら `masked` を通す。
    # ⚠ Hash は毎回新しいが、値の文字列は `env` と同じもの。書き換えない。
    def child_env
      return UNSET_ENV_KEYS.to_h {|key| [key, nil]}.merge(@env.stringify_keys)
    end

    # サブプロセスへ渡す環境変数の**全体** (#710)。親の bundler の痕跡を剥がした環境に `child_env` を重ねる。
    #
    # 🔴🔴 **`Bundler.with_unbundled_env` で囲まない。** あれは**プロセス全体の `ENV` を差し替えて戻す**ので、
    # 2 本のスレッドが重なると、後から入った側が差し替え後の `ENV` を控えてそれで戻し、**`ENV` が bundler
    # 起動前の状態のまま残る**（pooza/tomato-shrieker#1715。`ENV['TEST']` が消えてテストが 18 本落ちた）。
    # ⚠ `ENV` には触らず、子へ渡す環境だけを組んで `unsetenv_others: true`（→ `spawn_options`）で渡す。
    #
    # ⚠ **公開の口。** 利用側が同じ環境で別のコマンドを走らせるときは、`child_env` ではなくこちらを使う
    # （`child_env` だけでは親の `BUNDLE_GEMFILE` などが子へ漏れる）。
    # ⚠ 元になるのは bundler 起動時の環境（`Bundler.original_env`）。**起動後に `ENV` へ足した値は子へ渡らない**
    # （`with_unbundled_env` で囲んでいた頃と同じ）。渡したい値は `env=` で渡す。
    # 🔴 **値は伏せていない。** 親の環境の全体なので、ログに出すと `child_env` よりずっと多くが漏れる。
    # 出すなら `masked` を通す（4.2.0 リリース前レビュー）。
    def spawn_env
      return Bundler.unbundled_env.merge(child_env)
    end

    private

    # ⚠ 流さないときは従来どおり `Open3.capture3`。
    def capture(sink)
      return capture_streaming(sink) if sink
      @stdout, @stderr, @status = Open3.capture3(*spawn_args, **spawn_options)
    end

    # 伏せる形を、**本文側の符号化に寄せてから**返す (#642 Codex P2)。
    #
    # 🔴🔴 **符号化が食い違うと `gsub` が落ちる。** 実測: UTF-8 の非 ASCII な秘密を
    # Shift_JIS / BINARY の本文へ当てると `Encoding::CompatibilityError`。
    # ⚠⚠ **コマンドは成功しているのに `log_exec` が例外を上げる** —
    # `exec` / `exec_system` が失敗に化ける。
    #
    # ⚠ **その符号化で表せない秘密は、本文に現れようが無い** — 当てずに飛ばしてよい
    # （🔴 伏せ損ねにはならない）。
    #
    # ⚠⚠ **2 段のエスケープも伏せる (#702)。** `sudo_command` は `to_s`（1 段）をさらに
    # shellescape するので、`sudo` の経路のコマンド行や、それを写した例外メッセージでは
    # 1 段の形では当たらなかった。
    #
    # 🔴 **NUL を含む秘密はエスケープした形を作らない（4.0.0 リリース前レビュー）。** `shellescape` が
    # `ArgumentError` を上げ、`to_json` の中で走る `as_json` 経由で `Logger#create_entry` まで上がっていた。
    # ⚠ NUL は引数にも環境変数にも渡せないので、エスケープした形が本文に現れることは無い。
    def mask_patterns(secret, encoding)
      if secret.include?("\0")
        return [secret].filter_map {|pattern| convert_encoding(pattern, encoding)}
      end
      escaped = secret.shellescape
      return [secret, escaped, escaped.shellescape].uniq.filter_map do |pattern|
        convert_encoding(pattern, encoding)
      end
    end

    # ⚠ **BINARY だけ `force_encoding`** — 🔴 `encode` は非 ASCII を必ず
    # `UndefinedConversionError` にするが、BINARY の本文に入っているのは
    # **元のバイト列そのもの**なので、ラベルを合わせるのが正しい。
    def convert_encoding(pattern, encoding)
      return pattern if pattern.encoding == encoding
      return pattern.dup.force_encoding(encoding) if encoding == Encoding::BINARY
      return pattern.encode(encoding)
    rescue EncodingError
      return nil
    end

    # 🔴🔴 **秘密の伏字が、URL の走査を途中で切らないこと（Codex P1）。** `[FILTERED]` を先に
    # 入れると、その `[` で走査が止まり、`https://h/api/s3cret?token=Q` の `token` が平文で残った。
    # ⚠ 順序を逆にすると、秘密が URL まるごとのときにマスク後の文字列に秘密が現れず、パスが残る。
    # 🔴🔴 **目印に替えるだけでも足りない（Codex P1・2 巡目）。** 秘密が URL の構文と重なると
    # （`secrets = ['token']` と `?token=OTHER`）、目印に替えた時点でパラメータの名前が消え、
    # URL のマスクが値を伏せなくなる。
    # ⚠⚠ **両方の順序で計算し、一致すればそれを使う。食い違えば引数ごと伏せる。** どちらの順序にも
    # 漏れる形があり、食い違いはその合図。ふつうの形（パスの秘密＋クエリの資格情報、URL まるごとの
    # 秘密）では一致するので、引数ごと伏せるのは秘密が構文と重なるときだけ。
    def masked_arg(arg)
      return masked(arg) unless @logger.respond_to?(:mask_urls_in)
      marker = "GINSENGMASKED#{SecureRandom.hex(8)}"
      secrets_first = @logger.mask_urls_in(masked(arg, marker)).gsub(marker, Masking::FILTERED)
      return secrets_first if secrets_first == masked(@logger.mask_urls_in(arg))
      return Masking::FILTERED
    end

    def log_exec(secs, success:)
      params = {
        command: masked_to_s, dir: masked_dir, env: masked_env, user: @user,
        status: @status, seconds: secs.round(3)
      }
      success ? @logger.info(params) : @logger.error(params)
    end

    # 🔴 **`dir` も伏せる (#719)。** 同じ行の `command:` と `env:` は伏せるのに `dir:` だけ平文で、
    # `inspect` も同じだった。⚠ `secrets` が無ければ値をそのまま返す（`Pathname` のまま）。
    # ⚠ `secrets` があれば、伏せるものが無くても文字列になる（JSON にした中身は変わらない）。
    # ⚠ spawn の例外（`chdir` の `Errno::ENOENT` など）のメッセージは伏せない。呼び出し側が受けて伏せる。
    def masked_dir
      return dir if secrets.empty? || dir.nil?
      return masked(dir)
    end

    # 🔴 **`env:` の値も伏せる (#642)。**
    #
    # ⚠⚠ **同じ資格情報を環境変数で渡す形では、伏せたつもりで漏れる**。
    # 実測: キー名が `TOKEN` なら上流の `mask` が落とすが、🔴 `PUSH_URL` のような
    # 名前だと**パスに埋まったトークンがそのまま出る**。
    #
    # 🔴🔴 **String 以外は触らない（リリース前レビューの黄）。** ⚠⚠ `masked` は
    # `text.to_s` から始まるので、そのまま通すと **`nil` が `""` に、数値が文字列に
    # 変わる** — 🔴 `child_env` は **`nil` を「その環境変数を外す」の意味で使う**
    # （`UNSET_ENV_KEYS`）ので、`secrets` を渡した日だけログの意味が変わる。
    # ⚠ 「`secrets` が空なら触らない」だけでは、**この機能を使った瞬間に型が変わる**。
    def masked_env
      return @env if secrets.empty?
      return @env.transform_values {|value| value.is_a?(String) ? masked(value) : value}
    end

    def spawn_args
      return [sudo_spawn_env, sudo_command] if @user
      return [spawn_env, to_s]
    end

    # `sudo` の経路で、`sudo` プロセス自身へ渡す環境 (#708)。
    #
    # 🔴 **`env=` の値は `sudo` 自身へ渡さない。** 子へは `sudo_command` の `env K=V` が渡す。
    # ⚠⚠ #710 で `exec_system` の `sudo` 経路も `spawn_env` を渡すようになり、`@env` が `sudo` の
    # 環境にも載っていた（`exec` の経路は以前から同じ形）。ふつうは sudoers の `env_reset` で落ちるが、
    # 🔴 `!env_reset` / `env_keep` / `SETENV` を許すホストでは、`sudo` 越しに別のユーザーへ渡っていた。
    # ⚠ 親の bundler の痕跡を剥がすのと、`RBENV_VERSION` を外すのは同じ（`spawn_env` から `@env` だけ抜いた形）。
    def sudo_spawn_env
      return Bundler.unbundled_env.merge(UNSET_ENV_KEYS.to_h {|key| [key, nil]})
    end

    # ⚠ `spawn_env` は環境の全体なので、親の `ENV` を引き継がせない（`unsetenv_others`）。
    def spawn_options
      return {chdir: dir, unsetenv_others: true}
    end

    # 🔴🔴 **`env` の値は argv に載り、同じホストの誰でも `ps` で読める (#708)。** ログの経路
    # ではないので `secrets=` では伏せられない。⚠ `user=` と一緒に使うときは、`env` に資格情報を
    # 置かないこと。
    # ⚠ argv に載せない渡し方（`sudo --preserve-env` / 一時ファイル / 標準入力）は、対象ホストの
    # sudoers に左右されるので選んでいない（2026-11-08 オーナー判断・保留）。
    def sudo_command
      parts = ['sudo', '-u', @user, 'env']
      UNSET_ENV_KEYS.each {|key| parts.push('-u', key)}
      @env.stringify_keys.each {|k, v| parts.push("#{k}=#{v}")}
      return [*parts.map(&:shellescape), 'sh', '-c', to_s.shellescape].join(' ')
    end
  end
end
