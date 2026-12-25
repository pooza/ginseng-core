# frozen_string_literal: true

require 'timeout'

module Ginseng
  class Daemon
    # pid ファイルの番号が「うちの常駐か」を、コマンド行で確かめる (#676)。
    #
    # 🔴 **pid の生死だけでは、番号の再利用を見抜けない。** 残った pid ファイルの番号を
    # 別のプロセスが引くと、`start` は「already running」で起動しない（実例: OS の再起動後に
    # puma が約 6 分上がらなかった。pooza/mulukhiya-toot-proxy#4792）。
    # ⚠⚠ **pid ファイルは正常停止でも残りうる** — 既定の `start` は `exec` するので、
    # `run_start` が張った TERM / INT の trap は置き換わった時点で消える。TERM を直接送る
    # 停止（systemd の `ExecStop=/bin/kill -TERM $MAINPID` など）では毎回残る。
    # ＝ **残さないことは保証できないので、残っても取り違えない側で閉じる。**
    #
    # ⚠⚠ **既定では何もしない。利用側が `process_pattern` を宣言したときだけ効く。**
    # 「うちの常駐」の姿は利用側ごとに違い（`exec` する先・プロセス名の書き換え）、
    # gem からは決められない。
    #
    #   def process_pattern
    #     return Regexp.union(
    #       launcher_pattern('puma_daemon.rb'),                   # 起動スクリプトのまま
    #       exec_pattern('puma', '--config', puma_config_path),   # exec した直後
    #       /\bpuma [\d.]+ \(.*\) \[#{Regexp.escape(app_tag)}\]/, # puma が書き換えたあと
    #     )
    #   end
    #
    # ⚠ `puma_config_path` / `app_tag` は利用側のメソッド（gem には無い）。3 つ目の形は
    # 常駐ごとに違うので、**動いている常駐の `ps -ww -o command= -p <pid>` を見て書く**。
    # 🔴 **行頭に錨を打たない (#699)。** FreeBSD では、書き換えた名前の前後に `ruby: ` と ` (ruby)` が
    # 付く（実測: `ruby: puma 8.2.0 (tcp://…) [app] (ruby)`）。`\Apuma` は本物を他人と答える。
    #
    # ⚠⚠ **見抜けるのは、こちらから触れる番号だけ**（同じユーザーのプロセス。root なら
    # 全部）。触れない番号（`EPERM`。別ユーザーのプロセスが引いた場合）は従来どおり
    # :unknown で、`start` は起動しない — 🔴 そこを :dead へ倒すと、生きている常駐の上に
    # 2 本目を立てうる (#510)。
    #
    # ⚠ **時刻では見ない。** 「プロセスの開始時刻が pid ファイルの書き込みより後なら他人」と
    # する案は、時計が飛ぶと本物を他人と誤る向きに倒れる（#676）。
    module ProcessIdentity
      # コマンド行が読めないときに `ps` が代わりに返す姿（`[ruby]` / `[sh] <defunct>`）。
      #
      # 🔴🔴 **`exec` の最中は、コマンド行が一瞬だけ空になる**（Linux で 1 回につき 1〜2 ms）。
      # その間 `ps -o command=` は空行ではなく `[プロセス名]` を返すので、空行だけを
      # 「分からない」にしていると、**起動中の本物を他人と答える** — そこへ `stop` が重なると
      # TERM を送らずに pid ファイルを消し、`start` が重なると 2 本目が立つ（実測）。
      # ⚠⚠ **利用側のパターンでは塞げない**（`[ruby]` は「うちの常駐」の姿として書けない）。
      # ⚠ ゾンビ（`<defunct>`）と kernel thread もこの形（FreeBSD のゾンビは `<defunct>` だけで、
      # この形に当たらず他人と答える。死んでいるので、奪っても害は無い。#699）。起動の側はどちらも「分からない」＝
      # 従来どおり生きている扱いへ倒す。⚠ 止める側は、kernel thread は「確かめられない」で
      # 止まり、ゾンビは送って片付ける（TERM が効かず番号も再利用されないので害が無い）(#756)。
      UNREADABLE_COMMAND_LINE = /\A\[[^\]]*\](?: <defunct>)?\z/

      # コマンド行が読めないときに読み直す回数と間隔 (#756)。
      IDENTITY_READ_ATTEMPTS = 3
      IDENTITY_READ_INTERVAL = 0.01

      # `ps` 1 回を待つ上限（秒）(#699)。⚠ `restart` は 2 回訊くので、合計はその倍になりうる。
      # ⚠ 短くしすぎない — 超えると `start` も `stop` も「確かめられない」で止まる。普段は数十ミリ秒で返る。
      PS_TIMEOUT = 5

      # `ps` に渡すロケール (#699)。叩く側のロケールに任せると、非 ASCII の引数の見え方が変わり、
      # 本物を他人と答える（実測: `C` では Linux が `?`、FreeBSD が `\M-c\M^B…` にする）。
      # ⚠ `C.UTF-8` の無い OS では `C` と同じ見え方になる（Debian 13 と FreeBSD 15.2 にはある）。
      PS_ENV = {'LC_ALL' => 'C.UTF-8'}.freeze
      private_constant :PS_TIMEOUT, :PS_ENV

      # うちの常駐のコマンド行に一致する `Regexp`。⚠ **利用側の宣言点。** nil なら見ない。
      #
      # 🔴🔴 **常駐が取りうる姿を全部挙げること。** 挙げ漏らした姿は「他人」になり、
      # **`start` が 2 本目を立て、`stop` は TERM を送らずに pid ファイルを消す**。
      # ⚠⚠ 姿は 1 つではない — 起動スクリプトのまま居る間（`exec` の前、`exec` しない
      # 常駐はずっと）、`exec` した直後、常駐がプロセス名を書き換えたあと
      # （puma / sidekiq は書き換える）。⚠ `launcher_pattern` / `exec_pattern` が使える。
      # ⚠ **部分一致を広く取らないこと** — 他人を「うちの常駐」と答えると、従来どおり
      # 「already running」で起動せず、`stop` はそこへ TERM を送る。
      # ⚠ 非 ASCII の文字は UTF-8 で書けば当たる（`ps` は UTF-8 のロケールで呼ぶ。#699）。
      # 自分で組む正規表現にパスなどを埋めるなら、先に UTF-8 のラベルを付ける（下の 2 つは中で付ける）。
      # ⚠⚠ **制御文字（タブ・改行も）とバックスラッシュは避ける** — `ps` が書き換える（FreeBSD では
      # `\011` や `\\`、Linux ではタブが `?`）。FreeBSD では、`-ww` でも 2048 バイトで切れる（15.2 で実測）。
      # ⚠ 書き換えられるプロセス名の可変部（sidekiq の `[0 of 5 busy]`）には
      # 錨を打たない — 書き換えの途中の姿が見えることがある。
      # 🔴 **`Regexp` を返すこと。** 文字列を返すと「分からない」扱いになり、身元は
      # 見られない（error を 1 行残す）。⚠ 例外を上げた場合も同じ。
      # ⚠ `ps` が使えない環境で宣言した場合も、呼び出しのたびに 1 行鳴る。抑えない — 身元を
      # 確かめられないまま答えた記録が、その行しか無い (#699)。
      # 🔴🔴 **7.0.0 から、そのとき `stop` / `restart` は送らずに exit 1 で止まる (#756)。**
      def process_pattern
        return nil
      end

      # 起動スクリプトのまま居るプロセスの姿（`bin/xxx_daemon.rb start`）。
      #
      # ⚠⚠ **スクリプト名だけの部分一致にしない。** `vim bin/xxx_daemon.rb` や
      # `bin/xxx_daemon.rb stop` まで「うちの常駐」と答えると、`stop` がそこへ送る。
      # ⚠ `restart` も常駐の姿 — `run_restart` は fork した子がそのまま `run_start` へ進む。
      def launcher_pattern(script)
        return %r{(?:\A|[\s/])#{escape_argument(script)} (?:start|restart)(?:\s|\z)}
      end

      # `exec` した直後の姿（`ruby .../bin/puma --config <path>`）。
      # ⚠ **引数は末尾まで一致させる**（`<path>.bak` を拾わない）。フルパスを渡せば、
      # 同じホストの別のチェックアウトと見分けられる。
      def exec_pattern(*args)
        return %r{(?:\A|[\s/])#{args.map {|v| escape_argument(v.to_s)}.join(' ')}(?:\s|\z)}
      end

      private

      # ⚠ ロケールが UTF-8 でないと、`__dir__` などから作ったパスには UTF-8 のラベルが付かない。
      # そのままだと、非 ASCII を含むときに `ps` の行と照合できない (#699)。
      # 🔴 ここで `to_s` しない。`launcher_pattern(nil)` が黙って通り、本物を他人と答える。
      def escape_argument(text)
        text = text.dup.force_encoding(Encoding::UTF_8) unless text.ascii_only?
        return Regexp.escape(text)
      end

      # その番号は、うちの常駐ではないと言い切れるか。
      #
      # ⚠⚠ **分からないときは false（＝うちの常駐として扱う）へ倒す。** 🔴 true と誤ると
      # `start` が pid ファイルを奪って 2 本目を立てる。「起動しない」は外から見えるが、
      # **二重起動は黙って進む**ので、迷ったら従来どおりの側に置く。
      # ⚠ 分からない場合 = コマンド行が取れない（`ps` が無い・失敗した・返らない・空を返した・
      # `[プロセス名]` だけを返した → `UNREADABLE_COMMAND_LINE`）／
      # 宣言が読めない（`process_pattern` が例外を上げた・`Regexp` でないものを返した）。
      #
      # 🔴🔴 **`Regexp` でない宣言を `match?` へ流さない。** `String#match?` は**引数の側を
      # 正規表現にする**ので、パターンとコマンド行の役が入れ替わり、本物の常駐がほぼ必ず
      # 不一致になる（＝黙って 2 本目が立つ）。⚠ `'puma_daemon.rb start'` と書く誤りは自然。
      # ⚠⚠ **`process_pattern` も rescue の内側で呼ぶ。** 外に置くと、宣言の中の例外が
      # `status` / `restart` をログ無しで抜ける。
      #
      # ⚠ **他人と答えるときは warn を 1 行残す。** 🔴 `start` はこのあと黙って pid ファイルを
      # 奪うので、ここで残さないと**挙げ漏らしによる二重起動の瞬間が、どこにも記録されない**。
      # ⚠⚠ **コマンド行そのものは載せない** — 他人のプロセスの引数で、資格情報を含みうる。
      # 番号があれば、運用者が `ps` で見られる。
      #
      # ⚠⚠ **この倒し方は起動の側のもの。** 止める側は「分からない」を別に受け取って
      # 送らずに止める (#756) → `identity_state` / `last_identity_state`。
      def identity_mismatch?(found)
        return identity_state(found) == :mismatch
      end

      # 身元の答え。:match / :mismatch / :unknown（確かめられない）/ :defunct（ゾンビ）/
      # :undeclared（宣言が無い）。⚠ :defunct は起動の側では :unknown と同じ（生きている扱い）。
      #
      # ⚠ **答えは `last_identity_state` に残す (#756)。** 止める側は `alive_state_of`
      # （利用側の上書き点）を通して訊くので、戻り値の :alive からは「一致した」と
      # 「分からなかった」を見分けられない。⚠ もう一度 `ps` を撃つと、2 回の間に
      # 姿が変わりうる（`exec` の最中）ので、同じ答えを読む。
      def identity_state(found)
        @last_identity_state = [found, read_identity_state(found)]
        return @last_identity_state.last
      end

      # 直前の `identity_state` の答え（番号が違えば nil）。
      def last_identity_state(found)
        recorded, state = @last_identity_state
        return state if recorded == found
        return nil
      end

      def forget_identity_state
        @last_identity_state = nil
      end

      def read_identity_state(found)
        return :undeclared unless pattern = process_pattern
        unless pattern.is_a?(Regexp)
          raise TypeError, "process_pattern must be a Regexp (#{pattern.class})"
        end
        line = readable_command_line(found)
        # 🔴 **読めないかを、照合より先に見る (#758 Codex P2)。** 広いパターン（`[mydaemon]` や
        # 空の選択肢を含むもの）が読めない姿に一致すると、確かめられないのに「一致」になり TERM が飛ぶ。
        return unreadable_identity_state(found, line) if unreadable_command_line?(line)
        return :match if pattern.match?(line)
        @logger.warn(daemon: app_name, version: package_class.version,
          message: 'process identity mismatch', pid: found)
        return :mismatch
      rescue StandardError => e
        @logger.error(daemon: app_name, version: package_class.version,
          message: 'process identity unavailable', error: e, pid: found)
        return :unknown
      end

      # コマンド行。読めなければ、最後に見た姿（空か `[プロセス名]`）。
      #
      # ⚠ **読めないときは数回だけ読み直す (#756)。** `exec` の最中の空白（1〜2 ms）は
      # すぐ抜けるので、そこで止める側が「確かめられない」と止まらないようにする。
      # ⚠ ゾンビと kernel thread は読み直しても変わらない。
      # ⚠ `ps` が返らない・失敗したときは、例外で抜けて読み直さない（待つのは 1 回の `PS_TIMEOUT` まで）。
      def readable_command_line(found)
        line = ''
        IDENTITY_READ_ATTEMPTS.times do |i|
          sleep(IDENTITY_READ_INTERVAL) if i.positive?
          line = process_command_line(found)
          return line unless unreadable_command_line?(line)
        end
        return line
      end

      def unreadable_command_line?(line)
        return line.empty? || UNREADABLE_COMMAND_LINE.match?(line)
      end

      # ⚠ **読めなかったことを、番号と姿の種類つきで残す (#756 リリース前レビュー)。** 🔴 止める側は
      # このあと `abort_stop!` で止まるが、そちらの行には番号も理由も無い。⚠ コマンド行そのものは
      # 載せない（他人の引数は資格情報を含みうる。`[プロセス名]` の形でも同じ扱いにする）。
      def unreadable_identity_state(found, line)
        return :defunct if line.end_with?(' <defunct>')
        @logger.warn(daemon: app_name, version: package_class.version,
          message: 'process identity unavailable', pid: found,
          reason: line.empty? ? 'command line empty' : 'command line unreadable')
        return :unknown
      end

      # ⚠ **`/proc` ではなく `ps` を使う。** FreeBSD では `/proc` が既定でマウントされて
      # いない。⚠ `-ww` は幅で切られないようにするため — 🔴 **切られるとパターンの後半が
      # 落ち、うちの常駐を他人と誤る**。
      #
      # 🔴 **`ps` の失敗を、空のコマンド行と混ぜない (#699)。** `ps` は居ない番号にも非 0 を返すので、
      # 生死を訊き直して分ける。生きているのに失敗したなら例外 → `read_identity_state` が error を残し、
      # 「分からない」にする。
      def process_command_line(found)
        out, status = capture_ps(found)
        return out.strip if status.success?
        return '' if Process.alive_state(found) == :dead
        reason = status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"
        raise "ps failed (#{reason})"
      end

      # `ps` の出力と終了状態。`ps_timeout` までに終わらなければ、止めて `Timeout::Error`。
      #
      # 🔴 **`Timeout.timeout { Open3.capture2(...) }` にしない (#699)。** 後始末が `ps` の終了を待つので、
      # 締切が効かない（#684 と同じ形）。
      # ⚠ `CommandLine#exec(timeout:)` も使わない — 1 回ごとにログを 1 行残し、番人のプロセスも増える。
      def capture_ps(found)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ps_timeout
        reader, writer = IO.pipe
        child = Process.spawn(PS_ENV, 'ps', '-ww', '-o', 'command=', '-p', found.to_s,
          in: File::NULL, out: writer, err: File::NULL)
        writer.close
        out = read_ps(reader, deadline)
        status = wait_ps(child, deadline)
        child = nil
        return out, status
      ensure
        [reader, writer].each {|io| io&.close}
        abandon_ps(child) if child
      end

      # ⚠ テストのための継ぎ目。
      def ps_timeout
        return PS_TIMEOUT
      end

      # ⚠ ラベルは `PS_ENV` に合わせる（食い違うと、非 ASCII を含むパターンの照合が落ちる）。
      # ⚠ 締切は毎回見る — 途切れずに出し続ける相手では、`wait_readable` が待たずに真を返し続ける。
      def read_ps(reader, deadline)
        out = +''
        loop do
          raise_ps_timeout! unless ps_remaining(deadline).positive?
          raise_ps_timeout! unless reader.wait_readable(ps_remaining(deadline))
          out << reader.readpartial(4096)
        rescue EOFError
          return out.force_encoding(Encoding::UTF_8)
        end
      end

      def wait_ps(child, deadline)
        loop do
          _, status = Process.wait2(child, Process::WNOHANG)
          return status if status
          raise_ps_timeout! unless ps_remaining(deadline).positive?
          sleep(0.001)
        end
      end

      # ⚠ まだ自分の子だと確かめてから送る。横取りされて回収済み（`ECHILD`）なら、番号は別人かもしれない。
      # 🔴 確かめてから送るまでの隙間は残る。ホストが `SIGCHLD` を無視しているか、別のスレッドが
      # `Process.wait(-1)` を回していて、その間に `ps` が終わり、番号が再利用されたときだけ誤爆する。
      # ⚠ 回収は待たない — ディスク待ちの `ps` は KILL でもすぐには終わらない。
      def abandon_ps(child)
        return if Process.wait2(child, Process::WNOHANG)
        Process.kill('KILL', child)
        Process.detach(child)
      rescue Errno::ECHILD, Errno::ESRCH
        nil
      end

      def ps_remaining(deadline)
        return [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max
      end

      def raise_ps_timeout!
        raise Timeout::Error, "ps did not finish in #{ps_timeout}s"
      end
    end
  end
end
