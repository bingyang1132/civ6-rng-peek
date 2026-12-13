# RngPeek：文明6 伟人与村庄随机数预览

[English below](#english) · [Steam 创意工坊 / Workshop](https://steamcommunity.com/sharedfiles/filedetails/?id=3854175291)

![面板截图](preview.png)

**目的：省去手动 SL 调伟人顺序的时间。** 以前想要某位伟人接在后面，只能反复读档；现在在面板里直接选。

## 功能

- **选择下一位伟人（主要功能）**：每类伟人一行下拉菜单，列出所有可能的继任者，以及轮到他需要消耗多少个随机数。选中后先显示会连带改变哪些其他伟人和村庄奖励，确认后模组才消耗随机数。
- **村庄奖励预览**：选中一个单位，显示它现在去踩村会得到什么；点“消耗1个”可以换一个结果。
- 面板可停靠在屏幕左侧或右侧。右下角可切换到开发者面板（种子、前瞻表、验证日志等）。
- 面板关闭时模组不做任何事，不拖慢选中、移动单位和 AI 回合；打开面板时按当前对局状态完整刷新。

## 用法

1. 在附加内容里启用本模组，进入对局后点顶栏右侧的 `RNG` 按钮。
2. 在想换继任者的那类伟人的下拉菜单里选人，点确认。
3. **立刻招募当前伟人。** 中间如果移动单位、踩村或战斗，随机数会被用掉，结果就变了。

## 兼容性

- 仅限**单人游戏**，需要**风云变幻**规则集。
- 纯 Lua 模组，不含 DLL，除文本外不改数据库，可与 DLL 模组共存。
- 在游戏版本 1.0.12.74 与“和而不同”（Harmony in Diversity）下测试通过；规则数据在对局内读取，其他修改伟人或村庄数据的模组理论上也适用，但未逐一测试。
- 用 DLL 或脚本改写了伟人更替、村庄奖励抽取逻辑的模组，预测可能不准。
- 可以中途加入已有存档。但村庄预测依赖“每种奖励已拿过几次”，模组只能从启用之后开始记，所以**村庄预测建议开新档使用**；伟人预测不受影响。
- 村庄预测是“此刻踩下去”的结果；单位走过去的路上如果用掉了随机数，结果会不同。
- 消耗随机数会改变之后所有随机事件（包括战斗结果）。

## 验证日志（开发者用）

每次踩村或伟人更替，模组会对比“事件前的预测”和实际结果，在 `Lua.log` 里写一行 `RNGPEEK|ev=goody|...` 或 `RNGPEEK|ev=gp|...`（含 `result=HIT/MISS`），最近几条也显示在开发者面板。**从 1.1 起，这些验证行只在面板打开时写入**；面板关闭期间发生的踩村和伟人更替不做验证，下次打开面板时丢弃积压的事件并写一行 `RNGPEEK|ev=wake|dropped_events=N`。游戏逻辑端的 `RNGPEEK|ev=goody_raw|...` 行和村庄奖励计数不受影响。

## 更新日志

- **1.1**（2026-12-12）：面板关闭时所有事件处理立即返回（不建状态、不打快照、不写种子追踪、不验证），打开面板时清掉过期快照并完整刷新。实测选中或移动单位时本模组以前每次要 10–17 毫秒，改后 10 个回合里只剩 2 帧偏慢。副作用：面板关闭期间不写验证日志。
- **1.0**（2026-12-10）：首次发布。

## 安装

在[创意工坊](https://steamcommunity.com/sharedfiles/filedetails/?id=3854175291)订阅，或手动安装：

把 `RngPeek` 文件夹复制到 `文档\My Games\Sid Meier's Civilization VI\Mods\`。

## 原理

游戏的同步随机数是一个线性同余发生器。模组读取当前种子，按与游戏相同的算法推算下一次伟人更替和村庄奖励的抽取结果；“消耗”就是向游戏多要几个随机数，把序列往前推。

## 许可

MIT。

---

<a name="english"></a>
# RngPeek: pick your next great person (Civilization VI)

**Purpose: stop save-scumming to get the great person you want.**

- **Pick the next great person (main feature).** One pull-down per class lists every possible successor and how many random numbers must be burned to reach it. After you select one, the panel shows which other successors and village rewards change as a side effect; nothing is burned until you confirm.
- **Village reward preview.** Select a unit to see what it would get from a tribal village right now; "Burn 1" rerolls it.
- The panel docks left or right. A button switches to a developer panel (seed, look-ahead tables, validation log).
- While the panel is closed the mod does nothing, so it does not slow down unit selection, unit moves or AI turns; opening the panel rebuilds it from the current game state.

**How to use:** open the panel with the `RNG` button in the top bar, choose a successor, confirm, then recruit the current great person at once. Moving units, popping villages or fighting in between uses random numbers and changes the result.

**Compatibility**

- Single-player only; Gathering Storm ruleset required.
- Lua only, no DLL, no database changes besides text; works alongside DLL mods.
- Tested on game version 1.0.12.74 with Harmony in Diversity. Rule data is read in game, so other mods that change great-person or village data should work but were not tested one by one.
- Mods that replace the great-person or village draw logic itself (by DLL or script) can make predictions wrong.
- Can be added to an existing save. Village prediction needs the number of times each reward was received, which is only tracked while the mod is enabled, so start a new game for village prediction. Great-person prediction is unaffected.
- The village prediction is for entering the village now; random numbers used on the way change it.
- Burning random numbers changes every later random event, combat included.

**Validation log (for developers).** On every village or great-person change the mod compares the prediction made before the event with the actual result and writes a `RNGPEEK|ev=goody|...` or `RNGPEEK|ev=gp|...` line with `result=HIT/MISS` to `Lua.log`; the latest entries also show in the developer panel. **Since 1.1 these lines are only written while the panel is open.** Villages and great-person changes that happen while it is closed are not validated; on the next open the queued events are dropped and one `RNGPEEK|ev=wake|dropped_events=N` line is written. The gameplay-side `RNGPEEK|ev=goody_raw|...` lines and the village reward counts are unaffected.

**Changelog**

- **1.1** (2026-12-12): every event handler returns at once while the panel is closed (no state build, snapshots, seed trace or validation); opening the panel drops stale snapshots and runs a full refresh. Measured in game: unit selections and moves used to cost 10-17 ms each in this mod; afterwards 2 slow frames remained in 10 turns. Side effect: no validation log while the panel is closed.
- **1.0** (2026-12-10): first release.

**Manual install:** copy the `RngPeek` folder into `Documents\My Games\Sid Meier's Civilization VI\Mods\`.

MIT licence.
