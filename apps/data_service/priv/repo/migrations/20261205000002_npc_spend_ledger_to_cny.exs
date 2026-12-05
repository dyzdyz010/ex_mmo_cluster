defmodule DataService.Repo.Migrations.NpcSpendLedgerToCny do
  use Ecto.Migration

  # NPC 花费额度改人民币原生计价（2026-12-05，用户定）：账本金额列 `nano_usd` 改名 `nano_cny`，已有行换算成人民币。
  #
  # 换算依据：2026-11-19 起生产 `NPC_SPEND_PRICES` 的美元价恰是 DeepSeek 官方人民币价 × 0.15（deepseek-flash：高峰
  # miss 0.3 / hit 0.006 / out 1.2 美元 ↔ 2 / 0.04 / 8 元；空闲 0.15 / 0.003 / 0.6 ↔ 1 / 0.02 / 4 元，2026-12-05 对照官方价目页核过），
  # 计价是逐 token 线性的，所以已有行 × 20/3 就是按官方人民币价重算的金额（只差取整）。向上取整，与 `SpendBudget.Price`
  # “宁多计不少计”一致。未定价的行（null）保持 null。账本只留 7 天，换算只影响这几天的当日总额。
  #
  # 当日额度判定读的是当日总额：不换算的话，当天已花的美元数会被当成人民币读，少计约 6.67 倍。
  def up do
    rename(table(:npc_spend_ledger), :nano_usd, to: :nano_cny)
    flush()

    execute(
      "UPDATE npc_spend_ledger SET nano_cny = (nano_cny * 20 + 2) / 3 WHERE nano_cny IS NOT NULL"
    )
  end

  def down do
    execute(
      "UPDATE npc_spend_ledger SET nano_cny = (nano_cny * 3 + 19) / 20 WHERE nano_cny IS NOT NULL"
    )

    rename(table(:npc_spend_ledger), :nano_cny, to: :nano_usd)
  end
end
