-- ===========================================================================
-- RngPeek_Gameplay.lua  (gameplay script context)
-- Authoritative reads and the only writes of the mod:
--   * Game.GetRandomSeed()  - reads the game RNG seed WITHOUT consuming a draw (IGame binding, SPEC.md section 1)
--   * Game.GetRandNum()     - ONLY inside Burn(), called from the panel's burn buttons
--   * per-player goody receive counters (not readable from the engine), counted from Events.GoodyHutReward and
--     persisted with Player:SetProperty (saved with the game; same mechanism HD uses)
--   * panel settings persisted as properties of the local player
-- Everything is exposed to the UI context through ExposedMembers.RngPeek (same bridge as the Button mod).
-- Cross-context data are plain tables of numbers/strings/booleans.  The UI is never called from here (the UI drains
-- an event queue on its own events), so no UI code runs on the gameplay thread.
-- ===========================================================================

local TWO32 = 4294967296
local PREFIX_GH = "RNGPEEK_GH_"        -- + GoodyHutType : times this player received the type
local PREFIX_CFG = "RNGPEEK_CFG_"      -- + key          : UI settings (local player)
local QUEUE_MAX = 64

local m_reported = {}
local m_memCfg = {}                    -- fallback when no local player (observer / autoplay)
local m_queue = {}
local m_serial = 0

local function Missing(name, err)
  if not m_reported[name] then
    m_reported[name] = true
    print("RNGPEEK|missing_api=" .. tostring(name) .. "|ctx=gameplay|err=" .. string.gsub(tostring(err or ""), "[|\r\n]", " "))
  end
end

-- ---------------------------------------------------------------------------
local function GetSeed()
  if Game == nil or Game.GetRandomSeed == nil then Missing("Game.GetRandomSeed") return nil end
  local ok, v = pcall(Game.GetRandomSeed)
  if not ok or type(v) ~= "number" then Missing("Game.GetRandomSeed", v) return nil end
  v = math.floor(v) % TWO32                    -- signed int32 -> u32
  return v
end

local function GetTurn()
  if Game == nil or Game.GetCurrentGameTurn == nil then return -1 end
  local ok, v = pcall(Game.GetCurrentGameTurn)
  if ok and type(v) == "number" then return v end
  return -1
end

local function GetLocalPlayerID()
  if Game == nil or Game.GetLocalPlayer == nil then Missing("Game.GetLocalPlayer") return -1 end
  local ok, v = pcall(Game.GetLocalPlayer)
  if ok and type(v) == "number" then return v end
  return -1
end

local function GetPlayer(playerID)
  if Players == nil or playerID == nil or playerID < 0 then return nil end
  local ok, p = pcall(function() return Players[playerID] end)
  if ok then return p end
  return nil
end

local function GetProp(pPlayer, key)
  if pPlayer == nil then return nil end
  local ok, v = pcall(function() return pPlayer:GetProperty(key) end)
  if not ok then Missing("Player:GetProperty", v) return nil end
  return v
end

local function SetProp(pPlayer, key, value)
  if pPlayer == nil then return false end
  local ok, err = pcall(function() pPlayer:SetProperty(key, value) end)
  if not ok then Missing("Player:SetProperty", err) return false end
  return true
end

local function GoodyTypeNames()
  local t = {}
  if GameInfo == nil or GameInfo.GoodyHuts == nil then return t end
  for row in GameInfo.GoodyHuts() do t[#t + 1] = row.GoodyHutType end
  return t
end

-- ---------------------------------------------------------------------------
-- Counters
-- ---------------------------------------------------------------------------
local function GetGoodyCounts(playerID)
  local out = {}
  local p = GetPlayer(playerID)
  for _, name in ipairs(GoodyTypeNames()) do
    out[name] = tonumber(GetProp(p, PREFIX_GH .. name)) or 0
  end
  return out
end

local function SetGoodyCount(playerID, goodyHutType, n)
  local p = GetPlayer(playerID)
  if p == nil or goodyHutType == nil then return false end
  n = math.max(0, math.floor(tonumber(n) or 0))
  local ok = SetProp(p, PREFIX_GH .. goodyHutType, n)
  print("RNGPEEK|ev=count_set|player=" .. tostring(playerID) .. "|type=" .. tostring(goodyHutType) .. "|n=" .. n)
  return ok
end

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
local function GetSetting(key)
  local p = GetPlayer(GetLocalPlayerID())
  local v = GetProp(p, PREFIX_CFG .. key)
  if v == nil then v = m_memCfg[key] end
  return v
end

local function SetSetting(key, value)
  m_memCfg[key] = value
  local p = GetPlayer(GetLocalPlayerID())
  if p ~= nil then return SetProp(p, PREFIX_CFG .. key, value) end
  return false
end

-- ---------------------------------------------------------------------------
-- Event queue (drained by the UI)
-- ---------------------------------------------------------------------------
local function Push(ev)
  m_serial = m_serial + 1
  ev.serial = m_serial
  m_queue[#m_queue + 1] = ev
  while #m_queue > QUEUE_MAX do table.remove(m_queue, 1) end
end

local function PopEvents()
  local q = m_queue
  m_queue = {}
  return q
end

-- ---------------------------------------------------------------------------
-- Burn: the ONLY place where the mod consumes random numbers.
-- Game.GetRandNum(max, label) consumes one draw when max ~= 0 (SPEC.md section 1).
-- ---------------------------------------------------------------------------
local function Burn(k)
  k = math.max(0, math.min(1000, math.floor(tonumber(k) or 1)))
  if Game == nil or Game.GetRandNum == nil then Missing("Game.GetRandNum") return nil end
  local before = GetSeed()
  local done = 0
  for _ = 1, k do
    local ok, err = pcall(Game.GetRandNum, 100, "RngPeek burn")
    if not ok then Missing("Game.GetRandNum", err) break end
    done = done + 1
  end
  local after = GetSeed()
  local line = "RNGPEEK|ev=burn|turn=" .. GetTurn() .. "|n=" .. done .. "|seed_before=" .. tostring(before) ..
               "|seed_after=" .. tostring(after)
  print(line)
  Push({ kind = "burn", n = done, before = before, after = after, turn = GetTurn() })
  return { n = done, before = before, after = after }
end

-- ---------------------------------------------------------------------------
-- Events.GoodyHutReward(playerID, unitID, rewardType, rewardSubType)
-- rewardType is resolved like HD's BannockburnGoodyHutReward (GameInfo.GoodyHuts[rewardType]); shipped scenario UI
-- compares it with a GoodyHuts Hash.  Index and Hash are both tried.
-- ---------------------------------------------------------------------------
-- keyField: column whose DB.MakeHash() is compared too.  GoodyHutSubTypes rows carry no Hash field (the table
-- is not a "Types" kind), but the event still passes the hash of SubTypeGoodyHut - first in-game run, 2026-12-10:
-- raw_sub=1171999597 == hash("GOODYHUT_ENVOY") while the row lookup returned nil.
local function ResolveRow(tableName, v, keyField)
  if v == nil or GameInfo == nil or GameInfo[tableName] == nil then return nil end
  local tbl = GameInfo[tableName]
  local ok, row = pcall(function() return tbl[v] end)
  if ok and row ~= nil then return row end
  local canHash = keyField ~= nil and DB ~= nil and DB.MakeHash ~= nil
  for r in tbl() do
    if r.Hash == v or r.Index == v then return r end
    if canHash and r[keyField] ~= nil then
      local okh, h = pcall(DB.MakeHash, r[keyField])
      if okh and h == v then return r end
    end
  end
  return nil
end

local function OnGoodyHutReward(playerID, unitID, rewardType, rewardSubType)
  local seedAtEvent = GetSeed()
  local p = GetPlayer(playerID)
  local tRow = ResolveRow("GoodyHuts", rewardType, "GoodyHutType")
  local sRow = ResolveRow("GoodyHutSubTypes", rewardSubType, "SubTypeGoodyHut")
  local typeName = tRow and tRow.GoodyHutType or nil
  local subName = sRow and sRow.SubTypeGoodyHut or nil
  local countsBefore = GetGoodyCounts(playerID)
  if p ~= nil and typeName ~= nil then
    SetProp(p, PREFIX_GH .. typeName, (countsBefore[typeName] or 0) + 1)
  end
  local ux, uy = -1, -1
  if unitID ~= nil and unitID >= 0 and UnitManager ~= nil and UnitManager.GetUnit ~= nil then
    local ok, u = pcall(UnitManager.GetUnit, playerID, unitID)
    if ok and u ~= nil then
      pcall(function() ux, uy = u:GetX(), u:GetY() end)
    end
  end
  local ev = { kind = "goody", player = playerID, unit = unitID, rawType = rewardType, rawSub = rewardSubType,
               type = typeName, sub = subName, improvement = tRow and tRow.ImprovementType or nil,
               seedAtEvent = seedAtEvent, countsBefore = countsBefore, turn = GetTurn(), x = ux, y = uy }
  Push(ev)
  print("RNGPEEK|ev=goody_raw|turn=" .. ev.turn .. "|player=" .. tostring(playerID) .. "|unit=" .. tostring(unitID) ..
        "|type=" .. tostring(typeName) .. "|sub=" .. tostring(subName) .. "|raw_type=" .. tostring(rewardType) ..
        "|raw_sub=" .. tostring(rewardSubType) .. "|seed_evt=" .. tostring(seedAtEvent) ..
        "|count_before=" .. tostring(typeName and countsBefore[typeName] or "-"))
end

if Events ~= nil and Events.GoodyHutReward ~= nil then
  Events.GoodyHutReward.Add(OnGoodyHutReward)
else
  Missing("Events.GoodyHutReward")
end

-- ---------------------------------------------------------------------------
ExposedMembers.RngPeek = ExposedMembers.RngPeek or {}
local X = ExposedMembers.RngPeek
X.Version = "1.0.0"
X.GetSeed = GetSeed
X.GetTurn = GetTurn
X.Burn = Burn
X.GetGoodyCounts = GetGoodyCounts
X.SetGoodyCount = SetGoodyCount
X.GetSetting = GetSetting
X.SetSetting = SetSetting
X.PopEvents = PopEvents
X.GameplayReady = true
-- test hook (used by tests\run_glue_tests.py; harmless in game)
X._OnGoodyHutReward = OnGoodyHutReward

print("RNGPEEK|ev=gameplay_loaded|version=" .. X.Version .. "|seed=" .. tostring(GetSeed()) .. "|turn=" .. GetTurn())
