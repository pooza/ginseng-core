# frozen_string_literal: true

module Ginseng
  class CommandLine
    # 出力の上限つきの `exec(max_bytes:)` (#772)。HTTP の `max_bytes:`（#526）と同じ形。
    #
    # ⚠⚠ 上限が無いと、子の出力を全部メモリに載せてから利用側のパーサへ渡す。
    # 実測（pooza/tomato-shrieker の 4.16.0 リリース前レビュー）: 改行の無い 50MB の出力を
    # iCalendar として読ませると、RSS 4GB・9 秒。
    #
    # - **上限は stdout と stderr のそれぞれに掛かる。** どちらかが超えたら止める
    #   （⚠ `stdout` / `stderr` として持つ量は、合わせて最大で上限の 2 倍）
    # - 超えたら、超えた分は持たずに読み捨て、**子をプロセスグループごと止めて**
    #   `TooLargeError` を上げる。止め方は締切と同じ（TERM → 猶予 → KILL。→ `Deadline`）
    #   - ⚠ 止められない相手も締切と同じ。文言に `still running` が入る
    #   - ⚠ 締切が先に来たら、締切のほう（`Timeout::Error`）。止めている間に超えても変わらない
    # - ⚠ **上限までに読んだ分は `stdout` / `stderr` に残す**（診断用）。超えた側は上限ちょうどで
    #   切るので、文字の途中で切れうる。`status` は nil
    #   - ⚠ ただし、止められなかったとき（`still running`）は、読み終えていない側が nil（締切と同じ）
    # - ⚠ **締切と同じく、別のプロセスグループで起こす**（端末の Ctrl-C は届かず、入力も読めない）。
    #   締切と併せて使える。`io:` で流すときは、超えた行は流さない
    # - ⚠ `TooLargeError` は `GatewayError` の子。HTTP の上限と同じ `rescue` で受けられる
    # - ⚠ Windows はプロセスグループが使えないので、受けない（`ArgumentError`）
    # - ⚠ 上限と併せて渡す `timeout:` は、負の数・数でないものを `ArgumentError` にする。🔴 この経路は
    #   締切が無くても通るので、検査しないと書き間違いが黙って「締切なし」になる
    module ByteLimit
      # 上限つきの経路で 1 回に読む単位（バイト）。超えたあとの読み捨ても同じ単位。
      # ⚠ 上限の無い経路の読み方には効かない。
      CHUNK_BYTES = 64 * 1024

      # 読み手の番号から、出力の名前へ。⚠ 文言とログに出す。
      STREAM_NAMES = ['stdout', 'stderr'].freeze

      private_constant :CHUNK_BYTES, :STREAM_NAMES

      private

      # ⚠ **受け取る側で検査する。** 正の整数か nil だけ受ける（0 や負の数を「上限なし」にすると、
      # 書き間違いが黙って上限を外す）。⚠ 併せて渡す `timeout:` もここで見る（見出し）。
      def byte_limit(max_bytes, timeout)
        return nil if max_bytes.nil?
        unless max_bytes.is_a?(Integer) && max_bytes.positive?
          raise ArgumentError, "max_bytes must be a positive Integer (#{max_bytes.inspect})"
        end
        unless timeout.nil? || (timeout.is_a?(Numeric) && !timeout.negative?)
          raise ArgumentError, "timeout must be a non-negative number (#{timeout.inspect})"
        end
        raise ArgumentError, 'max_bytes is not supported on Windows' if environment_class.win?
        return max_bytes
      end

      # 上限つきでパイプを読む。超えたらブロックを呼び、残りは読み捨てて、上限までの分を返す。
      # ⚠ 流すときは 1 行ずつ（`Stream#drain` と同じ）。超えた行（上限をまたぐ行）は流さない。
      # 🔴 **流すときも `each_line` で読まない (#783 Codex P2)。** `each_line` は改行か EOF が来るまで
      # 戻らないので、行の途中で上限を超えた子（`12345678\n` のあと `ab` を書いて眠る・上限 10）を、
      # 子が次の改行を書くまで止められなかった（締切が無ければ永久に）。読めた分ずつ数え、行は自前で切る。
      # 🔴 **行は、読んだ全体（`buffer`）の中の位置で切る（7.3.0 リリース前レビュー）。** 行ごとに残りを
      # 詰め直す形（`slice!`）では、細かい行で 13 倍遅く、読む手が遅れて**締切つきで終わるはずの
      # コマンドが締切で止められた**（`Stream` の 6.1.0 と同じ形）。⚠ 改行を探すのも、足した分からだけ。
      def drain_limited(io, sink, max_bytes, &)
        return read_limited(io, max_bytes, &) unless sink
        encoding = io.external_encoding || Encoding.default_external
        buffer = String.new(encoding: Encoding::BINARY)
        patterns = stream_mask_patterns(encoding)
        head = 0
        loop do
          chunk = io.readpartial(CHUNK_BYTES)
          over = over?(buffer, chunk, max_bytes)
          from = buffer.bytesize
          buffer << chunk.byteslice(0, max_bytes - from)
          head = each_line_from(buffer, head, from) do |line|
            emit_line(line, sink, patterns, encoding)
          end
          break discard_rest(io, buffer, &) if over
        rescue EOFError
          emit_line(buffer.byteslice(head..), sink, patterns, encoding) if head < buffer.bytesize
          break
        end
        return buffer.force_encoding(encoding)
      end

      # `buffer` の `from` から先にある改行までを、`head`（まだ流していない行の頭）から 1 行ずつ渡す。
      # 次の `head` を返す。⚠ `buffer` は BINARY なので、位置はバイトで数える。
      def each_line_from(buffer, head, from)
        while (index = buffer.index("\n", from))
          yield buffer.byteslice(head, index - head + 1)
          head = from = index + 1
        end
        return head
      end

      # 🔴 **流し先へは、読んだ全体と切り離した文字列を渡す (#784 Codex P2)。** `byteslice` の末尾の切り出しは
      # 全体と記憶を共有する（`.b` / `dup` も同じ）ので、行を持ち続ける流し先（非同期のロガーなど）が
      # 全体を手放させず、足すたびの複製が積み上がる。⚠ 空の文字列へ `<<` で足すと、本当に複製される。
      def emit_line(line, sink, patterns, encoding)
        return unless sink.live?
        copy = String.new(encoding: Encoding::BINARY) << line
        sink.write(mask_line(copy.force_encoding(encoding), patterns))
      end

      # ⚠ 読む単位は `CHUNK_BYTES`。全体はパイプの符号化にする（`IO#read` と同じ）。
      def read_limited(io, max_bytes, &)
        buffer = String.new(encoding: Encoding::BINARY)
        loop do
          chunk = io.readpartial(CHUNK_BYTES)
          break overflow(io, buffer, chunk, max_bytes, &) if over?(buffer, chunk, max_bytes)
          buffer << chunk
        rescue EOFError
          break
        end
        return buffer.force_encoding(io.external_encoding || Encoding.default_external)
      end

      def over?(buffer, piece, max_bytes)
        return buffer.bytesize + piece.bytesize > max_bytes
      end

      # 上限ちょうどまで足してから、残りを読み捨てる。
      def overflow(io, buffer, piece, max_bytes, &)
        buffer << piece.byteslice(0, max_bytes - buffer.bytesize)
        return discard_rest(io, buffer, &)
      end

      # 知らせてから、残りを読み捨てる。
      # ⚠⚠ **パイプは閉じるまで読み続ける。** やめると、締切の経路の「止まったか（出力が閉じたか）」を
      # 測れない（→ `Deadline`）。読み捨てるのでメモリは増えない。
      def discard_rest(io, buffer)
        yield
        loop {io.readpartial(CHUNK_BYTES)}
      rescue EOFError
        return buffer
      end

      # 🔴 **`expire!` と同じく、文言にコマンドを載せない。** コマンドは error の行に出す。
      def overflow!(child, readers, max_bytes)
        stopped = settle(child, readers)
        name = STREAM_NAMES[child.overflow]
        @logger.error(
          command: masked_to_s, dir: masked_dir, env: masked_env, user: @user, pid: child.pid,
          max_bytes:, stream: name,
          message: overflow_message(stopped)
        )
        detail = stopped ? '' : "; still running: output still held, pid #{child.pid}"
        raise TooLargeError, "Command output exceeded #{max_bytes} bytes (#{name}#{detail})"
      end

      def overflow_message(stopped)
        return 'output too large' if stopped
        return 'output too large, but the child could not be stopped'
      end
    end
  end
end
