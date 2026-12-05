defmodule NpcServer.SpendFixtures do
  @moduledoc """
  只测试：花费额度用例共用的运行环境（`NpcServer.SpendBudget.Config.load!/1` 的输入）与时刻换算。

  价目数值沿用 2026-11-19 按美元核对的 deepseek-flash（高峰入未命中 0.3 / 命中 0.006 / 出 1.2，非高峰各取一半）；2026-12-05 起
  配置按人民币元读，这里只作“元 / 百万 token”的测试价——计价逐 token 线性、与币种无关，用例里的金额都按这组数手算。
  生产的人民币价见 `deploy/.env.example`。高峰时段照官方原文写成 UTC 工作日规则：周一至周五 UTC 01:00–04:00 与 06:00–10:00，其余（含周末）为非高峰；
  中国法定节假日不建模（按高峰计，多计不少计）。
  """

  @prices %{
    "deepseek-flash" => %{
      "peak" => %{"miss" => 0.3, "hit" => 0.006, "out" => 1.2},
      "off_peak" => %{"miss" => 0.15, "hit" => 0.003, "out" => 0.6}
    }
  }

  @doc "合法的一组运行环境（上限 65 元、停止线 90%，测试值）；`overrides` 覆盖或增删键（值为 nil 即删掉这个键）。"
  def env(overrides \\ %{}) do
    %{
      "NPC_LIFE_HINDSIGHT_URL" => "http://127.0.0.1:9",
      "NPC_SPEND_LIMIT_CNY" => "65",
      "NPC_SPEND_STOP_RATIO" => "0.9",
      "NPC_SPEND_PRICES_CNY" => Jason.encode!(@prices),
      "NPC_SPEND_PEAK_UTC" => "mon-fri 01:00-04:00,06:00-10:00",
      "NPC_JEV_API" => "openai",
      "NPC_JEV_MODEL" => "deepseek-flash",
      "NPC_REFLECT_MODEL" => "deepseek-flash"
    }
    |> Map.merge(overrides)
    |> Map.reject(fn {_, value} -> value == nil end)
  end

  @doc "ISO 8601（带时区）→ Unix 毫秒。"
  def ms(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at, :millisecond)
  end
end
