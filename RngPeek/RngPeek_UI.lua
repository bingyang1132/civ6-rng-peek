-- ===========================================================================
-- RngPeek_UI.lua  (UI context "InGame")
-- Reads game facts through UI (Cache) bindings, the seed and counters through ExposedMembers.RngPeek (gameplay),
-- predicts with RngPeek_Core.lua, renders the panel, keeps rolling pre-event snapshots and writes the validation
-- log (RNGPEEK|... lines in Lua.log).  Never consumes random numbers itself: only the burn buttons call
-- ExposedMembers.RngPeek.Burn (gameplay).
-- ===========================================================================

include("InstanceManager")
include("RngPeek_Core")

local C = RngPeekCore
local MAX_SNAPSHOTS = 8
local MAX_LOG = 40
local SHOW_LOG = 10
local EXPLAIN_MAX_K = 40

-- ---------------------------------------------------------------------------
-- state
-- ---------------------------------------------------------------------------
local m_reported = {}
local m_cfg = { order = "index", N = 12, k = 1, x = 60, y = 90, side = "L", dev = 0 }   -- dev = 1: developer panel
local PANEL_WIDTH = 560   -- PanelRoot width in RngPeek_UI.xml
local m_cfgLoaded = false
local m_tables = nil          -- { index = goodyTables, pk = goodyTables }
local m_gp = nil              -- { index = gpTables, pk = gpTables }
local m_snapshots = {}        -- newest first: { seed, turn, stUnit, stPlot, gstate, tag }
local m_cache = {}            -- last full state: stUnit, stPlot, gstate, unitName, localPlayer
local m_prevTL = nil          -- { cls = individual } at the last full refresh
local m_log = {}              -- display strings, newest first
local m_attached = nil
local m_countIM = nil
local m_inTurnBegin = false
local m_relicSlotTypes = {}
local FullRefresh             -- forward declaration (assigned below)
-- "choose the next great person"
local GPT_MAX_K = (RngPeekCore and RngPeekCore.GP_TARGET_MAX_K) or 200
local m_gptIM = nil           -- InstanceManager for GPTargetRowInstance
local m_gptRows = {}          -- { {cls, inst, costs, names = {}, ks = {}} } in display order
local m_gptSig = nil          -- data signature (seed, order, per-class removed + candidates) the rows were built from
local m_gptDeferred = false   -- data changed while a pull-down was open: rebuild on the next refresh
local m_gptPlan = nil         -- pending choice (C.GPTargetPlan result + order, note)
local m_gptStatus = nil       -- one-line status text below the rows

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------
local function Missing(name, err)
  if not m_reported[name] then
    m_reported[name] = true
    print("RNGPEEK|missing_api=" .. tostring(name) .. "|ctx=ui|err=" .. string.gsub(tostring(err or ""), "[|\r\n]", " "))
  end
end

-- pcall wrapper: f(...) -> value or nil (reports once)
local function Try(name, f, ...)
  if f == nil then Missing(name) return nil end
  local ok, a, b = pcall(f, ...)
  if not ok then Missing(name, a) return nil end
  return a, b
end

local function L(key, fallback)
  if Locale == nil or Locale.Lookup == nil then return fallback or key end
  local ok, s = pcall(Locale.Lookup, key)
  if not ok or s == nil or s == "" or s == key then return fallback or key end
  return s
end

local function Ctl(name)
  if Controls == nil then return nil end
  local c = Controls[name]
  if c == nil then Missing("Controls." .. name) end
  return c
end

local function SetText(name, s)
  local c = Ctl(name)
  if c ~= nil then Try("SetText:" .. name, function() c:SetText(s) end) end
end

local function X()
  return ExposedMembers and ExposedMembers.RngPeek or nil
end

local function GP_Call(fname, ...)
  local x = X()
  if x == nil or x[fname] == nil then Missing("ExposedMembers.RngPeek." .. fname) return nil end
  local ok, a = pcall(x[fname], ...)
  if not ok then Missing("ExposedMembers.RngPeek." .. fname, a) return nil end
  return a
end

local function GetSeed()
  return GP_Call("GetSeed")
end

local function Pct(p)
  return string.format("%.1f%%", (p or 0) * 100)
end

local function ShortType(name)
  if name == nil then return "-" end
  return L("LOC_RNGPEEK_GH_" .. name, (string.gsub(name, "^GOODYHUT_", "")))
end

local function ShortSub(name)
  if name == nil then return "-" end
  return L("LOC_RNGPEEK_SUB_" .. name, (string.gsub(name, "^GOODYHUT_", "")))
end

local function IndName(name)
  if name == nil then return L("LOC_RNGPEEK_NONE", "none") end
  local row = GameInfo.GreatPersonIndividuals and GameInfo.GreatPersonIndividuals[name]
  if row ~= nil and row.Name ~= nil then return L(row.Name, name) end
  return name
end

local function ClassName(name)
  local row = GameInfo.GreatPersonClasses and GameInfo.GreatPersonClasses[name]
  if row ~= nil and row.Name ~= nil then return L(row.Name, name) end
  return tostring(name)
end

local function RowsOf(tableName, fields)
  local rows = {}
  if GameInfo == nil or GameInfo[tableName] == nil then return rows end
  local ok, err = pcall(function()
    for row in GameInfo[tableName]() do
      local r = { Index = row.Index }
      for _, f in ipairs(fields) do r[f] = row[f] end
      rows[#rows + 1] = r
    end
  end)
  if not ok then Missing("GameInfo." .. tableName, err) end
  return rows
end

-- ---------------------------------------------------------------------------
-- rule tables from GameInfo (follows whatever ruleset is loaded)
-- ---------------------------------------------------------------------------
local function LoadTables()
  if m_tables ~= nil and m_gp ~= nil then return true end
  if C == nil then return false end
  local tRows = RowsOf("GoodyHuts", { "GoodyHutType", "ImprovementType", "Weight" })
  local sRows = RowsOf("GoodyHutSubTypes", { "GoodyHut", "SubTypeGoodyHut", "Weight", "Turn", "Heal", "UpgradeUnit",
    "Experience", "Relic", "Trader", "MinOneCity", "RequiresUnit", "ModifierID", "Description" })
  local xRows = RowsOf("GoodyHutSubTypes_XP2", { "SubTypeGoodyHut", "CityState", "StrategicResources" })
  m_tables = { index = C.BuildGoodyTables(tRows, sRows, xRows, "index"), pk = C.BuildGoodyTables(tRows, sRows, xRows, "pk") }
  local eRows = RowsOf("Eras", { "EraType", "ChronologyIndex" })
  local cRows = RowsOf("GreatPersonClasses", { "GreatPersonClassType", "AvailableInTimeline", "GenerateDuplicateIndividuals" })
  local iRows = RowsOf("GreatPersonIndividuals", { "GreatPersonIndividualType", "GreatPersonClassType", "EraType" })
  m_gp = { index = C.BuildGPTables(eRows, cRows, iRows, "index"), pk = C.BuildGPTables(eRows, cRows, iRows, "pk") }
  print("RNGPEEK|ev=tables|goody_types=" .. #tRows .. "|goody_subs=" .. #sRows .. "|xp2=" .. #xRows ..
        "|gp_classes=" .. #cRows .. "|gp_individuals=" .. #iRows)
  return true
end

-- ---------------------------------------------------------------------------
-- panel position: m_cfg.x is the gap to the docked screen edge (left or right), m_cfg.y the gap to the top
-- ---------------------------------------------------------------------------
local function ApplyPanelPosition()
  local root = Ctl("PanelRoot")
  if root == nil then return end
  local x = m_cfg.x
  if m_cfg.side == "R" then
    local w = Try("GetScreenSizeVal", function() local sw = UIManager:GetScreenSizeVal() return sw end)
    if w ~= nil then x = math.max(0, w - PANEL_WIDTH - m_cfg.x) else m_cfg.side = "L" end
  end
  Try("SetOffsetVal", function() root:SetOffsetVal(x, m_cfg.y) end)
  -- the button shows where the panel will go
  SetText("SideButton", (m_cfg.side == "R") and "<<" or ">>")
end

-- ---------------------------------------------------------------------------
-- user panel / developer panel.  The user panel shows only what a player acts on: the great-person
-- pull-downs first, then the village reward of the selected unit.  Everything else is developer-only.
-- ---------------------------------------------------------------------------
local DEV_ONLY = { "SeedLabel", "RefreshButton", "MoveLeftButton", "MoveUpButton", "MoveDownButton", "MoveRightButton",
  "GPHeader", "GPText", "BurnHeader", "BurnKMinusButton", "BurnKLabel", "BurnKPlusButton", "BurnKButton",
  "CountsHeader", "CountsHint", "CountsStack", "SettingsHeader", "SettingsStack", "LogHeader", "LogText" }
local USER_ONLY = { "VillageUserHint" }
local PANEL_HEIGHT = { [0] = 600, [1] = 720 }   -- user panel: nine class rows + village fit without scrolling

local function IsDev() return m_cfg.dev == 1 end

local function ApplyMode()
  local dev = IsDev()
  for _, n in ipairs(DEV_ONLY) do
    local c = Ctl(n)
    if c ~= nil then Try("SetHide:" .. n, function() c:SetHide(not dev) end) end
  end
  for _, n in ipairs(USER_ONLY) do
    local c = Ctl(n)
    if c ~= nil then Try("SetHide:" .. n, function() c:SetHide(dev) end) end
  end
  SetText("ModeButton", dev and L("LOC_RNGPEEK_MODE_TO_USER", "Simple") or L("LOC_RNGPEEK_MODE_TO_DEV", "Developer"))
  SetText("GPTargetHint", dev and L("LOC_RNGPEEK_GPT_HINT", "") or L("LOC_RNGPEEK_GPT_HINT_USER", ""))
  local root = Ctl("PanelRoot")
  if root ~= nil then
    Try("PanelRoot:SetSizeVal", function() root:SetSizeVal(PANEL_WIDTH, PANEL_HEIGHT[dev and 1 or 0]) end)
    Try("PanelRoot:ReprocessAnchoring", function() root:ReprocessAnchoring() end)
  end
  for _, n in ipairs({ "HeaderStack", "BurnStack" }) do
    local c = Ctl(n)
    if c ~= nil then Try("CalculateSize:" .. n, function() c:CalculateSize() end) end
  end
end

-- ---------------------------------------------------------------------------
-- settings (persisted as local-player properties by the gameplay script)
-- ---------------------------------------------------------------------------
local function LoadConfig()
  if m_cfgLoaded then return end
  local x = X()
  if x == nil or x.GetSetting == nil then return end
  m_cfgLoaded = true
  local o = GP_Call("GetSetting", "order")
  if o == "index" or o == "pk" then m_cfg.order = o end
  local n = tonumber(GP_Call("GetSetting", "N"))
  if n ~= nil and n >= 0 and n <= 60 then m_cfg.N = math.floor(n) end
  local k = tonumber(GP_Call("GetSetting", "k"))
  if k ~= nil and k >= 1 and k <= 200 then m_cfg.k = math.floor(k) end
  local px, py = tonumber(GP_Call("GetSetting", "x")), tonumber(GP_Call("GetSetting", "y"))
  if px ~= nil and py ~= nil then m_cfg.x, m_cfg.y = px, py end
  local side = GP_Call("GetSetting", "side")
  if side == "L" or side == "R" then m_cfg.side = side end
  m_cfg.dev = (tonumber(GP_Call("GetSetting", "dev")) == 1) and 1 or 0
  ApplyPanelPosition()
  ApplyMode()
end

local function SaveConfig(key)
  GP_Call("SetSetting", key, m_cfg[key])
end

-- ---------------------------------------------------------------------------
-- game-state readers (UI context)
-- ---------------------------------------------------------------------------
local function LocalPlayerID()
  if Game == nil or Game.GetLocalPlayer == nil then Missing("Game.GetLocalPlayer") return -1 end
  local id = Try("Game.GetLocalPlayer", Game.GetLocalPlayer)
  if type(id) ~= "number" then return -1 end
  return id
end

local function CurrentTurn()
  local t = Try("Game.GetCurrentGameTurn", Game and Game.GetCurrentGameTurn)
  return tonumber(t) or 0
end

local function LookupEra(v)
  if v == nil or GameInfo.Eras == nil then return nil end
  local ok, row = pcall(function() return GameInfo.Eras[v] end)
  if ok then return row end
  return nil
end

local m_relicBuildings = nil   -- { {index, ...} } buildings with at least one relic-capable slot
local function RelicBuildings()
  if m_relicBuildings ~= nil then return m_relicBuildings end
  m_relicBuildings = {}
  local relicSlot = {}
  for _, r in ipairs(RowsOf("GreatWork_ValidSubTypes", { "GreatWorkSlotType", "GreatWorkObjectType" })) do
    if r.GreatWorkObjectType == "GREATWORKOBJECT_RELIC" then relicSlot[r.GreatWorkSlotType] = true end
  end
  m_relicSlotTypes = relicSlot
  local seen = {}
  for _, r in ipairs(RowsOf("Building_GreatWorks", { "BuildingType", "GreatWorkSlotType" })) do
    if relicSlot[r.GreatWorkSlotType] and not seen[r.BuildingType] then
      seen[r.BuildingType] = true
      local b = GameInfo.Buildings[r.BuildingType]
      if b ~= nil then m_relicBuildings[#m_relicBuildings + 1] = b.Index end
    end
  end
  return m_relicBuildings
end

-- INFERRED (SPEC 2.3 #6): native GetNearestRelicSlot != NULL  <=>  some city has an empty relic-capable slot.
local function HasFreeRelicSlot(pPlayer)
  local found = false
  local ok, err = pcall(function()
    local list = RelicBuildings()
    for _, pCity in pPlayer:GetCities():Members() do
      local pB = pCity:GetBuildings()
      for _, bIdx in ipairs(list) do
        if pB:HasBuilding(bIdx) then
          local n = pB:GetNumGreatWorkSlots(bIdx) or 0
          for i = 0, n - 1 do
            local slotType = pB:GetGreatWorkSlotType(bIdx, i)
            local slotRow = GameInfo.GreatWorkSlotTypes[slotType]
            if slotRow ~= nil and m_relicSlotTypes[slotRow.GreatWorkSlotType] and pB:GetGreatWorkInSlot(bIdx, i) == -1 then
              found = true
              return
            end
          end
        end
      end
    end
  end)
  if not ok then Missing("relic slot scan", err) end
  return found
end

local function BuildCommonState(pPlayer, playerID)
  local st = { player = playerID, max_hit_points = 100 }
  st.turn = CurrentTurn()
  st.game_speed_cost_multiplier = 100
  local speedRow = Try("GameConfiguration.GetGameSpeedType", function()
    return GameInfo.GameSpeeds[GameConfiguration.GetGameSpeedType()]
  end)
  if speedRow ~= nil and speedRow.CostMultiplier ~= nil then st.game_speed_cost_multiplier = speedRow.CostMultiplier end
  st.ignore_goody_hut_turn = false
  local eraRow = LookupEra(Try("GameConfiguration.GetStartEra", function() return GameConfiguration.GetStartEra() end))
  if eraRow ~= nil and GameInfo.StartEras ~= nil then
    local se = GameInfo.StartEras[eraRow.EraType]
    if se ~= nil then st.ignore_goody_hut_turn = C.Truthy(se.IgnoreGoodyHutTurn) end
  end
  st.num_cities = tonumber(Try("PlayerCities:GetCount", function() return pPlayer:GetCities():GetCount() end)) or 0
  st.has_city_with_free_relic_slot = HasFreeRelicSlot(pPlayer)
  -- Trader: decompiled IsValid compares OutgoingRouteCapacity with Trade::Manager::CountOutgoingRoutes
  st.trade_route_capacity = tonumber(Try("PlayerTrade:GetOutgoingRouteCapacity", function()
    return pPlayer:GetTrade():GetOutgoingRouteCapacity() end)) or 0
  st.num_traders = tonumber(Try("PlayerTrade:GetNumOutgoingRoutes", function()
    return pPlayer:GetTrade():GetNumOutgoingRoutes() end)) or 0
  st.met_any_city_state = false
  Try("PlayerManager.GetAliveMinors/HasMet", function()
    local diplo = pPlayer:GetDiplomacy()
    for _, pOther in ipairs(PlayerManager.GetAliveMinors()) do
      if diplo:HasMet(pOther:GetID()) then st.met_any_city_state = true end
    end
  end)
  st.strategic_resource_below_cap = false
  Try("PlayerResources strategic scan", function()
    local res = pPlayer:GetResources()
    for r in GameInfo.Resources() do
      if r.ResourceClassType == "RESOURCECLASS_STRATEGIC" and res:IsResourceVisible(r.Hash) then
        if (res:GetResourceAmount(r.Index) or 0) < (res:GetResourceStockpileCap(r.Index) or 0) then
          st.strategic_resource_below_cap = true
        end
      end
    end
  end)
  -- receipts so far per village type (each one halves that type's weight)
  st.times_received = GP_Call("GetGoodyCounts", playerID) or {}
  return st
end

local function CopyState(st)
  local t = {}
  for k, v in pairs(st) do t[k] = v end
  return t
end

-- nearest goody improvement around the unit (radius 1, then 2); default IMPROVEMENT_GOODY_HUT
local function NearbyGoodyImprovement(pUnit)
  local found = nil
  Try("Map.GetAdjacentPlot", function()
    local x, y = pUnit:GetX(), pUnit:GetY()
    for dir = 0, 5 do
      local plot = Map.GetAdjacentPlot(x, y, dir)
      if plot ~= nil then
        local imp = plot:GetImprovementType()
        if imp ~= nil and imp >= 0 then
          local row = GameInfo.Improvements[imp]
          if row ~= nil and C.Truthy(row.Goody) then found = row.ImprovementType return end
        end
      end
    end
  end)
  return found
end

local function BuildUnitState(common, pUnit)
  local st = CopyState(common)
  st.path = "unit"
  st.unit_damage = tonumber(Try("Unit:GetDamage", function() return pUnit:GetDamage() end)) or 0
  -- INFERRED approximation of Unit::Experience::CanEarnExperience: unit type has a PromotionClass
  local unitRow = Try("Unit:GetUnitType", function() return GameInfo.Units[pUnit:GetUnitType()] end)
  st.unit_can_gain_experience = (unitRow ~= nil and unitRow.PromotionClass ~= nil)
  st.unit_can_upgrade = false            -- GOODYHUT_GRANT_UPGRADE has weight 0 in HD; not evaluated
  st.improvement = NearbyGoodyImprovement(pUnit) or "IMPROVEMENT_GOODY_HUT"
  st.unit_type = unitRow and unitRow.UnitType or "?"
  return st
end

local function BuildPlotState(common, playerID)
  local st = CopyState(common)
  st.path = "plot"
  st.plot_owner = playerID
  st.improvement = "IMPROVEMENT_GOODY_HUT"
  return st
end

local function TypeOfIndex(tbl, idx)
  if idx == nil or idx < 0 or GameInfo[tbl] == nil then return nil end
  local row = GameInfo[tbl][idx]
  return row
end

local function BuildGPState()
  local g = { timeline = {}, past = {}, class_caps = {} }
  local pGP = Try("Game.GetGreatPeople", function() return Game.GetGreatPeople() end)
  if pGP == nil then return nil end
  Try("GreatPeople:GetTimeline", function()
    for _, e in ipairs(pGP:GetTimeline()) do
      local cRow = TypeOfIndex("GreatPersonClasses", e.Class)
      if cRow ~= nil then
        local iRow = TypeOfIndex("GreatPersonIndividuals", e.Individual)
        local eRow = TypeOfIndex("Eras", e.Era)
        g.timeline[#g.timeline + 1] = { class = cRow.GreatPersonClassType,
          individual = iRow and iRow.GreatPersonIndividualType or nil, era = eRow and eRow.EraType or nil }
      end
    end
  end)
  Try("GreatPeople:GetPastTimeline", function()
    for _, e in ipairs(pGP:GetPastTimeline()) do
      local iRow = TypeOfIndex("GreatPersonIndividuals", e.Individual)
      if iRow ~= nil then g.past[#g.past + 1] = iRow.GreatPersonIndividualType end
    end
  end)
  local eraIdx = Try("Game.GetEras():GetCurrentEra", function() return Game.GetEras():GetCurrentEra() end)
  local eRow = LookupEra(eraIdx)
  g.game_era = eRow and eRow.EraType or nil
  -- class caps: Map_GreatPersonClasses for the current map size (religion part of the prophet cap not modelled)
  Try("Map.GetMapSize", function()
    local mapRow = GameInfo.Maps[Map.GetMapSize()]
    if mapRow ~= nil then
      for row in GameInfo.Map_GreatPersonClasses() do
        if row.MapSizeType == mapRow.MapSizeType then
          local cur = g.class_caps[row.GreatPersonClassType]
          if cur == nil or row.MaxWorldInstances < cur then g.class_caps[row.GreatPersonClassType] = row.MaxWorldInstances end
        end
      end
    end
  end)
  return g
end

-- ---------------------------------------------------------------------------
-- snapshots
-- ---------------------------------------------------------------------------
local m_traceSeed = nil
local function PushSnapshot(seed, tag)
  if seed == nil then return end
  -- seed trace: one line whenever the game RNG has advanced since the last look, with how many numbers
  -- were consumed and which UI event noticed it.  Used to find what draws numbers besides the things we predict.
  if seed ~= m_traceSeed then
    local d = (m_traceSeed ~= nil) and C.Distance(m_traceSeed, seed, 4000) or nil
    print("RNGPEEK|ev=seed|turn=" .. tostring(CurrentTurn()) .. "|tag=" .. tostring(tag) .. "|d=" .. tostring(d or "?") ..
          "|seed=" .. tostring(seed))
    m_traceSeed = seed
  end
  local s = { seed = seed, turn = CurrentTurn(), stUnit = m_cache.stUnit, stPlot = m_cache.stPlot,
              gstate = m_cache.gstate, tag = tag }
  if m_snapshots[1] ~= nil and m_snapshots[1].seed == seed and m_snapshots[1].stUnit == s.stUnit
     and m_snapshots[1].gstate == s.gstate then
    m_snapshots[1].tag = tag
    return
  end
  table.insert(m_snapshots, 1, s)
  while #m_snapshots > MAX_SNAPSHOTS do table.remove(m_snapshots) end
end

-- most recent snapshot from which seedAtEvent is reachable in >= minDist steps
local function PickSnapshot(seedAtEvent, minDist)
  for i, s in ipairs(m_snapshots) do
    local d = C.Distance(s.seed, seedAtEvent, 4000)
    if d ~= nil and d >= minDist then return s, i, d end
  end
  return m_snapshots[1], 0, nil
end

local function AddLog(display, line)
  print(line)
  table.insert(m_log, 1, display)
  while #m_log > MAX_LOG do table.remove(m_log) end
end

local function FitString(fit)
  local parts = {}
  for _, o in ipairs({ "index", "pk" }) do parts[#parts + 1] = o .. ":" .. tostring(fit[o] or 0) end
  return table.concat(parts, ",")
end

-- ---------------------------------------------------------------------------
-- validation: villages
-- ---------------------------------------------------------------------------
local function ValidateGoody(ev)
  if not LoadTables() then return end
  local snap, age, dist = PickSnapshot(ev.seedAtEvent, 2)
  if snap == nil then
    AddLog("goody: no snapshot", C.LogLine({ "ev", "goody", "turn", ev.turn, "result", "NOSNAP", "act_type", ev.type,
      "act_sub", ev.sub, "seed_evt", ev.seedAtEvent }))
    return
  end
  local unitPath = ev.unit ~= nil and ev.unit >= 0
  local base = unitPath and snap.stUnit or snap.stPlot
  if base == nil then base = snap.stPlot or snap.stUnit end
  if base == nil then
    AddLog("goody: no state", C.LogLine({ "ev", "goody", "turn", ev.turn, "result", "NOSTATE", "act_type", ev.type,
      "act_sub", ev.sub }))
    return
  end
  local st = CopyState(base)
  if not unitPath then st.path = "plot"; st.plot_owner = ev.player end
  if ev.improvement ~= nil then st.improvement = ev.improvement end
  st.times_received = ev.countsBefore or {}
  local tables = m_tables[m_cfg.order]
  local pred = C.PredictGoody(tables, st, snap.seed, {})
  local hit = (pred.type == ev.type and pred.sub == ev.sub)
  local ex = C.ExplainGoody(m_tables, st, snap.seed, { type = ev.type, sub = ev.sub },
                            { maxK = EXPLAIN_MAX_K, defaultOrder = m_cfg.order })
  local result = hit and "HIT" or "MISS"
  local cnt = {}
  for _, t in ipairs(tables.types) do cnt[#cnt + 1] = t.name .. ":" .. tostring((ev.countsBefore or {})[t.name] or 0) end
  local line = C.LogLine({
    "ev", "goody", "turn", ev.turn, "player", ev.player, "unit", ev.unit, "path", st.path, "imp", st.improvement,
    "seed_pre", snap.seed, "seed_evt", ev.seedAtEvent, "dist", dist or "?", "snap_age", age, "snap_tag", snap.tag,
    "pred_type", pred.type, "pred_sub", pred.sub, "act_type", ev.type, "act_sub", ev.sub, "result", result,
    "k_default", ex.kDefault, "best", C.FormatGoodyMatch(ex.best), "best_dev", ex.best and ex.best.dev or "-",
    "nmatch", #ex.matches, "nvariants", ex.nVariants, "order_fit", FitString(ex.orderFit), "kmin", C.FormatKMin(ex.kMinByOrder),
    "order_cfg", m_cfg.order,
    "counts", table.concat(cnt, ","), "unit_type", st.unit_type or "-",
    "cs", tostring(st.met_any_city_state), "sr", tostring(st.strategic_resource_below_cap),
    "relic", tostring(st.has_city_with_free_relic_slot), "tradecap", st.trade_route_capacity, "routes", st.num_traders,
    "xp", tostring(st.unit_can_gain_experience), "cities", st.num_cities })
  local disp = string.format("T%s %s %s: %s/%s -> %s/%s (k=%s, dist=%s)", tostring(ev.turn), L("LOC_RNGPEEK_VILLAGE_SHORT", "village"),
    result, ShortType(pred.type), ShortSub(pred.sub), ShortType(ev.type), ShortSub(ev.sub),
    tostring(ex.kDefault or (ex.best and C.FormatGoodyMatch(ex.best)) or "?"), tostring(dist or "?"))
  AddLog(disp, line)
end

-- ---------------------------------------------------------------------------
-- validation: great people (detected as a change of the present timeline)
-- ---------------------------------------------------------------------------
local function ValidateGPChanges(newG, curSeed)
  if m_prevTL == nil or newG == nil or not LoadTables() then return end
  -- Snapshots that still carry the previous timeline.  There is no gameplay-side GP event with the seed at the
  -- moment of the draw, so some of these may already be post-draw (light snapshots).  Rule: the newest one whose
  -- default prediction hits; otherwise the oldest one (the shift search from it covers the newer seeds).
  -- A successor draw consumes >= 1 number, so snapshots whose seed equals the current seed are post-draw: skip them
  -- unless nothing else is available.
  local cands, postDraw = {}, {}
  for i, s in ipairs(m_snapshots) do
    if s.gstate ~= nil and s.gstate == m_cache.gstate then
      if s.seed == curSeed then postDraw[#postDraw + 1] = { s = s, age = i }
      else cands[#cands + 1] = { s = s, age = i } end
    end
  end
  if #cands == 0 then cands = postDraw end
  if #cands == 0 then return end
  for _, e in ipairs(newG.timeline) do
    local prev = m_prevTL[e.class]
    if prev ~= nil and prev ~= e.individual then
      local snap, age, pred = nil, nil, nil
      for _, c in ipairs(cands) do
        local p = C.PredictGPReplacement(m_gp[m_cfg.order], c.s.gstate, e.class, c.s.seed, {})
        if p ~= nil and p.next == e.individual then snap, age, pred = c.s, c.age, p break end
      end
      if snap == nil then
        snap, age = cands[#cands].s, cands[#cands].age
        pred = C.PredictGPReplacement(m_gp[m_cfg.order], snap.gstate, e.class, snap.seed, {})
      end
      local dist = C.Distance(snap.seed, curSeed, 4000)
      local predNext = pred and pred.next or nil
      local hit = (predNext == e.individual)
      local ex = C.ExplainGP(m_gp, snap.gstate, e.class, snap.seed, e.individual,
                             { maxK = EXPLAIN_MAX_K, defaultOrder = m_cfg.order })
      local result = hit and "HIT" or "MISS"
      local line = C.LogLine({
        "ev", "gp", "turn", CurrentTurn(), "class", e.class, "removed", prev, "seed_pre", snap.seed, "seed_now", curSeed,
        "dist", dist or "?", "snap_age", age, "nsnap", #cands, "ctx", m_inTurnBegin and "turn" or "immediate",
        "pred", predNext, "act", e.individual,
        "ncands", pred and #pred.candidates or 0, "era_start", pred and pred.draw_era_start or "-",
        "game_era", snap.gstate.game_era, "result", result, "k_default", ex.kDefault, "best", C.FormatGPMatch(ex.best),
        "best_dev", ex.best and ex.best.dev or "-", "nmatch", #ex.matches, "order_fit", FitString(ex.orderFit),
        "kmin", C.FormatKMin(ex.kMinByOrder), "order_cfg", m_cfg.order })
      local disp = string.format("T%d GP %s %s: %s -> %s (k=%s)", CurrentTurn(), ClassName(e.class), result,
        IndName(predNext), IndName(e.individual), tostring(ex.kDefault or "?"))
      AddLog(disp, line)
    end
  end
end

-- ---------------------------------------------------------------------------
-- event queue from the gameplay script
-- ---------------------------------------------------------------------------
local function DrainEvents()
  local q = GP_Call("PopEvents")
  if q == nil then return 0 end
  local localID = LocalPlayerID()
  local n = 0
  for _, ev in ipairs(q) do
    n = n + 1
    if ev.kind == "goody" then
      if ev.player == localID then
        local ok, err = pcall(ValidateGoody, ev)
        if not ok then print("RNGPEEK|error=validate_goody|err=" .. string.gsub(tostring(err), "[|\r\n]", " ")) end
      end
    elseif ev.kind == "burn" then
      table.insert(m_log, 1, string.format("T%s %s %d", tostring(ev.turn), L("LOC_RNGPEEK_BURNED", "burned"), ev.n or 0))
      while #m_log > MAX_LOG do table.remove(m_log) end
    end
  end
  return n
end

-- ---------------------------------------------------------------------------
-- rendering
-- ---------------------------------------------------------------------------
local function IsPanelVisible()
  local root = Controls and Controls.PanelRoot
  if root == nil then return false end
  local ok, hidden = pcall(function() return root:IsHidden() end)
  return ok and not hidden
end

local function GoodyBlock(lines, st, seed, title)
  local tables = m_tables[m_cfg.order]
  local pred = C.PredictGoody(tables, st, seed, {})
  lines[#lines + 1] = title
  if pred.type == nil then
    lines[#lines + 1] = "  " .. L("LOC_RNGPEEK_NO_CANDIDATES", "no valid reward (no draw)")
    return
  end
  lines[#lines + 1] = string.format("  %s: [COLOR_Civ6LightBlue]%s / %s[ENDCOLOR]", L("LOC_RNGPEEK_NEXT", "next"),
    ShortType(pred.type), ShortSub(pred.sub))
  local probs, total = C.GoodyProbabilities(tables, st, {})
  local parts = {}
  for _, p in ipairs(probs) do
    parts[#parts + 1] = string.format("%s %d (%s)", ShortType(p.name), p.w, Pct(p.p))
  end
  lines[#lines + 1] = "  " .. L("LOC_RNGPEEK_TYPES", "types") .. " [" .. total .. "]: " .. table.concat(parts, ", ")
  local sp, stot = C.SubProbabilities(tables, st, pred.type)
  parts = {}
  for _, p in ipairs(sp) do parts[#parts + 1] = string.format("%s %d (%s)", ShortSub(p.name), p.w, Pct(p.p)) end
  lines[#lines + 1] = "  " .. ShortType(pred.type) .. " [" .. stot .. "]: " .. table.concat(parts, ", ")
  local la = C.GoodyLookahead(tables, st, seed, m_cfg.N, {})
  lines[#lines + 1] = "  " .. L("LOC_RNGPEEK_LOOKAHEAD_TITLE", "after k burns") .. ":"
  for _, e in ipairs(la) do
    lines[#lines + 1] = string.format("    k=%-2d  %s / %s", e.k, ShortType(e.type), ShortSub(e.sub))
  end
end

local function RenderVillage(seed)
  local lines = {}
  local lp = m_cache.localPlayer or -1
  if lp < 0 or m_cache.stPlot == nil then
    lines[#lines + 1] = L("LOC_RNGPEEK_OBSERVER", "No local player (observer): only the seed is shown.")
  elseif not IsDev() then
    -- user panel: only the reward the selected unit would get right now
    if m_cache.stUnit == nil then
      lines[#lines + 1] = L("LOC_RNGPEEK_VILLAGE_USER_NONE", "Select a unit to see its village reward.")
    else
      local pred = C.PredictGoody(m_tables[m_cfg.order], m_cache.stUnit, seed, {})
      if pred.type == nil then
        lines[#lines + 1] = tostring(m_cache.unitName or "?") .. ": " .. L("LOC_RNGPEEK_NO_CANDIDATES", "no valid reward (no draw)")
      else
        lines[#lines + 1] = string.format("%s  %s: [COLOR_Civ6LightBlue]%s / %s[ENDCOLOR]", tostring(m_cache.unitName or "?"),
          L("LOC_RNGPEEK_VILLAGE_USER_NEXT", "reward"), ShortType(pred.type), ShortSub(pred.sub))
      end
    end
  else
    if m_cache.stUnit ~= nil then
      GoodyBlock(lines, m_cache.stUnit, seed, string.format("%s: %s (%s)", L("LOC_RNGPEEK_UNIT", "Selected unit"),
        tostring(m_cache.unitName or "?"), L("LOC_RNGPEEK_IMP_" .. tostring(m_cache.stUnit.improvement), m_cache.stUnit.improvement)))
    else
      lines[#lines + 1] = L("LOC_RNGPEEK_NO_UNIT", "No unit selected.")
    end
    -- border growth / plot path: compact look-ahead
    local tables = m_tables[m_cfg.order]
    local st = m_cache.stPlot
    local pred = C.PredictGoody(tables, st, seed, {})
    lines[#lines + 1] = string.format("%s: %s / %s", L("LOC_RNGPEEK_BORDER", "Border growth (plot path)"),
      ShortType(pred.type), ShortSub(pred.sub))
    local la = C.GoodyLookahead(tables, st, seed, m_cfg.N, {})
    local runs = C.Runs(la, function(e) return ShortType(e.type) .. "/" .. ShortSub(e.sub) end)
    lines[#lines + 1] = "  " .. table.concat(runs, "  ")
  end
  SetText("VillageText", table.concat(lines, "[NEWLINE]"))
end

local function RenderGP(seed)
  local lines = {}
  local g = m_cache.gstate
  if g == nil then
    lines[#lines + 1] = L("LOC_RNGPEEK_GP_NA", "Great people timeline not available.")
  else
    local gp = m_gp[m_cfg.order]
    for _, e in ipairs(g.timeline) do
      if e.individual == nil then
        lines[#lines + 1] = string.format("%s: %s", ClassName(e.class), L("LOC_RNGPEEK_NONE_AVAILABLE", "none available"))
      else
        local r1, r2 = C.PredictGPChain(gp, g, e.class, seed, {})
        local nxt = r1 and r1.next or nil
        local s = string.format("%s: %s -> [COLOR_Civ6LightBlue]%s[ENDCOLOR] (%d)", ClassName(e.class), IndName(e.individual),
          IndName(nxt), r1 and #r1.candidates or 0)
        if r2 ~= nil and r2.next ~= nil then s = s .. " -> " .. IndName(r2.next) end
        if nxt == nil then s = s .. " " .. L("LOC_RNGPEEK_CAPPED", "(no successor: cap reached or pool empty)") end
        lines[#lines + 1] = s
        if nxt ~= nil and m_cfg.N > 0 then
          local la = C.GPLookahead(gp, g, e.class, seed, m_cfg.N, {})
          local runs = C.Runs(la, function(x) return IndName(x.next) end)
          lines[#lines + 1] = "    k " .. table.concat(runs, "  ")
        end
      end
    end
  end
  SetText("GPText", table.concat(lines, "[NEWLINE]"))
end

-- ---------------------------------------------------------------------------
-- choose the next great person: per-class pull-down of successor candidates with the burn cost k, an in-panel
-- confirmation area (side effects of burning k), Confirm burns exactly k through the gameplay script.
-- ---------------------------------------------------------------------------
local function Relayout()
  local function CalcSize(c)
    if c ~= nil then Try("Stack:CalculateSize", function() c:CalculateSize() end) end
  end
  -- inner stacks first, then the body stack
  CalcSize(Ctl("GPConfirmButtons"))
  CalcSize(Ctl("GPConfirmStack"))
  CalcSize(Ctl("GPTargetStack"))
  CalcSize(Ctl("BodyStack"))
  local sc = Ctl("BodyScroll")
  if sc ~= nil then Try("ScrollPanel:CalculateInternalSize", function() sc:CalculateInternalSize() end) end
end

local function GoodyForEffects()
  local tables = m_tables and m_tables[m_cfg.order]
  if tables == nil then return nil end
  if m_cache.stUnit ~= nil then return { tables = tables, st = m_cache.stUnit, label = L("LOC_RNGPEEK_UNIT", "Selected unit") } end
  if m_cache.stPlot ~= nil then return { tables = tables, st = m_cache.stPlot, label = L("LOC_RNGPEEK_BORDER", "Border growth (plot path)") } end
  return nil
end

-- plan from the cached rule tables / timeline and the given seed
local function ComputeGPTPlan(gstate, cls, target, seed)
  local gp = m_gp and m_gp[m_cfg.order]
  if gp == nil or gstate == nil or seed == nil then return nil end
  local goody = GoodyForEffects()
  local plan = C.GPTargetPlan(gp, gstate, cls, target, seed, GPT_MAX_K, goody, {})
  plan.order = m_cfg.order
  plan.villageLabel = goody and goody.label or nil
  return plan
end

local function GPTEntryLabel(e)
  if not IsDev() then
    -- user panel: name first, cost in plain words
    if e.k == nil then return string.format("%s  (%s)", IndName(e.name), L("LOC_RNGPEEK_GPT_UNREACHABLE", "unreachable")) end
    if e.k == 0 then return string.format("%s  (%s)", IndName(e.name), L("LOC_RNGPEEK_GPT_NOW", "now")) end
    return string.format("%s  (%s %d)", IndName(e.name), L("LOC_RNGPEEK_GPT_COST", "burn"), e.k)
  end
  if e.k == nil then
    return string.format(">%d  %s  %s", GPT_MAX_K, IndName(e.name), L("LOC_RNGPEEK_GPT_UNREACHABLE", "unreachable"))
  end
  local s = string.format("k=%d  %s", e.k, IndName(e.name))
  if e.k == 0 then s = s .. "  (" .. L("LOC_RNGPEEK_GPT_NOW", "now") .. ")" end
  return s
end

-- text on the closed pull-down: the pending choice of this class, else the successor that happens now
local function UpdateGPTRowButtons()
  for _, row in ipairs(m_gptRows) do
    local pd = row.inst.GPTargetPull
    local s
    if m_gptPlan ~= nil and m_gptPlan.class == row.cls then
      s = string.format("> %s (k=%d)", IndName(m_gptPlan.target), m_gptPlan.k or -1)
    elseif #row.costs.candidates == 0 then
      s = L("LOC_RNGPEEK_GPT_NO_SUCCESSOR", "no successor (cap reached or pool empty)")
    else
      s = L("LOC_RNGPEEK_GPT_NOW", "now") .. ": " .. IndName(row.costs.now)
    end
    Try("PullDown:GetButton", function() pd:GetButton():SetText(s) end)
  end
end

local function RenderGPTConfirm()
  local seedNow = GetSeed()
  SetText("GPTargetStatus", m_gptStatus or "")
  local status = Ctl("GPTargetStatus")
  if status ~= nil then Try("SetHide:GPTargetStatus", function() status:SetHide(m_gptStatus == nil) end) end
  local area = Ctl("GPConfirmStack")
  local plan = m_gptPlan
  if area ~= nil then Try("SetHide:GPConfirmStack", function() area:SetHide(plan == nil) end) end
  if plan == nil then
    SetText("GPConfirmText", "")
    Relayout()
    return
  end
  local lines = {}
  if plan.note ~= nil then lines[#lines + 1] = "[COLOR_Civ6Red]" .. plan.note .. "[ENDCOLOR]" end
  lines[#lines + 1] = string.format("%s: %s -> [COLOR_Civ6LightBlue]%s[ENDCOLOR]   %s k = %d", ClassName(plan.class),
    IndName(plan.removed), IndName(plan.target), L("LOC_RNGPEEK_GPT_BURN_K", "burn"), plan.k)
  if IsDev() then
    lines[#lines + 1] = string.format("%s 0x%s -> 0x%s", L("LOC_RNGPEEK_SEED", "Seed"), C.Hex(plan.seed), C.Hex(plan.seedAfter))
  end
  if plan.k == 0 then lines[#lines + 1] = L("LOC_RNGPEEK_GPT_NO_BURN", "k = 0: already the successor, nothing to burn.") end
  lines[#lines + 1] = L("LOC_RNGPEEK_GPT_EFFECTS", "Side effects (now -> after burning k):")
  for _, ce in ipairs(plan.effects.classes) do
    if ce.class ~= plan.class and (IsDev() or ce.changed) then
      local s = string.format("  %s: %s -> %s", ClassName(ce.class), IndName(ce.now), IndName(ce.after))
      if ce.changed then s = "[COLOR_Civ6Red]" .. s .. "  *[ENDCOLOR]" end
      lines[#lines + 1] = s
    end
  end
  local v = plan.effects.village
  if v ~= nil and (IsDev() or v.changed) then
    local s = string.format("  %s (%s): %s / %s -> %s / %s", L("LOC_RNGPEEK_VILLAGE_SHORT", "village"), tostring(plan.villageLabel),
      ShortType(v.nowType), ShortSub(v.nowSub), ShortType(v.afterType), ShortSub(v.afterSub))
    if v.changed then s = "[COLOR_Civ6Red]" .. s .. "  *[ENDCOLOR]" end
    lines[#lines + 1] = s
  end
  if seedNow ~= nil and seedNow ~= plan.seed then
    lines[#lines + 1] = "[COLOR_Civ6Red]" .. L("LOC_RNGPEEK_GPT_STALE", "The seed changed since this plan was made: Confirm will recompute it first.") .. "[ENDCOLOR]"
  end
  SetText("GPConfirmText", table.concat(lines, "[NEWLINE]"))
  Relayout()
end

-- Entry click.  Runs inside the pull-down's own entry callback, so it never rebuilds the pull-downs (that would
-- clear the entry whose handler is running): it only computes the plan and fills the confirmation area.
local function OnGPTargetSelected(cls, target, shownK)
  local ok, err = pcall(function()
    local seed = GetSeed()
    local plan = (seed ~= nil) and ComputeGPTPlan(m_cache.gstate, cls, target, seed) or nil
    if plan == nil then
      m_gptPlan = nil
      m_gptStatus = L("LOC_RNGPEEK_NO_GAMEPLAY", "Gameplay script not loaded: no seed.")
    elseif plan.status == "unreachable" then
      m_gptPlan = nil
      m_gptStatus = string.format("%s: %s (k > %d)", IndName(target), L("LOC_RNGPEEK_GPT_UNREACHABLE", "unreachable"), GPT_MAX_K)
    elseif plan.status ~= "ok" then
      m_gptPlan = nil
      m_gptStatus = L("LOC_RNGPEEK_GPT_GONE", "This choice is no longer possible (timeline or candidates changed).")
    else
      if shownK ~= plan.k then plan.note = L("LOC_RNGPEEK_GPT_OUTDATED", "The list was out of date: k recomputed from the current seed.") end
      m_gptPlan = plan
      m_gptStatus = nil
    end
    print(C.LogLine({ "ev", "gp_target_select", "class", cls, "target", target, "status", plan and plan.status or "noseed",
      "k", plan and plan.k or "-", "k_shown", shownK or "-", "seed", seed }))
    UpdateGPTRowButtons()
    RenderGPTConfirm()
  end)
  if not ok then print("RNGPEEK|error=gp_target_select|err=" .. string.gsub(tostring(err), "[|\r\n]", " ")) end
end

-- Fill one pull-down.  Pattern copied from the shipped Base\Assets\UI\FrontEnd\GameSetupLogic.lua:423-437
-- (ClearEntries; per value: BuildEntry("InstanceOne", entry), entry.Button:SetText, entry.Button:RegisterCallback(
-- Mouse.eLClick, ...); CalculateInternals) and GetButton():SetText from GameSetupLogic.lua:397-398.
local function FillGPTPullDown(row)
  local pd = row.inst.GPTargetPull
  row.names, row.ks = {}, {}
  Try("PullDown:ClearEntries", function() pd:ClearEntries() end)
  for _, e in ipairs(C.GPTargetSorted(row.costs)) do
    local entry = {}
    Try("PullDown:BuildEntry", function() pd:BuildEntry("InstanceOne", entry) end)
    if entry.Button ~= nil then
      local cls, name, k = row.cls, e.name, e.k
      row.names[#row.names + 1], row.ks[#row.ks + 1] = name, k or -1
      Try("PullDownEntry:SetText", function() entry.Button:SetText(GPTEntryLabel(e)) end)
      Try("PullDownEntry:RegisterCallback", function()
        entry.Button:RegisterCallback(Mouse.eLClick, function() OnGPTargetSelected(cls, name, k) end)
      end)
    end
  end
  Try("PullDown:CalculateInternals", function() pd:CalculateInternals() end)
  Try("PullDown:SetDisabled", function() pd:SetDisabled(#row.costs.candidates == 0) end)
end

local function AnyGPTPullDownOpen()
  for _, row in ipairs(m_gptRows) do
    -- PullDown:IsOpen as in the shipped Base\Assets\UI\Choosers\TradeRouteChooser.lua:956
    if Try("PullDown:IsOpen", function() return row.inst.GPTargetPull:IsOpen() end) == true then return true end
  end
  return false
end

local function BuildGPTRows(list)
  if m_gptIM == nil then
    if InstanceManager == nil or Ctl("GPTargetStack") == nil then Missing("InstanceManager/GPTargetStack") return false end
    m_gptIM = InstanceManager:new("GPTargetRowInstance", "Root", Controls.GPTargetStack)
  end
  m_gptIM:ResetInstances()
  m_gptRows = {}
  for _, costs in ipairs(list) do
    local inst = m_gptIM:GetInstance()
    local row = { cls = costs.class, inst = inst, costs = costs }
    m_gptRows[#m_gptRows + 1] = row
    Try("SetText:GPTClassLabel", function() inst.GPTClassLabel:SetText(ClassName(costs.class)) end)
    FillGPTPullDown(row)
  end
  return true
end

-- Rows are rebuilt only when the data behind them changed (seed, order, timeline, candidate sets), and never while
-- one of the pull-downs is open (rebuilding would close the list under the cursor).
local function RenderGPTarget(seed)
  local g = m_cache.gstate
  local gp = m_gp and m_gp[m_cfg.order]
  local list = {}
  local sig = { tostring(seed), m_cfg.order, tostring(GPT_MAX_K) }
  if g ~= nil and gp ~= nil and seed ~= nil then
    for _, e in ipairs(g.timeline) do
      if e.individual ~= nil then
        local costs = C.GPTargetCosts(gp, g, e.class, seed, GPT_MAX_K, {})
        if costs ~= nil then
          list[#list + 1] = costs
          sig[#sig + 1] = e.class .. "=" .. tostring(costs.removed) .. ":" .. table.concat(costs.candidates, ",")
        end
      end
    end
  end
  local s = table.concat(sig, ";")
  if s ~= m_gptSig or m_gptDeferred then
    if AnyGPTPullDownOpen() then
      m_gptDeferred = true
    elseif BuildGPTRows(list) then
      m_gptSig = s
      m_gptDeferred = false
    end
  end
  UpdateGPTRowButtons()
  RenderGPTConfirm()
end

local function OnGPTargetCancel()
  m_gptPlan = nil
  m_gptStatus = nil
  UpdateGPTRowButtons()
  RenderGPTConfirm()
end

local function OnGPTargetConfirm()
  local ok, err = pcall(function()
    local plan = m_gptPlan
    if plan == nil then return end
    local seedNow = GetSeed()
    if seedNow == nil then
      m_gptStatus = L("LOC_RNGPEEK_NO_GAMEPLAY", "Gameplay script not loaded: no seed.")
      RenderGPTConfirm()
      return
    end
    -- Recompute from the live timeline and seed; burn only if nothing changed since the plan was shown.
    local newG = BuildGPState()
    local fresh = ComputeGPTPlan(newG, plan.class, plan.target, seedNow)
    if seedNow ~= plan.seed or plan.order ~= m_cfg.order or fresh == nil or fresh.status ~= "ok"
       or fresh.k ~= plan.k or fresh.candKey ~= plan.candKey then
      print(C.LogLine({ "ev", "gp_target_refresh", "class", plan.class, "target", plan.target, "seed_plan", plan.seed,
        "seed_now", seedNow, "k_plan", plan.k, "k_new", fresh and fresh.k or "-", "status", fresh and fresh.status or "-" }))
      FullRefresh("gp_target_refresh")          -- not inside a pull-down callback: rows may be rebuilt
      local seed2 = GetSeed()
      local p2 = ComputeGPTPlan(m_cache.gstate, plan.class, plan.target, seed2)
      if p2 ~= nil and p2.status == "ok" then
        p2.note = L("LOC_RNGPEEK_GPT_REFRESHED", "The seed or timeline changed before Confirm: nothing was burned, the plan was recomputed.")
        m_gptPlan, m_gptStatus = p2, nil
      else
        m_gptPlan = nil
        m_gptStatus = L("LOC_RNGPEEK_GPT_REFRESHED", "The seed or timeline changed before Confirm: nothing was burned, the plan was recomputed.") ..
          " " .. L("LOC_RNGPEEK_GPT_GONE", "This choice is no longer possible (timeline or candidates changed).")
      end
      UpdateGPTRowButtons()
      RenderGPTConfirm()
      return
    end
    local burned = 0
    if plan.k > 0 then
      local r = GP_Call("Burn", plan.k)
      if r == nil then
        m_gptStatus = L("LOC_RNGPEEK_GPT_BURN_FAILED", "Burn failed: gameplay script not available.")
        RenderGPTConfirm()
        return
      end
      burned = tonumber(r.n) or 0
    end
    -- verify from the new seed
    local seedAfter = GetSeed()
    local gp = m_gp[m_cfg.order]
    local pr = (seedAfter ~= nil and newG ~= nil) and C.PredictGPReplacement(gp, newG, plan.class, seedAfter, {}) or nil
    local predAfter = pr and pr.next or nil
    local verified = (burned == plan.k) and (predAfter == plan.target)
    local disp = string.format("T%d GP %s -> %s: k=%d %s", CurrentTurn(), ClassName(plan.class), IndName(plan.target), plan.k,
      verified and "ok" or "FAILED")
    AddLog(disp, C.LogLine({ "ev", "gp_target", "class", plan.class, "target", plan.target, "k", plan.k,
      "seed_before", seedNow, "seed_after", seedAfter, "pred_after", predAfter, "ok", tostring(verified), "burned", burned }))
    m_gptPlan = nil
    if verified then
      m_gptStatus = L("LOC_RNGPEEK_GPT_DONE_OK", "Done and verified. Successor now:") .. " " .. IndName(predAfter)
    else
      m_gptStatus = L("LOC_RNGPEEK_GPT_DONE_FAIL", "Verification FAILED. Successor now:") .. " " .. IndName(predAfter)
    end
    FullRefresh("gp_target")
  end)
  if not ok then print("RNGPEEK|error=gp_target_confirm|err=" .. string.gsub(tostring(err), "[|\r\n]", " ")) end
end

local function RenderCounts()
  if m_countIM == nil then
    if InstanceManager == nil or Controls.CountsStack == nil then Missing("InstanceManager/CountsStack") return end
    m_countIM = InstanceManager:new("CountRowInstance", "Root", Controls.CountsStack)
  end
  m_countIM:ResetInstances()
  local lp = m_cache.localPlayer or -1
  if lp < 0 then return end
  local counts = GP_Call("GetGoodyCounts", lp) or {}
  for _, t in ipairs(m_tables.index.types) do
    local inst = m_countIM:GetInstance()
    local name = t.name
    local n = counts[name] or 0
    inst.CountName:SetText(ShortType(name) .. "  (" .. name .. ")")
    inst.CountValue:SetText(tostring(n))
    inst.CountMinus:RegisterCallback(Mouse.eLClick, function()
      GP_Call("SetGoodyCount", lp, name, math.max(0, n - 1)); FullRefresh("count")
    end)
    inst.CountPlus:RegisterCallback(Mouse.eLClick, function()
      GP_Call("SetGoodyCount", lp, name, n + 1); FullRefresh("count")
    end)
  end
end

local function RenderLog()
  local lines = {}
  for i = 1, math.min(SHOW_LOG, #m_log) do lines[#lines + 1] = m_log[i] end
  if #lines == 0 then lines[1] = L("LOC_RNGPEEK_LOG_EMPTY", "(no events yet)") end
  SetText("LogText", table.concat(lines, "[NEWLINE]"))
end

local function RenderSettings()
  SetText("OrderButton", L("LOC_RNGPEEK_ORDER", "Order") .. ": " .. (m_cfg.order == "pk" and L("LOC_RNGPEEK_ORDER_PK", "primary key")
    or L("LOC_RNGPEEK_ORDER_INDEX", "index")))
  SetText("NLabel", tostring(m_cfg.N))
  SetText("BurnKLabel", tostring(m_cfg.k))
end

local function Render(seed)
  if not IsPanelVisible() then return end
  local ok, err = pcall(function()
    local turn = CurrentTurn()
    if seed == nil then
      SetText("SeedLabel", L("LOC_RNGPEEK_NO_GAMEPLAY", "Gameplay script not loaded: no seed."))
    else
      SetText("SeedLabel", string.format("%s 0x%s = %s   %s %d   [%s]", L("LOC_RNGPEEK_SEED", "Seed"), C.Hex(seed),
        tostring(seed), L("LOC_RNGPEEK_TURN", "Turn"), turn, m_attached or "-"))
    end
    RenderSettings()
    if seed ~= nil and m_tables ~= nil then
      RenderVillage(seed)
      RenderGP(seed)
      local okT, errT = pcall(RenderGPTarget, seed)
      if not okT then print("RNGPEEK|error=gp_target_render|err=" .. string.gsub(tostring(errT), "[|\r\n]", " ")) end
    end
    RenderCounts()
    RenderLog()
    Relayout()
  end)
  if not ok then print("RNGPEEK|error=render|err=" .. string.gsub(tostring(err), "[|\r\n]", " ")) end
end

-- ---------------------------------------------------------------------------
-- refresh
-- ---------------------------------------------------------------------------
FullRefresh = function(reason)
  local ok, err = pcall(function()
    if C == nil then SetText("SeedLabel", "RngPeek_Core.lua not loaded") Missing("include RngPeek_Core") return end
    LoadConfig()
    LoadTables()
    DrainEvents()
    local seed = GetSeed()
    local lp = LocalPlayerID()
    m_cache.localPlayer = lp
    local pPlayer = (lp >= 0 and Players ~= nil) and Players[lp] or nil
    local newG = BuildGPState()
    if seed ~= nil then ValidateGPChanges(newG, seed) end
    if pPlayer ~= nil then
      local common = BuildCommonState(pPlayer, lp)
      m_cache.stPlot = BuildPlotState(common, lp)
      local pUnit = Try("UI.GetHeadSelectedUnit", UI and UI.GetHeadSelectedUnit)
      if pUnit ~= nil then
        local owner = Try("Unit:GetOwner", function() return pUnit:GetOwner() end)
        if owner == lp then
          m_cache.stUnit = BuildUnitState(common, pUnit)
          m_cache.unitName = L(Try("Unit:GetName", function() return pUnit:GetName() end) or "", m_cache.stUnit.unit_type)
        else
          m_cache.stUnit = nil
        end
      else
        m_cache.stUnit = nil
      end
    else
      m_cache.stPlot, m_cache.stUnit = nil, nil
    end
    m_cache.gstate = newG
    m_prevTL = {}
    if newG ~= nil then
      for _, e in ipairs(newG.timeline) do m_prevTL[e.class] = e.individual end
    end
    PushSnapshot(seed, reason)
    Render(seed)
  end)
  if not ok then print("RNGPEEK|error=refresh|reason=" .. tostring(reason) .. "|err=" .. string.gsub(tostring(err), "[|\r\n]", " ")) end
end

-- cheap: new seed with the cached state (keeps the pre-event snapshot fresh), drain the gameplay queue
local function LightSnapshot(reason)
  local ok, err = pcall(function()
    if C == nil then return end
    local seed = GetSeed()
    PushSnapshot(seed, reason)
    if DrainEvents() > 0 then Render(seed) end
  end)
  if not ok then print("RNGPEEK|error=light|err=" .. string.gsub(tostring(err), "[|\r\n]", " ")) end
end

-- ---------------------------------------------------------------------------
-- dormant while the panel is hidden
-- Nothing the player sees depends on per-event work while the panel is hidden: opening it rebuilds everything from
-- live state (FullRefresh("open")).  So with the panel hidden every event handler returns at once: no state build,
-- no snapshot, no seed trace, no validation.  This matters most during AI turns, when UnitMoved,
-- GameCoreEventPublishComplete and GreatPeoplePointsChanged (fired for every player's change) arrive in the hundreds.
-- Behaviour with the panel shown is unchanged.  On the next open the validation state gathered before is dropped
-- (it would be compared against stale snapshots) and the gameplay event queue is emptied without validating.
-- ---------------------------------------------------------------------------
local m_dormant = false       -- true once an event was skipped while the panel was hidden

local function Awake()
  if IsPanelVisible() then return true end
  m_dormant = true
  return false
end

local function WakeUp()
  if not m_dormant then return end
  m_dormant = false
  local q = GP_Call("PopEvents")
  local dropped = 0
  for _, ev in ipairs(q or {}) do
    if ev.kind == "burn" then
      table.insert(m_log, 1, string.format("T%s %s %d", tostring(ev.turn), L("LOC_RNGPEEK_BURNED", "burned"), ev.n or 0))
      while #m_log > MAX_LOG do table.remove(m_log) end
    else
      dropped = dropped + 1
    end
  end
  m_snapshots = {}
  m_prevTL = nil
  m_traceSeed = nil
  print("RNGPEEK|ev=wake|dropped_events=" .. dropped)
end


-- ---------------------------------------------------------------------------
-- buttons
-- ---------------------------------------------------------------------------
local function TogglePanel()
  local root = Ctl("PanelRoot")
  if root == nil then return end
  local hidden = root:IsHidden()
  root:SetHide(not hidden)
  -- The launcher lives in the top bar after re-parenting, but the panel stays in this context:
  -- if the context itself is hidden the panel toggles without ever being drawn.
  local ctxHidden = Try("ContextPtr:IsHidden", function() return ContextPtr:IsHidden() end)
  if ctxHidden then Try("ContextPtr:SetHide", function() ContextPtr:SetHide(false) end) end
  print("RNGPEEK|ev=toggle|panel_was_hidden=" .. tostring(hidden) .. "|ctx_was_hidden=" .. tostring(ctxHidden))
  if hidden then
    WakeUp()
    FullRefresh("open")
  end
end

local function DoBurn(k)
  local r = GP_Call("Burn", k)
  if r == nil then return end
  FullRefresh("burn")
end

local function Move(dx, dy)
  if m_cfg.side == "R" then dx = -dx end   -- x is the gap to the docked edge
  m_cfg.x = math.max(0, m_cfg.x + dx)
  m_cfg.y = math.max(0, m_cfg.y + dy)
  ApplyPanelPosition()
  SaveConfig("x"); SaveConfig("y")
end

local function Register(name, fn)
  local c = Ctl(name)
  if c == nil then return end
  Try("RegisterCallback:" .. name, function() c:RegisterCallback(Mouse.eLClick, fn) end)
end

local function SetupButtons()
  Register("LauncherButton", TogglePanel)
  Register("CloseButton", function() Controls.PanelRoot:SetHide(true) end)
  Register("RefreshButton", function() FullRefresh("button") end)
  Register("SideButton", function()
    m_cfg.side = (m_cfg.side == "R") and "L" or "R"
    ApplyPanelPosition()
    SaveConfig("side")
  end)
  Register("ModeButton", function()
    m_cfg.dev = IsDev() and 0 or 1
    SaveConfig("dev")
    ApplyMode()
    m_gptSig = nil   -- entry labels differ between the two panels: rebuild the pull-downs
    FullRefresh("mode")
  end)
  Register("MoveLeftButton", function() Move(-60, 0) end)
  Register("MoveRightButton", function() Move(60, 0) end)
  Register("MoveUpButton", function() Move(0, -60) end)
  Register("MoveDownButton", function() Move(0, 60) end)
  Register("BurnOneButton", function() DoBurn(1) end)
  Register("BurnKButton", function() DoBurn(m_cfg.k) end)
  Register("BurnKMinusButton", function() m_cfg.k = math.max(1, m_cfg.k - 1); SaveConfig("k"); RenderSettings() end)
  Register("BurnKPlusButton", function() m_cfg.k = math.min(200, m_cfg.k + 1); SaveConfig("k"); RenderSettings() end)
  Register("NMinusButton", function() m_cfg.N = math.max(0, m_cfg.N - 1); SaveConfig("N"); FullRefresh("setting") end)
  Register("NPlusButton", function() m_cfg.N = math.min(60, m_cfg.N + 1); SaveConfig("N"); FullRefresh("setting") end)
  Register("GPConfirmButton", OnGPTargetConfirm)
  Register("GPCancelButton", OnGPTargetCancel)
  Register("OrderButton", function()
    m_cfg.order = (m_cfg.order == "index") and "pk" or "index"
    SaveConfig("order")
    FullRefresh("setting")
  end)
end

-- launcher: into the top bar like OverflowBugFix; free-floating fallback
local function AttachLauncher()
  if m_attached ~= nil then return end
  local btn = Ctl("LauncherButton")
  if btn == nil then return end
  local parent = nil
  if ContextPtr ~= nil and ContextPtr.LookUpControl ~= nil then
    local ok, p = pcall(function() return ContextPtr:LookUpControl("/InGame/TopPanel/RightContents") end)
    if ok then parent = p end
  end
  if parent ~= nil then
    local ok, err = pcall(function()
      btn:ChangeParent(parent)
      parent:CalculateSize()
      parent:ReprocessAnchoring()
    end)
    if ok then m_attached = "toppanel" else Missing("ChangeParent TopPanel", err) end
  end
  if m_attached == nil then
    m_attached = "floating"
    Try("LauncherFloat", function()
      btn:SetAnchor("C,T")
      btn:SetOffsetVal(300, 32)
    end)
  end
  print("RNGPEEK|ev=launcher|where=" .. m_attached)
end

-- ---------------------------------------------------------------------------
-- events
-- ---------------------------------------------------------------------------
local function OnLoadScreenClose()
  AttachLauncher()
  FullRefresh("loadscreen")
end

-- every handler below returns at once while the panel is hidden (see "dormant while the panel is hidden")
local function OnUnitSelectionChanged(playerID, unitID, hexI, hexJ, hexK, bSelected, bEditable)
  if not Awake() then return end
  FullRefresh("select")
end

local function OnUnitMoveComplete(playerID, unitID, x, y)
  if not Awake() then return end
  if playerID == LocalPlayerID() then FullRefresh("movecomplete") else LightSnapshot("movecomplete_other") end
end

local function OnUnitMoved(playerID, unitID, x, y)
  if not Awake() then return end
  LightSnapshot("moved")
end

local function OnLocalPlayerTurnBegin()
  if not Awake() then return end
  m_inTurnBegin = true
  FullRefresh("turnbegin")
  m_inTurnBegin = false
end

local function OnGreatPeopleChanged()
  if not Awake() then return end
  FullRefresh("gp")
end

local function OnGoodyHutRewardUI()
  if not Awake() then return end
  LightSnapshot("goody_ui")      -- drains the queue filled by the gameplay handler
end

local function OnPublishComplete()
  if not Awake() then return end
  LightSnapshot("publish")
end

local function OnImprovementRemoved()
  if not Awake() then return end
  LightSnapshot("imp_removed")
end

local function OnLocalPlayerChanged()
  if not Awake() then return end
  FullRefresh("localplayer")
end

local function OnUnitAddedToMap()
  if not Awake() then return end
  LightSnapshot("unitadded")
end

local function AddEvent(name, fn)
  if Events == nil or Events[name] == nil then Missing("Events." .. name) return end
  local ok, err = pcall(function() Events[name].Add(fn) end)
  if not ok then Missing("Events." .. name, err) end
end

local function Initialize()
  if C == nil then Missing("include RngPeek_Core") end
  -- Hidden="1" on a direct child of a Context is not reliable, and an added context may start
  -- hidden: set both explicitly.
  Try("ContextPtr:SetHide", function() ContextPtr:SetHide(false) end)
  Try("PanelRoot:SetHide", function() Controls.PanelRoot:SetHide(true) end)
  SetupButtons()
  ApplyMode()   -- user panel until the saved setting is read
  AddEvent("LoadScreenClose", OnLoadScreenClose)
  AddEvent("UnitSelectionChanged", OnUnitSelectionChanged)
  AddEvent("UnitMoveComplete", OnUnitMoveComplete)
  AddEvent("UnitMoved", OnUnitMoved)
  AddEvent("LocalPlayerTurnBegin", OnLocalPlayerTurnBegin)
  AddEvent("LocalPlayerChanged", OnLocalPlayerChanged)
  AddEvent("GreatPeoplePointsChanged", OnGreatPeopleChanged)
  AddEvent("UnitGreatPersonActivated", OnGreatPeopleChanged)
  AddEvent("UnitAddedToMap", OnUnitAddedToMap)
  AddEvent("ImprovementRemovedFromMap", OnImprovementRemoved)
  AddEvent("GoodyHutReward", OnGoodyHutRewardUI)
  AddEvent("GameCoreEventPublishComplete", OnPublishComplete)
  print("RNGPEEK|ev=ui_loaded|core=" .. tostring(C and C.VERSION) .. "|gameplay=" .. tostring(X() and X().Version))
end

Initialize()

-- test hooks (used by tests\run_glue_tests.py)
RngPeekUI_Test = { FullRefresh = FullRefresh, LightSnapshot = LightSnapshot, Snapshots = function() return m_snapshots end,
                   Log = function() return m_log end, Cfg = function() return m_cfg end, Cache = function() return m_cache end,
                   GPTRows = function() return m_gptRows end, GPTPlan = function() return m_gptPlan end,
                   GPTStatus = function() return m_gptStatus end, Dormant = function() return m_dormant end }
