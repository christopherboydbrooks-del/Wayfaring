-- Wayfaring: Explore achievement tracker with map pins and group sharing. /wayfaring
local ROW = 22
local PREFIX = "WAYF1"
local READY = "Interface\\RaidFrame\\ReadyCheck-Ready"
local NOTREADY = "Interface\\RaidFrame\\ReadyCheck-NotReady"
local PARENTS = { "explore eastern kingdoms", "explore kalimdor" }
local data = { { name = "Eastern Kingdoms", zones = {} }, { name = "Kalimdor", zones = {} } }
local curCont, curZone, hideDone = 1, 1, false
local selZ, selS -- selected zone / subzone (lowercase names)
local zoneBtns, subRows = {}, {}
local byZone, zoneMaps = {}, nil
local peers, lastSent, outq = {}, {}, {}
local pending, triedLoad = false, false
local db
local Refresh

local function Say(msg) print("|cff00ccffWayfaring:|r " .. msg) end

-- Wayfaring is being merged into Headway. When Headway is loaded it does all of this itself (the missing
-- subzone list, the arrow, routes), so Wayfaring steps aside: no window, no arrow, no learning and no group
-- messages, so the two never draw over each other. Its saved spots stay untouched for Headway to import.
local HEADWAY_NOTE = "Wayfaring is now part of Headway. Find Headway on CurseForge, or at github.com/MrSelkies/Headway."
local function Retired()
  return QuestRouteCore ~= nil
end

------------------------------------------------------------
-- Achievement data
------------------------------------------------------------
local function Scan() -- find every "Explore ..." achievement by name
  local found = {}
  for _, c in ipairs(GetCategoryList() or {}) do
    for i = 1, GetCategoryNumAchievements(c, true) or 0 do
      local id, name, _, done = GetAchievementInfo(c, i)
      if name and name:find("^Explore ") then found[name:lower()] = { id = id, done = done } end
    end
  end
  return found
end

local function Criteria(id) -- zones or subzones of one achievement
  local list = {}
  for i = 1, GetAchievementNumCriteria(id) or 0 do
    local name, _, done = GetAchievementCriteriaInfo(id, i)
    if name and name ~= "" then list[#list + 1] = { name = name, low = name:lower(), done = done and true or false } end
  end
  return list
end

local function Build()
  local found = Scan()
  if not found[PARENTS[1]] and not triedLoad and LegacySystemFrame_LoadUI then
    triedLoad = true
    pcall(LegacySystemFrame_LoadUI) -- loads the Legacy panel data
    found = Scan()
  end
  byZone = {}
  for ci, key in ipairs(PARENTS) do
    local zones = {}
    local parent = found[key]
    if parent then
      for _, z in ipairs(Criteria(parent.id)) do
        local a = found["explore " .. z.low]
        z.done = z.done or (a and a.done) or false
        z.subs = a and Criteria(a.id) or {}
        z.index = {}
        for i, s in ipairs(z.subs) do z.index[s.low] = i end
        zones[#zones + 1] = z
        byZone[z.low] = z
      end
    end
    data[ci].zones = zones
  end
end

local function Count(z)
  local n = 0
  for _, s in ipairs(z.subs) do if s.done then n = n + 1 end end
  return n
end

------------------------------------------------------------
-- Locations: learned in game, shared by group, or estimated
------------------------------------------------------------
local function Loc(zl, sl) -- returns {x, y}, isApprox
  local l = db.locs[zl] and db.locs[zl][sl]
  if l and l.n >= 3 then return { l.x, l.y }, false end
  local m = Wayfaring_Map and Wayfaring_Map[zl] and Wayfaring_Map[zl][sl]
  if m then return { m[1] / 100, m[2] / 100 }, true end
  local e = Wayfaring_Estimates[zl] and Wayfaring_Estimates[zl][sl]
  if e then return { e[1] / 100, e[2] / 100 }, true end
  local o = Wayfaring_Overlay and Wayfaring_Overlay[zl] and Wayfaring_Overlay[zl][sl]
  if o then return { o[1] / 100, o[2] / 100 }, true end
  if l then return { l.x, l.y }, false end
end

local function ZoneMapID(name)
  if not zoneMaps then
    zoneMaps = {}
    for _, root in ipairs({ 947, 1414, 1415 }) do
      local ok, kids = pcall(C_Map.GetMapChildrenInfo, root, 3, true)
      for _, k in ipairs(ok and kids or {}) do zoneMaps[k.name:lower()] = k.mapID end
    end
  end
  return zoneMaps[name:lower()]
end

local function Find(zl, sl) -- zone and subzone objects by lowercase name
  local z = byZone[zl]
  return z, z and z.subs[z.index[sl] or 0]
end

------------------------------------------------------------
-- Quickest route: shortest path over walking, flights, boats and zeppelins
------------------------------------------------------------
local FLY_SPEED, FLY_WAIT = 30, 25 -- yards/sec in the air, seconds waiting and boarding
-- Flight paths come first: a walk longer than WALK_FREE seconds counts WALK_PENALTY times its real time when
-- the route is chosen, so a usable flight wins unless walking is far shorter. Times shown stay real.
local WALK_FREE, WALK_PENALTY = 60, 3
local SHIP_TIME = 200 -- seconds for a boat or zeppelin, including the wait
local CONT_MAP = { [0] = 1415, [1] = 1414 } -- world continent id -> map id
local CONT_NAME = { [0] = "Eastern Kingdoms", [1] = "Kalimdor" }

-- Boat and zeppelin stops: id, name, zone, subzone (or x,y in percent), type
local DOCKS = {
  auberdine = { "Auberdine", "darkshore", "auberdine", nil, nil, "boat dock" },
  southshore = { "Southshore", "hillsbrad foothills", "southshore", nil, nil, "boat dock" },
  rutheran = { "Rut'theran Village", "teldrassil", "rut'theran village", nil, nil, "boat dock" },
  stormwind = { "Stormwind Harbor", "stormwind city", nil, 35, 13, "boat dock" },
  menethil = { "Menethil Harbor", "wetlands", "menethil harbor", nil, nil, "boat dock" },
  theramore = { "Theramore Isle", "dustwallow marsh", "theramore isle", nil, nil, "boat dock" },
  bootybay = { "Booty Bay", "stranglethorn vale", "booty bay", nil, nil, "boat dock" },
  ratchet = { "Ratchet", "the barrens", "ratchet", nil, nil, "boat dock" },
  steamwheedle = { "Steamwheedle Port", "tanaris", "steamwheedle port", nil, nil, "boat dock" },
  powderfuse = { "Powderfuse Port", "riverglades", "powderfuse port", nil, nil, "boat dock" },
  orgrimmar = { "Orgrimmar", "durotar", nil, 50, 13, "zeppelin tower" },
  undercity = { "Undercity", "tirisfal glades", nil, 61, 59, "zeppelin tower" },
  gromgol = { "Grom'gol Base Camp", "stranglethorn vale", "grom'gol base camp", nil, nil, "zeppelin tower" },
}
local LINKS = { -- from, to, vehicle, faction ("" = both)
  { "auberdine", "southshore", "boat", "Alliance" }, { "auberdine", "rutheran", "boat", "Alliance" },
  { "auberdine", "stormwind", "boat", "Alliance" }, { "menethil", "theramore", "boat", "Alliance" },
  { "bootybay", "ratchet", "boat", "" }, { "steamwheedle", "powderfuse", "boat", "" },
  { "orgrimmar", "undercity", "zeppelin", "Horde" }, { "orgrimmar", "gromgol", "zeppelin", "Horde" },
  { "undercity", "gromgol", "zeppelin", "Horde" },
}

-- Towns used to say where a spot is: zone -> subzone names
local TOWNS = {
  ["elwynn forest"] = { "goldshire", "northshire valley" }, ["westfall"] = { "sentinel hill", "moonbrook" },
  ["duskwood"] = { "darkshire", "raven hill" }, ["redridge mountains"] = { "lakeshire" },
  ["dun morogh"] = { "kharanos", "anvilmar" }, ["loch modan"] = { "thelsamar" }, ["wetlands"] = { "menethil harbor" },
  ["arathi highlands"] = { "hammerfall", "refuge pointe" }, ["hillsbrad foothills"] = { "southshore", "tarren mill" },
  ["silverpine forest"] = { "the sepulcher" }, ["tirisfal glades"] = { "brill", "deathknell" },
  ["western plaguelands"] = { "hearthglen", "chillwind camp" }, ["eastern plaguelands"] = { "light's hope chapel" },
  ["the hinterlands"] = { "aerie peak", "revantusk village" }, ["burning steppes"] = { "morgan's vigil" },
  ["searing gorge"] = { "thorium point" }, ["badlands"] = { "kargath" }, ["blasted lands"] = { "nethergarde keep" },
  ["swamp of sorrows"] = { "stonard" }, ["stranglethorn vale"] = { "booty bay", "grom'gol base camp" },
  ["durotar"] = { "razor hill", "sen'jin village" }, ["the barrens"] = { "the crossroads", "ratchet", "camp taurajo" },
  ["mulgore"] = { "bloodhoof village", "camp narache" }, ["ashenvale"] = { "astranaar", "splintertree post" },
  ["darkshore"] = { "auberdine" }, ["teldrassil"] = { "dolanaar", "rut'theran village" },
  ["stonetalon mountains"] = { "sun rock retreat", "stonetalon peak" }, ["desolace"] = { "nijel's point", "shadowprey village" },
  ["feralas"] = { "feathermoon stronghold", "camp mojache" }, ["thousand needles"] = { "freewind post" },
  ["dustwallow marsh"] = { "theramore isle", "brackenwall village" }, ["tanaris"] = { "gadgetzan", "steamwheedle port" },
  ["un'goro crater"] = { "marshal's refuge" }, ["winterspring"] = { "everlook" }, ["felwood"] = { "emerald sanctuary" },
  ["silithus"] = { "cenarion hold" }, ["azshara"] = { "talrendis point", "valormok" }, ["moonglade"] = { "nighthaven" },
  ["riverglades"] = { "powderfuse port", "meadowsbrook", "windstead" }, ["mount hyjal"] = { "cradle of tranquility" },
  ["shen'dralas"] = { "evenshade's overlook" },
}

local function WalkSpeed() return (db and db.speed) or 11 end

local function Mins(s)
  if s < 90 then return "under 2 min" end
  return "about " .. math.floor(s / 60 + 0.5) .. " min"
end

local anyMap = {} -- a map id known for each world continent id
local function World(mapID, x, y) -- map position -> continent id and yards
  local ok, cont, pos = pcall(C_Map.GetWorldPosFromMapPos, mapID, CreateVector2D(x, y))
  if ok and cont and pos then
    anyMap[cont] = anyMap[cont] or mapID
    return cont, pos.x, pos.y
  end
end

local function ContinentOf(mapID) -- continent map that holds a map
  for _ = 1, 8 do
    local info = mapID and C_Map.GetMapInfo(mapID)
    if not info then return end
    if info.mapType == (Enum and Enum.UIMapType and Enum.UIMapType.Continent or 2) then return mapID end
    mapID = info.parentMapID
  end
end

local function PlayerWorld()
  local m = C_Map.GetBestMapForUnit("player")
  local p = m and C_Map.GetPlayerMapPosition(m, "player")
  if not p then return end
  local x, y = p:GetXY()
  if not x or (x == 0 and y == 0) then return end
  return World(m, x, y)
end

local function Dist(ax, ay, bx, by) return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2) end

local function SubPos(zl, sl) -- zone-map percent of a named subzone
  local m = Wayfaring_Map and Wayfaring_Map[zl] and Wayfaring_Map[zl][sl]
  local e = Wayfaring_Estimates and Wayfaring_Estimates[zl] and Wayfaring_Estimates[zl][sl]
  m = m or e
  if m then return m[1] / 100, m[2] / 100 end
end

local Route_destMap
local nodeCache = {}
local function Cached(key, ttl, make)
  local c = nodeCache[key]
  if c and GetTime() - c.t < ttl then return c.v end
  local v = make()
  nodeCache[key] = { t = GetTime(), v = v }
  return v
end

local function FlightUsable(n) -- discovered, and your faction can use it
  if n.isUndiscovered then return false end
  local mine = UnitFactionGroup("player") == "Horde" and 1 or 2
  return not n.faction or n.faction == 0 or n.faction == mine
end

local function FlightNodes() -- flight paths you have discovered, on every continent map
  return Cached("fp", 20, function()
    local maps, seenMap, list, seen = {}, {}, {}, {}
    local pm = C_Map.GetBestMapForUnit("player")
    for _, m in ipairs({ 1414, 1415, ContinentOf(pm) or 0, ContinentOf(Route_destMap) or 0 }) do
      if m ~= 0 and not seenMap[m] then seenMap[m] = true maps[#maps + 1] = m end
    end
    for _, map in ipairs(maps) do
      local ok, nodes = pcall(C_TaxiMap.GetTaxiNodesForMap, map)
      for _, n in ipairs(ok and nodes or {}) do
        if FlightUsable(n) and n.position then
          local c, wx, wy = World(map, n.position.x, n.position.y)
          local key = n.name .. math.floor((wx or 0) / 50)
          if wx and not seen[key] then
            seen[key] = true
            list[#list + 1] = { kind = "fp", label = n.name, cont = c, x = wx, y = wy, map = { map, n.position.x, n.position.y } }
          end
        end
      end
    end
    return list
  end)
end

local function DockNodes() -- boat and zeppelin stops usable by your faction
  return Cached("docks", 600, function()
    local faction = UnitFactionGroup("player")
    local used, list = {}, {}
    for _, l in ipairs(LINKS) do
      if l[4] == "" or l[4] == faction then used[l[1]], used[l[2]] = true, true end
    end
    for id in pairs(used) do
      local d = DOCKS[id]
      local mapID = ZoneMapID(d[2])
      local px, py = d[4] and d[4] / 100, d[5] and d[5] / 100
      if not px then px, py = SubPos(d[2], d[3]) end
      if mapID and px then
        local c, wx, wy = World(mapID, px, py)
        if wx then list[id] = { kind = "dock", id = id, label = d[1], what = d[6], cont = c, x = wx, y = wy,
          map = { mapID, px, py } } end
      end
    end
    return list
  end)
end

local function NearestTown(zl, cont, x, y) -- closest town to a point, by name
  return Cached("town" .. zl, 600, function()
    local out = {}
    for z, subs in pairs(TOWNS) do
      local mapID = ZoneMapID(z)
      for _, s in ipairs(subs) do
        local px, py = SubPos(z, s)
        if mapID and px then
          local c, wx, wy = World(mapID, px, py)
          if wx then out[#out + 1] = { name = s, cont = c, x = wx, y = wy } end
        end
      end
    end
    return out
  end), cont, x, y
end

local function ClosestTown(cont, x, y)
  local list = NearestTown("all", cont, x, y)
  local best, bd
  for _, t in ipairs(list) do
    if t.cont == cont then
      local d = Dist(x, y, t.x, t.y)
      if not bd or d < bd then best, bd = t, d end
    end
  end
  return best, bd
end

local function Title(s) return (s:gsub("(%a)([%w']*)", function(a, b) return a:upper() .. b end)) end

-- Shortest path over every stop: you, flight paths, docks, and the destination
local function Route(zl, sl)
  local loc = Loc(zl, sl)
  local mapID = ZoneMapID(zl)
  if not (loc and mapID) then return nil, "No location known yet." end
  local dc, dx, dy = World(mapID, loc[1], loc[2])
  if not dc then return nil, "Can't place that on the world map." end
  local pc, px, py = PlayerWorld()
  if not pc then return nil, "Your position isn't known here (instance?)." end
  local _, s = Find(zl, sl)
  local name = s and s.name or sl

  local N = { { kind = "you", label = "you", cont = pc, x = px, y = py },
    { kind = "dest", label = name, cont = dc, x = dx, y = dy, map = { mapID, loc[1], loc[2] } } }
  Route_destMap = mapID
  for _, n in ipairs(FlightNodes()) do N[#N + 1] = n end
  local docks = DockNodes()
  local dockAt = {}
  for id, n in pairs(docks) do N[#N + 1] = n dockAt[id] = #N end

  local ship = {} -- ship[i][j] = vehicle between dock nodes
  local faction = UnitFactionGroup("player")
  for _, l in ipairs(LINKS) do
    local a, b = dockAt[l[1]], dockAt[l[2]]
    if a and b and (l[4] == "" or l[4] == faction) then
      ship[a] = ship[a] or {} ship[b] = ship[b] or {}
      ship[a][b], ship[b][a] = l[3], l[3]
    end
  end

  local walk = WalkSpeed()
  local n = #N
  local function Cost(i, j) -- seconds and how, from stop i to stop j
    local a, b = N[i], N[j]
    local best, how, real = math.huge, nil, math.huge
    if a.cont == b.cont then
      real = Dist(a.x, a.y, b.x, b.y) / walk
      best, how = real > WALK_FREE and real * WALK_PENALTY or real, "walk"
      if a.kind == "fp" and b.kind == "fp" then
        local t = FLY_WAIT + Dist(a.x, a.y, b.x, b.y) / FLY_SPEED
        if t < best then best, how, real = t, "fly", t end
      end
    end
    if ship[i] and ship[i][j] and SHIP_TIME < best then best, how, real = SHIP_TIME, ship[i][j], SHIP_TIME end
    return best, how, real
  end

  local T, R, prev, how, done = {}, {}, {}, {}, {}
  for i = 1, n do T[i] = math.huge end
  T[1], R[1] = 0, 0
  for _ = 1, n do
    local u, bu = nil, math.huge
    for i = 1, n do if not done[i] and T[i] < bu then u, bu = i, T[i] end end
    if not u or u == 2 then break end
    done[u] = true
    for v = 1, n do
      if not done[v] then
        local c, h, r = Cost(u, v)
        if bu + c < T[v] then T[v], R[v], prev[v], how[v] = bu + c, R[u] + r, u, h end
      end
    end
  end
  if T[2] == math.huge then return nil, "No way to reach that from here." end

  local path, i = {}, 2
  while i do table.insert(path, 1, i) i = prev[i] end -- path[1] is you

  local steps, last = {}, nil
  local zone, sub = GetZoneText() or "", GetSubZoneText() or ""
  local here = sub ~= "" and (sub .. ", " .. zone) or zone
  for k = 2, #path do
    local a, b = N[path[k - 1]], N[path[k]]
    local h = how[path[k]]
    local d = Dist(a.x, a.y, b.x, b.y)
    if h == "walk" then
      local label = b.kind == "fp" and (b.label .. " flight master") or b.kind == "dock" and (b.label .. " " .. b.what) or b.label
      steps[#steps + 1] = { text = "Travel to " .. label .. " (" .. math.floor(d / 10) * 10 .. " yards, " .. Mins(d / walk) .. ").", node = b }
    elseif h == "fly" then
      steps[#steps + 1] = { text = "Talk to the " .. a.label .. " flight master and fly to " .. b.label .. " (" .. Mins(FLY_WAIT + d / FLY_SPEED) .. ").", node = a, action = true }
    else
      steps[#steps + 1] = { text = "Take the " .. h .. " from " .. a.label .. " to " .. b.label .. " (" .. Mins(SHIP_TIME) .. ").", node = a, action = true }
    end
    last = b
  end
  local town, td = ClosestTown(dc, dx, dy)
  local tail = town and td > 150 and ("The closest town to it is " .. Title(town.name) .. ".") or nil
  if tail then steps[#steps + 1] = { text = tail, note = true } end

  -- the arrow points at the first stop that is not behind you
  local target
  for _, st in ipairs(steps) do
    if st.node then target = st break end
  end
  local summary = "Flight paths first: " .. Mins(R[2]) .. ", " .. (#path - 2) .. " stop" .. (#path - 2 == 1 and "" or "s") .. " on the way."
  return { steps = steps, here = here, summary = summary, total = R[2], target = target }
end

local function Hint(zl, sl) -- short line shown under the list
  local loc, approx = Loc(zl, sl)
  if not loc then return "No location known yet. Visit it once, or get it from a groupmate." end
  local r, why = Route(zl, sl)
  return (approx and "Approximate location. " or "Saved location. ") .. (r and r.summary or why or "")
end

------------------------------------------------------------
-- Live arrow, route box and map pin
------------------------------------------------------------
local active, lastTarget, ticker, goal -- route followed, last pin, update timer, arrow goal

local trk = CreateFrame("Frame", "WayfaringTracker", UIParent, "BackdropTemplate")
trk:SetSize(320, 90)
trk:SetPoint("TOP", 0, -140)
trk:SetBackdrop({ bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
  edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
trk:SetBackdropColor(0, 0, 0, 0.8)
trk:SetMovable(true)
trk:EnableMouse(true)
trk:RegisterForDrag("LeftButton")
trk:SetScript("OnDragStart", trk.StartMoving)
trk:SetScript("OnDragStop", trk.StopMovingOrSizing)
trk:Hide()
local trkText = trk:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
trkText:SetPoint("TOPLEFT", 10, -9)
trkText:SetWidth(300)
trkText:SetJustifyH("LEFT")

local arrow = CreateFrame("Frame", "WayfaringArrow", UIParent)
arrow:SetSize(120, 100)
arrow:SetPoint("TOP", 0, -30)
arrow:SetMovable(true)
arrow:EnableMouse(true)
arrow:RegisterForDrag("LeftButton")
arrow:SetScript("OnDragStart", arrow.StartMoving)
arrow:SetScript("OnDragStop", arrow.StopMovingOrSizing)
arrow:Hide()
local aTex = arrow:CreateTexture(nil, "ARTWORK")
aTex:SetSize(56, 56)
aTex:SetPoint("TOP", 0, 0)
aTex:SetTexture("Interface\\Minimap\\ROTATING-MINIMAPARROW")
aTex:SetVertexColor(1, 0.82, 0)
local aLabel = arrow:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
aLabel:SetPoint("TOP", aTex, "BOTTOM", 0, -2)
aLabel:SetWidth(240)
local aDist = arrow:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
aDist:SetPoint("TOP", aLabel, "BOTTOM", 0, -2)

local axes = {} -- east and north directions in world coordinates, per continent
local function Axes(cont)
  if axes[cont] then return axes[cont] end
  local m = anyMap[cont]
  if not m then return end
  local _, x0, y0 = World(m, 0.5, 0.5)
  local _, xe, ye = World(m, 0.6, 0.5)
  local _, xn, yn = World(m, 0.5, 0.4)
  if not (x0 and xe and xn) then return end
  local el, nl = Dist(x0, y0, xe, ye), Dist(x0, y0, xn, yn)
  axes[cont] = { (xe - x0) / el, (ye - y0) / el, (xn - x0) / nl, (yn - y0) / nl }
  return axes[cont]
end

local clock = 0
arrow:SetScript("OnUpdate", function(_, dt)
  clock = clock + dt
  if clock < 0.05 or not goal then return end
  clock = 0
  local pc, px, py = PlayerWorld()
  if not pc or pc ~= goal.cont then aDist:SetText("") aTex:Hide() return end
  local dx, dy = goal.x - px, goal.y - py
  local dist = math.sqrt(dx * dx + dy * dy)
  aLabel:SetText(goal.label or "")
  aDist:SetText(goal.action and dist < 40 and "|cff00ff00You are here|r" or (math.floor(dist) .. " yards"))
  local ax, facing = Axes(pc), GetPlayerFacing and GetPlayerFacing()
  if goal.action and dist < 40 or not ax or not facing then aTex:Hide() return end
  local east = dx * ax[1] + dy * ax[2]
  local north = dx * ax[3] + dy * ax[4]
  aTex:SetRotation(-(math.atan2(east, north) + facing))
  aTex:Show()
end)

local function PutWaypoint(t) -- t = { mapID, x, y }
  if lastTarget and lastTarget[1] == t[1] and math.abs(lastTarget[2] - t[2]) < 0.001
    and math.abs(lastTarget[3] - t[3]) < 0.001 then return end
  if C_Map.CanSetUserWaypointOnMap and not C_Map.CanSetUserWaypointOnMap(t[1]) then return end
  local pt = UiMapPoint and UiMapPoint.CreateFromCoordinates and UiMapPoint.CreateFromCoordinates(t[1], t[2], t[3])
    or { uiMapID = t[1], position = CreateVector2D(t[2], t[3]), z = 0 }
  C_Map.SetUserWaypoint(pt)
  lastTarget = t
end

local function StopRoute()
  active, lastTarget, goal = nil, nil, nil
  if ticker then ticker:Cancel() ticker = nil end
  trk:Hide()
  arrow:Hide()
  C_Map.ClearUserWaypoint()
end

local function UpdateRoute()
  if not active then return end
  local r, why = Route(active.zl, active.sl)
  local _, s = Find(active.zl, active.sl)
  local dest = s and s.name or active.sl
  local text = "|cffffd100Route to " .. dest .. "|r"
  if r then
    text = text .. "  (" .. Mins(r.total) .. ")\n|cffaaaaaaYou are in " .. r.here .. ".|r\n"
    local num = 0
    for _, st in ipairs(r.steps) do
      if st.note then text = text .. "|cffaaaaaa" .. st.text .. "|r\n"
      else num = num + 1 text = text .. num .. ". " .. st.text .. "\n" end
    end
    local tg = r.target
    if tg and tg.node.map then
      PutWaypoint(tg.node.map)
      goal = { cont = tg.node.cont, x = tg.node.x, y = tg.node.y, label = tg.node.label, action = tg.action }
      arrow:Show()
    end
    if r.steps[1] and not r.steps[1].node and #r.steps == 1 then goal = nil end
    local lastNode = nil
    for _, st in ipairs(r.steps) do if st.node then lastNode = st.node end end
    local pc, px, py = PlayerWorld()
    if pc and lastNode and lastNode.kind == "dest" and Dist(px, py, lastNode.x, lastNode.y) < 25 then
      Say("you have arrived at " .. dest .. ".")
      return StopRoute()
    end
  else
    text = text .. "\n" .. (why or "")
    goal = nil
    arrow:Hide()
  end
  trkText:SetText(text)
  trk:SetHeight(trkText:GetStringHeight() + 20)
  trk:Show()
end

local function SetWaypoint()
  if not selZ then return Say("Select a subzone first.") end
  local loc = Loc(selZ, selS)
  if not (loc and ZoneMapID(selZ)) then return Say("No location known for that subzone yet.") end
  active, lastTarget = { zl = selZ, sl = selS }, nil
  if ticker then ticker:Cancel() end
  ticker = C_Timer.NewTicker(1, UpdateRoute)
  UpdateRoute()
  if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then C_SuperTrack.SetSuperTrackedUserWaypoint(true) end
  local _, s = Find(selZ, selS)
  Say("route set for " .. (s and s.name or selS) .. ". Follow the arrow on screen.")
end

------------------------------------------------------------
-- Learning positions as you explore
------------------------------------------------------------
local function QueueSend(text) outq[#outq + 1] = text end

local function Learn()
  if Retired() then return end
  local sub = GetSubZoneText()
  if not sub or sub == "" or not db then return end
  local m = C_Map.GetBestMapForUnit("player")
  local info = m and C_Map.GetMapInfo(m)
  if not info or info.mapType ~= 3 then return end
  local zl, sl = info.name:lower(), sub:lower()
  local z = byZone[zl]
  if not (z and z.index[sl]) then return end
  local pos = C_Map.GetPlayerMapPosition(m, "player")
  if not pos then return end
  local x, y = pos:GetXY()
  if not x or (x == 0 and y == 0) then return end
  db.locs[zl] = db.locs[zl] or {}
  local l = db.locs[zl][sl]
  if not l then
    l = { x = x, y = y, n = 0 }
    db.locs[zl][sl] = l
  end
  local n = math.min(l.n, 29) -- running average of your positions
  l.x, l.y = (l.x * n + x) / (n + 1), (l.y * n + y) / (n + 1)
  l.n = l.n + 1
  if l.n == 3 then
    QueueSend(string.format("L~%s~%s~%.4f~%.4f", zl, sl, l.x, l.y))
  end
end

------------------------------------------------------------
-- Group sharing
------------------------------------------------------------
local function Channel()
  if IsInRaid() then return "RAID" end
  if IsInGroup() then return "PARTY" end
end

local function SendProgress()
  if not Channel() then return end
  for _, c in ipairs(data) do
    for _, z in ipairs(c.zones) do
      if #z.subs > 0 then
        local bits = {}
        for i, s in ipairs(z.subs) do bits[i] = s.done and "1" or "0" end
        local text = "P~" .. z.low .. "~" .. table.concat(bits)
        if lastSent[z.low] ~= text then
          lastSent[z.low] = text
          QueueSend(text)
        end
      end
    end
  end
end

local function SendLocs()
  for zl, subs in pairs(db.locs) do
    for sl, l in pairs(subs) do
      if l.n >= 3 and not l.shared then
        QueueSend(string.format("L~%s~%s~%.4f~%.4f", zl, sl, l.x, l.y))
      end
    end
  end
end

local function OnAddonMessage(text, sender)
  sender = Ambiguate(sender, "short")
  if sender == UnitName("player") then return end
  local kind, a, b, c, d = strsplit("~", text)
  if kind == "P" and a and b then
    peers[sender] = peers[sender] or {}
    peers[sender][a] = b
  elseif kind == "L" and a and b and tonumber(c) and tonumber(d) then
    db.locs[a] = db.locs[a] or {}
    local l = db.locs[a][b]
    if not l or l.n < 3 then db.locs[a][b] = { x = tonumber(c), y = tonumber(d), n = 3, shared = true } end
  end
  if WayfaringFrame and WayfaringFrame:IsShown() then Refresh() end
end

-- Send one queued message at a time (avoids throttling)
C_Timer.NewTicker(0.25, function()
  if Retired() then return end
  local ch = Channel()
  local msg = table.remove(outq, 1)
  if msg and ch then C_ChatInfo.SendAddonMessage(PREFIX, msg, ch) end
end)

local function Needers(zl, idx) -- group members who still need this subzone
  local names = {}
  for who, zones in pairs(peers) do
    local bits = zones[zl]
    if bits and bits:sub(idx, idx) == "0" then names[#names + 1] = who end
  end
  table.sort(names)
  return names
end

------------------------------------------------------------
-- Window
------------------------------------------------------------
local f = CreateFrame("Frame", "WayfaringFrame", UIParent, "BackdropTemplate")
f:SetSize(620, 495)
f:SetPoint("CENTER")
f:SetMovable(true)
f:EnableMouse(true)
f:RegisterForDrag("LeftButton")
f:SetScript("OnDragStart", f.StartMoving)
f:SetScript("OnDragStop", f.StopMovingOrSizing)
f:SetBackdrop({
  bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
  edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
  tile = true, tileSize = 32, edgeSize = 32,
  insets = { left = 11, right = 12, top = 12, bottom = 11 },
})
f:SetFrameStrata("DIALOG")
f:Hide()
tinsert(UISpecialFrames, "WayfaringFrame") -- Esc closes

local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
title:SetPoint("TOP", 0, -18)
title:SetText("Wayfaring  |cffffd100(now part of Headway)|r")

local icon = f:CreateTexture(nil, "ARTWORK")
icon:SetSize(36, 36)
icon:SetPoint("TOPLEFT", 18, -14)
icon:SetTexture("Interface\\AddOns\\Wayfaring\\icon")

local progress = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
progress:SetPoint("TOP", 0, -42)

local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
close:SetPoint("TOPRIGHT", -6, -6)

for i, c in ipairs(data) do -- continent tabs
  local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  b:SetSize(130, 22)
  b:SetPoint("TOPLEFT", 20 + (i - 1) * 135, -58)
  b:SetText(c.name)
  b:SetScript("OnClick", function()
    curCont, curZone = i, 1
    Refresh()
  end)
end

local hide = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
hide:SetSize(24, 24)
hide:SetPoint("TOPRIGHT", -130, -57)
hide.label = hide:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
hide.label:SetPoint("LEFT", hide, "RIGHT", 2, 0)
hide.label:SetText("Hide done")
hide:SetScript("OnClick", function(self)
  hideDone = self:GetChecked() and true or false
  Refresh()
end)

local function MakeScroll(x, w)
  local s = CreateFrame("ScrollFrame", nil, f, "UIPanelScrollFrameTemplate")
  s:SetPoint("TOPLEFT", x, -90)
  s:SetSize(w, 330)
  local c = CreateFrame("Frame", nil, s)
  c:SetSize(w, 1)
  s:SetScrollChild(c)
  return s, c
end
local zs, zc = MakeScroll(20, 170)
local ss, sc = MakeScroll(225, 345)

local empty = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
empty:SetPoint("CENTER", 0, -20)
empty:SetText("No explorer data found yet.\nOpen the Legacy panel once, then type /wayfaring refresh")
empty:Hide()

-- Bottom bar: route hint and waypoint buttons
local status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
status:SetPoint("BOTTOMLEFT", 22, 20)
status:SetWidth(360)
status:SetJustifyH("LEFT")
status:SetWordWrap(true)

local wp = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
wp:SetSize(110, 22)
wp:SetPoint("BOTTOMRIGHT", -135, 18)
wp:SetText("Route there")
wp:SetScript("OnClick", SetWaypoint)

local clr = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
clr:SetSize(100, 22)
clr:SetPoint("BOTTOMRIGHT", -26, 18)
clr:SetText("Clear")
clr:SetScript("OnClick", StopRoute)

local function NewZoneBtn(i)
  local b = CreateFrame("Button", nil, zc)
  b:SetSize(168, ROW)
  b:SetPoint("TOPLEFT", 0, -(i - 1) * ROW)
  b.text = b:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  b.text:SetPoint("LEFT", 4, 0)
  b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
  b:SetScript("OnClick", function()
    curZone = i
    ss:SetVerticalScroll(0)
    Refresh()
  end)
  zoneBtns[i] = b
  return b
end

local function NewSubRow(i)
  local r = CreateFrame("Button", nil, sc)
  r:SetSize(325, ROW)
  r:SetPoint("TOPLEFT", 0, -(i - 1) * ROW)
  r.sel = r:CreateTexture(nil, "BACKGROUND")
  r.sel:SetAllPoints()
  r.sel:SetColorTexture(1, 0.82, 0, 0.18)
  r.icon = r:CreateTexture(nil, "ARTWORK")
  r.icon:SetSize(16, 16)
  r.icon:SetPoint("LEFT", 2, 0)
  r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  r.text:SetPoint("LEFT", r.icon, "RIGHT", 6, 0)
  r.text:SetWidth(295)
  r.text:SetJustifyH("LEFT")
  r.text:SetWordWrap(false)
  r:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
  r:SetScript("OnClick", function(self)
    selZ, selS = self.zl, self.sl
    Refresh()
  end)
  subRows[i] = r
  return r
end

function Refresh()
  if not db then return end
  local cont = data[curCont]
  local zones = cont.zones
  if curZone > #zones then curZone = 1 end
  empty:SetShown(#zones == 0)

  local zonesDone = 0 -- zone list
  for i, z in ipairs(zones) do
    if z.done then zonesDone = zonesDone + 1 end
    local b = zoneBtns[i] or NewZoneBtn(i)
    local col = (i == curZone) and "|cffffd100" or (z.done and "|cff00ff00" or "|cffffffff")
    local label = (#z.subs > 0) and (" (" .. Count(z) .. "/" .. #z.subs .. ")") or ""
    b.text:SetText(col .. z.name .. label .. "|r")
    b:Show()
  end
  for i = #zones + 1, #zoneBtns do zoneBtns[i]:Hide() end
  zc:SetHeight(math.max(#zones * ROW, 1))
  progress:SetText(cont.name .. ": " .. zonesDone .. "/" .. #zones .. " zones explored")

  local shown, z = 0, zones[curZone] -- subzone list
  if z then
    for idx, s in ipairs(z.subs) do
      if not (hideDone and s.done) then
        shown = shown + 1
        local r = subRows[shown] or NewSubRow(shown)
        r.zl, r.sl = z.low, s.low
        r.icon:SetTexture(s.done and READY or NOTREADY)
        local line = s.done and ("|cff00ff00" .. s.name .. "|r") or s.name
        if not s.done then
          local _, approx = Loc(z.low, s.low)
          local known = Loc(z.low, s.low)
          if not known then line = line .. " |cff777777(no location)|r"
          elseif approx then line = line .. " |cff777777(approx)|r" end
        end
        local need = Needers(z.low, idx)
        if #need > 0 then line = line .. " |cffffa040- needs: " .. table.concat(need, ", ") .. "|r" end
        r.text:SetText(line)
        r.sel:SetShown(selZ == z.low and selS == s.low)
        r:Show()
      end
    end
  end
  for i = shown + 1, #subRows do subRows[i]:Hide() end
  sc:SetHeight(math.max(shown * ROW, 1))

  if selZ then
    local sz, ss2 = Find(selZ, selS)
    status:SetText((ss2 and ("|cffffd100" .. ss2.name .. "|r  ") or "") .. Hint(selZ, selS))
  else
    status:SetText("Click a subzone, then Route there for the quickest way, a map pin and an arrow.")
  end
end

f:SetScript("OnShow", function()
  Build()
  Refresh()
end)

------------------------------------------------------------
-- Events
------------------------------------------------------------
local function Rebuild()
  Build()
  SendProgress()
  if f:IsShown() then Refresh() end
end

local function ScheduleRebuild() -- wait 2s to avoid spam
  if pending then return end
  pending = true
  C_Timer.After(2, function()
    pending = false
    Rebuild()
  end)
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
for _, e in ipairs({ "PLAYER_ENTERING_WORLD", "CRITERIA_UPDATE", "ACHIEVEMENT_EARNED",
  "ZONE_CHANGED_NEW_AREA", "GROUP_ROSTER_UPDATE", "CHAT_MSG_ADDON", "TAXIMAP_OPENED" }) do
  pcall(ev.RegisterEvent, ev, e)
end
local function RecordTaxi() -- runs when you open a flight master map
  if not (db and NumTaxiNodes) then return end
  local list = {}
  local pc, px, py = PlayerWorld()
  for i = 1, NumTaxiNodes() do
    local x, y = TaxiNodePosition(i)
    local kind = TaxiNodeGetType(i)
    list[#list + 1] = TaxiNodeName(i) .. "|" .. tostring(kind) .. "|" .. string.format("%.4f,%.4f", x or 0, y or 0)
    if kind == "CURRENT" and pc then
      db.fps = db.fps or {}
      db.fps[TaxiNodeName(i)] = { cont = pc, x = px, y = py }
    end
  end
  db.taxi = list
end

ev:SetScript("OnEvent", function(_, event, a1, a2, a3, a4)
  if event ~= "ADDON_LOADED" and Retired() then
    if event == "PLAYER_ENTERING_WORLD" and db and not db.noticed then
      db.noticed = true
      Say(HEADWAY_NOTE .. " Wayfaring has stepped aside, so Headway's window and arrow are the ones you will see.")
    end
    return
  end
  if event == "TAXIMAP_OPENED" then return RecordTaxi() end
  if event == "ADDON_LOADED" then
    if a1 ~= "Wayfaring" then return end
    WayfaringDB = WayfaringDB or {}
    db = WayfaringDB
    db.locs = db.locs or {}
    db.probe6, db.probe7 = nil, nil
    C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)
  elseif event == "CHAT_MSG_ADDON" then
    if db and a1 == PREFIX then OnAddonMessage(a2, a4) end
  elseif event == "GROUP_ROSTER_UPDATE" then
    for who in pairs(peers) do
      if not (UnitInParty(who) or UnitInRaid(who)) then peers[who] = nil end
    end
    C_Timer.After(3, function() -- share everything with new members
      lastSent = {}
      if db then SendProgress() SendLocs() end
    end)
  elseif db then
    ScheduleRebuild()
  end
end)

C_Timer.NewTicker(2, Learn)

------------------------------------------------------------
-- Slash command
------------------------------------------------------------
SLASH_WAYFARING1 = "/wayfaring"
SlashCmdList["WAYFARING"] = function(msg)
  if Retired() then
    Say(HEADWAY_NOTE .. " Type /headway to open it.")
    return
  end
  local n = tonumber(msg:match("^speed%s+(%d+)"))
  if n then
    db.speed = math.max(4, math.min(n, 40))
    Say("travel speed set to " .. db.speed .. " yards per second (7 on foot, 11 or 14 mounted).")
  elseif msg == "probe8" then
    local out = {}
    local keys = {}
    for k in pairs(C_TaxiMap or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    out[#out + 1] = "C_TaxiMap: " .. table.concat(keys, ",")
    local pm = C_Map.GetBestMapForUnit("player")
    for _, fn in ipairs({ "GetAllTaxiNodes", "GetTaxiNodesForMap" }) do
      for _, m in ipairs({ 1414, 1415, pm or 0, 947 }) do
        local ok, r = pcall(C_TaxiMap[fn] or function() error("missing") end, m)
        local n = ok and type(r) == "table" and #r or -1
        out[#out + 1] = fn .. "(" .. m .. ") ok=" .. tostring(ok) .. " count=" .. n
        if n > 0 then
          for i = 1, math.min(n, 3) do
            local s = ""
            for k, v in pairs(r[i]) do s = s .. k .. "=" .. tostring(type(v) == "table" and (v.x and (v.x .. "/" .. v.y) or "tbl") or v) .. " " end
            out[#out + 1] = "   " .. s
          end
        end
      end
    end
    out[#out + 1] = "NumTaxiNodes=" .. tostring(NumTaxiNodes and NumTaxiNodes() or "nil")
    out[#out + 1] = "recorded taxi names=" .. tostring(db.taxi and #db.taxi or 0)
    db.probe8 = out
    for _, s in ipairs(out) do Say(s) end
    Say("saved. Type /reload so the file is written.")
  elseif msg == "debug" then
    local out = {}
    local function Log(s) out[#out + 1] = s Say(s) end
    local pm = C_Map.GetBestMapForUnit("player")
    local pc = PlayerWorld()
    Log("map " .. tostring(pm) .. ", continent map " .. tostring(ContinentOf(pm)) .. ", world continent " .. tostring(pc))
    Log("faction " .. tostring(UnitFactionGroup("player")))
    for _, m in ipairs({ 1414, 1415, ContinentOf(pm) or 0 }) do
      local ok, nodes = pcall(C_TaxiMap.GetTaxiNodesForMap, m)
      local known, unknown = 0, 0
      for _, n in ipairs(ok and nodes or {}) do
        if n.isUndiscovered then unknown = unknown + 1 else known = known + 1 end
        out[#out + 1] = "  " .. n.name .. " undiscovered=" .. tostring(n.isUndiscovered) .. " faction=" .. tostring(n.faction)
      end
      Log("map " .. m .. ": discovered=" .. known .. " undiscovered=" .. unknown)
    end
    local names = {}
    for _, n in ipairs(FlightNodes()) do names[#names + 1] = n.label .. "(" .. tostring(n.cont) .. ")" end
    Log("usable: " .. table.concat(names, ", "))
    if active then
      local r, why = Route(active.zl, active.sl)
      Log("route to " .. active.sl .. ": " .. tostring(r and r.total or why))
      if r then for _, st in ipairs(r.steps) do Log(st.text) end end
    else
      Log("no active route; click Route there first, then run /wayfaring debug")
    end
    db.debugOut = out
    Say("saved. Type /reload so the file is written.")
  elseif msg == "refresh" then
    Rebuild()
  elseif f:IsShown() then
    f:Hide()
  else
    f:Show()
  end
end
