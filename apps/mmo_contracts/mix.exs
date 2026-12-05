defmodule MmoContracts.MixProject do
  use Mix.Project

  def project do
    [
      app: :mmo_contracts,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # 离线作者／标定工具仅在 :dev 与 :test 编译，不进入生产 release 分发包（Testing.md §4.3）。
  defp elixirc_paths(:prod), do: ["lib"]
  defp elixirc_paths(_), do: ["lib", "tools_lib"]

  # 纯契约库:无监督树,只暴露类型与校验。
  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp deps do
    [{:jason, "~> 1.4"}]
  end
end
