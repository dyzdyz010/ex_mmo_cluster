defmodule MmoContracts.Weather.Blake3 do
  @moduledoc """
  纯 Elixir 实现的 BLAKE3-256 哈希（标准规范 `https://github.com/BLAKE3-team/BLAKE3-specs`），
  用于零外部依赖校验 Sekai 站点气候导出文件字节指纹，与 `b3sum` 及 Rust `blake3` 逐字节一致。
  """

  import Bitwise

  @iv {
    0x6A09E667,
    0xBB67AE85,
    0x3C6EF372,
    0xA54FF53A,
    0x510E527F,
    0x9B05688C,
    0x1F83D9AB,
    0x5BE0CD19
  }

  @msg_perm {2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8}
  @u32 0xFFFFFFFF

  @chunk_start 1
  @chunk_end 2
  @parent 4
  @root 8

  @doc "返回输入字节的 32 字节 BLAKE3 摘要。"
  @spec hash(binary()) :: <<_::256>>
  def hash(data) when is_binary(data) do
    chunks = split_chunks(data, 0, [])
    {cv, block_words, block_len, counter, flags} = reduce_chunks(chunks)
    out = compress(cv, block_words, counter, block_len, flags ||| @root)

    for i <- 0..7, into: <<>> do
      <<elem(out, i)::unsigned-little-32>>
    end
  end

  @doc "返回输入字节的小写 64 位十六进制 BLAKE3 指纹。"
  @spec hex(binary()) :: String.t()
  def hex(data) when is_binary(data), do: data |> hash() |> Base.encode16(case: :lower)

  # 按 1024 字节切块；空输入产生单个空块。
  defp split_chunks(<<>>, 0, []), do: [{0, <<>>}]
  defp split_chunks(<<>>, _idx, acc), do: Enum.reverse(acc)

  defp split_chunks(<<chunk::binary-size(1024), rest::binary>>, idx, acc),
    do: split_chunks(rest, idx + 1, [{idx, chunk} | acc])

  defp split_chunks(chunk, idx, acc), do: Enum.reverse([{idx, chunk} | acc])

  defp reduce_chunks([{0, chunk}]) do
    chunk_output(0, chunk)
  end

  defp reduce_chunks(chunks) do
    {stack, last_out} = push_chunks(chunks, [])
    merge_stack(stack, last_out)
  end

  defp push_chunks([{idx, chunk}], stack) do
    {stack, chunk_output(idx, chunk)}
  end

  defp push_chunks([{idx, chunk} | rest], stack) do
    cv = chaining_value(chunk_output(idx, chunk))
    total = idx + 1
    stack = merge_trailing_zeros(total, cv, stack)
    push_chunks(rest, stack)
  end

  defp merge_trailing_zeros(total, cv, [left | rest]) when (total &&& 1) == 0 do
    parent_cv = chaining_value(parent_output(left, cv))
    merge_trailing_zeros(total >>> 1, parent_cv, rest)
  end

  defp merge_trailing_zeros(_total, cv, stack), do: [cv | stack]

  defp merge_stack([], out), do: out

  defp merge_stack([left | rest], out) do
    merge_stack(rest, parent_output(left, chaining_value(out)))
  end

  defp chunk_output(chunk_counter, chunk) do
    blocks = split_blocks(chunk, [])
    process_chunk_blocks(blocks, @iv, chunk_counter, 0)
  end

  defp split_blocks(<<>>, []), do: [<<>>]
  defp split_blocks(<<>>, acc), do: Enum.reverse(acc)

  defp split_blocks(<<block::binary-size(64), rest::binary>>, acc),
    do: split_blocks(rest, [block | acc])

  defp split_blocks(block, acc), do: Enum.reverse([block | acc])

  defp process_chunk_blocks([block], cv, counter, idx) do
    flags = @chunk_end ||| if(idx == 0, do: @chunk_start, else: 0)
    {cv, block_words(block), byte_size(block), counter, flags}
  end

  defp process_chunk_blocks([block | rest], cv, counter, idx) do
    flags = if idx == 0, do: @chunk_start, else: 0
    next_cv = first_8(compress(cv, block_words(block), counter, 64, flags))
    process_chunk_blocks(rest, next_cv, counter, idx + 1)
  end

  defp parent_output(left_cv, right_cv) do
    words =
      {
        elem(left_cv, 0),
        elem(left_cv, 1),
        elem(left_cv, 2),
        elem(left_cv, 3),
        elem(left_cv, 4),
        elem(left_cv, 5),
        elem(left_cv, 6),
        elem(left_cv, 7),
        elem(right_cv, 0),
        elem(right_cv, 1),
        elem(right_cv, 2),
        elem(right_cv, 3),
        elem(right_cv, 4),
        elem(right_cv, 5),
        elem(right_cv, 6),
        elem(right_cv, 7)
      }

    {@iv, words, 64, 0, @parent}
  end

  defp chaining_value({cv, words, block_len, counter, flags}) do
    first_8(compress(cv, words, counter, block_len, flags))
  end

  defp block_words(block) do
    pad_len = 64 - byte_size(block)
    padded = block <> :binary.copy(<<0>>, pad_len)
    words_from_64(padded)
  end

  defp words_from_64(<<
         w0::unsigned-little-32,
         w1::unsigned-little-32,
         w2::unsigned-little-32,
         w3::unsigned-little-32,
         w4::unsigned-little-32,
         w5::unsigned-little-32,
         w6::unsigned-little-32,
         w7::unsigned-little-32,
         w8::unsigned-little-32,
         w9::unsigned-little-32,
         w10::unsigned-little-32,
         w11::unsigned-little-32,
         w12::unsigned-little-32,
         w13::unsigned-little-32,
         w14::unsigned-little-32,
         w15::unsigned-little-32
       >>) do
    {w0, w1, w2, w3, w4, w5, w6, w7, w8, w9, w10, w11, w12, w13, w14, w15}
  end

  defp compress(cv, m, counter, block_len, flags) do
    s = {
      elem(cv, 0),
      elem(cv, 1),
      elem(cv, 2),
      elem(cv, 3),
      elem(cv, 4),
      elem(cv, 5),
      elem(cv, 6),
      elem(cv, 7),
      elem(@iv, 0),
      elem(@iv, 1),
      elem(@iv, 2),
      elem(@iv, 3),
      counter &&& @u32,
      counter >>> 32 &&& @u32,
      block_len &&& @u32,
      flags &&& @u32
    }

    {s, m} = round_fn(s, m)
    {s, m} = round_fn(s, permute(m))
    {s, m} = round_fn(s, permute(m))
    {s, m} = round_fn(s, permute(m))
    {s, m} = round_fn(s, permute(m))
    {s, m} = round_fn(s, permute(m))
    {s, _} = round_fn(s, permute(m))

    {
      bxor(elem(s, 0), elem(s, 8)),
      bxor(elem(s, 1), elem(s, 9)),
      bxor(elem(s, 2), elem(s, 10)),
      bxor(elem(s, 3), elem(s, 11)),
      bxor(elem(s, 4), elem(s, 12)),
      bxor(elem(s, 5), elem(s, 13)),
      bxor(elem(s, 6), elem(s, 14)),
      bxor(elem(s, 7), elem(s, 15)),
      bxor(elem(s, 8), elem(cv, 0)),
      bxor(elem(s, 9), elem(cv, 1)),
      bxor(elem(s, 10), elem(cv, 2)),
      bxor(elem(s, 11), elem(cv, 3)),
      bxor(elem(s, 12), elem(cv, 4)),
      bxor(elem(s, 13), elem(cv, 5)),
      bxor(elem(s, 14), elem(cv, 6)),
      bxor(elem(s, 15), elem(cv, 7))
    }
  end

  defp round_fn(s, m) do
    s = g(s, 0, 4, 8, 12, elem(m, 0), elem(m, 1))
    s = g(s, 1, 5, 9, 13, elem(m, 2), elem(m, 3))
    s = g(s, 2, 6, 10, 14, elem(m, 4), elem(m, 5))
    s = g(s, 3, 7, 11, 15, elem(m, 6), elem(m, 7))
    s = g(s, 0, 5, 10, 15, elem(m, 8), elem(m, 9))
    s = g(s, 1, 6, 11, 12, elem(m, 10), elem(m, 11))
    s = g(s, 2, 7, 8, 13, elem(m, 12), elem(m, 13))
    s = g(s, 3, 4, 9, 14, elem(m, 14), elem(m, 15))
    {s, m}
  end

  defp g(s, ia, ib, ic, id, mx, my) do
    va = elem(s, ia)
    vb = elem(s, ib)
    vc = elem(s, ic)
    vd = elem(s, id)

    va = va + vb + mx &&& @u32
    vd = rotr32(bxor(vd, va), 16)
    vc = vc + vd &&& @u32
    vb = rotr32(bxor(vb, vc), 12)
    va = va + vb + my &&& @u32
    vd = rotr32(bxor(vd, va), 8)
    vc = vc + vd &&& @u32
    vb = rotr32(bxor(vb, vc), 7)

    s
    |> put_elem(ia, va)
    |> put_elem(ib, vb)
    |> put_elem(ic, vc)
    |> put_elem(id, vd)
  end

  defp rotr32(x, n), do: (x >>> n ||| x <<< (32 - n)) &&& @u32

  defp permute(m) do
    {
      elem(m, elem(@msg_perm, 0)),
      elem(m, elem(@msg_perm, 1)),
      elem(m, elem(@msg_perm, 2)),
      elem(m, elem(@msg_perm, 3)),
      elem(m, elem(@msg_perm, 4)),
      elem(m, elem(@msg_perm, 5)),
      elem(m, elem(@msg_perm, 6)),
      elem(m, elem(@msg_perm, 7)),
      elem(m, elem(@msg_perm, 8)),
      elem(m, elem(@msg_perm, 9)),
      elem(m, elem(@msg_perm, 10)),
      elem(m, elem(@msg_perm, 11)),
      elem(m, elem(@msg_perm, 12)),
      elem(m, elem(@msg_perm, 13)),
      elem(m, elem(@msg_perm, 14)),
      elem(m, elem(@msg_perm, 15))
    }
  end

  defp first_8(t) do
    {
      elem(t, 0),
      elem(t, 1),
      elem(t, 2),
      elem(t, 3),
      elem(t, 4),
      elem(t, 5),
      elem(t, 6),
      elem(t, 7)
    }
  end
end
