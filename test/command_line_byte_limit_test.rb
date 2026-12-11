# frozen_string_literal: true

module Ginseng
  # `exec(max_bytes:)`（出力の上限・#772）。
  class CommandLineByteLimitTest < TestCase
    def disable?
      return true if environment_class.win?
      return false
    end

    def setup
      @command = CommandLine.new
    end

    # ⚠⚠ **ここの芯。** 改行の無い巨大な出力を、上限で止める（読み切ってから捨てるのでは意味が無い）。
    def test_stops_at_the_limit
      @command.args = ['sh', '-c', 'head -c 50000000 /dev/zero | tr "\\0" a']
      started = monotonic

      error = assert_raise(TooLargeError) {@command.exec(max_bytes: 100_000)}

      assert_operator(monotonic - started, :<, 5)
      assert_equal('Command output exceeded 100000 bytes (stdout)', error.message)
      assert_equal('a' * 100_000, @command.stdout)
      assert_nil(@command.status)
      assert_kind_of(Integer, @command.pid)
    end

    # 🔴 **待っていない側の読み手が超えても、すぐ気づいて止める。** 読み手を 1 本ずつ `join` で待つと、
    # stdout が閉じるまで（締切が無ければ子が終わるまで）気づけない。
    def test_stops_on_stderr_while_stdout_is_open
      nap = unique_sleep
      @command.args = ['sh', '-c', "head -c 1000000 /dev/zero >&2; #{nap}"]
      started = monotonic

      error = assert_raise(TooLargeError) {@command.exec(max_bytes: 1000)}

      assert_operator(monotonic - started, :<, 5)
      assert_match(/\(stderr\)\z/, error.message)
      assert_equal('', @command.stdout)
      assert_equal(1000, @command.stderr.bytesize)
      assert_empty(running(nap))
    end

    def test_within_the_limit
      @command.args = ['sh', '-c', 'printf %0100d 0; printf %0100d 0 >&2']

      assert_equal(0, @command.exec(max_bytes: 100))
      assert_equal(100, @command.stdout.bytesize)
      assert_equal(100, @command.stderr.bytesize)

      @command.args = ['sh', '-c', 'printf %0101d 0']

      assert_raise(TooLargeError) {@command.exec(max_bytes: 100)}
    end

    # ⚠ 符号化は上限の無いときと同じ（パイプの符号化）。
    def test_keeps_the_encoding
      @command.args = ['echo', 'あいう']
      @command.exec

      expected = @command.stdout
      @command.exec(max_bytes: 100)

      assert_equal(expected, @command.stdout)
      assert_equal(expected.encoding, @command.stdout.encoding)
    end

    # 🔴 TERM を無視する相手は KILL で止める（締切と同じ）。
    def test_escalates_to_kill
      nap = unique_sleep
      @command.args = ['sh', '-c', "trap '' TERM; head -c 10000 /dev/zero; #{nap}; #{nap}"]

      assert_raise(TooLargeError) {@command.exec(max_bytes: 100)}
      assert_empty(running(nap))
    end

    # ⚠ 締切と併せて使える。先に来たほうで止まる。
    def test_with_timeout
      nap = unique_sleep
      @command.args = ['sh', '-c', nap]

      assert_raise(Timeout::Error) {@command.exec(timeout: 0.5, max_bytes: 100)}
      assert_empty(running(nap))

      @command.args = ['sh', '-c', "head -c 10000 /dev/zero; #{nap}"]

      assert_raise(TooLargeError) {@command.exec(timeout: 10, max_bytes: 100)}
      assert_empty(running(nap))
    end

    # ⚠ 流すときは、超えた行は流さない。それまでの行は流れている。
    def test_with_io
      sink = StringIO.new
      @command.args = ['sh', '-c', 'echo first; echo second; head -c 1000 /dev/zero; echo']

      assert_raise(TooLargeError) {@command.exec(io: sink, max_bytes: 100)}
      assert_equal("first\nsecond\n", sink.string)
      assert_equal(100, @command.stdout.bytesize)
    end

    # 🔴 **行の途中で超えても、改行を待たずに止める (#783 Codex P2)。** `each_line` で読んでいた頃は、
    # 子が次の改行を書くまで（ここでは眠り終わるまで）止められなかった。
    def test_with_io_stops_in_the_middle_of_a_line
      nap = unique_sleep
      sink = StringIO.new
      @command.args = ['sh', '-c', "printf '12345678\\n'; printf ab; #{nap}"]
      started = monotonic

      assert_raise(TooLargeError) {@command.exec(io: sink, max_bytes: 10)}

      assert_operator(monotonic - started, :<, 5)
      assert_equal("12345678\n", sink.string)
      assert_equal("12345678\na", @command.stdout)
      assert_empty(running(nap))
    end

    # ⚠ 改行の無い最後の行も流す（上限の無いときの `each_line` と同じ）。
    def test_with_io_streams_the_last_line_without_newline
      sink = StringIO.new
      @command.args = ['sh', '-c', 'printf "a\\nb"']

      assert_equal(0, @command.exec(io: sink, max_bytes: 100))
      assert_equal("a\nb", sink.string)
      assert_equal("a\nb", @command.stdout)
    end

    # 🔴 **文言にコマンドを載せない。** 行は伏せる（`log_exec` と同じ）。
    def test_masks_the_log
      logger = Logger.new
      logs = []
      logger.define_singleton_method(:error) {|message| logs.push(logger.create_message(message))}
      @command.instance_variable_set(:@logger, logger)
      @command.secrets = ['s3cret']
      @command.args = ['sh', '-c', 'head -c 10000 /dev/zero', 's3cret']

      error = assert_raise(TooLargeError) {@command.exec(max_bytes: 100)}

      assert_not_include(error.message, 's3cret')
      assert_not_include(logs.last[:command], 's3cret')
      assert_equal('stdout', logs.last[:stream])
      assert_equal(100, logs.last[:max_bytes])
      assert_equal('output too large', logs.last[:message])
    end

    # 🔴 グループを抜けて書き続ける相手は止められない。それでも戻り、`still running` と言う。
    def test_returns_even_if_the_child_cannot_be_stopped
      omit('setsid is not available') unless system('command -v setsid >/dev/null 2>&1')
      @command.args = ['sh', '-c', 'setsid sh -c "while :; do echo yyyyyyyy; done" & wait']
      started = monotonic

      error = assert_raise(TooLargeError) {@command.exec(max_bytes: 1000)}

      assert_operator(monotonic - started, :<, 6)
      assert_match(/still running/, error.message)
    end

    # ⚠ **受け取る側で検査する。** 0 や負の数を「上限なし」にしない。
    def test_rejects_invalid_limits
      @command.args = ['true']

      [0, -1, 1.5, '10'].each do |value|
        assert_raise(ArgumentError, value.inspect) {@command.exec(max_bytes: value)}
      end
    end

    private

    def monotonic
      return Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def unique_sleep
      return "sleep 30.#{SecureRandom.random_number(10**8).to_s.rjust(8, '0')}"
    end

    # ⚠ KILL はグループへ送った時点で戻る。消えるまでの一瞬を待ってから数える。
    def running(command)
      pids = []
      20.times do
        pids = `pgrep -f '^#{command}$'`.split
        break if pids.empty?
        sleep(0.1)
      end
      return pids
    end
  end
end
