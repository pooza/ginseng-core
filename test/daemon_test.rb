# frozen_string_literal: true

require 'open3'

module Ginseng
  # デーモンの停止・起動判断 (#509 / #510)。
  #
  # ⚠ **芯は「消したのに生きている」状態を作らないこと。**`Errno::EPERM` のときに
  # pid ファイルだけ消えると、プロセスは生きたまま残り、次の start が 2 本目を
  # 立てて 1 本目がどの pid ファイルからも辿れない孤児になる。
  class DaemonTest < TestCase
    # シグナル送信だけ差し替えたデーモン。⚠ 他人のプロセスへ実際に TERM を送る
    # テストは書けないので、継ぎ目 (send_signal) で例外を注入する。
    class Stub < Daemon
      attr_reader :signals, :logs

      def initialize(opts = {})
        super
        @signals = []
        @error = opts[:error]
        # ⚠⚠ **ログは「出たこと」を測る対象**（リリース前レビューの赤 2 回とも
        # 「起動しなかったのに 1 行も残らない」形だった）。syslog へは出さない。
        @logs = []
        @logger = Recorder.new(@logs)
      end

      # 出力先ではなく記録だけする logger。⚠ 上流が渡す Hash をそのまま持つ。
      class Recorder
        def initialize(logs)
          @logs = logs
        end

        [:error, :warn, :info, :debug, :fatal].each do |severity|
          define_method(severity) do |message = nil|
            @logs.push([severity, message])
            return true
          end
        end
      end

      def command
        return 'true'
      end

      private

      def send_signal(signal, pid)
        @signals.push([signal, pid])
        raise @error if @error
      end
    end

    # ⚠ **`exec` はプロセスを置き換えるので、テストからは呼べない。**
    # 🔴 測りたいのは**失敗したときに何が残るか**なので、そちらだけ差し替える。
    class FailingStub < Stub
      def start(_args = [])
        raise Errno::ENOENT, 'bundle'
      end
    end

    # 引数に資格情報を持つ常駐。⚠ `exec` は置き換えず、渡された引数を覚えるだけ。
    class SecretStub < Stub
      attr_reader :exec_args, :command_calls

      def command
        @command_calls = @command_calls.to_i + 1
        command = CommandLine.new(['puma', 'https://push.example/api/push/s3cret', 'https://h.example/?token=QUERYTOKEN'])
        command.secrets = ['s3cret']
        return command
      end

      def exec(*args)
        @exec_args = args
      end

      # ⚠ 設定のキャッシュは別のテスト（daemon_config_cache_test）が見る。
      def save_config
      end
    end

    def setup
      @dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(@dir, 'tmp/pids'))
    end

    def teardown
      super
      FileUtils.remove_entry(@dir) if @dir && File.exist?(@dir)
    end

    def test_alive_state_without_pid_file
      assert_equal(:dead, create.alive_state)
      assert_false(create.alive?)
    end

    def test_alive_state_with_own_pid
      daemon = create(pid: Process.pid)

      assert_equal(:alive, daemon.alive_state)
      assert_predicate(daemon, :alive?)
    end

    # ⚠ pid ファイルが古くてプロセスが居なければ :dead。
    def test_alive_state_with_stale_pid
      daemon = create(pid: unused_pid)

      assert_equal(:dead, daemon.alive_state)
    end

    # ⚠⚠ **`alive_state` は pid ファイルを 1 回だけ読み、その番号を上書き点へ渡す
    # (#638)。** 🔴 利用側（`makoto2`）は身元（`/proc/<pid>/cmdline`）を足すために
    # `super` のあと `pid` を読み直していた — ⚠ **2 回の読みの間に書き換わると、
    # 「A の生死」に「B の身元」を掛けた答え**になる。
    def test_alive_state_hands_the_number_it_read_to_the_override
      daemon = create(pid: Process.pid)
      seen = []
      reads = 0
      daemon.define_singleton_method(:alive_state_of) do |found|
        seen.push(found)
        next super(found)
      end
      daemon.define_singleton_method(:pid) do
        reads += 1
        next super()
      end

      assert_equal(:alive, daemon.alive_state)
      assert_equal([Process.pid], seen, '読んだ番号がそのまま渡ること')
      assert_equal(1, reads, 'pid ファイルを読み直さないこと')
    end

    # ⚠ **番号が取れなかったときの答えは `alive_state` が決める (#638)。**
    # 🔴 上書き点に nil を渡すと、利用側が毎回「番号の無い場合」を書くことになり、
    # ⚠⚠ そこで :dead に倒すと**読めないだけの pid ファイルが「起動していない」に化ける**。
    def test_alive_state_of_is_not_called_without_a_number
      daemon = create
      seen = []
      daemon.define_singleton_method(:alive_state_of) do |found|
        seen.push(found)
        next :alive
      end

      assert_equal(:dead, daemon.alive_state)
      assert_empty(seen, '番号が無いときは上書き点を通らないこと')
    end

    # 🔴 **読めないときも上書き点を通らないこと (#638)。** ⚠⚠ ここで通すと、利用側の
    # 身元チェックが「番号が無い」を :dead と答え、**生きている常駐の pid ファイルを
    # 奪いにいける**（#635 で上流に寄せた判断が戻る）。
    def test_alive_state_of_is_not_called_when_the_pid_file_cannot_be_read
      daemon = create(pid: Process.pid)
      seen = []
      daemon.define_singleton_method(:alive_state_of) do |found|
        seen.push(found)
        next :alive
      end
      original = stub_read_error(daemon, Errno::EIO)

      assert_equal(:unknown, daemon.alive_state)
      assert_empty(seen, '読めないときは上書き点を通らないこと')
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **判断の入口は `alive_state` を通すこと (#638)。** ⚠⚠ 入口が
    # `alive_state_of` を直に呼ぶ形へ畳まれると、**上書きした身元チェックが黙って
    # 外れる** — 生きてはいるが「うちの常駐ではない」pid を `status` が running と言う。
    def test_run_status_honours_the_override
      daemon = create(pid: Process.pid)
      daemon.define_singleton_method(:alive_state_of) {|_found| :dead}

      output = capture_stdout {daemon.send(:run_status)}

      assert_match(/is not running/, output)
      assert_not_match(/is running/, output, '身元の否定が届くこと')
    end

    # ⚠ **起動の門にも届くこと (#638)。** 🔴 pid が再利用されているだけなら、
    # 利用側は起動させたい（上流だけ見ると :alive で永久に拒む）。
    def test_abort_if_running_honours_the_override
      daemon = create(pid: Process.pid)
      daemon.define_singleton_method(:alive_state_of) {|_found| :dead}

      assert_nothing_raised(SystemExit) {daemon.send(:abort_if_running!)}
    end

    # 🔴🔴 **`exec` が落ちても成功と同じ 1 行しか出ていなかった (#637)。**
    #
    # ⚠⚠ `start` は `info` を出してから `exec` するので、**コマンドのパスが変わった**
    # ときでもログは成功時と同一だった。🔴 `restart` の子は stderr が `/dev/null`。
    def test_run_start_reports_a_failed_exec
      daemon = FailingStub.new({application: 'GinsengDaemonTest', working_dir: @dir})
      FileUtils.rm_f(daemon.pid_file)

      output = fail_to_start(daemon)

      assert_equal('start failed', daemon.logs.last.last[:reason])
      assert_equal('Errno::ENOENT', daemon.logs.last.last[:error])
      assert_not_empty(output)
    end

    # 🔴🔴 **`start` の行にも伏せた形を出す (#702)。** `exec` は `CommandLine#log_exec` を
    # 通らないので、`secrets` も引数の URL のマスクも効かず、常駐のコマンド行が素のまま出ていた。
    # ⚠ `exec` に渡すのは**伏せていない**コマンド行（伏せたもので起動しない）。
    def test_start_logs_the_masked_command
      daemon = SecretStub.new({application: 'GinsengDaemonTest', working_dir: @dir})
      daemon.start
      logged = daemon.logs.find {|_, entry| entry.is_a?(Hash) && entry[:message] == 'start'}.last

      assert_not_include(logged[:command], 's3cret')
      assert_not_include(logged[:command], 'QUERYTOKEN')
      assert_include(daemon.exec_args.first, 's3cret')
      assert_equal(1, daemon.command_calls, 'command は 1 度だけ呼ぶ')
    end

    # ⚠ **起動できていない pid ファイルを残さない (#637)。**
    def test_run_start_removes_the_pid_file_after_a_failed_exec
      daemon = FailingStub.new({application: 'GinsengDaemonTest', working_dir: @dir})
      FileUtils.rm_f(daemon.pid_file)

      fail_to_start(daemon)

      assert_false(File.exist?(daemon.pid_file))
    end

    # 🔴 **`exec` しない常駐も、TERM / INT の 1 回で終わること (#787)。** 既定の `stop` は自分の
    # グループへ TERM を送るので、自分の受け手が繰り返し走り、KILL するまで終わらなかった。
    # ⚠ グループの子にも TERM が届くこと（子が残ると、パイプが閉じずに締切で落ちる）。
    def test_in_process_daemon_stops_on_a_signal
      ['TERM', 'INT'].each do |signal|
        output, status = run_in_process_daemon('daemon.send(:run_start)') {|pid| Process.kill(signal, pid)}

        assert_equal(1, output.scan('stopping').size, "#{signal}: #{output}")
        assert_equal(0, status.exitstatus, "#{signal}: #{status.inspect}")
        assert_empty(Dir.glob(File.join(@dir, 'tmp/pids/*.pid')), "#{signal}: pid ファイルを残さないこと")
      end
    end

    # ⚠ 受け手の外から呼ばれた `stop` は、従来どおり自分も TERM で終わる。
    def test_stop_outside_the_handler_terminates_itself
      output, status = run_in_process_daemon('daemon.start') {|pid| Process.kill('USR1', pid)}

      assert_equal(1, output.scan('stopping').size, output)
      assert_equal(Signal.list['TERM'], status.termsig, status.inspect)
    end

    # `exec` しない常駐を別のプロセスグループで動かし、準備ができたらブロックを呼ぶ。
    # 出力（グループの全員が終わるまで読む）と終了状態を返す。⚠ 止まらなければ KILL して落とす。
    # ⚠ `stop` の中で起こした子も TERM で終わること（受け手を `'IGNORE'` にすると、子が無視を引き継ぐ）。
    def run_in_process_daemon(launch)
      script = <<~RUBY
        require 'ginseng'
        class InProcessDaemon < Ginseng::Daemon
          def start(_args = [])
            trap('USR1') {stop}
            spawn('sleep', '60')
            STDOUT.syswrite("ready\n")
            sleep
          end

          def stop
            STDOUT.syswrite("stopping\n")
            super
            child = spawn('sleep', '60')
            Process.kill('TERM', child)
            Process.wait(child)
          end
        end
        daemon = InProcessDaemon.new({working_dir: ARGV.first})
        #{launch}
      RUBY
      reader, writer = IO.pipe
      pid = Process.spawn(RbConfig.ruby, '-rbundler/setup', '-I', File.join(Environment.dir, 'lib'),
        '-e', script, @dir, out: writer, pgroup: true)
      writer.close
      Timeout.timeout(20) do
        output = +''
        output << reader.readline until output.end_with?("ready\n")
        yield pid
        output << reader.read
        _, status = Process.wait2(pid)
        pid = nil
        return output, status
      end
    ensure
      reader&.close
      if pid
        Process.kill('KILL', -pid)
        Process.wait(pid)
      end
    end

    # `run_start` をこのプロセスの中で呼び、起動に失敗したときの標準出力を返す。
    #
    # 🔴 **`run_start` が張る TERM / INT の受け手を元に戻す (#733)。** 残すと、以後のテストの途中で
    # TERM が来てもスイートが止まらず、受け手の `exit` がそのテストの失敗として数えられる (#696)。
    def fail_to_start(daemon)
      handlers = ['TERM', 'INT'].to_h {|signal| [signal, trap(signal, 'DEFAULT')]}
      return capture_stdout do
        capture_stderr do
          assert_raise(SystemExit) {daemon.send(:run_start)}
        end
      end
    ensure
      handlers&.each {|signal, handler| trap(signal, handler || 'DEFAULT')}
    end

    # 🔴 **`ESRCH` だけ logger を通っていなかった (#637)。**
    # ⚠⚠ **pid ファイルが在るのに中のプロセスが消えている**は、運用上
    # いちばん知りたい状態。
    def test_run_stop_logs_a_missing_process
      daemon = create(pid: Process.pid, error: Errno::ESRCH)

      capture_stderr {daemon.send(:run_stop)}

      assert_include(daemon.logs.map {|_severity, message| message[:reason]},
        'process was not running')
    end

    # 🔴🔴 **「在るが pid ファイルとして読めるものではない」を「無い」と言わない (#637)。**
    def test_run_stop_reports_an_invalid_pid_file
      daemon = create
      File.write(daemon.pid_file, "ごみ\n")

      output = capture_stderr do
        assert_raise(SystemExit) {daemon.send(:run_stop)}
      end

      assert_match(/is not a valid PID file/, output)
      assert_not_match(/not found/, output, '在るのに「無い」と言わないこと')
      assert_equal('pid file invalid', daemon.logs.last.last[:reason])
    end

    # ⚠ `status` も同じ第 3 の状態を言い分ける (#637)。
    def test_run_status_reports_an_invalid_pid_file
      daemon = create
      File.write(daemon.pid_file, "ごみ\n")

      output = capture_stdout {daemon.send(:run_status)}

      assert_match(/is not a valid PID file/, output)
      assert_not_match(/is not running/, output)
    end

    # 🔴🔴 **「番号は読めたが死んでいる」を「妥当でない」と言わない (#637 の回帰)。**
    #
    # ⚠⚠ ふつうの停止・異常終了のあとは**必ずこの形**（pid ファイルは在り、中の番号は
    # 正しく、プロセスだけ居ない）になる。🔴 ここを `is not a valid PID file` と言うと
    # **いちばん多い状態が毎回「壊れている」に見え**、本物のゴミと区別できなくなる。
    def test_run_status_does_not_call_a_stale_pid_file_invalid
      daemon = create(pid: unused_pid)

      output = capture_stdout {daemon.send(:run_status)}

      assert_match(/is not running/, output)
      assert_not_match(/is not a valid PID file/, output, '古いだけのものを壊れていると言わないこと')
      assert_match(/stale/, output, '置かれたままであることは伝えること')
    end

    # ⚠ `start` も同じ (#637)。🔴 従来は `Could not acquire`（`error: nil`）だけだった。
    def test_write_pid_reports_an_invalid_pid_file
      daemon = create
      File.mkfifo(daemon.pid_file)

      Timeout.timeout(5) do
        assert_raise(SystemExit) {daemon.send(:write_pid)}
      end

      assert_equal('pid file invalid', daemon.logs.last.last[:reason])
    end

    # 🔴🔴 **`remove_pid` の失敗が完全に無音だった (#637)。**
    # ⚠⚠ stdout / stderr / ログすべて空で exit 0 — 「stop は成功」に見えて pid
    # ファイルが残る。🔴 その間に pid が再利用されると、`already running (PID N)` が
    # 無関係のプロセスを指す。
    def test_run_stop_logs_a_pid_file_left_behind
      daemon = create(pid: Process.pid)
      original = stub_read_error(daemon, Errno::EIO, on: 2)

      capture_stderr {daemon.send(:run_stop)}

      assert_include(daemon.logs.map {|_severity, message| message[:message]},
        'pid file left behind')
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **もう無いなら黙る (#637 Codex P2)。**
    #
    # ⚠⚠ 相手の trap が先に自分の pid ファイルを消すので、止める側が見るときには
    # 無くなっていることがある — 🔴 **これは正常な停止なので、鳴ると誤報になる**。
    def test_run_stop_is_quiet_when_the_pid_file_is_already_gone
      daemon = create(pid: Process.pid)
      daemon.define_singleton_method(:send_signal) do |signal, pid|
        FileUtils.rm_f(pid_file)
        next super(signal, pid)
      end

      capture_stderr {daemon.send(:run_stop)}

      assert_not_include(daemon.logs.map {|_severity, message| message[:message]},
        'pid file left behind')
    end

    # ⚠ **後継が取り直した形では黙る (#532 / #637)。**
    # 🔴🔴 ここで警報を出すと、**正常な交代のたびに鳴る**。
    def test_run_stop_is_quiet_when_a_successor_took_over
      daemon = create(pid: Process.pid)
      successor = Process.ppid
      daemon.define_singleton_method(:send_signal) do |signal, pid|
        File.write(pid_file, successor.to_s)
        next super(signal, pid)
      end

      capture_stderr {daemon.send(:run_stop)}

      assert_not_include(daemon.logs.map {|_severity, message| message[:message]},
        'pid file left behind')
      assert_equal(successor, daemon.pid, '後継の pid ファイルを消さないこと')
    end

    # 🔴 **通常ファイルでないものを黙って置き換えない (#637 / #643)。**
    #
    # ⚠ `rename` は名前を差し替えるだけなので壊れはしないが、この位置に FIFO や
    # ディレクトリが置かれる正当な形が無い。🔴 無音だと、最後に出るのは
    # `Could not acquire PID file` だけになる。
    def test_write_pid_refuses_a_non_regular_pid_file
      daemon = create
      File.mkfifo(daemon.pid_file)

      output = capture_stderr do
        Timeout.timeout(5) {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      end

      assert_match(/exists but is not a valid PID file \(fifo\)/, output)
      # ⚠ **1 行だけ残す**（warn と error の二重にしない。種類は本文に入れる）。
      assert_equal([[:error, 'pid file invalid']],
        daemon.logs.map {|severity, message| [severity, message[:reason]]})
      assert_equal('fifo', File.lstat(daemon.pid_file).ftype, '置き換えないこと')

      File.unlink(daemon.pid_file)
      Dir.mkdir(daemon.pid_file)

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_true(File.directory?(daemon.pid_file))
    end

    # ⚠ **番号が無いときに "exists" と言わない (#637)。**
    # 🔴 2 つの読み取りの間に現れて消えた形もここへ来る。
    def test_run_status_does_not_claim_a_missing_pid_file_exists
      daemon = create
      daemon.define_singleton_method(:alive_state) {:unknown}

      output = capture_stdout {daemon.send(:run_status)}

      assert_match(/state is unknown/, output)
      assert_not_match(/exists/, output)
    end

    # 🔴🔴 **子の起動失敗を exit 0 で返さない (#630)。**
    #
    # ⚠⚠ 子は stdout / stderr を `/dev/null` へ付け替えているので、**親が見なければ
    # 監視・デプロイのスクリプトからは「再起動は成功」に見える**。
    #
    # 🔴🔴 **このテストが通っているのは `run_start` まで届いたからではない
    # （リリース前レビューの黄）。** ⚠⚠ `capture_stderr` が `$stderr` を `StringIO` へ
    # 差し替えるので、子の `$stderr.reopen(File::NULL, 'w')` が `Errno::EACCES` で落ちる。
    # ⚠ **固定しているのは「子が非ゼロで終われば親が `not restarted` を出して exit 1
    # する」だけ** — `write_pid` / `exec` / 失敗時の後始末は restart 経路では通らない。
    def test_run_restart_reports_a_child_that_did_not_stay_up
      daemon = create

      output = capture_stderr do
        assert_raise(SystemExit) {daemon.send(:run_restart)}
      end

      assert_match(/did not stay up/, output)
      assert_equal('not restarted', daemon.logs.last.last[:message])
      assert_equal('child exited', daemon.logs.last.last[:reason])
    end

    # ⚠ **生きていれば猶予を使い切って真を返す (#630)。**
    # 🔴 こちらを本番の猶予（3 秒）で測るとテストがその分止まるので、**短く渡す**。
    def test_await_child_waits_out_the_grace_period
      daemon = create
      child = fork {sleep 5}

      begin
        assert_true(daemon.send(:await_child, child, 0.3))
      ensure
        Process.kill('TERM', child)
        Process.waitpid(child)
      end
    end

    # 🔴🔴 **猶予の終わり際に落ちた子を見落とさない (#630 Codex P2)。**
    #
    # ⚠⚠ 最後の `sleep` のあいだに落ちると、ループの条件が偽になって
    # **見ないまま成功と答えてしまう**。⚠ 猶予 0 秒（ループを 1 回も回さない）で測る。
    def test_await_child_checks_once_more_at_the_deadline
      daemon = create
      child = fork {exit 1}
      sleep 0.5

      assert_false(daemon.send(:await_child, child, 0), '締め切りでもう一度見ること')
    end

    # ⚠ **落ちたことを見たら即座に戻る**（猶予を使い切らない）。
    def test_await_child_returns_false_as_soon_as_the_child_exits
      daemon = create
      child = fork {exit 1}
      started = Time.now

      assert_false(daemon.send(:await_child, child, 5))
      assert_operator(Time.now - started, :<, 5, '猶予を使い切らないこと')
    end

    def test_run_stop_sends_term_and_removes_pid
      daemon = create(pid: Process.pid)
      daemon.send(:run_stop)

      assert_equal([['TERM', Process.pid]], daemon.signals)
      assert_false(File.exist?(daemon.pid_file))
    end

    # 既に居ないなら pid ファイルは消してよい（従来どおり）。
    def test_run_stop_removes_pid_when_process_is_gone
      daemon = create(pid: Process.pid, error: Errno::ESRCH)
      daemon.send(:run_stop)

      assert_false(File.exist?(daemon.pid_file))
    end

    # ⚠⚠ **本件の芯** (#509)。触れなかったときに pid ファイルを消さない。
    # 消すと生きたままのプロセスが辿れなくなり、次の start が 2 本目を立てる。
    def test_run_stop_keeps_pid_on_eperm
      daemon = create(pid: Process.pid, error: Errno::EPERM)

      assert_raise(SystemExit) {daemon.send(:run_stop)}
      # ⚠ assert_path_exists は Minitest のもので test-unit には無い。
      # cop は ginseng-style の正本で切ってあるので、行内の disable は要らない (#535)。
      assert(File.exist?(daemon.pid_file))
      assert_equal(Process.pid, daemon.pid)
    end

    # 🔴🔴 **`stop` も身元を見る (#673)。** ⚠⚠ 利用側が「うちの常駐ではない」と答えた
    # 番号へは TERM を送らず、古い pid ファイルだけ片付ける。
    def test_run_stop_does_not_signal_a_foreign_process
      daemon = create(pid: Process.pid)
      daemon.define_singleton_method(:alive_state_of) {|_found| :dead}

      stderr = capture_stderr {daemon.send(:run_stop)}

      assert_empty(daemon.signals)
      assert_false(File.exist?(daemon.pid_file))
      assert_match(/PID #{Process.pid} is not /, stderr)
      entry = daemon.logs.map(&:last).find {|message| message[:reason] == 'pid file points to another process'}

      assert_equal(Process.pid, entry[:pid])
    end

    # 🔴🔴 **上書き側が例外を上げたら、送らずに止める (#756)。** 確かめられないので。
    # ⚠⚠ `Errno::ESRCH` を漏らすと `run_stop` の rescue が「既に居ない」と取り違え、
    # **TERM を送らないまま pid ファイルを消す**（リリース前レビュー）。⚠ pid ファイルは残す。
    def test_run_stop_does_not_signal_when_the_override_raises
      [Errno::ESRCH, RuntimeError].each do |error|
        daemon = create(pid: Process.pid)
        daemon.define_singleton_method(:alive_state_of) {|_found| raise error}

        stderr = capture_stderr {assert_raise(SystemExit) {daemon.send(:run_stop)}}

        assert_empty(daemon.signals, error.name)
        assert_equal(Process.pid, daemon.pid, error.name)
        assert_match(/PID '#{Process.pid}' could not be identified/, stderr)
        assert_equal(['identity check failed', 'identity unavailable'],
          daemon.logs.map {|_severity, message| message[:reason]}, error.name)
      end
    end

    # 🔴🔴 **`process_pattern` を宣言していて、コマンド行が読めないなら送らない (#756)。**
    # ⚠⚠ 起動の側（`alive_state_of`）は従来どおり「うちの常駐」と答える — 二重起動を避ける。
    def test_run_stop_does_not_signal_when_the_identity_is_unavailable
      {'' => 'command line empty', '[ruby]' => 'command line unreadable',
       '[kworker/0:1-events]' => 'command line unreadable'}.each do |line, reason|
        daemon = identified(/exp_daemon\.rb start/, line)
        File.write(daemon.pid_file, Process.pid.to_s)

        assert_equal(:alive, daemon.alive_state_of(Process.pid), line)
        stderr = capture_stderr {assert_raise(SystemExit) {daemon.send(:run_stop)}}

        assert_empty(daemon.signals, line)
        assert_equal(Process.pid, daemon.pid, line)
        assert_match(/could not be identified \(check process_pattern, or `ps -ww -o command= -p #{Process.pid}`\)\. Not stopping /, stderr)
        assert_equal([:error, 'not stopped', 'identity unavailable'],
          daemon.logs.last.then {|severity, message| [severity, message[:message], message[:reason]]},
          line)
        # 🔴 **番号と種類は、その前の行に残る**（`abort_stop!` の行には無い。リリース前レビュー）。
        assert_include(daemon.logs, [:warn, {
          daemon: daemon.app_name, version: daemon.package_class.version,
          message: 'process identity unavailable', pid: Process.pid, reason:
        }], line)
      end
    end

    # 🔴 **読めない姿にパターンが一致しても、確かめられない側に置く (#758 Codex P2)。**
    def test_run_stop_does_not_trust_a_pattern_that_matches_an_unreadable_line
      [[/\[ruby\]|exp_daemon/, '[ruby]'], [/|exp_daemon/, ''], [/.*/, '[kworker/0:1]']].each do |pattern, line|
        daemon = identified(pattern, line)
        File.write(daemon.pid_file, Process.pid.to_s)

        capture_stderr {assert_raise(SystemExit) {daemon.send(:run_stop)}}

        assert_empty(daemon.signals, line)
        assert_equal('identity unavailable', daemon.logs.last.last[:reason], line)
      end
    end

    # ⚠ **ゾンビは送って片付ける（リリース前レビュー）。** TERM は効かず、回収されるまで番号は
    # 再利用されない。🔴 止めたままだと、回収されるまで `start` も `stop` も通らない。
    def test_run_stop_cleans_up_a_zombie
      daemon = identified(/exp_daemon\.rb start/, '[ruby] <defunct>')
      File.write(daemon.pid_file, Process.pid.to_s)

      daemon.send(:run_stop)

      assert_equal([['TERM', Process.pid]], daemon.signals)
      assert_false(File.exist?(daemon.pid_file))
      # ⚠ 起動の側は従来どおり生きている扱い。
      assert_equal(:alive, daemon.alive_state_of(Process.pid))
    end

    # 🔴 **確かめている途中で居なくなったら、従来どおり片付けて正常終了（リリース前レビュー）。**
    # `ps` は居ない番号に空を返すので、⚠⚠ 自分で終わりかけた常駐への `stop` が exit 1 で
    # pid ファイルを残していた。
    def test_run_stop_cleans_up_when_the_process_exits_during_the_check
      child = fork {sleep 60}
      daemon = identified(/exp_daemon\.rb start/, nil)
      daemon.define_singleton_method(:process_command_line) do |found|
        Process.kill('KILL', found)
        Process.wait(found)
        ''
      end
      File.write(daemon.pid_file, child.to_s)

      assert_nothing_raised {capture_stderr {daemon.send(:run_stop)}}
      assert_false(File.exist?(daemon.pid_file))
      child = nil
    ensure
      if child
        Process.kill('KILL', child) rescue nil
        Process.wait(child) rescue nil
      end
    end

    # ⚠ **宣言が読めない（例外・`Regexp` でない）も「確かめられない」 (#756)。**
    def test_run_stop_does_not_signal_when_the_pattern_is_unusable
      [-> {raise 'no config'}, -> {'exp_daemon.rb start'}].each do |pattern|
        daemon = identified(nil, 'ruby bin/exp_daemon.rb start')
        daemon.define_singleton_method(:process_pattern, &pattern)
        File.write(daemon.pid_file, Process.pid.to_s)

        capture_stderr {assert_raise(SystemExit) {daemon.send(:run_stop)}}

        assert_empty(daemon.signals)
        assert_equal(Process.pid, daemon.pid)
        # ⚠ どの出口で止まったかまで見る（別の `abort_stop!` でも上の 2 つは成り立つ）。
        assert_equal('identity unavailable', daemon.logs.last.last[:reason])
      end
    end

    # ⚠ 一致すれば、従来どおり送って消す。
    def test_run_stop_signals_a_process_that_matches_the_pattern
      daemon = identified(/exp_daemon\.rb start/, 'ruby bin/exp_daemon.rb start')
      File.write(daemon.pid_file, Process.pid.to_s)

      daemon.send(:run_stop)

      assert_equal([['TERM', Process.pid]], daemon.signals)
      assert_false(File.exist?(daemon.pid_file))
    end

    # 🔴 **`exec` の最中の一瞬で止まらない (#756)。** 読めないときは数回だけ読み直す。
    def test_run_stop_reads_the_command_line_again_while_it_is_unreadable
      daemon = identified(/exp_daemon\.rb start/, nil)
      lines = ['[ruby]', '', 'ruby bin/exp_daemon.rb start']
      daemon.define_singleton_method(:process_command_line) {|_found| lines.shift || 'unexpected'}
      File.write(daemon.pid_file, Process.pid.to_s)

      daemon.send(:run_stop)

      assert_equal([['TERM', Process.pid]], daemon.signals)
      assert_empty(lines)
    end

    # ⚠ 読み直しは有限。⚠⚠ ゾンビなど、読み直しても変わらないものは何度でも同じ。
    def test_identity_read_attempts_are_bounded
      daemon = identified(/exp_daemon/, nil)
      asked = 0
      daemon.define_singleton_method(:process_command_line) {|_found| (asked += 1) && '[ruby]'}

      assert_equal(:unknown, daemon.send(:identity_state, Process.pid))
      assert_equal(3, asked)
    end

    # ⚠⚠ **前の判断の「確かめられない」を持ち越さない (#756)。** `alive_state_of` を
    # `super` 無しで上書きしている利用側では、身元は訊かれない＝従来どおり送る。
    def test_run_stop_does_not_reuse_an_earlier_identity_answer
      daemon = identified(/exp_daemon/, '')
      File.write(daemon.pid_file, Process.pid.to_s)

      assert_equal(:alive, daemon.alive_state_of(Process.pid))
      daemon.define_singleton_method(:alive_state_of) {|_found| :alive}
      daemon.send(:run_stop)

      assert_equal([['TERM', Process.pid]], daemon.signals)
    end

    # ⚠ 利用側が「うちの常駐」と答えたなら、従来どおり止める。
    def test_run_stop_signals_a_process_the_override_accepts
      daemon = create(pid: Process.pid)
      daemon.define_singleton_method(:alive_state_of) {|_found| :alive}

      daemon.send(:run_stop)

      assert_equal([['TERM', Process.pid]], daemon.signals)
      assert_false(File.exist?(daemon.pid_file))
    end

    # ⚠ **:unknown（触れない）は止めにいく側のまま** — `EPERM` の経路で pid ファイルを残す (#509)。
    def test_run_stop_still_tries_when_the_override_is_unsure
      daemon = create(pid: Process.pid, error: Errno::EPERM)
      daemon.define_singleton_method(:alive_state_of) {|_found| :unknown}

      assert_raise(SystemExit) {capture_stderr {daemon.send(:run_stop)}}
      assert_equal([['TERM', Process.pid]], daemon.signals)
      assert(File.exist?(daemon.pid_file))
    end

    # ⚠⚠ **宣言が無ければ、身元は見ない (#676)。** 🔴 既定のふるまいを変えない —
    # `ps` を呼ばないことまで固定する。
    def test_alive_state_of_ignores_identity_without_a_pattern
      daemon = create
      asked = []
      daemon.define_singleton_method(:process_command_line) {|found| asked.push(found) && ''}

      assert_equal(:alive, daemon.alive_state_of(Process.pid))
      assert_empty(asked)
    end

    # 🔴 **生きていても、コマンド行が一致しなければ :dead (#676)。** pid の再利用。
    def test_alive_state_of_tells_a_reused_pid
      daemon = identified(/exp_daemon\.rb start/, 'sidekiq 8.0 other [0 of 5 busy]')

      assert_equal(:dead, daemon.alive_state_of(Process.pid))
      # ⚠⚠ **他人と答えたことを残す。** `start` はこのあと黙って pid ファイルを奪う。
      # 🔴 コマンド行は載せない（他人の引数は資格情報を含みうる）。
      assert_equal([[:warn, {
        daemon: daemon.app_name, version: daemon.package_class.version,
        message: 'process identity mismatch', pid: Process.pid
      }]], daemon.logs)
    end

    # 🔴🔴 **`Regexp` でない宣言は「分からない」へ倒す (#676)。** ⚠⚠ `String#match?` は
    # 引数の側を正規表現にするので、流すと本物の常駐が他人になる（＝ 2 本目が立つ）。
    def test_alive_state_of_stays_alive_when_the_pattern_is_not_a_regexp
      ['exp_daemon.rb start', '', :exp_daemon, true, [/exp_daemon/]].each do |pattern|
        daemon = identified(pattern, 'ruby bin/exp_daemon.rb start')

        assert_equal(:alive, daemon.alive_state_of(Process.pid), pattern.inspect)
        assert_equal([:error, 'process identity unavailable'],
          [daemon.logs.last.first, daemon.logs.last.last[:message]], pattern.inspect)
      end
    end

    # ⚠⚠ **宣言の中の例外も「分からない」へ倒す。** 🔴 外へ抜けると、`status` /
    # `restart` がログ無しで落ちる。
    def test_alive_state_of_stays_alive_when_the_pattern_raises
      daemon = identified(nil, 'ruby bin/exp_daemon.rb start')
      daemon.define_singleton_method(:process_pattern) {raise 'no config'}

      assert_equal(:alive, daemon.alive_state_of(Process.pid))
      assert_equal([:error, 'process identity unavailable'],
        [daemon.logs.last.first, daemon.logs.last.last[:message]])
    end

    # 🔴 **触れない番号（:unknown）は `ps` へ回さない (#510)。** ⚠⚠ 回すと、不一致で
    # :dead に化け、生きている常駐の上に 2 本目を立てうる。
    def test_alive_state_of_does_not_ask_ps_about_an_untouchable_pid
      daemon = identified(/exp_daemon/, nil)
      asked = []
      daemon.define_singleton_method(:process_command_line) {|found| asked.push(found) && ''}
      original = Process.method(:alive_state)
      Process.define_singleton_method(:alive_state) {|_pid| :unknown}

      assert_equal(:unknown, daemon.alive_state_of(Process.pid))
      assert_empty(asked)
    ensure
      Process.define_singleton_method(:alive_state, original) if original
    end

    def test_alive_state_of_accepts_a_matching_process
      daemon = identified(/exp_daemon\.rb start/, 'ruby bin/exp_daemon.rb start')

      assert_equal(:alive, daemon.alive_state_of(Process.pid))
    end

    # ⚠⚠ **分からないときは、うちの常駐として扱う (#676)。** 🔴 :dead と誤ると
    # `start` が 2 本目を立てる。
    def test_alive_state_of_stays_alive_when_the_command_line_is_unavailable
      daemon = identified(/exp_daemon/, '')

      assert_equal(:alive, daemon.alive_state_of(Process.pid))

      daemon = identified(/exp_daemon/, nil)
      daemon.define_singleton_method(:process_command_line) {|_found| raise Errno::ENOENT, 'ps'}

      assert_equal(:alive, daemon.alive_state_of(Process.pid))
      assert_include(daemon.logs.map {|_severity, message| message[:message]},
        'process identity unavailable')
    end

    # 🔴🔴 **`exec` の最中の姿（`[ruby]`）を、他人と答えない (#676)。** ⚠⚠ コマンド行が
    # 一瞬だけ空になる間、`ps` は空行ではなく `[プロセス名]` を返す。🔴 ここを不一致に
    # 数えると、起動中の本物に `stop` が重なったとき TERM を送らずに pid ファイルを消す。
    def test_alive_state_of_stays_alive_while_the_command_line_is_unreadable
      ['[ruby]', '[sh]', '[ruby] <defunct>', '[kworker/0:1-events]'].each do |line|
        daemon = identified(/exp_daemon\.rb start/, line)

        assert_equal(:alive, daemon.alive_state_of(Process.pid), line)
        # ⚠ 読めなかったことは番号つきで残す（ゾンビは除く）(#756 リリース前レビュー)。
        expected = line.end_with?('<defunct>') ? [] : ['process identity unavailable']

        assert_equal(expected, daemon.logs.map {|_severity, message| message[:message]}, line)
      end
      # ⚠ 角括弧で始まるだけの、読めている行は別（不一致なら他人）。
      daemon = identified(/exp_daemon\.rb start/, '[ruby] bin/other.rb start')

      assert_equal(:dead, daemon.alive_state_of(Process.pid))
    end

    # ⚠ 居ない番号には `ps` を撃たない（素の生死が先）。
    def test_alive_state_of_does_not_ask_ps_about_a_dead_pid
      daemon = identified(/exp_daemon/, nil)
      asked = []
      daemon.define_singleton_method(:process_command_line) {|found| asked.push(found) && ''}
      child = fork {exit!(0)}
      Process.wait(child)

      assert_equal(:dead, daemon.alive_state_of(child))
      assert_empty(asked)
    end

    # ⚠ **本物の `ps` で、自分のコマンド行が取れる**（Linux / FreeBSD / macOS で同じ書式）。
    def test_process_command_line_reads_the_real_process
      line = create.send(:process_command_line, Process.pid)

      assert_match(/ruby|rake/, line)
      assert_empty(create.send(:process_command_line, (2**22) + 12_345))
    end

    # 🔴🔴 **本物の `ps` の行が、引数の末尾まで取れて、照合まで繋がる (#676)。**
    #
    # ⚠⚠ ほかのテストは `process_command_line` を差し替えているので、`ps` の引数を
    # 壊しても落ちない — `-ww` を外す（幅で切られる）・`command=` を `comm=` にする
    # （引数が落ちる）・`=` を外す（見出しが付く）は、どれも**全部の常駐を他人にする**。
    # ⚠ 幅は `COLUMNS` で狭める（端末が無いと `ps` は幅を環境変数から取る）。
    def test_real_ps_line_reaches_the_pattern_untruncated
      marker = "exp-marker-#{'x' * 300}-end"
      child = Process.spawn(RbConfig.ruby, '-e', 'sleep 60', '--', marker, out: File::NULL)
      columns = ENV.fetch('COLUMNS', nil)
      ENV['COLUMNS'] = '20'
      daemon = create
      line = daemon.send(:process_command_line, child)

      assert_match(/\A\S*ruby\S* -e sleep 60 -- #{marker}\z/, line)

      daemon.define_singleton_method(:process_pattern) {/ -- #{marker}\z/}

      assert_equal(:alive, daemon.alive_state_of(child))

      daemon.define_singleton_method(:process_pattern) {/ -- #{marker}-other\z/}

      assert_equal(:dead, daemon.alive_state_of(child))
    ensure
      ENV['COLUMNS'] = columns
      if child
        Process.kill('KILL', child)
        Process.wait(child)
      end
    end

    # 🔴🔴 **返らない `ps` を待ち続けない (#699)。** 「分からない」へ倒し、`ps` も残さない。
    # ⚠ 出力を閉じてから居座る形も見る（出力を読み終えたあとの待ちにも締切が要る）。
    def test_identity_gives_up_on_a_hanging_ps
      ['exec sleep 60', 'exec >&-; exec sleep 60'].each do |body|
        with_fake_ps(body) do |dir|
          daemon = identified(/exp_daemon/, nil)
          daemon.define_singleton_method(:ps_timeout) {1}
          File.write(daemon.pid_file, Process.pid.to_s)
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

          assert_equal(:alive, daemon.alive_state_of(Process.pid), body)
          assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5, body)
          severity, message = daemon.logs.last

          assert_equal([:error, 'process identity unavailable', Process.pid],
            [severity, message[:message], message[:pid]], body)
          assert_kind_of(Timeout::Error, message[:error], body)
          pids = File.readlines(File.join(dir, 'pids')).map(&:to_i)

          # ⚠ 1 回で諦める（読み直すと、その回数だけ待つ）。
          assert_equal(1, pids.size, body)
          assert_true(gone?(pids.first), body)

          capture_stderr {assert_raise(SystemExit) {daemon.send(:run_stop)}}

          assert_empty(daemon.signals, body)
          assert_equal(Process.pid, daemon.pid, body)
        end
      end
    end

    # ⚠ 締切の内なら、遅い `ps` の答えも使う。
    def test_identity_waits_for_a_slow_ps
      with_fake_ps('sleep 0.3; echo "ruby bin/exp_daemon.rb start"') do
        daemon = identified(/exp_daemon\.rb start/, nil)

        assert_equal(:match, daemon.send(:identity_state, Process.pid))
        assert_empty(daemon.logs)
        assert_equal(5, daemon.send(:ps_timeout))
      end
    end

    # 🔴 **叩く側のロケールで、答えを変えない (#699)。** `C` では、非 ASCII のパスを持つ本物を
    # 他人と答えていた。⚠ パスのラベルも UTF-8 でなくなるので、別のプロセスで丸ごと測る。
    def test_identity_does_not_depend_on_the_locale
      script = <<~'RUBY'
        require 'ginseng'
        path = ARGV.first
        child = Process.spawn(RbConfig.ruby, '-e', 'sleep 60', '--', path, out: File::NULL, err: File::NULL)
        daemon = Ginseng::Daemon.new
        daemon.define_singleton_method(:process_pattern) {exec_pattern(path)}
        puts daemon.send(:identity_state, child)
        daemon.define_singleton_method(:process_pattern) {exec_pattern("#{path}.bak")}
        puts daemon.send(:identity_state, child)
        Process.kill('KILL', child)
        Process.wait(child)
      RUBY
      ['C', 'C.UTF-8'].each do |locale|
        out, status = Open3.capture2e({'LC_ALL' => locale}, RbConfig.ruby, '-I', File.join(Environment.dir, 'lib'),
          '-e', script, '/tmp/キュア/設定.rb')

        assert_predicate(status, :success?, out)
        assert_equal(['match', 'mismatch'], out.lines.map(&:chomp).last(2), "#{locale}: #{out}")
      end
    end

    # ⚠ 起動スクリプトの側も、ラベルに依らず当たる (#699)。
    def test_launcher_pattern_accepts_any_label
      line = 'ruby bin/キュア_daemon.rb start'
      [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].each do |encoding|
        pattern = create.launcher_pattern((+'キュア_daemon.rb').force_encoding(encoding))

        assert_match(pattern, line, encoding.to_s)
      end
    end

    # 🔴 **`nil` を黙って通さない (#699)。** 通すと本物を他人と答え、`start` が 2 本目を立てる。
    def test_launcher_pattern_with_nil_is_not_a_mismatch
      daemon = identified(nil, 'ruby bin/exp_daemon.rb start')
      daemon.define_singleton_method(:process_pattern) {launcher_pattern(nil)}

      assert_equal(:alive, daemon.alive_state_of(Process.pid))
      assert_equal([[:error, 'process identity unavailable']],
        daemon.logs.map {|severity, message| [severity, message[:message]]})
    end

    # 🔴🔴 **`ps` の出力を最後まで読む (#699)。** ⚠⚠ 途中で切ると、本物を他人と答える
    # （`start` が 2 本目を立てる）。⚠ ラベルも見る — BINARY だと非 ASCII のパターンで落ちる。
    def test_process_command_line_reads_ps_to_the_end
      with_fake_ps('printf "ruby bin/"; sleep 0.3; echo "exp_daemon.rb start"') do
        line = create.send(:process_command_line, Process.pid)

        assert_equal('ruby bin/exp_daemon.rb start', line)
        assert_equal(Encoding::UTF_8, line.encoding)
      end
    end

    # ⚠ 途切れずに出し続ける `ps` でも、締切で抜ける。
    def test_read_ps_gives_up_on_endless_output
      reads = 0
      reader = Object.new
      reader.define_singleton_method(:wait_readable) {|_timeout| self}
      reader.define_singleton_method(:readpartial) do |_size|
        raise EOFError if (reads += 1) > 1000
        sleep(0.001)
        'x'
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.05

      assert_raise(Timeout::Error) {create.send(:read_ps, reader, deadline)}
    end

    # 🔴 **`ps` の失敗を黙って通さない (#699)。** ⚠ 居ない番号の非 0 は失敗に数えない。
    def test_identity_reports_a_failing_ps
      {'exit 3' => 'ps failed (exit 3)', 'kill -KILL $$' => 'ps failed (signal 9)'}.each do |body, expected|
        with_fake_ps(body) do
          daemon = identified(/exp_daemon/, nil)

          assert_equal(:alive, daemon.alive_state_of(Process.pid), body)
          assert_equal([[:error, expected]],
            daemon.logs.map {|severity, message| [severity, message[:error].message]}, body)
          assert_empty(daemon.send(:process_command_line, (2**22) + 12_345), body)
        end
      end
    end

    # 🔴 **宣言だけで `start` と `stop` の両方に効く (#676 / #673)。**
    def test_process_pattern_reaches_start_and_stop
      daemon = identified(/exp_daemon\.rb start/, 'puma 7.0 (tcp://0.0.0.0:3000) [mastodon]')
      File.write(daemon.pid_file, Process.pid.to_s)

      assert_nothing_raised {capture_stderr {daemon.send(:abort_if_running!)}}
      capture_stderr {daemon.send(:run_stop)}

      assert_empty(daemon.signals)
      assert_false(File.exist?(daemon.pid_file))
    end

    # ⚠⚠ **スクリプト名だけの部分一致にしない (#676)。** `stop` や編集中のエディタを
    # 「うちの常駐」と答えると、`stop` がそこへ TERM を送る。
    def test_launcher_pattern
      pattern = create.launcher_pattern('exp_daemon.rb')

      assert_match(pattern, 'ruby bin/exp_daemon.rb start')
      assert_match(pattern, '/usr/local/bin/ruby /srv/app/bin/exp_daemon.rb restart')
      assert_match(pattern, 'exp_daemon.rb start --foo')
      assert_no_match(pattern, 'ruby bin/exp_daemon.rb stop')
      assert_no_match(pattern, 'vim bin/exp_daemon.rb')
      assert_no_match(pattern, 'ruby bin/other_exp_daemon.rb start')
      assert_no_match(pattern, 'ruby bin/exp_daemon.rb starting')
      assert_no_match(pattern, 'ruby bin/exp_daemonXrb start')
    end

    # ⚠ **引数は末尾まで一致させる**（`<path>.bak` や別のチェックアウトを拾わない）。
    def test_exec_pattern
      pattern = create.exec_pattern('puma', '--config', '/srv/app/config/puma.rb')

      assert_match(pattern, 'ruby /srv/app/vendor/bin/puma --config /srv/app/config/puma.rb')
      assert_match(pattern, 'puma --config /srv/app/config/puma.rb --quiet')
      assert_no_match(pattern, 'puma --config /srv/app/config/puma.rb.bak')
      assert_no_match(pattern, 'puma --config /srv/app-old/config/puma.rb')
      assert_no_match(pattern, 'notpuma --config /srv/app/config/puma.rb')
    end

    def test_run_stop_exits_without_pid_file
      assert_raise(SystemExit) {create.send(:run_stop)}
    end

    # 🔴 **後継の pid ファイルを消さないこと (#532)。**
    #
    # 相手が TERM を先に処理して自分の trap で pid ファイルを消し、supervisor が
    # 後継を起動して**新しい pid を書いた**あとに、こちらの remove_pid が走ると、
    # **後継の pid ファイルが消える**。⚠⚠ 後継はどの pid ファイルからも辿れなく
    # なり、次の start が 2 本目を立てる（#509 と同じ結末の、別のレース）。
    def test_run_stop_keeps_pid_of_successor
      daemon = create(pid: unused_pid)
      successor = Process.pid
      # send_signal の中で「相手が消して後継が書き直した」状態を作る。
      daemon.define_singleton_method(:send_signal) do |_signal, _pid|
        File.write(pid_file, successor.to_s)
      end

      daemon.send(:run_stop)

      assert_equal(successor, daemon.pid, '後継の pid ファイルが残ること')
    end

    # 自分が知っている pid のままなら、従来どおり消す。
    def test_run_stop_removes_own_pid
      daemon = create(pid: unused_pid)

      daemon.send(:run_stop)

      assert_nil(daemon.pid)
      assert_path_not_exist(daemon.pid_file)
    end

    # ⚠⚠ **読む直前に消えても例外にしない (#561)。** 相手の trap が消した直後に
    # `File.read` すると `Errno::ENOENT` になり、🔴 `run_restart` が `run_stop` の
    # 途中で抜けて**止めただけで後継を fork しない**。
    def test_pid_tolerates_concurrent_removal
      daemon = create(pid: unused_pid)
      # 開こうとした瞬間には消えている状況を作る。
      original = stub_read_error(daemon, Errno::ENOENT)

      assert_nil(daemon.pid)
      # ⚠ 「無い」なので :dead。**読めなかった（:unknown）と混ぜない。**
      assert_equal(:dead, daemon.alive_state)
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # ⚠⚠ **本件の芯 (#622)。** pid ファイルが既に在って持ち主が生きているなら、
    # `write_pid` は**上書きせずに終了する**。🔴 上書きすると、先に起動した 1 本が
    # どの pid ファイルからも辿れない孤児になる（start 同士のレースの帰結）。
    def test_write_pid_refuses_when_owner_is_alive
      owner = Process.ppid
      daemon = create(pid: owner)

      assert_raise(SystemExit) {daemon.send(:write_pid)}
      assert_equal(owner, daemon.pid, '先に取った側の pid が残ること')
    end

    # ⚠ **:unknown でも取らない** (#510)。触れないだけで生きている可能性がある。
    # ⚠⚠ **中身を書き替えないこと**まで測る — 奪うと次の start が 2 本目を立てる。
    def test_write_pid_refuses_when_owner_is_unknown
      stale = unused_pid
      daemon = create(pid: stale)
      daemon.define_singleton_method(:alive_state) {:unknown}

      assert_raise(SystemExit) {daemon.send(:write_pid)}
      assert_equal(stale, daemon.pid, 'pid ファイルを奪わないこと')
    end

    # ⚠⚠ **異常終了で残った pid ファイルは置き換えて起動する (#622 / #643)。**
    # 死んでいると断定できた pid ファイルは、一時ファイルの `rename` で置き換える。
    # unlink してから作り直す形は取らない（→ `test_write_pid_never_unlinks`）。
    def test_write_pid_reclaims_dead_pid_file
      daemon = create(pid: unused_pid)

      # ⚠⚠ **`SystemExit` は受けること** — 素で投げさせるとスイート自体が途中で
      # 終わり、🔴 **test-unit は「100% passed」のまま件数だけ減らす**（実測）。
      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # ⚠⚠ **自分が既に取っている pid ファイルで自分を殺さないこと。**
    # 2 度目の呼び出しは自分の pid を読む。`observed_pid == Process.pid` の早期 return が
    # 無いと、`abort_if_running!` が自分を :alive と見て「already running」で終わる。
    def test_write_pid_is_idempotent_for_the_owner
      daemon = create
      daemon.send(:write_pid)

      # 🔴🔴 **`assert_nothing_raised` で受けること。** ここが `exit 1` に倒れると
      # ⚠⚠ **SystemExit がスイート自体を打ち切る** — test-unit は**そこまでの件数で
      # 「100% passed」と表示して緑で終わる**（実測: 17 件が 12 件になり、失敗は 0）。
      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    def test_write_pid_creates_pid_file
      daemon = create

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # 🔴 **奪ってよいのは「自分が死んでいると判断した pid のまま」のときだけ (#532)。**
    # 判断してから奪うまでの間に別の start が取り直していたら、それは他人の pid
    # ファイルで、⚠⚠ **書き替えればその 1 本を孤児にする**。
    def test_write_pid_keeps_pid_file_taken_by_another_start
      daemon = create(pid: unused_pid)
      successor = Process.ppid
      states = [:dead, :alive]
      # alive_state を見ている隙に「別の start が取り直した」状態を作る。
      daemon.define_singleton_method(:alive_state) do
        File.write(pid_file, successor.to_s) if states.first == :dead
        next states.shift || :alive
      end

      assert_raise(SystemExit) {daemon.send(:write_pid)}
      assert_equal(successor, daemon.pid, '後から取った側の pid ファイルが残ること')
    end

    # ⚠⚠ **奪えるのはロックを取れた 1 本だけ (#622 / #643)。**
    # 別の start が判断している間は置き換えずに諦める。
    def test_write_pid_gives_up_while_another_start_holds_the_lock
      stale = unused_pid
      daemon = create(pid: stale)
      File.open(daemon.pid_lock_file, File::RDONLY | File::CREAT) do |holder|
        holder.flock(File::LOCK_EX)

        output = capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}

        assert_match(/Could not acquire PID file/, output)
        assert_equal(stale, daemon.pid, '中身を書き替えないこと')
      end
    end

    # 🔴🔴 **判断のあいだに中身が変わったら置き換えない (#643)。**
    #
    # ⚠ ロックを取らない書き手が居る（移行期の旧版の start / stop・ロックを使えずに従来どおり消す `remove_pid`）。
    # ⚠⚠ **pid として読めない中身の経路**を測る — こちらは `alive_state` を通らないので、
    # `test_write_pid_keeps_pid_file_taken_by_another_start` では押さえられない。
    def test_write_pid_keeps_a_pid_file_written_while_deciding
      daemon = create
      File.write(daemon.pid_file, '')
      successor = Process.ppid
      reads = 0
      daemon.define_singleton_method(:read_pid_file) do
        found = super()
        reads += 1
        File.write(pid_file, successor.to_s) if reads == 1
        next found
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal(successor, daemon.pid, '後から書かれた pid を残すこと')
    end

    # 🔴🔴 **見捨てられた空の pid ファイルから復帰できること (#622 Codex P1)。**
    #
    # 1.25.0 からは `rename` で置くので自分では空を作らないが、旧版（`O_EXCL` で作って
    # から書いていた）や外部の書き手が残しうる。⚠⚠ **ここを拒むと、失敗した 1 回の
    # 起動が恒久的な起動不能に化ける**（手で消すまで直らない）。
    #
    # ⚠ 置き換えてよいのは、判断と置き換えをロックの中で行い、置き換える直前に中身が
    # 変わっていないことを確かめているから（→ `test_write_pid_keeps_a_pid_file_written_while_deciding`）。
    def test_write_pid_reclaims_an_abandoned_empty_pid_file
      daemon = create
      File.write(daemon.pid_file, '')

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # ⚠⚠ **一時ファイルを作れないときも、例外のまま抜けないこと。** 🔴 例外のまま
    # 抜けると backtrace だけが出て、運用者には理由が伝わらない。
    # ⚠ 権限そのものではなく `Errno::EACCES` の扱いを測る（CI は root で回るので、
    # chmod では再現できない）。🔴🔴 **ここで塞げるのは「作れない」側だけ** —
    # **読めない側は `test_pid_tolerates_an_unreadable_pid_file` で別に測る**。
    def test_write_pid_gives_up_cleanly_when_the_temp_file_cannot_be_created
      stale = unused_pid
      daemon = create(pid: stale)
      original = File.method(:open)
      File.define_singleton_method(:open) do |path, *args, &block|
        raise Errno::EACCES, path if args.first == Daemon::PidFile::PID_TEMP_OPEN_FLAGS
        next original.call(path, *args, &block)
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal(stale, daemon.pid, 'pid ファイルは元のまま')
      # ⚠ **errno まで残ること**（理由だけだと、権限か満杯かを切り分けられない）。
      assert_equal([[:error, 'pid file write failed', 'Errno::EACCES']],
        daemon.logs.map {|severity, message| [severity, message[:reason], message[:error]]})
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **start の経路で `rm_f` を使わないこと (#622 Codex P1)。**
    #
    # 「消して作り直す」だと、⚠⚠ **同じ stale を見た 2 本が両方 `remove_pid` の
    # 検査を通る** — 片方が消して作った直後に、もう片方の `rm_f` が**その新しい
    # pid ファイルを消す**。⚠ 置き換えは `rename` 1 回で行い、名前が無い瞬間を作らない
    # (#643)。
    def test_write_pid_never_unlinks
      daemon = create(pid: unused_pid)
      removed = []
      original = FileUtils.method(:rm_f)
      FileUtils.define_singleton_method(:rm_f) do |*args|
        removed.push(args.first)
        next original.call(*args)
      end

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal([], removed, 'pid ファイルを消さずに奪うこと')
      assert_equal(Process.pid, daemon.pid)
    ensure
      FileUtils.define_singleton_method(:rm_f, original) if original
    end

    # 🔴🔴 **pid として読めない中身は「起動していない」と答えること (#627)。**
    #
    # ⚠⚠ **`to_i` の結果をそのまま返すと空も壊れた中身も `0` になる。** `0` は truthy な
    # うえ `Process.kill(0, 0)` は自分のプロセスグループ宛てなので成功するため、
    # 🔴 `alive_state` が `:alive` と答えていた。
    def test_pid_rejects_a_broken_pid_file
      daemon = create

      # ⚠ **どの門で落ちるかで分けて並べる。** 3 つの上限（量・形・番号）は理由が
      # 別なので、まとめて 1 本の配列にすると何を測っているのか読めなくなる。
      broken = {
        # 🔴 **`'123abc'.to_i` は `123`。** 先頭が数字なら壊れたファイルでも通り、
        # ⚠⚠ **`run_stop` がその番号の無関係なプロセスへ `TERM` を送る**（Codex P1）。
        # 🔴 **`Integer(value, 10)` でもまだ足りない** — Ruby は**アンダースコアを
        # 桁区切りとして受け付ける**ので `'12_34'` が `1234` になる（Codex P1・2 巡目）。
        形: ['', "\n", 'not a pid', '-1', '123abc', '12 34', "1\n2", '0x10', '12_34',
          '+123', '１２３'],
        # ⚠ `0` は「自分のプロセスグループ」を指すので pid ではない (#627)。
        下端: ['0', "0\n"],
        # 🔴🔴 **`9999999999` は 10 桁だが `pid_t`（32bit 符号付き）の範囲外**（Codex P2）。
        # `Process.kill` が `RangeError` を上げ、`alive_state` が `:unknown` に丸めるので、
        # ⚠⚠ **通してしまうと起動を永久に拒み、奪って復帰する機会も来ない**。
        上端: ['2147483648', '9999999999'],
      }
      broken.values.flatten.each do |content|
        File.write(daemon.pid_file, content)

        assert_nil(daemon.pid, "#{content.inspect} は pid として読めない")
        assert_equal(:dead, daemon.alive_state, "#{content.inspect} で :alive と答えない")
      end
    end

    # 🔴🔴 **読めない pid ファイルを「無い」と答えないこと (#627 Codex P2)。**
    #
    # ⚠⚠ **:dead に倒すと `run_status` が「動いていない」と嘘をつき、`run_restart` が
    # 停止を飛ばす。** 別ユーザーの pid ファイルは**触れないだけで生きている可能性が
    # ある**ので :unknown（#510 と同じ理由）。
    # ⚠ 権限そのものは測れない（CI は root で回る）ので、読めない状態を注入する。
    def test_alive_state_is_unknown_for_an_unreadable_pid_file
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EACCES)

      assert_equal(:unknown, daemon.alive_state)
      assert_false(daemon.alive?)
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **`run_start` の門は `abort_if_running!` (リリース前レビュー)。**
    # ⚠⚠ **ここで止まると `write_pid` の丁寧な扱いは届かない** — 見捨てられた
    # pid ファイルからの復帰は、この門が通って初めて実運用に効く。
    def test_abort_if_running_passes_for_a_broken_pid_file
      daemon = create

      ['', 'not a pid'].each do |content|
        File.write(daemon.pid_file, content)

        assert_nothing_raised(SystemExit) {daemon.send(:abort_if_running!)}
      end
    end

    # 🔴🔴 **プロセスグループ全体へ TERM を送らないこと (#627)。**
    # `Process.kill('TERM', 0)` は**呼び出し元のプロセスグループ全体**に届く。
    def test_run_stop_does_not_signal_the_process_group_for_a_broken_pid_file
      daemon = create
      File.write(daemon.pid_file, '')

      assert_raise(SystemExit) {daemon.send(:run_stop)}
      assert_equal([], daemon.signals, 'pid として読めない中身にシグナルを送らないこと')
    end

    # ⚠⚠ **読めない pid ファイルで例外のまま抜けないこと（リリース前レビュー）。**
    # 🔴 `File.read` は `File.open` を通らないので、開く側の rescue では塞げない。
    def test_pid_tolerates_an_unreadable_pid_file
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EACCES)

      assert_nil(daemon.pid)
      # ⚠ 触れないので取得もできない。**起動しないが、backtrace では終わらない。**
      assert_raise(SystemExit) {daemon.send(:write_pid)}
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **上限で切った先頭が「読める pid」に化けないこと (#629 Codex P1)。**
    #
    # `File.read(path, n)` は EOF に届いたかを教えないので、⚠⚠ **`'123' ＋ 空白 ＋
    # ゴミ` を切って `strip` すると `123` として通る** — その番号は無関係なプロセスで
    # ありうる（`run_stop` がそちらへ `TERM` を送る）。
    def test_pid_rejects_an_oversized_file_whose_head_looks_like_a_pid
      daemon = create
      File.write(daemon.pid_file, "#{Process.ppid}#{' ' * 200}junk")

      assert_nil(daemon.pid)
      # ⚠ 読めないだけで、奪って復帰はできる。
      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # 🔴🔴 **読めない理由は権限だけではない (#633 Codex P2)。**
    #
    # `EIO` のような読み取り失敗を `:dead` に倒すと、⚠⚠ **`run_status` が「動いて
    # いない」と嘘をつき、`run_restart` が停止を飛ばす** — pid ファイルが生きている
    # プロセスを指している可能性があるのに。
    def test_alive_state_is_unknown_when_the_pid_file_cannot_be_read
      daemon = create(pid: unused_pid)
      # ⚠ **1 回だけ失敗する**（一過性の EIO）。🔴 読み直して確かめる実装だと、
      # 2 回目が成功して :dead に落ちる — **読めなかった事実を捨てている**。
      original = stub_read_error(daemon, Errno::EIO, once: true)

      assert_equal(:unknown, daemon.alive_state)
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **起動しない・止められないときは、必ず logger に 1 行残ること (#635)。**
    #
    # ⚠⚠ **stderr は当てにできない** — `run_restart` は fork した子の stderr を
    # `File::NULL` へ付け替え、利用側の起動スクリプトも非 tty では捨てる。
    # 🔴 リリース前レビューは**同じ形の赤を 2 回**出している（1 回目は
    # 当時の `create_pid_file`（#643 で廃止）、2 回目は `run_stop`）。**出口ごとに測る。**
    def test_every_refusal_is_logged
      # ⚠ 状態はケースごとに作る（`create` は同じ working_dir を使うので持ち越す）。
      refusals = {
        'start: 既に動いている' => [Process.ppid, :write_pid],
        'stop: pid ファイルが無い' => [nil, :run_stop],
      }

      refusals.each do |name, (pid, method)|
        daemon = create(pid:)
        assert_raise(SystemExit, name) {daemon.send(method)}
        assert_equal([:error], daemon.logs.map(&:first), name)
        assert(daemon.logs.first.last.key?(:reason), "#{name}: 理由が入っていること")
      end
    end

    # 🔴🔴 **読めない pid ファイルで `restart` が無音にならないこと (#635)。**
    #
    # ⚠⚠ **`run_restart` は `alive_state` が :dead でなければ `run_stop` を通る。**
    # 読めないと :unknown なので必ず通り、そこが黙って `exit 1` していた
    # （⚠ しかも「PID file not found」は**嘘** — ファイルはそこに在る）。
    def test_run_stop_logs_when_the_pid_file_cannot_be_read
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EACCES)

      assert_equal(:unknown, daemon.alive_state, 'restart はここで run_stop を通る')
      assert_raise(SystemExit) {daemon.send(:run_stop)}
      assert_equal([:error], daemon.logs.map(&:first))
      assert_equal('pid file unreadable', daemon.logs.first.last[:reason])
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **拒む理由を組み立てる途中で、読み直して errno を消さないこと (#635 Codex P2)。**
    #
    # ⚠ `pid_label` は `pid` を呼ぶので pid ファイルを読み直す。一過性の失敗だと
    # ⚠⚠ **2 回目が成功して `error: nil` になり、しかも「PID 123 could not be read」と
    # いう矛盾したメッセージになる** — 足したばかりの errno の記録が消える。
    def test_refusal_keeps_the_read_error
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EIO, once: true)

      assert_raise(SystemExit) {daemon.send(:abort_if_running!)}
      assert_equal('Errno::EIO', daemon.logs.first.last[:error], '読めなかった理由が残ること')
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # ⚠⚠ **`pid_label` は `v1.23.6` で公開した形。引数なしでも呼べること (#635 Codex P2)。**
    # 🔴 必須にすると、上書きしている利用側が `ArgumentError` で落ちる。
    def test_pid_label_is_callable_without_an_argument
      daemon = create(pid: unused_pid)

      assert_equal("PID #{daemon.pid}", daemon.send(:pid_label))
      assert_match(/PID file/, create.send(:pid_label))
    end

    # 🔴🔴 **検証の読み取り自身が失敗しても、正しく報告すること (#635 Codex P2・7 巡目)。**
    # ⚠⚠ 失敗すると `nil` が返るので、**「変わった」にも「変わっていない」にも化ける**。
    def test_run_status_reports_a_failed_verification_read
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EIO, on: 3)

      output = capture_stdout {daemon.send(:run_status)}

      assert_match(/could not be read/, output)
      assert_not_match(/changed while checking/, output)
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **起動を拒むときも、変わった番号を名乗らないこと (#635 Codex P2・7 巡目)。**
    # ⚠ 拒むこと自体は変わらないが、**ログに残る番号が別のプロセスのもの**になる。
    def test_abort_if_running_does_not_name_a_changed_pid
      daemon = create(pid: unused_pid)
      successor = Process.ppid
      daemon.define_singleton_method(:alive_state) do
        File.write(pid_file, successor.to_s)
        next :alive
      end

      output = capture_stderr do
        assert_raise(SystemExit) {daemon.send(:abort_if_running!)}
      end

      assert_not_match(/PID \d/, output, '別のプロセスの番号を名乗らないこと')
      assert_match(/PID file/, output)
    end

    # 🔴🔴 **検査のあいだに pid ファイルが変わったら、番号入りで報告しないこと
    # (#635 Codex P2・6 巡目)。**
    #
    # ⚠⚠ 別の start が死んだ pid を奪って自分のものを書くと、`alive_state` は新しい方を
    # 見て `:alive`、番号は古い方になる — 🔴 **死んだ番号を「動いている」と報告する**。
    def test_run_status_detects_a_pid_change_while_checking
      daemon = create(pid: unused_pid)
      successor = Process.ppid
      # 検査のあいだに別の start が奪った状態を作る。
      daemon.define_singleton_method(:alive_state) do
        File.write(pid_file, successor.to_s)
        next :alive
      end

      output = capture_stdout {daemon.send(:run_status)}

      assert_not_match(/is running/, output, '死んだ番号を running と言わないこと')
      assert_match(/changed while checking/, output)
    end

    # 🔴🔴 **2 回目の読み取りで失敗したら、`status` もそう言うこと (#635 Codex P2・4 巡目)。**
    # ⚠⚠ 番号を持ったまま `:unknown` を報告すると、**「その pid は他人のもの」という
    # 別の話に化ける** — 実際には読めなかっただけ。
    def test_run_status_reports_a_failed_second_read
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EIO, on: 2)

      output = capture_stdout {daemon.send(:run_status)}

      assert_match(/could not be read/, output)
      assert_not_match(/is not ours/, output)
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **2 つの読み取りの間に別の start が pid ファイルを作っても、番号の無い
    # メッセージにしないこと (#635 Codex P2・4 巡目)。**
    def test_abort_if_running_never_reports_an_empty_pid
      daemon = create
      daemon.define_singleton_method(:alive_state) {:alive}

      output = capture_stderr do
        assert_raise(SystemExit) {daemon.send(:abort_if_running!)}
      end

      assert_equal('already running', daemon.logs.first.last[:reason])
      assert_not_match(/\(PID \)/, output, '番号の無い括弧を出さないこと')
      assert_match(/PID file/, output)
    end

    # 🔴🔴 **`status` が壊れた行を出さないこと (#635 Codex P2・3 巡目)。**
    #
    # ⚠ 番号と状態を別々の読み取りから出していると、⚠⚠ **片方だけ失敗したときに
    # `is running (PID )` になる** — しかも一過性の失敗、つまりこの PR が扱っている
    # まさにその状況で。
    def test_run_status_never_prints_an_empty_pid
      daemon = create(pid: Process.ppid)
      original = stub_read_error(daemon, Errno::EIO, on: 1)

      output = capture_stdout {daemon.send(:run_status)}

      assert_not_match(/PID \)/, output, '番号の無い running を出さないこと')
      assert_match(/could not be read/, output)
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **上書きされた `alive_state` の中で失敗が消えないこと (#635 Codex P2・5 巡目)。**
    #
    # ⚠ 利用側（`makoto2`）は `super` のあとにもう一度 `pid` を呼ぶ。⚠⚠ **読み取りごとに
    # 記録を消していると、途中の失敗が後の成功で消える** — 前後で挟むだけでは
    # 原理的に見えない窓。🔴 消えると「読めなかった」が「他人の pid」に化け、
    # override が :dead を返す形なら**起動まで通る**。
    def test_refusal_keeps_an_error_cleared_inside_the_override
      daemon = create(pid: unused_pid)
      # `super` のあとに読み直す形（利用側の実物と同じ）。
      daemon.define_singleton_method(:alive_state) do
        state = super()
        pid
        next state
      end
      original = stub_read_error(daemon, Errno::EIO, on: 2)

      assert_raise(SystemExit) {daemon.send(:abort_if_running!)}
      assert_equal('pid file unreadable', daemon.logs.first.last[:reason])
      assert_equal('Errno::EIO', daemon.logs.first.last[:error])
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **2 回目の読み取りで失敗しても、理由が残ること (#635 Codex P2・2 巡目)。**
    #
    # ⚠ 1 回目（門の手前）は通り、`alive_state` の中の読み取りで失敗する窓。
    # ⚠⚠ **状態が決められていない**ので、`:unknown` として番号入りで報告するのではなく
    # 「読めなかった」で拒む。
    def test_refusal_keeps_the_error_from_the_second_read
      daemon = create(pid: unused_pid)
      original = stub_read_error(daemon, Errno::EIO, on: 2)

      assert_raise(SystemExit) {daemon.send(:abort_if_running!)}
      assert_equal('Errno::EIO', daemon.logs.first.last[:error], '読めなかった理由が残ること')
      assert_equal('pid file unreadable', daemon.logs.first.last[:reason])
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **上書きされた `alive_state` が :dead と答えても、読めないなら起動しない (#635)。**
    #
    # ⚠ 利用側（`makoto2`）は `alive_state` を上書きし、`super` のあと `pid` を呼び直して
    # `pid&.positive?` で判定している。⚠⚠ **`pid` は「無い」も「読めない」も nil に
    # 畳む**ので、読めないときに :dead へ化ける — そこから**生きている常駐の pid
    # ファイルを奪いにいける**。上流で拒む。
    def test_abort_if_running_refuses_when_the_pid_file_cannot_be_read
      daemon = create(pid: unused_pid)
      daemon.define_singleton_method(:alive_state) {:dead}
      original = stub_read_error(daemon, Errno::EIO)

      assert_raise(SystemExit) {daemon.send(:abort_if_running!)}
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **ハードリンクされた pid ファイルでリンク先を壊さない (#632 / #643)。**
    #
    # 旧版は pid ファイルの inode に書いていたので、`link(victim, pid_file)` で
    # victim が pid の数字で上書き＋ truncate された（#632 では拒んで塞いだ）。
    # いまは新しい inode を `rename` するので、置き換わるのは名前だけ。
    # Linux の `fs.protected_hardlinks` は緩和だが、FreeBSD の既定には無い。
    def test_write_pid_replaces_a_hard_linked_pid_file_without_touching_the_target
      daemon = create
      victim = File.join(@dir, 'victim')
      File.write(victim, 'secret')
      FileUtils.rm_f(daemon.pid_file)
      File.link(victim, daemon.pid_file)

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal('secret', File.read(victim), 'リンク先を壊さないこと')
      assert_equal(1, File.stat(victim).nlink, 'リンク先から名前が外れていること')
      assert_equal(Process.pid, daemon.pid)
    end

    # ⚠ **置き換えても跡は残す。** `cp -al` のようなスナップショットでなければ、
    # 誰かが仕掛けている。
    def test_write_pid_logs_a_hard_linked_pid_file
      daemon = create
      victim = File.join(@dir, 'victim')
      File.write(victim, 'secret')
      FileUtils.rm_f(daemon.pid_file)
      File.link(victim, daemon.pid_file)

      daemon.send(:write_pid)

      assert_include(daemon.logs.map {|_severity, message| message[:message]},
        'pid file is hard linked')
    end

    # 🔴🔴 **検査のあとに経路をすり替えられても、リンク先を壊さない (#643 の芯)。**
    #
    # 旧版は `nlink` と `lstat` の同一性で確かめていたが、確かめたあとに張り直される形は
    # 閉じられなかった（検査と書き込みが原子的でないため）。いまは検査の結果に頼って
    # いない — 書くのは自分が作った inode だけ。
    # 🔴 **すり替えが起きたことまで assert する。** 割り込み先（`pid_file_stat`）の名前が
    # 変わると、このテストは何もせずに緑になる（実際に一度そうなっていた — リリース前
    # レビューの直しで割り込み先を消したとき）。
    def test_write_pid_survives_a_link_swapped_in_after_the_check
      daemon = create(pid: unused_pid)
      victim = File.join(@dir, 'victim')
      File.write(victim, 'secret')
      swapped = false
      daemon.define_singleton_method(:pid_file_stat) do
        found = super()
        FileUtils.rm_f(pid_file)
        File.link(victim, pid_file)
        swapped = true
        next found
      end

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_true(swapped, '前提: 検査のあとですり替えたこと')
      assert_equal('secret', File.read(victim), 'リンク先を壊さないこと')
      assert_equal(Process.pid, daemon.pid)
    end

    # 🔴🔴 **読み直しが読めなかったとき、「無いまま」と読んで置き換えない**（リリース前レビュー）。
    #
    # `read_pid_file` は「無い」も「読めない」も nil なので、1 回目が「無い」だと
    # 比べるだけでは同じに見える。⚠⚠ その間に現れた pid ファイル（ロックを取らない
    # 旧版の start が書いたもの）を上書きし、その 1 本を孤児にしていた。
    def test_write_pid_does_not_replace_after_a_failed_reread
      daemon = create
      successor = Process.ppid
      reads = 0
      daemon.define_singleton_method(:read_pid_file) do
        reads += 1
        next super() unless reads == 2
        File.write(pid_file, successor.to_s)
        @pid_file_error = Errno::EACCES.new(pid_file)
        next nil
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal(successor, File.read(daemon.pid_file).to_i, '後から書かれた pid を残すこと')
    end

    # ⚠⚠ **ロックを取ったあとで、そのパスがまだ同じ inode か確かめる**（リリース前レビュー）。
    # 判断の最中にロック専用ファイルを消されると、次の start は新しい inode でロックを
    # 取れてしまい、2 本とも起動しうる。消された inode を握ったままの周回では判断しない。
    def test_write_pid_does_not_decide_under_a_removed_lock
      daemon = create
      locks = 0
      daemon.define_singleton_method(:lock_pid_file) do |file|
        locked = super(file)
        locks += 1
        File.unlink(pid_lock_file) if locks == 1
        next locked
      end
      held = []
      daemon.define_singleton_method(:try_acquire_pid_file) do
        held.push(File.exist?(pid_lock_file))
        next super()
      end

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(2, locks, '消された周回は捨てて取り直すこと')
      assert_equal([true], held, '消されたロックの下では判断しないこと')
    end

    # ⚠ **ロックは `0600`、pid ファイルは `0644` で作る**（リリース前レビュー）。
    # ロックを読めるだけの相手でも `flock` を握り続けて起動を止められる。pid ファイルが
    # グループに書けると、`stop` が別のプロセスへ `TERM` を送る。
    # ⚠ umask に左右されないことを測るので、あえて緩い umask で作る。
    # 🔴🔴 **置き換えた古い inode のロックを放さない (#643 Codex P1・2 巡目)。**
    #
    # 旧版が open と `flock` の間でスケジュールから外れた形。置き換えが済んでから
    # 消えた inode の `flock` を取れてしまうと、旧版はそこへ書いて「取れた」と読む。
    def test_write_pid_keeps_the_old_inode_locked_for_a_paused_old_starter
      daemon = create(pid: unused_pid)
      File.open(daemon.pid_file, File::RDWR) do |old|
        assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
        assert_equal(Process.pid, daemon.pid)

        assert_false(old.flock(File::LOCK_EX | File::LOCK_NB), '旧版が消えた inode を取れないこと')
      end
    end

    # 🔴🔴 **無かった pid ファイルを、読み直しのあとで旧版に作られた形 (#643 Codex P1・3 巡目)。**
    #
    # 無いときは握る古い inode が無いので、旧版が `O_EXCL` で作って `flock` の手前で止まると、
    # `rename` がそれを上書きしていた。`link` で置けば `EEXIST` で気づき、次の周回で
    # 旧版のファイルを握ってから置き換える。
    def test_write_pid_does_not_overwrite_a_pid_file_created_by_an_old_starter
      daemon = create
      legacy = nil
      daemon.define_singleton_method(:install_pid_file) do |temp, stat|
        legacy ||= File.new(pid_file, File::RDWR | File::CREAT | File::EXCL)
        next super(temp, stat)
      end

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
      assert_false(legacy.flock(File::LOCK_EX | File::LOCK_NB), '旧版が消えた inode を取れないこと')
      assert_equal([], Dir.glob("#{daemon.pid_file}.*.tmp"), '一時ファイルを残さないこと')
    ensure
      legacy&.close
    end

    # ⚠ **在ったときも、置く直前にパスが握った inode を指すか確かめる。** 消されたあとに
    # 旧版が作り直した形を上書きしない。
    def test_write_pid_does_not_overwrite_a_pid_file_recreated_by_an_old_starter
      daemon = create(pid: unused_pid)
      legacy = nil
      daemon.define_singleton_method(:install_pid_file) do |temp, stat|
        unless legacy
          File.unlink(pid_file)
          legacy = File.new(pid_file, File::RDWR | File::CREAT | File::EXCL)
        end
        next super(temp, stat)
      end

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
      assert_false(legacy.flock(File::LOCK_EX | File::LOCK_NB), '旧版が作り直した inode を取れないこと')
      assert_equal([], Dir.glob("#{daemon.pid_file}.*.tmp"), '一時ファイルを残さないこと')
    ensure
      legacy&.close
    end

    # 🔴 **`exec` をまたいでも握り続ける。** 常駐は `write_pid` のあとに `exec` するので、
    # close-on-exec のままだと、そこでロックが外れる。
    def test_write_pid_keeps_the_old_inode_locked_across_exec
      daemon = create(pid: unused_pid)
      File.open(daemon.pid_file, File::RDWR) do |old|
        child = fork do
          $stderr.reopen(File::NULL)
          daemon.send(:write_pid)
          exec('sleep', '10')
        end
        begin
          Timeout.timeout(10) {sleep(0.05) until File.read(daemon.pid_file) == child.to_s}
          sleep(0.3)

          assert_false(old.flock(File::LOCK_EX | File::LOCK_NB), 'exec のあとも握っていること')
        ensure
          Process.kill('KILL', child)
          Process.waitpid(child)
        end

        # 前提: 常駐が終われば外れる（このテストが「握っていること」を測っている）。
        assert_equal(0, old.flock(File::LOCK_EX | File::LOCK_NB))
      end
    end

    # 🔴 **厳しい umask でも pid ファイルは `0644`** (#643 Codex P2)。作るときの引数は
    # umask で削られるので、`077` だと `0600` になり、監視から読めなくなっていた。
    def test_write_pid_fixes_the_modes
      [0o000, 0o077].each do |mask|
        daemon = create
        FileUtils.rm_f(daemon.pid_lock_file)
        original = File.umask(mask)
        begin
          daemon.send(:write_pid)
        ensure
          File.umask(original)
        end

        assert_equal(0o600, File.stat(daemon.pid_lock_file).mode & 0o777, "umask #{mask.to_s(8)}")
        assert_equal(0o644, File.stat(daemon.pid_file).mode & 0o777, "umask #{mask.to_s(8)}")
      end
    end

    # 🔴🔴 **移行期の旧版（1.24.0 まで）の start と排他を合わせる (#643 Codex P1)。**
    #
    # 旧版は `O_EXCL` で pid ファイルを作り、その inode に `flock` を取ってから pid を書く。
    # ⚠⚠ その途中（空のまま）を新版が「変わっていない」と読んで置き換えると、旧版は
    # 消えた inode に書いて「取れた」と読み、2 本とも起動する。
    # ⚠ 旧版が異常終了で残った pid ファイルを奪うとき（`reclaim_pid_file`）も同じ形。
    def test_write_pid_waits_for_an_old_starter_holding_the_pid_file
      daemon = create
      File.open(daemon.pid_file, File::RDWR | File::CREAT | File::EXCL) do |old|
        old.flock(File::LOCK_EX)
        inode = old.stat.ino

        output = capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}

        assert_match(/the PID file kept changing/, output)
        assert_equal(inode, File.stat(daemon.pid_file).ino, '旧版が握っている pid ファイルを置き換えないこと')
        # 旧版が書き終えて放すと、新版はその pid を読んで止まる。
        old.write(Process.ppid.to_s)
        old.flush
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal(Process.ppid, daemon.pid)
    end

    # ⚠⚠ **ロック専用ファイルは消さない (#643)。** 🔴 消すと、消す前の inode を
    # ロックした 1 本と、作り直された inode をロックした 1 本が両方「取れた」と読む。
    def test_pid_lock_file_is_kept
      daemon = create
      daemon.send(:write_pid)
      lock = File.stat(daemon.pid_lock_file)

      daemon.send(:remove_pid, Process.pid)

      assert_path_not_exist(daemon.pid_file)
      assert_equal(lock.ino, File.stat(daemon.pid_lock_file).ino, '同じ inode のまま残ること')
    end

    # 別の fd でロック専用ファイルを握る（並行する start の代わり）。⚠ `flock` は開いた
    # ファイルごとなので、同じプロセスでも別の fd なら排他になる。
    def hold_pid_lock(daemon)
      File.open(daemon.pid_lock_file, File::RDWR | File::CREAT, 0o600) do |lock|
        # ⚠ `flock` は取れたら `0`、取れなければ `false`（`true` ではない）。
        assert_equal(0, lock.flock(File::LOCK_EX | File::LOCK_NB))
        yield lock
      end
    end

    # 🔴🔴 **読んでから消すまでを、start と同じロックの中で行う (#752)。** ロックの外だと、
    # 読んだあと消すまでの間に並行する start が後継の pid ファイルを置き、それを消していた。
    def test_remove_pid_reads_and_removes_under_the_pid_lock
      daemon = create
      daemon.send(:write_pid)
      File.write(daemon.pid_file, unused_pid.to_s)
      held = []
      daemon.define_singleton_method(:remove_pid_unless_replaced) do |expected|
        File.open(pid_lock_file, File::RDWR) do |other|
          held.push(other.flock(File::LOCK_EX | File::LOCK_NB) == false)
        end
        next super(expected)
      end

      daemon.send(:run_stop)

      assert_equal([true], held, '読む・比べる・消すのあいだ、ロックを握っていること')
      assert_path_not_exist(daemon.pid_file)
    end

    # ⚠⚠ **取れなければ消さずに、残したことを warn で残す (#752)。** 🔴 消すと、並行する
    # start が置いた後継の pid ファイルかもしれないものを消す。⚠ 待たない（`trap` の中から呼ばれる）。
    def test_remove_pid_keeps_the_pid_file_while_the_lock_is_busy
      daemon = create(pid: unused_pid)
      waits = 0
      daemon.define_singleton_method(:pid_lock_remove_interval) do
        waits += 1
        next 0
      end

      hold_pid_lock(daemon) do
        assert_nothing_raised {daemon.send(:run_stop)}
      end

      assert_path_exist(daemon.pid_file, 'ロックを取れないあいだは消さないこと')
      log = daemon.logs.find {|_, message| message[:reason] == 'pid lock busy'}

      assert_not_nil(log, '消さなかったことを残すこと')
      assert_equal(:warn, log.first)
      assert_equal(Daemon::PidLock::PID_LOCK_REMOVE_ATTEMPTS - 1, waits, '決めた回数だけ取り直すこと')
    end

    # ⚠ **取れたあとでパスが別の inode を指していたら、取れなかったと読む (#752)。**
    # 消されたあとに作り直された inode で、別の start が判断しうる（`acquire_pid_lock` と同じ理由）。
    def test_remove_pid_does_not_remove_under_a_removed_lock
      daemon = create
      daemon.send(:write_pid)
      File.write(daemon.pid_file, unused_pid.to_s)
      # ⚠ 消すだけだと、取り直したときに「無い」としてロックなしで消す経路に入る（それは文書化した
      # 扱い）。inode の確かめだけを測るため、毎回作り直す（＝別の start が新しい inode で握りうる形）。
      daemon.define_singleton_method(:lock_pid_file) do |file|
        locked = super(file)
        File.unlink(pid_lock_file)
        File.open(pid_lock_file, File::RDWR | File::CREAT, 0o600) {nil}
        next locked
      end
      daemon.define_singleton_method(:pid_lock_remove_interval) {0}

      daemon.send(:run_stop)

      assert_path_exist(daemon.pid_file, '消されたロックの下では消さないこと')
      assert(daemon.logs.any? {|_, message| message[:reason] == 'pid lock busy'})
    end

    # 🔴 **ふつうの停止で誤報を出さない（6.1.1 のリリース前レビュー）。** 止める側と常駐側の trap の
    # `remove_pid` は重なる。相手が読んで消して手放すのを待って取り直し、消えていれば黙る。
    # ⚠ 取り直しを入れる前は、実プロセス 300 回で 15 回「pid file left behind」が鳴っていた。
    def test_remove_pid_retries_and_stays_quiet_after_the_other_side_removed
      daemon = create(pid: unused_pid)
      waits = 0
      hold_pid_lock(daemon) do |lock|
        daemon.define_singleton_method(:pid_lock_remove_interval) do
          waits += 1
          # 相手（止める側）が消して手放した、を作る。
          FileUtils.rm_f(pid_file)
          lock.flock(File::LOCK_UN)
          next 0
        end
        daemon.send(:remove_pid, File.read(daemon.pid_file).to_i)
      end

      assert_equal(1, waits, '1 回待って取り直すこと')
      assert_path_not_exist(daemon.pid_file)
      assert_empty(daemon.logs.select {|_, message| message[:message] == 'pid file left behind'})
    end

    # ⚠ **取り直しても取れないまま、相手が消していたら黙る（6.1.1 のリリース前レビュー）。**
    def test_remove_pid_stays_quiet_when_the_pid_file_is_gone_while_busy
      daemon = create(pid: unused_pid)
      expected = File.read(daemon.pid_file).to_i
      daemon.define_singleton_method(:pid_lock_remove_interval) {0}
      hold_pid_lock(daemon) do
        File.unlink(daemon.pid_file)
        daemon.send(:remove_pid, expected)
      end

      assert_empty(daemon.logs.select {|_, message| message[:message] == 'pid file left behind'})
    end

    # ⚠ **ロック専用ファイルの位置が通常ファイルでなければ、ロックなしで従来どおり消す (#752)。**
    # 新版の start はその状態では起動しない（`abort_invalid_pid_lock_file!`）ので、置き換える相手が居ない。
    # ⚠ FIFO は `O_NONBLOCK` で開けてしまうので、開いたあとの型の確かめで分ける。
    def test_remove_pid_falls_back_when_the_pid_lock_file_is_not_a_regular_file
      daemon = create(pid: unused_pid)
      FileUtils.rm_f(daemon.pid_lock_file)
      File.mkfifo(daemon.pid_lock_file)

      daemon.send(:run_stop)

      assert_path_not_exist(daemon.pid_file)
      assert_empty(daemon.logs.select {|_, message| message[:reason] == 'pid lock busy'})
    ensure
      FileUtils.rm_f(daemon.pid_lock_file) if daemon
    end

    # ⚠⚠ **ロック専用ファイルを作らない (#752)。** 🔴 別ユーザー（root の `stop` など）が作ると
    # `0600` で持ち主が変わり、以降の start が開けなくなる。⚠ 無ければロックなしで従来どおり消す。
    def test_remove_pid_does_not_create_the_pid_lock_file
      daemon = create(pid: unused_pid)
      FileUtils.rm_f(daemon.pid_lock_file)

      daemon.send(:run_stop)

      assert_path_not_exist(daemon.pid_file, '従来どおり消すこと')
      assert_path_not_exist(daemon.pid_lock_file, 'ロック専用ファイルを作らないこと')
    end

    # ⚠ **ロックを掛けられないときも、ロックなしで従来どおり消す (#752)。** 新版の start は
    # その状態では起動しない（`acquire_pid_lock` が止める）ので、置き換える相手が居ない。
    # 🔴 ここで abort すると、`trap` の中の後始末が例外で抜ける。
    def test_remove_pid_falls_back_when_the_lock_cannot_be_taken
      daemon = create(pid: unused_pid)
      daemon.send(:write_pid)
      File.write(daemon.pid_file, unused_pid.to_s)
      daemon.define_singleton_method(:lock_pid_file) {|_file| raise Errno::ENOLCK, 'flock'}

      assert_nothing_raised {daemon.send(:run_stop)}

      assert_path_not_exist(daemon.pid_file)
    end

    # 🔴🔴 **ロック専用ファイルの位置の symlink を辿らない (#643)。**
    # ⚠ 辿ると `O_CREAT` が**リンク先にファイルを作る**。
    def test_write_pid_does_not_follow_a_symlinked_lock_file
      daemon = create
      victim = File.join(@dir, 'victim')
      File.symlink(victim, daemon.pid_lock_file)

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_path_not_exist(victim, 'リンク先に作らないこと')
      assert_path_not_exist(daemon.pid_file)
      assert_include(daemon.logs.map {|_severity, message| message[:reason]},
        'pid lock file unusable')
    end

    # 🔴 **ロック専用ファイルの位置の FIFO / ディレクトリで止まらない (#643)。**
    def test_write_pid_refuses_a_non_regular_lock_file
      daemon = create
      File.mkfifo(daemon.pid_lock_file)

      Timeout.timeout(5) do
        capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      end

      assert_include(daemon.logs.map {|_severity, message| message[:reason]},
        'pid lock file invalid')

      File.unlink(daemon.pid_lock_file)
      Dir.mkdir(daemon.pid_lock_file)

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_path_not_exist(daemon.pid_file)
    end

    # 🔴🔴 **`tmp/pids` 自体が symlink なら起動しない (#632)。**
    # ⚠⚠ `O_NOFOLLOW` が効くのは**パスの最終要素だけ**なので、置き場所を
    # 差し替えられると**リンク先のファイルを掴まされる**。
    def test_write_pid_refuses_when_the_pid_dir_is_a_symlink
      elsewhere = File.join(@dir, 'elsewhere')
      FileUtils.mkdir_p(elsewhere)
      pids = File.join(@dir, 'tmp/pids')
      FileUtils.remove_entry(pids)
      File.symlink(elsewhere, pids)
      daemon = create
      victim = daemon.pid_file
      File.write(victim, 'secret')

      assert_raise(SystemExit) {daemon.send(:write_pid)}
      assert_equal('secret', File.read(victim), 'リンク先のファイルを壊さないこと')
    end

    # 🔴🔴 **最終要素だけ見ても足りない (#632 Codex P1)。**
    #
    # ⚠⚠ `tmp` の側を symlink にすれば、`tmp/pids` は**本物のディレクトリ**なので
    # 検査を通る — 🔴 実測で victim が pid の数字で上書きされた。
    def test_write_pid_refuses_when_an_ancestor_is_a_symlink
      elsewhere = File.join(@dir, 'elsewhere')
      FileUtils.mkdir_p(File.join(elsewhere, 'pids'))
      FileUtils.remove_entry(File.join(@dir, 'tmp'))
      File.symlink(elsewhere, File.join(@dir, 'tmp'))
      daemon = create
      victim = daemon.pid_file
      File.write(victim, 'secret')

      assert_raise(SystemExit) {daemon.send(:write_pid)}
      assert_equal('secret', File.read(victim), 'リンク先のファイルを壊さないこと')
    end

    # ⚠ **拒むときは原因の段を名乗る。** 🔴 `tmp/pids` を出すと、運用者は
    # 「ディレクトリはあるのに」となる（symlink なのは `tmp` の側）。
    def test_write_pid_names_the_unusable_directory
      elsewhere = File.join(@dir, 'elsewhere')
      FileUtils.mkdir_p(File.join(elsewhere, 'pids'))
      FileUtils.remove_entry(File.join(@dir, 'tmp'))
      File.symlink(elsewhere, File.join(@dir, 'tmp'))
      daemon = create

      output = capture_stderr do
        assert_raise(SystemExit) {daemon.send(:write_pid)}
      end

      assert_match(/#{Regexp.escape(File.join(@dir, 'tmp'))}'/, output)
    end

    # ⚠⚠ **作業ディレクトリより上は見ない (#632)。** 🔴 Capistrano 式の `current` のように
    # **上に symlink を置く運用は正当**で、そこを拒むと配置ごと壊す。
    def test_write_pid_allows_a_symlinked_working_dir
      real = File.join(@dir, 'releases/1')
      FileUtils.mkdir_p(File.join(real, 'tmp/pids'))
      link = File.join(@dir, 'current')
      File.symlink(real, link)
      daemon = Stub.new({application: 'GinsengDaemonTest', working_dir: link})

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # ⚠ **素のディレクトリなら従来どおり取れる。** 🔴 置き場所の検査を入れたことで
    # **普通の起動が拒まれていないこと**を固定する。
    def test_write_pid_accepts_a_plain_pid_dir
      daemon = create

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # 🔴🔴 **FIFO を置かれても止まらないこと (#633 Codex P1)。**
    #
    # pid ファイルの位置に FIFO があると、⚠⚠ **書き手が現れるまで `open` も `read` も
    # 返らない** — `status` / `start` / `restart` が丸ごとハングする。
    # ⚠ このファイルは `LOCK_NB` でハングを避けているのに、読む側から入られていた。
    def test_pid_does_not_block_on_a_fifo
      daemon = create
      File.mkfifo(daemon.pid_file)

      Timeout.timeout(5) do
        assert_nil(daemon.pid)
        assert_equal(:dead, daemon.alive_state)
        assert_raise(SystemExit) {daemon.send(:write_pid)}
      end
    end

    # 🔴 **中身が読めてしまう FIFO でも、pid として受け取らないこと (#633)。**
    # ⚠ 書き手が居ると `O_NONBLOCK` でも中身は読める。**型で弾く**のはそのため。
    def test_pid_ignores_a_fifo_with_a_writer
      daemon = create
      File.mkfifo(daemon.pid_file)
      File.open(daemon.pid_file, File::RDONLY | File::NONBLOCK) do |_reader|
        File.open(daemon.pid_file, File::WRONLY | File::NONBLOCK) do |writer|
          writer.write(Process.ppid.to_s)
          writer.flush

          Timeout.timeout(5) {assert_nil(daemon.pid, 'FIFO の中身を pid にしないこと')}
        end
      end
    end

    # 🔴🔴 **書いたあとの失敗で起動しないこと (#633 Codex P2 / #643)。**
    #
    # ⚠ `rename` まで届かなければ pid ファイルは自分のものになっていない。
    # ⚠⚠ **作った一時ファイルは残さない** — 名前の形で掃除すると他人のファイルを
    # 消しうるので、あとから拾う手段が無い。
    def test_write_pid_does_not_start_after_a_failed_rename
      stale = unused_pid
      daemon = create(pid: stale)
      original = File.method(:rename)
      File.define_singleton_method(:rename) {|_from, to| raise Errno::EIO, to}

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      File.define_singleton_method(:rename, original)

      assert_equal(stale, daemon.pid, 'pid ファイルは元のまま')
      assert_equal([], Dir.glob("#{daemon.pid_file}.*.tmp"), '一時ファイルを残さないこと')
    ensure
      File.define_singleton_method(:rename, original) if original
    end

    # 🔴🔴 **一時ファイルへの書き込み（close / writeback）の失敗でも起動しないこと。**
    def test_write_pid_does_not_start_after_a_late_write_error
      daemon = create
      original = File.method(:open)
      File.define_singleton_method(:open) do |path, *args, &block|
        next original.call(path, *args, &block) unless args.first == Daemon::PidFile::PID_TEMP_OPEN_FLAGS
        original.call(path, *args) do |file|
          file.define_singleton_method(:write) {|*| raise Errno::ENOSPC, path}
          next block.call(file)
        end
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      File.define_singleton_method(:open, original)

      assert_path_not_exist(daemon.pid_file)
      assert_equal([], Dir.glob("#{daemon.pid_file}.*.tmp"), '一時ファイルを残さないこと')
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # 🔴🔴 **`O_NOFOLLOW` の errno はプラットフォームで違う (#633)。**
    #
    # Linux / macOS は `ELOOP`、**FreeBSD は `EMLINK`**（キュアスタ！の本番は FreeBSD）。
    # ⚠⚠ **errno を列挙すると、そこでだけ例外が突き抜ける** — `run_restart` の子は
    # stderr を `/dev/null` へ付け替えているので、backtrace すら残らない。
    def test_write_pid_gives_up_cleanly_on_a_freebsd_style_nofollow_error
      daemon = create(pid: unused_pid)
      original = File.method(:open)
      File.define_singleton_method(:open) do |path, *args, &block|
        raise Errno::EMLINK, path if args.first == Daemon::PidFile::PID_LOCK_OPEN_FLAGS
        next original.call(path, *args, &block)
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal([[:error, 'pid lock file unusable', 'Errno::EMLINK']],
        daemon.logs.map {|severity, message| [severity, message[:reason], message[:error]]})
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # ⚠⚠ **ロック専用ファイルを作れないときも、例外のまま抜けないこと。**
    #
    # `tmp/pids` が書けない・ro・満杯・fd 枯渇のとき、⚠⚠ **`run_restart` の子では
    # backtrace も消え、親は exit 0 で返る** — 落ちているのにログが 1 行も増えない
    # （旧版の `create_pid_file` で出た赤と同じ形）。
    def test_write_pid_gives_up_cleanly_when_the_lock_file_cannot_be_created
      daemon = create
      original = File.method(:open)
      File.define_singleton_method(:open) do |path, *args, &block|
        raise Errno::EACCES, path if args.first == Daemon::PidFile::PID_LOCK_OPEN_FLAGS
        next original.call(path, *args, &block)
      end

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal([[:error, 'pid lock file unusable', 'Errno::EACCES']],
        daemon.logs.map {|severity, message| [severity, message[:reason], message[:error]]})
    ensure
      File.define_singleton_method(:open, original) if original
    end

    # ⚠ **ロック操作そのものの失敗も理由を名乗る**（リリース前レビュー）。
    # 例外のまま抜けると `run_start` の rescue が `Could not start` と言うだけで、
    # 理由がロックだと読めない。
    def test_write_pid_names_a_failed_lock
      daemon = create
      daemon.define_singleton_method(:lock_pid_file) {|_file| raise Errno::ENOLCK, 'flock'}

      capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}
      assert_equal([[:error, 'pid lock failed', 'Errno::ENOLCK']],
        daemon.logs.map {|severity, message| [severity, message[:reason], message[:error]]})
    end

    # 🔴 **pid ファイルの位置の symlink は置き換えない (#629 / #643)。**
    #
    # ⚠ `rename` なら symlink の先には書かないので壊れはしないが、この位置に symlink が
    # 置かれる正当な形が無いので、止めて知らせる（旧方式では、辿ると中身が pid の数字で
    # 上書き＋ truncate された）。
    def test_write_pid_refuses_a_symlinked_pid_file
      daemon = create
      victim = File.join(@dir, 'victim')
      File.write(victim, 'do not touch')
      File.symlink(victim, daemon.pid_file)

      output = capture_stderr {assert_raise(SystemExit) {daemon.send(:write_pid)}}

      assert_equal('do not touch', File.read(victim), 'リンク先を書き替えないこと')
      # ⚠ 後ろの `O_NOFOLLOW` の open も止めるが、それだと理由が「lock failed」になって原因が読めない。
      assert_match(/is not a valid PID file \(link\)/, output)
    end

    # ⚠⚠ **上限の内側は通ること。** 🔴 外側だけを測ると、`<` と `<=` の取り違えを
    # 素通りさせる（実際、上限を 11 バイトや 4096 バイトへ動かしてもスイートは
    # 全緑だった — リリース前レビューの実測）。
    def test_pid_accepts_the_boundaries
      daemon = create

      # 番号の上端ちょうど（`pid_t` の最大）。
      File.write(daemon.pid_file, '2147483647')

      assert_equal(2_147_483_647, daemon.pid)

      # 読む量の上限ちょうど（64 バイト）。⚠ 期待値は**リテラル**で置く — 定数から
      # 作ると、実装と一緒に動いて何も固定しない。
      File.write(daemon.pid_file, "123#{' ' * 61}")

      assert_equal(64, File.size(daemon.pid_file))
      assert_equal(123, daemon.pid)
    end

    # ⚠⚠ **不正な UTF-8 バイトで例外を上げないこと。** 🔴 長さを渡さない `File.read` は
    # UTF-8 で返るので、`strip` / `match?` が `Encoding::CompatibilityError` を上げ、
    # `pid` を呼んだ側が落ちる（`run_restart` は途中で抜けて後継を fork しない）。
    def test_pid_tolerates_invalid_byte_sequences
      daemon = create
      File.binwrite(daemon.pid_file, "123\xFF")

      assert_nothing_raised {daemon.pid}
      assert_nil(daemon.pid)
    end

    # ⚠⚠ **範囲外の番号でも「起動を永久に拒む」に落ちないこと (#629 Codex P2)。**
    def test_write_pid_reclaims_a_pid_file_out_of_range
      daemon = create
      File.write(daemon.pid_file, '9999999999')

      assert_nothing_raised(SystemExit) {daemon.send(:write_pid)}
      assert_equal(Process.pid, daemon.pid)
    end

    # ⚠ **pid ファイルは丸ごと読まない (#629)。** 数桁と改行しか入らないので、
    # 🔴 壊れたファイルや細工されたファイルをメモリへ載せる理由が無い。
    def test_read_pid_file_is_bounded
      daemon = create
      File.write(daemon.pid_file, '9' * 10_000)

      # ⚠ 期待値は**リテラル**（65 = 上限 64 ＋ 超過を知るための 1 バイト）。
      # 🔴 定数から作ると実装と一緒に動いて、上限が何であっても緑になる。
      assert_equal(65, daemon.send(:read_pid_file).bytesize,
        '上限を超えていることが分かるだけ余分に読むこと')
    end

    # ⚠⚠ **排他は分岐を並べても測れない。実際に同時へ走らせる (#622 / #643)。**
    def test_write_pid_has_exactly_one_winner
      daemon = create
      # ⚠ **バリアを張らないと「同時」にならない。** 逐次に走っても同じ結果になる
      # ので、それでは排他ではなく「敗者が拒まれること」しか測れない（リリース前レビュー）。
      gate = IO.pipe
      # ⚠⚠ **勝った側は、全員の結果が出るまで生かしておく。** 先に終わると pid が
      # 死んだ番号になり、後から来た側が正当に置き換えて「勝つ」。
      hold = IO.pipe
      results = IO.pipe
      children = Array.new(4) do
        fork do
          [gate.last, hold.last, results.first].each(&:close)
          $stderr.reopen(File::NULL)
          gate.first.read(1)
          outcome = begin
            daemon.send(:write_pid)
            'W'
          rescue SystemExit
            daemon.logs.last&.last&.dig(:reason) == 'already running' ? 'A' : 'C'
          end
          results.last.write(outcome)
          results.last.close
          hold.first.read(1)
          exit!(0)
        end
      end
      [gate.first, hold.first, results.last].each(&:close)
      gate.last.write('x' * children.size)
      gate.last.close
      outcome = results.first.read
      hold.last.close
      children.each {|child| Process.waitpid(child)}

      assert_equal(4, outcome.size)
      assert_equal(1, outcome.count('W'), '勝てるのは 1 本だけ')
      # 🔴 **負けた側は「already running」で終わること**（リリース前レビュー）。周回の間で
      # 待たないと、勝ち側がロックを握っている数 ms で周回を使い切り、原因の読めない
      # 「Could not acquire」になる。
      assert_equal(3, outcome.count('A'), "負け方: #{outcome}")
      assert_path_exist(daemon.pid_file)
    end

    private

    # 読む経路の `File.open` にだけ errno を注入する。
    #
    # ⚠⚠ **注入点は実装が実際に通る場所に置くこと。** 🔴 `File.read` / `File.file?` に
    # 挿していた版は、実装が `File.open` を使うようになった時点で**何も測らなくなった**
    # （リリース前レビューで踏んだ形と同じ）。
    # `on:` を渡すと**その回の読み取りだけ**失敗する。⚠⚠ **何回目で失敗するかで
    # 通る道が変わる** — 1 回目なら「読めない」で即拒み、2 回目なら `alive_state` の
    # 中で失敗するので、そこを区別できないと窓が残る（#635 Codex P2）。
    def stub_read_error(daemon, error, once: false, on: nil)
      target = daemon.pid_file
      original = File.method(:open)
      reads = 0
      File.define_singleton_method(:open) do |path, *args, &block|
        if path == target && args.first == Daemon::PidFile::PID_FILE_READ_FLAGS
          reads += 1
          raise error, path if on ? reads == on : !(once && reads > 1)
        end
        next original.call(path, *args, &block)
      end
      return original
    end

    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      return $stdout.string
    ensure
      $stdout = original
    end

    # `PATH` の先頭に偽の `ps` を置く (#699)。起動された番号を `pids` に残す。
    def with_fake_ps(body)
      path = ENV.fetch('PATH', nil)
      Dir.mktmpdir do |dir|
        script = File.join(dir, 'ps')
        File.write(script, "#!/bin/sh\necho $$ >> '#{dir}/pids'\n#{body}\n")
        File.chmod(0o755, script)
        ENV['PATH'] = "#{dir}:#{path}"
        yield dir
      end
    ensure
      ENV['PATH'] = path
    end

    # ⚠ KILL の回収は別スレッドなので、少し待つ。
    def gone?(pid)
      100.times do
        return true if Process.alive_state(pid) == :dead
        sleep 0.02
      end
      return false
    end

    # `process_pattern` を宣言し、`ps` の答えを差し替えた常駐 (#676)。
    def identified(pattern, line)
      daemon = create
      daemon.define_singleton_method(:process_pattern) {pattern}
      daemon.define_singleton_method(:process_command_line) {|_found| line} unless line.nil?
      return daemon
    end

    # ⚠ `warn` の行も測る。🔴 ログの `reason` だけ見ていると、**運用者が実際に読む
    # 文言**（`(PID )` のような壊れた形）を素通りさせる。
    def capture_stderr
      original = $stderr
      $stderr = StringIO.new
      yield
      return $stderr.string
    ensure
      $stderr = original
    end

    def create(pid: nil, error: nil)
      daemon = Stub.new({application: 'GinsengDaemonTest', working_dir: @dir, error:})
      # ⚠ **同じ working_dir を使い回すので、状態は毎回作り直す。**
      # 🔴 `pid:` 無しを「pid ファイルが無い」の意味で使うテストが、前のテストの
      # 書いたものを拾っていた。
      FileUtils.rm_f(daemon.pid_file)
      File.write(daemon.pid_file, pid.to_s) if pid
      return daemon
    end

    # 使われていない pid。実際に存在しないことを確かめてから返す。
    def unused_pid
      (2**15).downto(2) do |pid|
        Process.kill(0, pid)
      rescue Errno::ESRCH
        return pid
      rescue Errno::EPERM # rubocop:disable Lint/SuppressedException
      end
      return nil
    end
  end
end
