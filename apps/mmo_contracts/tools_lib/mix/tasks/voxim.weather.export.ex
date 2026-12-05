defmodule Mix.Tasks.Voxim.Weather.Export do
  @shortdoc "从 Sekai 站点气候导出文件标定并生成服务端权威 weather_climate.json"

  @moduledoc """
  分类：只测试／离线作者工具任务（决策稿 D4）。

  直接复用权威 `MmoContracts.Weather` 与 `MmoContracts.Weather.Calibration` 从 Sekai
  `site-climatology-*.json`（schema v1/v2）生成带 `export_blake3` 与 `generator_fingerprint` 的
  服务端权威 `weather_climate.json`。

  用法：

      mix voxim.weather.export <site-climatology.json> --out <weather_climate.json>
        [--auto-k | --k 0.6147900472889447]
        [--years 200]
        [--calendar-rate 1]
        [--world-ref-y 0.0]
        [--vertical-scale 1.0]
        [--lapse-rate 0.0065]
        [--no-spatial]
        [--no-verify-filename]
  """

  use Mix.Task
  alias MmoContracts.Weather
  alias MmoContracts.Weather.Calibration

  @impl Mix.Task
  def run(args) do
    {opts, positional, invalid} =
      OptionParser.parse(args,
        strict: [
          out: :string,
          k: :float,
          auto_k: :boolean,
          years: :integer,
          calendar_rate: :integer,
          world_ref_y: :float,
          vertical_scale: :float,
          lapse_rate: :float,
          spatial: :boolean,
          verify_filename: :boolean
        ]
      )

    if invalid != [] or length(positional) != 1 or is_nil(opts[:out]) do
      Mix.raise(
        "用法：mix voxim.weather.export <site-climatology.json> --out <weather_climate.json> " <>
          "[--auto-k | --k <float>] [--years <int>] [--calendar-rate <int>]"
      )
    end

    [input_path] = positional
    out_path = opts[:out]

    cal_opts =
      []
      |> maybe_put(:k, if(opts[:auto_k], do: :auto, else: opts[:k]))
      |> maybe_put(:years, opts[:years])
      |> maybe_put(:calendar_rate, opts[:calendar_rate])
      |> maybe_put(:world_reference_y_m, opts[:world_ref_y])
      |> maybe_put(:vertical_scale, opts[:vertical_scale])
      |> maybe_put(:lapse_rate_c_per_m, opts[:lapse_rate])
      |> maybe_put(:spatial, opts[:spatial])
      |> maybe_put(:verify_filename, opts[:verify_filename])

    case Calibration.build_from_file(input_path, cal_opts) do
      {:ok, config, report} ->
        {:ok, json} = Weather.to_json(config)
        out_path |> Path.dirname() |> File.mkdir_p!()
        File.write!(out_path, json <> "\n")

        Mix.shell().info(
          "已写入 #{out_path} | profile=#{report.climate_profile} | k=#{report.k} | " <>
            "blake3=#{report.export_blake3} | generator=#{report.generator_fingerprint}"
        )

        Enum.each(report.warnings, fn w -> Mix.shell().error("WARNING: #{w}") end)

      {:error, reason} ->
        Mix.raise("气候导出失败：#{inspect(reason)}")
    end
  end

  defp maybe_put(list, _key, nil), do: list
  defp maybe_put(list, key, value), do: Keyword.put(list, key, value)
end
