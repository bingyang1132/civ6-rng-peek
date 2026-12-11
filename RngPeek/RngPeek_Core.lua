-- ===========================================================================
-- RngPeek_Core.lua  -  pure logic, no game API calls.
-- Shared by the UI context (include("RngPeek_Core")) and the offline tests (tests\run_core_tests.py).
-- All data and state are passed in as plain tables.  Algorithms: F:\AutoCiv\rngpeek\SPEC.md, re-checked against
-- the FinalRelease decompilation (tests\decomp\*.c):
--   Player::Goody_Hut::GetNewType  0x2d9eb0   (type + sub-type selection, receive counters)
--   Player::Goody_Hut::IsValid     0x2da6b0   (sub-type validity)
--   GreatPeople::RollNewPerson     0x20e950   (era walk + uniform draw)
--   GreatPeople::FindNewPeopleCandidates 0x20b0e0 (cap, Index-order scan, duplicate-class rule)
-- Lua numbers are doubles: every 32-bit operation below is done with exact integer arithmetic below 2^53.
-- ===========================================================================

RngPeekCore = RngPeekCore or {}
local C = RngPeekCore

C.VERSION = "1.0.0"
local TWO16 = 65536
local TWO31 = 2147483648
local TWO32 = 4294967296
C.TWO32 = TWO32
local LCG_A = 1103515245
local LCG_C = 12345
local floor = math.floor

-- ---------------------------------------------------------------------------
-- 32-bit arithmetic
-- ---------------------------------------------------------------------------
-- (a*b) mod 2^32 for 0 <= a,b < 2^32, exact in doubles: split into 16-bit halves.
function C.Mul32(a, b)
  local ah, al = floor(a / TWO16), a % TWO16
  local bh, bl = floor(b / TWO16), b % TWO16
  local mid = (ah * bl + al * bh) % TWO16        -- < 2^33 before the mod: exact
  return (mid * TWO16 + al * bl) % TWO32         -- < 2^48: exact
end

-- Game.GetRandomSeed() pushes a signed int32 as a double.
function C.U32(v)
  if v == nil then return nil end
  v = floor(v) % TWO32                           -- Lua % is floored: negative -> +2^32
  return v
end

function C.S32(x)
  x = x % TWO32
  if x >= TWO31 then return x - TWO32 end
  return x
end

function C.Step(seed)
  return (C.Mul32(seed, LCG_A) + LCG_C) % TWO32
end

function C.Advance(seed, k)
  local s = seed
  for _ = 1, (k or 0) do s = C.Step(s) end
  return s
end

-- Number of LCG steps from `fromSeed` to `toSeed` (0..maxSteps), or nil.
function C.Distance(fromSeed, toSeed, maxSteps)
  if fromSeed == nil or toSeed == nil then return nil end
  local s = fromSeed
  for k = 0, (maxSteps or 2000) do
    if s == toSeed then return k end
    s = C.Step(s)
  end
  return nil
end

function C.Hex(seed)
  if seed == nil then return "--------" end
  local hi = floor(seed / TWO16)
  local lo = seed % TWO16
  return string.format("%04X%04X", hi, lo)
end

-- Random::Get: seed' = seed*A + C; r = ((seed'>>16) * (u16)max) >> 16.  No early-out for max 0 (native callers);
-- the Lua binding Game.GetRandNum skips the draw for max 0, but the selectors below call the native path.
function C.NewRng(seed)
  local r = { seed = seed, trace = {} }
  function r:get(max, label)
    max = floor(max) % TWO16
    local before = self.seed
    self.seed = C.Step(self.seed)
    local v = floor(floor(self.seed / TWO16) * max / TWO16)
    self.trace[#self.trace + 1] = { label = label, max = max, result = v, seed_before = before, seed_after = self.seed }
    return v
  end
  return r
end

-- WeightedVector::ChooseByWeight: x = r; first entry where (x -= w) < 0 (32-bit signed); falls off -> last.
function C.WeightedWalk(list, r)
  local x = r
  for i = 1, #list do
    x = C.S32(x - list[i].w)
    if x < 0 then return i end
  end
  return #list
end

-- ---------------------------------------------------------------------------
-- Ordering helpers (INFERRED alternative: Index order vs primary-key order)
-- ---------------------------------------------------------------------------
local function sortedCopy(rows, order, keyField)
  local t = {}
  for i = 1, #rows do t[i] = rows[i] end
  if order == "pk" then
    table.sort(t, function(a, b) return tostring(a[keyField]) < tostring(b[keyField]) end)
  else
    table.sort(t, function(a, b) return (a.Index or 0) < (b.Index or 0) end)
  end
  return t
end
C.SortedCopy = sortedCopy

local function truthy(v)
  return v == true or v == 1 or v == "1" or v == "true"
end
C.Truthy = truthy

-- ---------------------------------------------------------------------------
-- Goody huts: tables
-- typeRows: { {Index, GoodyHutType, ImprovementType, Weight}, ... }
-- subRows : { {Index, GoodyHut, SubTypeGoodyHut, Weight, Turn, Heal, UpgradeUnit, Experience, Relic, Trader,
--              MinOneCity, RequiresUnit, ModifierID, Description}, ... }
-- xp2Rows : { {SubTypeGoodyHut, CityState, StrategicResources}, ... }  (may be nil)
-- order   : "index" (default; native collection order = GameInfo Index) or "pk"
-- ---------------------------------------------------------------------------
function C.BuildGoodyTables(typeRows, subRows, xp2Rows, order)
  order = order or "index"
  local types, byName = {}, {}
  for _, row in ipairs(sortedCopy(typeRows, order, "GoodyHutType")) do
    local t = { name = row.GoodyHutType, improvement = row.ImprovementType, weight = tonumber(row.Weight) or 0,
                subs = {}, index = row.Index }
    types[#types + 1] = t
    byName[t.name] = t
  end
  local xp2 = {}
  for _, row in ipairs(xp2Rows or {}) do
    xp2[row.SubTypeGoodyHut] = { cs = truthy(row.CityState), sr = truthy(row.StrategicResources) }
  end
  for _, row in ipairs(sortedCopy(subRows, order, "SubTypeGoodyHut")) do
    local t = byName[row.GoodyHut]
    if t ~= nil then
      local x = xp2[row.SubTypeGoodyHut] or {}
      t.subs[#t.subs + 1] = {
        name = row.SubTypeGoodyHut, weight = tonumber(row.Weight) or 0, turn = tonumber(row.Turn) or 0,
        heal = tonumber(row.Heal) or 0, upgrade_unit = truthy(row.UpgradeUnit), experience = truthy(row.Experience),
        relic = truthy(row.Relic), trader = truthy(row.Trader), min_one_city = truthy(row.MinOneCity),
        requires_unit = truthy(row.RequiresUnit), city_state = x.cs or false, strategic_resources = x.sr or false,
        modifier = row.ModifierID, description = row.Description,
      }
    end
  end
  return { types = types, byName = byName, order = order }
end

-- Rules::Economic::AdjustForGameSpeed: fixed point Turn * CostMultiplier / 100 (24.8), truncated toward 0, >> 8.
function C.ScaleTurn(turn, mult)
  mult = mult or 100
  local fx = turn * 256 * mult * 256
  local q
  if fx >= 0 then q = floor(fx / 25600) else q = -floor(-fx / 25600) end
  if q > 2147483647 then q = 2147483647 end
  if q < -2147483648 then q = -2147483648 end
  return floor(q / 256)
end

-- Player::Goody_Hut::IsValid (0x2da6b0).  st keys are identical to predict.py's goody state:
--  path ("unit"|"plot"), plot_owner, ignore_goody_hut_turn, game_speed_cost_multiplier, turn, num_cities,
--  unit_can_upgrade, unit_can_gain_experience, max_hit_points, unit_damage, has_city_with_free_relic_slot,
--  trade_route_capacity, num_traders (= number of OUTGOING TRADE ROUTES: decompiled IsValid compares capacity
--  with Trade::Manager::CountOutgoingRoutes), met_any_city_state, strategic_resource_below_cap.
function C.SubValid(s, st, why)
  local function no(reason)
    if why ~= nil then why[#why + 1] = reason end
    return false
  end
  local unitPath = (st.path or "unit") == "unit"
  if not unitPath then
    if st.plot_owner == nil or st.plot_owner == -1 then return no("plot unowned") end
    if s.requires_unit then return no("RequiresUnit") end
  end
  if not st.ignore_goody_hut_turn and s.turn > 0 then
    local need = C.ScaleTurn(s.turn, st.game_speed_cost_multiplier or 100)
    if (st.turn or 0) < need then return no("turn<" .. need) end
  end
  if s.min_one_city and (st.num_cities or 0) < 1 then return no("MinOneCity") end
  if unitPath then
    if s.upgrade_unit and not st.unit_can_upgrade then return no("UpgradeUnit") end
    if s.experience and not st.unit_can_gain_experience then return no("Experience") end
    if s.heal > 0 then
      local maxhp = st.max_hit_points or 100
      local q = maxhp / s.heal
      local need = (q >= 0) and floor(q) or -floor(-q)     -- idiv truncates toward zero
      if (st.unit_damage or 0) < need then return no("Heal") end
    end
  end
  if s.relic and not st.has_city_with_free_relic_slot then return no("Relic") end
  if s.trader and not ((st.trade_route_capacity or 0) > (st.num_traders or 0)) then return no("Trader") end
  if unitPath then
    if s.city_state and not st.met_any_city_state then return no("CityState") end
    if s.strategic_resources and not st.strategic_resource_below_cap then return no("StrategicResources") end
  end
  return true
end

-- Weight*N in 24.8 fixed point, halved once per previous receipt (floor 1.0 once < 2.0), rounded half up.
function C.TypeWeight(baseWeight, n, timesReceived)
  local wfix = baseWeight * n * 256
  for _ = 1, (timesReceived or 0) do
    if wfix < 512 then
      wfix = 256
    else
      wfix = floor(wfix / 2)                -- (x<<8)/0x200, x > 0: truncation == floor
    end
  end
  local w = floor(wfix / 256)
  if floor(wfix / 128) % 2 == 1 then w = w + 1 end
  return w
end

-- Player::Goody_Hut::GetNewType.  opts.nMode = "all" (default, VERIFIED: N = all GoodyHuts rows) | "imp"
-- (alternative: only rows of this improvement).  Returns a result table (never nil):
--   { type, sub, typeCands = {{name,w}}, subCands = {{name,w}}, total, subTotal, trace, seedAfter, note }
function C.PredictGoody(tables, st, seed, opts)
  opts = opts or {}
  local types = tables.types
  local imp = st.improvement or "IMPROVEMENT_GOODY_HUT"
  local recv = st.times_received or {}
  local n = #types
  if opts.nMode == "imp" then
    n = 0
    for _, t in ipairs(types) do
      if t.improvement == nil or t.improvement == imp then n = n + 1 end
    end
  end
  local res = { typeCands = {}, subCands = {}, total = 0, subTotal = 0 }
  local cands = {}
  for _, t in ipairs(types) do
    -- decompiled: rows with a NULL improvement reference are accepted for any improvement
    if t.improvement == nil or t.improvement == imp then
      local nvalid = 0
      for _, s in ipairs(t.subs) do
        if s.weight > 0 and C.SubValid(s, st) then nvalid = nvalid + 1 end
      end
      if t.weight * n > 0 and nvalid > 0 then
        local w = C.TypeWeight(t.weight, n, recv[t.name] or 0)
        cands[#cands + 1] = { t = t, w = w }
        res.typeCands[#res.typeCands + 1] = { name = t.name, w = w }
      end
    end
  end
  local rng = C.NewRng(seed)
  res.trace = rng.trace
  if #cands == 0 then
    res.note = "no_type"
    res.seedAfter = seed
    return res
  end
  local total = 0
  for _, e in ipairs(cands) do total = total + e.w end
  total = total % TWO32
  res.total = total
  local r = rng:get(total, "Choosing a Goody Hut Type")
  local t = cands[C.WeightedWalk(cands, r)].t
  res.type = t.name
  if #t.subs == 0 then
    res.note = "no_subs"
    res.seedAfter = rng.seed
    return res
  end
  local subs = {}
  for _, s in ipairs(t.subs) do
    if s.weight > 0 and C.SubValid(s, st) then
      subs[#subs + 1] = { s = s, w = s.weight }
      res.subCands[#res.subCands + 1] = { name = s.name, w = s.weight }
    end
  end
  if #subs == 0 then
    res.note = "no_valid_sub"
    res.seedAfter = rng.seed
    return res
  end
  local stotal = 0
  for _, e in ipairs(subs) do stotal = stotal + e.w end
  stotal = stotal % TWO32
  res.subTotal = stotal
  local r2 = rng:get(stotal, "Choosing a Sub Type")
  local s = subs[C.WeightedWalk(subs, r2)].s
  res.sub = s.name
  res.modifier = s.modifier
  res.seedAfter = rng.seed
  return res
end

-- Probability of each (type, sub) outcome, independent of the seed: P(type) = w/total, P(sub|type) = w/subTotal.
-- (Exact draw probabilities differ slightly because max is truncated to u16 and r = (hi*max)>>16.)
function C.GoodyProbabilities(tables, st, opts)
  local res = C.PredictGoody(tables, st, 0, opts)
  local out = {}
  for _, tc in ipairs(res.typeCands) do
    out[#out + 1] = { name = tc.name, w = tc.w, p = (res.total > 0) and tc.w / res.total or 0 }
  end
  return out, res.total
end

function C.SubProbabilities(tables, st, typeName)
  local t = tables.byName[typeName]
  local out, tot = {}, 0
  if t == nil then return out, 0 end
  for _, s in ipairs(t.subs) do
    if s.weight > 0 and C.SubValid(s, st) then
      out[#out + 1] = { name = s.name, w = s.weight }
      tot = tot + s.weight
    end
  end
  for _, e in ipairs(out) do e.p = (tot > 0) and e.w / tot or 0 end
  return out, tot
end

-- Outcome for k = 0..N burned numbers.
function C.GoodyLookahead(tables, st, seed, N, opts)
  local out = {}
  local s = seed
  for k = 0, N do
    local r = C.PredictGoody(tables, st, s, opts)
    out[#out + 1] = { k = k, seed = s, type = r.type, sub = r.sub, note = r.note }
    s = C.Step(s)
  end
  return out
end

-- ---------------------------------------------------------------------------
-- Great people
-- eraRows  : { {Index, EraType, ChronologyIndex} }
-- classRows: { {Index, GreatPersonClassType, AvailableInTimeline, GenerateDuplicateIndividuals} }
-- indRows  : { {Index, GreatPersonIndividualType, GreatPersonClassType, EraType} }
-- ---------------------------------------------------------------------------
function C.BuildGPTables(eraRows, classRows, indRows, order)
  order = order or "index"
  local gp = { eras = {}, chrono = {}, classes = {}, classByName = {}, individuals = {}, classOf = {}, order = order }
  for _, r in ipairs(sortedCopy(eraRows, "index", "EraType")) do
    gp.eras[#gp.eras + 1] = { name = r.EraType, chrono = tonumber(r.ChronologyIndex) or 0 }
    gp.chrono[r.EraType] = tonumber(r.ChronologyIndex) or 0
  end
  for _, r in ipairs(sortedCopy(classRows, "index", "GreatPersonClassType")) do
    local c = { name = r.GreatPersonClassType, timeline = truthy(r.AvailableInTimeline),
                dup = truthy(r.GenerateDuplicateIndividuals) }
    gp.classes[#gp.classes + 1] = c
    gp.classByName[c.name] = c
  end
  for _, r in ipairs(sortedCopy(indRows, order, "GreatPersonIndividualType")) do
    gp.individuals[#gp.individuals + 1] = { name = r.GreatPersonIndividualType, cls = r.GreatPersonClassType,
                                            era = r.EraType }
    gp.classOf[r.GreatPersonIndividualType] = r.GreatPersonClassType
  end
  return gp
end

-- Rules::Era::GetNextEra: smallest ChronologyIndex greater than era's; the same era if it is the last.
function C.NextEra(gp, era)
  local ci = gp.chrono[era]
  if ci == nil then return era end
  local best, bestCi = nil, nil
  for _, e in ipairs(gp.eras) do
    if e.chrono > ci and (bestCi == nil or e.chrono < bestCi) then best, bestCi = e.name, e.chrono end
  end
  return best or era
end

function C.LaterEra(gp, a, b)
  if a == nil then return b end
  if b == nil then return a end
  if (gp.chrono[a] or -1) >= (gp.chrono[b] or -1) then return a end
  return b
end

-- RollNewPerson with bIgnoreCap = 0, player = -1 (timeline path).  used = set {name=true} of past U present.
function C.GPDraw(gp, cls, era, used, cap, usedCount, rng, ignoreCap)
  local cinfo = gp.classByName[cls]
  local prev, cands, tried = nil, {}, {}
  while era ~= nil and era ~= prev do
    tried[#tried + 1] = era
    cands = {}
    if cinfo ~= nil and (ignoreCap or cap == nil or (usedCount or 0) < cap) then
      for _, ind in ipairs(gp.individuals) do
        if ind.cls == cls and ind.era == era and not cinfo.dup and not used[ind.name] then
          cands[#cands + 1] = ind.name
        end
      end
    end
    prev = era
    era = C.NextEra(gp, era)
    if #cands > 0 then break end
  end
  if #cands == 0 then return nil, tried, cands end
  local r = rng:get(#cands, "Generating a random new Great Person")
  return cands[r + 1], tried, cands
end

-- gstate (same shape as predict.py): { game_era, timeline = {{class, individual, era}}, past = {names},
--   class_caps = {cls = n} }.  opts.eraMode = "later" (default, VERIFIED) | "removed" | "game"; opts.ignoreCap.
function C.PredictGPReplacement(gp, gstate, cls, seed, opts)
  opts = opts or {}
  local cur = nil
  for _, e in ipairs(gstate.timeline or {}) do
    if e.class == cls then cur = e end
  end
  if cur == nil or cur.individual == nil then return nil end
  local used = {}
  for _, nm in ipairs(gstate.past or {}) do used[nm] = true end
  for _, e in ipairs(gstate.timeline or {}) do
    if e.individual ~= nil then used[e.individual] = true end
  end
  local era
  if opts.eraMode == "removed" then era = cur.era
  elseif opts.eraMode == "game" then era = gstate.game_era or cur.era
  else era = C.LaterEra(gp, gstate.game_era, cur.era) end
  local cap = (gstate.class_caps or {})[cls]
  local cnt = 0
  for nm, _ in pairs(used) do
    if gp.classOf[nm] == cls then cnt = cnt + 1 end
  end
  local rng = C.NewRng(seed)
  local pick, tried, cands = C.GPDraw(gp, cls, era, used, cap, cnt, rng, opts.ignoreCap)
  return { class = cls, removed = cur.individual, draw_era_start = era, eras_tried = tried, candidates = cands,
           next = pick, trace = rng.trace, seedAfter = rng.seed }
end

-- Successor and the one after it (if the successor were also claimed right after, with no other draws).
function C.PredictGPChain(gp, gstate, cls, seed, opts)
  local r1 = C.PredictGPReplacement(gp, gstate, cls, seed, opts)
  if r1 == nil or r1.next == nil then return r1, nil end
  local g2 = { game_era = gstate.game_era, class_caps = gstate.class_caps, past = {}, timeline = {} }
  for _, nm in ipairs(gstate.past or {}) do g2.past[#g2.past + 1] = nm end
  g2.past[#g2.past + 1] = r1.removed
  local nextEra = nil
  for _, ind in ipairs(gp.individuals) do
    if ind.name == r1.next then nextEra = ind.era end
  end
  for _, e in ipairs(gstate.timeline or {}) do
    if e.class == cls then
      g2.timeline[#g2.timeline + 1] = { class = cls, individual = r1.next, era = nextEra }
    else
      g2.timeline[#g2.timeline + 1] = e
    end
  end
  local r2 = C.PredictGPReplacement(gp, g2, cls, r1.seedAfter, opts)
  return r1, r2
end

function C.GPLookahead(gp, gstate, cls, seed, N, opts)
  local out = {}
  local s = seed
  for k = 0, N do
    local r = C.PredictGPReplacement(gp, gstate, cls, s, opts)
    out[#out + 1] = { k = k, seed = s, next = r and r.next or nil, ncands = r and #r.candidates or 0 }
    s = C.Step(s)
  end
  return out
end

-- ---------------------------------------------------------------------------
-- "Choose the next great person": how many numbers to burn so that a class's successor draw picks a given candidate.
-- The successor candidate list depends only on the timeline / past / caps (GPDraw), never on the seed; the seed
-- only decides r = rand(#cands).  After burning k numbers the draw starts from Advance(seed, k).
-- ---------------------------------------------------------------------------
C.GP_TARGET_MAX_K = 200

-- Returns nil when the class has no current individual on the timeline, otherwise
--   { class, removed, candidates = {names, draw order}, entries = {{name, pos, k}}, byName = {name = entry},
--     now = successor at k = 0 (nil: no draw), seed, maxK, nReachable }
-- entry.k = smallest k in 0..maxK whose successor draw picks this candidate, nil if none (unreachable).
function C.GPTargetCosts(gp, gstate, cls, seed, maxK, opts)
  maxK = maxK or C.GP_TARGET_MAX_K
  local r0 = C.PredictGPReplacement(gp, gstate, cls, seed, opts)
  if r0 == nil then return nil end
  local cands = r0.candidates or {}
  local res = { class = cls, removed = r0.removed, candidates = cands, entries = {}, byName = {}, now = r0.next,
                seed = seed, maxK = maxK, nReachable = 0, draw_era_start = r0.draw_era_start }
  for i, nm in ipairs(cands) do
    local e = { name = nm, pos = i }
    res.entries[i] = e
    res.byName[nm] = e
  end
  local n = #cands
  if n == 0 then return res end
  local s = seed
  for k = 0, maxK do
    -- same draw as GPDraw: one Random::Get(#cands) from the seed reached after k burns
    local idx = C.NewRng(s):get(n, "Generating a random new Great Person") + 1
    local e = res.entries[idx]
    if e ~= nil and e.k == nil then
      e.k = k
      res.nReachable = res.nReachable + 1
      if res.nReachable == n then break end
    end
    s = C.Step(s)
  end
  return res
end

-- entries sorted by cost (unreachable last), ties in draw order
function C.GPTargetSorted(costs)
  local t = {}
  if costs == nil then return t end
  for i, e in ipairs(costs.entries) do t[i] = e end
  table.sort(t, function(a, b)
    local ka, kb = a.k or math.huge, b.k or math.huge
    if ka ~= kb then return ka < kb end
    return a.pos < b.pos
  end)
  return t
end

-- Side effects of burning k numbers right now.  goody = { tables, st, opts } or nil (village part skipped).
-- Returns { k, seedBefore, seedAfter, classes = {{class, now, after, changed}} (every timeline class with an
--   individual, in timeline order), village = { nowType, nowSub, afterType, afterSub, changed } or nil }
function C.BurnSideEffects(gp, gstate, seed, k, goody, opts)
  local after = C.Advance(seed, k)
  local out = { k = k, seedBefore = seed, seedAfter = after, classes = {} }
  for _, e in ipairs((gstate and gstate.timeline) or {}) do
    if e.individual ~= nil then
      local a = C.PredictGPReplacement(gp, gstate, e.class, seed, opts)
      local b = C.PredictGPReplacement(gp, gstate, e.class, after, opts)
      local now, aft = a and a.next or nil, b and b.next or nil
      out.classes[#out.classes + 1] = { class = e.class, now = now, after = aft, changed = (now ~= aft) }
    end
  end
  if goody ~= nil and goody.tables ~= nil and goody.st ~= nil then
    local a = C.PredictGoody(goody.tables, goody.st, seed, goody.opts or {})
    local b = C.PredictGoody(goody.tables, goody.st, after, goody.opts or {})
    out.village = { nowType = a.type, nowSub = a.sub, afterType = b.type, afterSub = b.sub,
                    changed = (a.type ~= b.type or a.sub ~= b.sub) }
  end
  return out
end

-- Plan for "make `target` the successor of `cls`".  status: "ok" | "no_class" (no current individual) |
-- "not_candidate" | "unreachable" (not within maxK).  On "ok": k, seedAfter, effects (C.BurnSideEffects).
function C.GPTargetPlan(gp, gstate, cls, target, seed, maxK, goody, opts)
  maxK = maxK or C.GP_TARGET_MAX_K
  local plan = { class = cls, target = target, seed = seed, maxK = maxK }
  local costs = C.GPTargetCosts(gp, gstate, cls, seed, maxK, opts)
  if costs == nil then plan.status = "no_class" return plan end
  plan.removed, plan.now, plan.ncands = costs.removed, costs.now, #costs.candidates
  plan.candKey = tostring(costs.removed) .. ":" .. table.concat(costs.candidates, ",")
  local e = costs.byName[target]
  if e == nil then plan.status = "not_candidate" return plan end
  if e.k == nil then plan.status = "unreachable" return plan end
  plan.status = "ok"
  plan.k = e.k
  plan.effects = C.BurnSideEffects(gp, gstate, seed, e.k, goody, opts)
  plan.seedAfter = plan.effects.seedAfter
  return plan
end

-- Compress a look-ahead list to runs: "0-2:A 3:B ..."; labelFn(entry) -> short string.
function C.Runs(list, labelFn)
  local parts = {}
  local i = 1
  while i <= #list do
    local lab = labelFn(list[i])
    local j = i
    while j + 1 <= #list and labelFn(list[j + 1]) == lab do j = j + 1 end
    if i == j then parts[#parts + 1] = list[i].k .. ":" .. lab
    else parts[#parts + 1] = list[i].k .. "-" .. list[j].k .. ":" .. lab end
    i = j + 1
  end
  return parts
end

-- ---------------------------------------------------------------------------
-- Validation: explain an actual outcome by INFERRED alternatives
-- ---------------------------------------------------------------------------
local function copyState(st)
  local t = {}
  for k, v in pairs(st) do t[k] = v end
  return t
end

-- Each flip names an INFERRED validity input (SPEC section 7 #3, #6) or the trigger path.
C.GOODY_FLIPS = { "none", "cs", "sr", "relic", "trader", "xp", "turn", "path" }

function C.ApplyGoodyFlip(st, flip)
  if flip == "none" then return st end
  local t = copyState(st)
  if flip == "cs" then t.met_any_city_state = not st.met_any_city_state
  elseif flip == "sr" then t.strategic_resource_below_cap = not st.strategic_resource_below_cap
  elseif flip == "relic" then t.has_city_with_free_relic_slot = not st.has_city_with_free_relic_slot
  elseif flip == "trader" then
    if (st.trade_route_capacity or 0) > (st.num_traders or 0) then
      t.trade_route_capacity = st.num_traders or 0
    else
      t.trade_route_capacity = (st.num_traders or 0) + 1
    end
  elseif flip == "xp" then t.unit_can_gain_experience = not st.unit_can_gain_experience
  elseif flip == "turn" then t.ignore_goody_hut_turn = not st.ignore_goody_hut_turn
  elseif flip == "path" then
    if (st.path or "unit") == "unit" then
      t.path = "plot"
      if t.plot_owner == nil then t.plot_owner = st.player or 0 end
    else
      t.path = "unit"
    end
  end
  return t
end

-- tablesByOrder = { index = tables, pk = tables }; actual = { type = name, sub = name or nil }.
-- opts: maxK (40), defaultOrder ("index").  Returns { matches = {...}, best = m or nil, kDefault = k or nil,
--   orderFit = {index = n, pk = n} (number of matching variants per order), nVariants }.
function C.ExplainGoody(tablesByOrder, st, seed, actual, opts)
  opts = opts or {}
  local maxK = opts.maxK or 40
  local defaultOrder = opts.defaultOrder or "index"
  local orders = { defaultOrder }
  for o, _ in pairs(tablesByOrder) do
    if o ~= defaultOrder then orders[#orders + 1] = o end
  end
  table.sort(orders, function(a, b)
    if a == defaultOrder then return b ~= defaultOrder end
    if b == defaultOrder then return false end
    return a < b
  end)
  local zero = {}
  local res = { matches = {}, orderFit = {}, nVariants = 0, kMinByOrder = {} }
  for _, o in ipairs(orders) do res.orderFit[o] = 0 end
  local seeds = {}
  local s = seed
  for k = 0, maxK do seeds[k] = s; s = C.Step(s) end
  for _, order in ipairs(orders) do
    local tables = tablesByOrder[order]
    for _, nMode in ipairs({ "all", "imp" }) do
      for _, counts in ipairs({ "rec", "zero" }) do
        for _, flip in ipairs(C.GOODY_FLIPS) do
          local st2 = C.ApplyGoodyFlip(st, flip)
          if counts == "zero" then
            st2 = copyState(st2); st2.times_received = zero
          end
          local dev = 0
          if order ~= defaultOrder then dev = dev + 1 end
          if nMode ~= "all" then dev = dev + 1 end
          if counts ~= "rec" then dev = dev + 1 end
          if flip ~= "none" then dev = dev + 1 end
          for k = 0, maxK do
            res.nVariants = res.nVariants + 1
            local r = C.PredictGoody(tables, st2, seeds[k], { nMode = nMode })
            if r.type == actual.type and (actual.sub == nil or r.sub == actual.sub) then
              local m = { k = k, order = order, nMode = nMode, counts = counts, flip = flip, dev = dev }
              res.matches[#res.matches + 1] = m
              res.orderFit[order] = res.orderFit[order] + 1
              if dev == 0 and res.kDefault == nil then res.kDefault = k end
              if nMode == "all" and counts == "rec" and flip == "none" and res.kMinByOrder[order] == nil then
                res.kMinByOrder[order] = k
              end
            end
          end
        end
      end
    end
  end
  local best = nil
  for _, m in ipairs(res.matches) do
    if best == nil or m.dev < best.dev or (m.dev == best.dev and m.k < best.k) then best = m end
  end
  res.best = best
  return res
end

-- gpByOrder = { index = gp, pk = gp }; actual = individual name.
function C.ExplainGP(gpByOrder, gstate, cls, seed, actual, opts)
  opts = opts or {}
  local maxK = opts.maxK or 40
  local defaultOrder = opts.defaultOrder or "index"
  local res = { matches = {}, orderFit = {}, nVariants = 0, kMinByOrder = {} }
  local orders = { defaultOrder }
  for o, _ in pairs(gpByOrder) do
    if o ~= defaultOrder then orders[#orders + 1] = o end
  end
  for _, o in ipairs(orders) do res.orderFit[o] = 0 end
  for _, order in ipairs(orders) do
    for _, eraMode in ipairs({ "later", "removed", "game" }) do
      for _, ignoreCap in ipairs({ false, true }) do
        local dev = 0
        if order ~= defaultOrder then dev = dev + 1 end
        if eraMode ~= "later" then dev = dev + 1 end
        if ignoreCap then dev = dev + 1 end
        local s = seed
        for k = 0, maxK do
          res.nVariants = res.nVariants + 1
          local r = C.PredictGPReplacement(gpByOrder[order], gstate, cls, s, { eraMode = eraMode, ignoreCap = ignoreCap })
          if r ~= nil and r.next == actual then
            res.matches[#res.matches + 1] = { k = k, order = order, eraMode = eraMode, ignoreCap = ignoreCap, dev = dev }
            res.orderFit[order] = res.orderFit[order] + 1
            if dev == 0 and res.kDefault == nil then res.kDefault = k end
            if eraMode == "later" and not ignoreCap and res.kMinByOrder[order] == nil then res.kMinByOrder[order] = k end
          end
          s = C.Step(s)
        end
      end
    end
  end
  local best = nil
  for _, m in ipairs(res.matches) do
    if best == nil or m.dev < best.dev or (m.dev == best.dev and m.k < best.k) then best = m end
  end
  res.best = best
  return res
end

-- ---------------------------------------------------------------------------
-- Log line: RNGPEEK|key=value|...  (values sanitised: no '|' or '=' or newlines)
-- ---------------------------------------------------------------------------
local function clean(v)
  local s = tostring(v)
  s = string.gsub(s, "[|=\r\n]", "_")
  return s
end

function C.LogLine(pairsList)
  local parts = { "RNGPEEK" }
  for i = 1, #pairsList, 2 do
    local v = pairsList[i + 1]
    if v == nil then v = "-" end
    parts[#parts + 1] = clean(pairsList[i]) .. "=" .. clean(v)
  end
  return table.concat(parts, "|")
end

-- "index:0,pk:3" (smallest shift k that explains the outcome with only the order changed)
function C.FormatKMin(kmin)
  local parts = {}
  for _, o in ipairs({ "index", "pk" }) do parts[#parts + 1] = o .. ":" .. tostring(kmin[o] or "-") end
  return table.concat(parts, ",")
end

function C.FormatGoodyMatch(m)
  if m == nil then return "none" end
  return m.k .. ":" .. m.order .. ":" .. m.nMode .. ":" .. m.counts .. ":" .. m.flip
end

function C.FormatGPMatch(m)
  if m == nil then return "none" end
  return m.k .. ":" .. m.order .. ":" .. m.eraMode .. ":" .. (m.ignoreCap and "nocap" or "cap")
end

return C
