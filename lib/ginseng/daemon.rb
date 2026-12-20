# frozen_string_literal: true

module Ginseng
  class Daemon
    include Package

    # ⚠ pid ファイルの取得・保持・後始末は別ファイルへ出してある (#627)。
    # **混ぜる側が `pid_file` / `app_name` / `@logger` を持つ前提**は変わらないので、
    # 利用側の見え方（`write_pid` を override する、など）は同じ。
    include PidFile

    # ⚠ 設定の書き出し（`save_config` / `config_cache_path`）も別ファイル (#651)。
    include ConfigCache

    # ⚠ 番号が「うちの常駐か」をコマンド行で確かめる一式 (#676)。**宣言しなければ効かない。**
    include ProcessIdentity

    # ⚠ `restart` が子の生存を見る猶予（秒） (#630)。🔴 **長くすると `restart` が
    # 戻らなくなる**。⚠⚠ pid ファイルの取得は `exec` の前なのですぐに終わる —
    # ここで見ているのは主に `exec` の成否。
    PID_WAIT_SECONDS = 3

    # ⚠ 見にいく間隔（秒）。
    PID_POLL_SECONDS = 0.1

    attr_reader :pid_file, :working_dir, :app_name

    def initialize(opts = {})
      @logger = logger_class.new
      @config = config_class.instance
      @app_name = opts[:application] || classname
      @working_dir = opts[:working_dir] || environment_class.dir
      @pid_file = File.join(@working_dir, 'tmp', 'pids', "#{@app_name}.pid")
    end

    def name
      return self.class.to_s.split('::').last.sub(/Daemon$/, '').underscore
    end

    def classname
      return self.class.to_s.split('::').last
    end

    def start(args = [])
      save_config
      # ⚠ **`command` は 1 度だけ呼ぶ（Codex P2）。** 上書きが状態から組み立てると、ログに出した
      # コマンド行と実行するコマンド行がずれうる。
      command = self.command
      @logger.info(
        daemon: app_name,
        version: package_class.version,
        message: 'start',
        # ⚠⚠ **ログには伏せた形を出す (#702)。** `exec` は `CommandLine#log_exec` を通らないので、
        # `secrets` も引数の URL のマスクも効いていなかった。⚠ 文字列を返す `command` は
        # 従来どおり（`Logger` の URL のマスクだけが効く）。
        command: command.respond_to?(:masked_to_s) ? command.masked_to_s : command.to_s,
      )
      exec(command.to_s)
    end

    # 自分のプロセスグループ全体へ TERM を送る。⚠ 自分もその中にいる。
    #
    # 🔴 **`run_start` の受け手から呼ばれたときは、自分に戻ってくる TERM を受け流す (#787)。**
    # 受け流さないと受け手がまた走り、`exit` まで進まずに繰り返す（`exec` しない常駐で、3 秒に 1 万回を実測）。
    # ⚠ `'IGNORE'` にしない。無視は `exec` した子へ引き継がれ、TERM で止まらない子ができる。
    # ⚠ 受け手の外から呼ばれたときは受け流さない。`run_start` の受け手があればそれが走り（`stop` は
    # 2 度呼ばれる）、無ければ自分も TERM で終わる。
    def stop
      @logger.info(daemon: app_name, version: package_class.version, message: 'stop')
      trap('TERM') {nil} if @terminating
      Process.kill('TERM', 0)
    end

    def command
      raise ImplementError, "'#{__method__}' not implemented"
    end

    def motd
      return self.class.to_s
    end

    def jit?
      return environment_class.jit?
    end

    alias jit_ready? jit?

    # pid ファイルが指すプロセスの状態。:alive / :dead / :unknown (#510)。
    #
    # ⚠ **:unknown を :dead と同じに扱わないこと。** `EPERM` は「プロセスは
    # 存在するが触れない」なので、:dead と混ぜると **start が 2 本目を立て、
    # 1 本目がどの pid ファイルからも辿れない孤児になる**。
    # ⚠⚠ **この中では pid ファイルを 1 回だけ読み、その番号を `alive_state_of` へ渡す
    # (#638)。** 🔴 利用側が身元を足すために読み直すと、**2 回の読みの間に書き換わった
    # とき「A の生死」に「B の身元」を掛けた答え**になる。
    # ⚠ **「上流は 1 回しか読まない」ではない** — 判断の入口（`abort_if_running!` /
    # `run_status`）は**前後で読み直して、変わったら決めない**ために別途読む。
    def alive_state
      reset_pid_file_error
      found = pid
      return alive_state_of(found) if found
      # ⚠⚠ **読めないファイルが在るなら「無い」ではない (#627 Codex P2)。**
      # 🔴 :dead と答えると `run_status` が「動いていない」と嘘をつき、
      # `run_restart` が停止を飛ばす。**触れないだけで生きている可能性がある**
      # ので :unknown に倒す（#510 と同じ理由）。
      return :unknown if pid_file_unreadable?
      return :dead
    end

    # 読んだ番号 `found` が指すプロセスの状態。⚠ **利用側の上書き点** (#638)。
    #
    # 🔴 pid が再利用されていると `Process.alive_state` は**無関係なプロセスを :alive と
    # 答える**ので、利用側は「それが本当にうちの常駐か」を足したい（`/proc/<pid>/cmdline`
    # を見る、など）。⚠⚠ **`alive_state` を上書きして `super` のあとに `pid` を読み直す
    # 形にすると、2 回の読みの間に pid ファイルが書き換わったとき答えが混ざる**
    # （pooza/makoto2#200）。ここで受け取れば読み直さずに済む。
    #
    # ⚠ **`found` は nil にならない** — 番号が取れなかったときの答え（:unknown / :dead）は
    # `alive_state` が決める。⚠⚠ **上書き側で pid ファイルを読み直さないこと。**
    #
    # 🔴 **`stop` もここへ訊く (#673)。** 生きている番号に :dead と答えると、**`stop` は
    # TERM を送らず、pid ファイルだけ片付けて正常終了する**（:unknown は従来どおり送る）。
    # ⚠ `process_pattern` の照合が「確かめられない」だったときは、:alive のままでも
    # `stop` は送らずに止める (#756)。
    # ⚠⚠ **起動の途中の姿も「うちの常駐」と答えること** — `exec` する前のランチャや、
    # プロセス名を書き換える前の姿を :dead と答えると、**起動中の `stop` が pid ファイル
    # だけ消し、常駐が孤児になる**。⚠ **例外を上げないこと** — `stop` は「確かめられない」と
    # 読んで、送らずに止める（→ `PidFile#stop_identity`。#756）。⚠ :unknown は「触れない」の
    # 意味（`EPERM`）で、`stop` は従来どおり送る。「送るな」を伝える答えは :dead だけ。
    # ⚠ **`run_stop` だけは `alive_state` を通さず、ここを直に呼ぶ** — 読んだ番号について
    # 訊きたいので（`alive_state` は引数を取れず、pid ファイルを読み直す）。
    #
    # 🔴🔴 **判断の入口（`abort_if_running!` / `run_restart` / `run_status`）は、引き続き
    # `alive_state` を通すこと。** ⚠⚠ 入口の「前後で読み直して、変わったら決めない」を
    # ここの直呼びへ畳むと、**`alive_state` を上書きしている利用側の身元チェックが黙って
    # 外れる**（pid の再利用を `status` と `start` で見逃す）。畳んでよいのは「`alive_state`
    # の上書きをやめてよい」と告知して、利用側が移ってから。
    #
    # ⚠ **`process_pattern` を宣言すれば、上書きせずに身元を足せる (#676)。** 生きている
    # 番号のコマンド行が一致しなければ :dead と答える（→ `ProcessIdentity`）。
    # ⚠ 宣言が無ければ、従来どおり生死だけを見る。
    def alive_state_of(found)
      state = Process.alive_state(found)
      return state unless state == :alive
      return identity_mismatch?(found) ? :dead : :alive
    end

    # ⚠ **既存の呼び出し側のために真偽 2 値のまま残す**（:unknown は false 側）。
    # 「起動していいか」「止めていいか」の判断には alive_state を使うこと。
    def alive?
      return alive_state == :alive
    end

    def self.spawn!(opts = {}, args = ARGV)
      daemon = new(opts)
      case args.any? && args.shift
      when 'start'
        daemon.send(:run_start, args)
      when 'stop'
        daemon.send(:run_stop)
      when 'restart'
        daemon.send(:run_restart, args)
      when 'status'
        daemon.send(:run_status)
      else
        warn "Usage: #{$PROGRAM_NAME} start|stop|restart|status"
        exit 1
      end
    end

    private

    # ⚠ **テストのための継ぎ目**。EPERM / ESRCH のときの pid ファイルの扱い (#509)
    # は実プロセスへシグナルを送らずに確かめたい（他人のプロセスへ TERM を送る
    # テストは書けない）。
    def send_signal(signal, pid)
      Process.kill(signal, pid)
    end

    # ⚠ **:unknown でも起動しない** (#509 / #510)。pid ファイルが指すプロセスに
    # 触れないだけで、生きている可能性がある。ここで通すと 2 本目が立ち、
    # 1 本目が孤児になる。
    #
    # ⚠⚠ **これは早期の診断であって、start 同士のレースは閉じない (#622)。**
    # 閉じているのは `write_pid` のロック（#643）。🔴 **ここを通ったことを「取れた」と
    # 読まないこと。**
    def abort_unreadable_pid_file!(error)
      abort_start!("PID file '#{pid_file}' exists but could not be read.",
        'pid file unreadable', error)
    end

    def abort_if_running!
      reset_pid_file_error
      # 🔴🔴 **読めなかったときは、サブクラスの `alive_state` に訊く前に拒む (#635)。**
      # ⚠⚠ **`pid` は「無い」も「読めない」も nil に畳む**ので、上書き側が
      # `pid&.positive?` で判定していると**「読めない」が :dead に化ける** — そこから
      # 生きている常駐の pid ファイルを奪いにいける。⚠ 上流でここを閉じておけば、
      # 利用側が見落としても二重起動には届かない。
      # ⚠⚠ **読むのはここだけ。以降は持ち回る (#635 Codex P2)。** 🔴 メッセージを
      # 組み立てる途中で読み直すと、**記録してあった errno が消え**、一過性の失敗なら
      # 番号入りの矛盾したメッセージにもなる。
      found = pid
      error = pid_file_error
      state = alive_state
      # ⚠⚠ **`alive_state` も pid ファイルを読む。** どちらの読み取りで失敗しても
      # 🔴 **状態は決められていない** — :dead / :alive と答えられていても起動しない。
      # ⚠ `alive_state` は入口でもあり記録を消すので、**呼ぶ前に受け取っておく**。
      error ||= pid_file_error
      current = pid
      error ||= pid_file_error
      abort_unreadable_pid_file!(error) if error
      # ⚠⚠ **検査のあいだに変わったなら番号を名乗らない (#635 Codex P2・7 巡目)。**
      # 状態は新しい方を、番号は古い方を指すため。⚠ **拒むこと自体は変わらない。**
      found = nil if current != found
      case state
      when :alive
        # ⚠ **番号が無いなら場所を出す**（🔴 `(PID )` にしない）。
        abort_start!("#{app_name} is already running (#{pid_label(found)}).", 'already running',
          nil)
      when :unknown
        abort_start!("#{pid_label(found)} exists but is not ours.", 'pid file is not ours', nil)
      end
    end

    def run_start(args = [])
      # ⚠ 早期に理由を出すためのもの。**取得そのものは write_pid がロックの中で行う** (#622 / #643)。
      abort_if_running!
      puts motd
      write_pid
      # ⚠ 自分の pid ファイルだけを消す (#532)。後継が書き直していたら触らない。
      ['TERM', 'INT'].each do |signal|
        trap(signal) do
          @terminating = true
          remove_pid(Process.pid)
          stop
          exit
        end
      end
      start(args)
    rescue StandardError => e
      # 🔴🔴 **`exec` が落ちても、成功と同じ 1 行しか出ていなかった (#637)。**
      # `start` は `info` を出してから `exec` するので、⚠⚠ **コマンドのパスが
      # 変わった・`bundle` が無いといった失敗でも、ログは成功時と同一**だった。
      # 🔴 `run_restart` の子は stderr を `/dev/null` へ付け替えているので、
      # **例外の backtrace も消える**。
      #
      # ⚠ **書いた pid ファイルは戻す。** 起動できていないのに残すと、次の `start` が
      # ファイルを見て判断することになる（⚠⚠ **中身が自分のもののときだけ消す** — #532）。
      remove_pid(Process.pid)
      abort_start!("Could not start: #{e.message}", 'start failed', e)
    end

    # ⚠ **シグナルを送ってから pid ファイルを消すこと** (#509)。
    #
    # 逆順にすると、`Errno::EPERM`（シグナルを送る権限が無い）のときに
    # **プロセスは生きたまま・pid ファイルだけ消える**。次の start は「未起動」と
    # 判断して 2 本目を立て、1 本目はどの pid ファイルからも辿れない孤児になる。
    # ⚠ **停止コマンド自身が孤児を作る**という形だった。
    # ⚠ **送らずに消すのは、利用側が「うちの常駐ではない」と答えた番号のときだけ**
    # (#673。→ `stop_identity`)。⚠ 確かめられないときは送らず、pid ファイルも残して止める (#756)。
    def run_stop
      reset_pid_file_error
      # ⚠ 番号が取れない理由は 3 通りある → `abort_stop_without_pid!`
      abort_stop_without_pid! unless (p = pid)
      # ⚠ **身元が違うなら送らない (#673)。確かめられないなら止める (#756)。** → `stop_identity`
      case stop_identity(p)
      when :foreign then return release_foreign_pid(p)
      when :unknown
        hint = "check process_pattern, or `ps -ww -o command= -p #{p}`"
        abort_stop!("PID '#{p}' could not be identified (#{hint}).", 'identity unavailable')
      end
      send_signal('TERM', p)
      # ⚠ **後継の pid ファイルを消さない (#532)。** 中身がまだ p のときだけ消す。
      remove_pid(p)
    rescue Errno::ESRCH
      # 既に居ないので pid ファイルは消してよい（⚠ ただし中身が p のときだけ）。
      remove_pid(p)
      warn 'PID file found, but process was not running.'
      # 🔴 **ここだけ logger を通っていなかった (#637)。** ⚠⚠ **pid ファイルが在るのに
      # 中のプロセスが消えている**は運用上いちばん知りたい状態で、他の出口
      # （not found / unreadable / EPERM）は全部 `abort_stop!` を通るので、**ここだけ非対称**だった。
      @logger.warn(daemon: app_name, version: package_class.version,
        message: 'stop', reason: 'process was not running', pid_file:)
    rescue Errno::EPERM
      # ⚠ **pid ファイルは残す。**消すと生きたままのプロセスが辿れなくなる。
      abort_stop!("PID '#{p}' is not ours.", 'pid file is not ours')
    end

    # 🔴🔴 **子の起動失敗を exit 0 で返さない (#630)。**
    #
    # ⚠⚠ 従来は fork して `Process.detach` するだけで、**終了ステータスを見ていなかった** —
    # 子は stdout / stderr を `File::NULL` へ付け替えているので、🔴 **監視やデプロイの
    # スクリプトからは「再起動は成功した」に見えていた**。
    #
    # ⚠ **「起動できた」の定義をここで決めている** — 子が `PID_WAIT_SECONDS` のあいだ
    # 落ちずに残っていること。⚠⚠ **pid ファイルを取れただけでは足りない** —
    # 🔴 `write_pid` は `exec` の**前**に走るので、コマンドが無いときでも一度は取れる
    # （#637 で、そのあと `abort_start!` を通って exit 1 になる）。
    #
    # ⚠ **それでも完全ではない** — 猶予を過ぎてから落ちる形は拾えない。
    # 🔴 **拾えないところを広げるために待ち続けない** — `restart` が戻らなくなる。
    def run_restart(args = [])
      # ⚠ **:unknown でも止めにいく** (#510)。ここを alive? で切ると、EPERM の
      # ときに停止を飛ばしたまま start へ進んで 2 本目が立つ。
      run_stop unless alive_state == :dead
      sleep 1
      child = fork do
        Process.setsid
        $stdout.reopen(File::NULL, 'w')
        $stderr.reopen(File::NULL, 'w')
        run_start(args)
      end
      abort_restart!(child) unless await_child(child)
      Process.detach(child)
    end

    # 子が猶予のあいだ残っていたか (#630)。
    #
    # ⚠⚠ **落ちたことを見たら即座に戻る** — 猶予を使い切るのは「起動している」側だけ。
    # ⚠ `WNOHANG` の `waitpid` は、まだ生きていれば nil を返す。
    def await_child(child, seconds = PID_WAIT_SECONDS)
      deadline = Time.now + seconds
      while Time.now < deadline
        return false if Process.waitpid(child, Process::WNOHANG)
        sleep(PID_POLL_SECONDS)
      end
      # 🔴🔴 **最後にもう一度見る (#630 Codex P2)。** ⚠⚠ 最後の `sleep` のあいだに
      # 落ちると、ループの条件が偽になって**見ないまま成功と答えてしまう** —
      # 🔴 猶予の中で落ちているのに「起動した」と言うことになる。
      return !Process.waitpid(child, Process::WNOHANG)
    rescue Errno::ECHILD
      # ⚠ 既に収穫されている（detach していないので通常は来ないが、
      # 利用側が `SIGCHLD` を扱っているとありうる）。**分からないので成功側に倒さない。**
      return false
    end

    # 🔴 **stderr と logger の両方へ出して終わる (#630)。** ⚠⚠ 子の出力は
    # `/dev/null` へ行っているので、**親が出さないと端末には何も残らない**。
    # ⚠ 子の側の理由（`exec` が落ちたなど）は #637 で syslog に残る。
    def abort_restart!(child)
      abort_daemon!("#{app_name} did not stay up (PID #{child}). Check the log.",
        'not restarted', 'child exited', nil)
    end

    # ⚠ **「触れなかった」を「動いていない」と表示しない** (#510)。運用者が
    # 自分のユーザーで叩いたときに、動いているのに not running と出る形だった。
    def run_status
      reset_pid_file_error
      found = pid
      # ⚠⚠ **番号と状態は同じ読み取りから出す (#635 Codex P2)。** 🔴 別々に読むと、
      # 片方だけ失敗したときに `is running (PID )` のような壊れた行になる。
      error = pid_file_error
      state = alive_state
      # ⚠⚠ **`alive_state` は入口でもあるので記録を消す。** 🔴 だから**呼ぶ前に
      # 受け取っておく**（持ち越しは `alive_state` の内側でだけ効く）。
      error ||= pid_file_error
      current = pid
      # ⚠⚠ **検証の読み取り自身の失敗も見る。** 🔴 失敗すると `nil` が返り、
      # 「変わった」にも「変わっていない」にも化ける (#635 Codex P2・7 巡目)。
      error ||= pid_file_error
      return puts "#{app_name}: PID file '#{pid_file}' could not be read" if error
      # 🔴🔴 **検査のあいだに中身が変わったら、番号と状態は別のプロセスを指す
      # (#635 Codex P2・6 巡目)。** ⚠⚠ 別の start が死んだ pid を奪って自分のものを
      # 書いた場合、**`alive_state` は新しい方を見て `:alive`、番号は古い方**になり、
      # **死んだ番号を「動いている」と報告する**。⚠ `alive_state` は利用側の上書き点で
      # 引数を取れないので、**変わっていないことを確かめる**側で閉じる。
      return puts "#{app_name}: PID file changed while checking (unknown)" if current != found
      # ⚠ 読めたのに番号が無い（2 つの読み取りの間にファイルが現れた）なら、分からない。
      state = :unknown if state == :alive && found.nil?
      report_status(state, found)
    end

    # ⚠ **報告だけを切り出してある (#637)。** 判断（読み直して変わっていないか）は
    # `run_status` に残す — 切り出すと、⚠⚠ **「変わったら決めない」が報告側に混ざる**。
    def report_status(state, found)
      case state
      when :alive
        return puts "#{app_name} is running (PID #{found})"
      when :unknown
        # ⚠ **番号が無いときに "exists" と言わない (#637)。** 🔴 2 つの読み取りの
        # 間に現れて消えた形もここへ来るので、**在ると断定できていない**。
        return puts "#{app_name}: PID file '#{pid_file}' state is unknown" unless found
        return puts "#{app_name}: #{pid_label(found)} exists but is not ours (unknown)"
      end
      # 🔴🔴 **「番号は読めたが死んでいる」を「妥当でない」と言わない。** ⚠⚠ ふつうの
      # 停止・異常終了のあとは**必ずこの形**なので、**いちばん多い状態が毎回異常に
      # 見える**。🔴 `stop` 側は `unless (p = pid)` の内側なのでこの形が来ない。
      return puts "#{app_name} is not running (stale PID file '#{pid_file}')" if found
      # 🔴 **`stop` と同じ第 3 の状態を、`status` でも言い分ける (#637)。**
      # ⚠⚠ 在るのに "is not running" と答えると、**置かれているゴミに気づけない**。
      return puts "#{app_name} is not running" unless pid_file_present?
      return puts "#{app_name}: PID file '#{pid_file}' exists but is not a valid PID file"
    end
  end
end
