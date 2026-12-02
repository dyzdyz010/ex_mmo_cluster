defmodule VoxelRegion.DamageToolGuardTest do
  @moduledoc """
  只测试：当工具动作在目标材料的 responses 中无匹配项（如 ore.sort 误入损伤路径）时，
  Damage.amount/3 显式返回 0.0 而非 Enum.EmptyError 崩溃 VoxelRegion.World。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Damage

  test "无匹配 response 的工具动作返回 0.0 不抛出 Enum.EmptyError" do
    iron_ore = %{
      "defense" => 8,
      "responses" => [
        %{"action" => "damage", "multiplier" => 1},
        %{"action" => "damage.impact", "multiplier" => 1},
        %{"action" => "damage.impact.pick", "multiplier" => 1}
      ]
    }

    ore_sort = %{"action" => "ore.sort", "power" => 1}
    assert Damage.amount(iron_ore, ore_sort, 0) == 0.0

    pick = %{"action" => "damage.impact.pick", "power" => 30}
    assert Damage.amount(iron_ore, pick, 0) == 22.0
  end
end
