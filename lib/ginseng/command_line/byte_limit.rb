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
    #   （⚠ 持つ量は最大で上限の 2 倍）
    # - 超えたら読むのをやめ（残りは読み捨てる）、**子をプロセスグループごと止めて**
    #   `TooLargeError` を上げる。止め方は締切と同じ（TERM → 猶予 → KILL。→ `Deadline`）
    #   - ⚠ 止められない相手も締切と同じ。文言に `still running` が入る
    # - ⚠ **上限までに読んだ分は `stdout` / `stderr` に残す**（診断用）。超えた側は上限ちょうどで
    #   切るので、文字の途中で切れうる。`status` は nil
    # - ⚠ **締切と同じく、別のプロセスグループで起こす**（端末の Ctrl-C は届かず、入力も読めない）。
    #   締切と併せて使える。`io:` で流すときは、超えた行は流さない
    # - ⚠ `TooLargeError` は `GatewayError` の子。HTTP の上限と同じ `rescue` で受けられる
    # - ⚠ Windows はプロセスグループが使えないので、受けない（`ArgumentError`）
    module ByteLimit
      # 上限を超えたあと、残りを読み捨てる単位（バイト）。⚠ 上限の無い経路の読み方には効かない。
      CHUNK_BYTES = 64 * 1024

      # 読み手の番号から、出力の名前へ。⚠ 文言とログに出す。
      STREAM_NAMES = ['stdout', 'stderr'].freeze

      private_constant :CHUNK_BYTES, :STREAM_NAMES

      private

      # ⚠ **受け取る側で検査する。** 正の整数か nil だけ受ける（0 や負の数を「上限なし」にすると、
      # 書き間違いが黙って上限を外す）。
      def byte_limit(max_bytes)
        return nil if max_bytes.nil?
        unless max_bytes.is_a?(Integer) && max_bytes.positive?
          raise ArgumentError, "max_bytes must be a positive Integer (#{max_bytes.inspect})"
        end
        raise ArgumentError, 'max_bytes is not supported on Windows' if environment_class.win?
        return max_bytes
      end

      # 上限つきでパイプを読む。超えたらブロックを呼び、残りは読み捨てて、上限までの分を返す。
      # ⚠ 流すときは 1 行ずつ（`Stream#drain` と同じ）。⚠ 1 行は上限 ＋ 1 バイトで区切る —
      # 改行の無い巨大な行も、上限を超えた時点で止まる。
      def drain_limited(io, sink, max_bytes, &)
        return read_limited(io, max_bytes, &) unless sink
        buffer = String.new(encoding: io.external_encoding || Encoding.default_external)
        patterns = nil
        io.each_line(max_bytes + 1) do |line|
          break overflow(io, buffer, line, max_bytes, &) if over?(buffer, line, max_bytes)
          buffer << line
          patterns ||= stream_mask_patterns(line.encoding)
          sink.write(mask_line(line, patterns)) if sink.live?
        end
        return buffer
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

      # 上限ちょうどまで足し、知らせてから、残りを読み捨てる。
      # ⚠⚠ **読むのをやめない。** パイプを読み続けないと、締切の経路の「止まったか（出力が閉じたか）」を
      # 測れない（→ `Deadline`）。読み捨てるのでメモリは増えない。
      def overflow(io, buffer, piece, max_bytes)
        buffer << piece.byteslice(0, max_bytes - buffer.bytesize)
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
