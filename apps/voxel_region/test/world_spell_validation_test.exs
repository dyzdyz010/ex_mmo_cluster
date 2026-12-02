defmodule VoxelRegion.WorldSpellValidationTest do
  @moduledoc """
  只测试（Hello 50 云端法术书）：验证 `VoxelRegion.World.validate_spell_program/3`
  在真实 World 上的只读 IR v2 校验：
  - 合法 IR v2（来自冻结样本 `ir-v2-samples.json`）且目录 digest 匹配 → `:ok`；
  - 目录 digest 不匹配 → `{:error, :stale_magic_catalog}`；
  - 非法 IR v2 字节 → `{:error, :invalid_program}`；
  - 未加载魔法目录的 World → `{:error, :magic_unavailable}`。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{OverlayLog, TestSupport, World}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog VoxelRegion.Magic.Catalog.published_path()
  @ir Path.join(@fixtures, "magic/ir-v2-samples.json") |> File.read!() |> Jason.decode!()
  @external_resource @catalog
  @external_resource Path.join(@fixtures, "magic/ir-v2-samples.json")

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_spell_val_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    File.cp!(
      Path.join([@fixtures, "combustion", @properties <> ".json"]),
      Path.join(root, "properties.json")
    )

    File.cp!(
      Path.join([@fixtures, "combustion", "environment-radiation.json"]),
      Path.join(root, "environment.json")
    )

    File.cp!(@catalog, Path.join(root, "magic.json"))
    %{root: root}
  end

  test "validate_spell_program 校验合法 IR v2、过期目录、非法程序与未启用魔法世界", %{root: root} do
    world_with_magic =
      start_supervised!(
        {World,
         [
           source: TestSupport.Source,
           log: OverlayLog.File,
           root: root,
           observer: self(),
           name: nil,
           property_catalog_path: Path.join(root, "properties.json"),
           thermal_environment_path: Path.join(root, "environment.json"),
           magic_catalog_path: Path.join(root, "magic.json")
         ]},
        id: :world_with_magic
      )

    digest = World.magic_digest(world_with_magic)
    assert byte_size(digest) == 32
    assert digest == :crypto.hash(:sha256, File.read!(@catalog))

    fireball =
      @ir["samples"]
      |> Enum.find(&(&1["id"] == "fireball"))
      |> Map.fetch!("program_hex")
      |> Base.decode16!(case: :lower)

    assert :ok = World.validate_spell_program(world_with_magic, digest, fireball)

    wrong_digest = :binary.copy(<<0xFF>>, 32)

    assert {:error, :stale_magic_catalog} =
             World.validate_spell_program(world_with_magic, wrong_digest, fireball)

    assert {:error, :invalid_program} =
             World.validate_spell_program(world_with_magic, digest, <<1, 2, 3>>)

    assert {:error, :invalid_program} =
             World.validate_spell_program(world_with_magic, digest, <<>>)

    # 未配置魔法目录的 World 返回 :magic_unavailable
    plain_root = Path.join(root, "plain")
    File.mkdir_p!(plain_root)

    world_without_magic =
      start_supervised!(
        {World,
         [
           source: TestSupport.Source,
           log: OverlayLog.File,
           root: plain_root,
           observer: self(),
           name: nil
         ]},
        id: :world_without_magic
      )

    assert {:error, :magic_unavailable} =
             World.validate_spell_program(world_without_magic, digest, fireball)
  end
end
