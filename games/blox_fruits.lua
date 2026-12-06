--[[
    blox_fruits.lua - level farm for Blox Fruits (256-UI window)

    The loop, per quest:
      1. pick the quest for your level (the game's own Quests table, read live)
      2. CommF_:InvokeServer("StartQuest", quest, step)
      3. fly above the nearest enemy of the quest's kind (collision off the whole time, cruising height
         relative to the target), hold there, and swing - the swings are sent to the server (RegisterAttack +
         RegisterHit every 80 ms, see remote_swing)
      4. when the quest's kill count is reached, start the next one
    Switching the farm off and on again keeps the running quest (StartQuest again would reset it).
    Stat points go into the stat you choose through CommF_ "AddPoint".

    What it reads from the game:
      ReplicatedStorage.Quests                    quest keys, level requirements, task kind and count
      workspace._WorldOrigin.EnemySpawns          every spawn point, named "<enemy> [Lv. N]"
      workspace.Enemies                           the live enemies
      LocalPlayer.Data.Level / Points             level and unspent stat points
]]

if _G.__bloxfarm and _G.__bloxfarm.stop then pcall(_G.__bloxfarm.stop) end

-- Every run is its own Lua state, so the line above only finds a copy started by this same run. A second copy (an MCP test of
-- the farm, the hub loaded twice) would drive the character beside the first. So each copy takes the next number from the
-- `shared` store, which all runs see, and a copy whose number is no longer the newest stops itself (watcher at the end).
local GEN = 1
if type(shared) == "table" then
    GEN = (tonumber(shared.bloxfarm_gen) or 0) + 1
    shared.bloxfarm_gen = GEN
end

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local lp = Players.LocalPlayer

local CFG = {
    HOVER     = 8,       -- studs above the enemy's root (measured: no damage beyond ~12, full damage at 9 and under)
    CLICK     = 0.1,     -- seconds between swings
    SPEED     = 150,     -- studs per second of the flight
    CRUISE_OVER = 40,    -- studs above the target the flight cruises at: relative to where it is going, not to the sea
                         -- (an absolute height was below the hills of a high island and sent the character down into them)
    REACH_H   = 14,      -- swings only while the character is within this many studs (sideways) of the enemy it is above
    MODE      = "duo",  -- "single": the best quest only; "duo": the best, and the second best while the best has no enemies
    PEEK_WAIT = 4,       -- seconds at the best quest's spawns with nothing there before it counts as not spawned
    PEEK_EVERY = 90,     -- duo: at least this many seconds between two looks at the best quest's spawns (only ever between quests)
    STATS     = { "Melee" },   -- stats that get points; several share them equally
    AUTO_STATS = false,
    CHEST_TYPES = { SilverChest = true, GoldChest = true, DiamondChest = true },   -- which chests are collected
    AUTO_BUSO = false,   -- armament haki kept on
    AUTO_KEN = false,    -- observation haki kept on
    BOAT_FLY = false,    -- fly the boat you are sitting in (W/S/A/D along the camera, Space up, Ctrl down)
    BOAT_SPEED = 120,    -- studs per second of the boat fly
    RAID_THEME = "Flame", -- the raid theme the Special Microchip is bought for
    RAID_PAY = "Beli",   -- "Beli", "Both" (a fruit when the chip is on cooldown) or "Fruit" (always a fruit)
    RAID_WITH = "Solo",  -- "Solo" or "Host" (waits 30 s at the button for other players)
    AUTO_REJOIN = false, -- rejoin (a new server of this game) when the game kicks or disconnects the player
    AUTO_RACE = false,   -- the race ability (the T key) used whenever it is ready and there is a fight
    AUTO_GACHA = false,  -- the Blox Fruit Gacha NPC's rolls, taken as soon as the cooldown is over
    GACHA = { ZiolesGacha = true },   -- which boxes
    DROP_FULL = true,    -- a fruit that cannot be stored (the storage is full) is dropped
    AUTO_STORE = false,  -- picked-up fruits put into the inventory
    BRING = false,       -- bring enemies: the enemies of the farm / raid are put right under the character
    BRING_RANGE = 50,    -- studs: only enemies this near are brought (further ones are not accepted by the server, 2026-11-30); the farm
                         -- keeps flying to the next enemy as usual, bring only gathers what is already within reach
    BRING_HOP = 40,      -- studs an enemy is moved at most per 60 ms (a longer jump is sent back by the server)
    AURA = false,        -- kill aura: every enemy within AURA_RANGE is hit with the remote attack
    AURA_RANGE = 50,     -- studs (the server counts a hit from about 70 studs, nothing from 93)
    AURA_SHOW = false,   -- a force field sphere of that size around the character
    REMOTE_MS = 80,          -- milliseconds between two remote swings (measured: 80-250 ms hits more often than the
                             -- game's own 500 ms swing; 30 ms did NO damage at all - the server drops a flood)
    RETRY_AFTER = 240,   -- seconds with no kill at all before the quest is requested again (asking again while a quest is
                         -- running RESETS its progress, so it is only done at the start, after a finish, or when nothing is dying)
}

local S = {
    running = true, farm = false,
    quest = nil,         -- { key, idx, level, name, mob, count }
    kills = 0, total_kills = 0, quests_done = 0,
    mode = "level",     -- "level" (quests), "chests", "boss", "goto" ...
    target = nil, status = "idle",
    hold = nil,          -- where the character is held (Vector3), set by the farm loop
    attack = false,      -- swing now
    started_t = 0,
}

-- the modes that fight enemies with the farm's own hover and swings: the quest farm and the Sea 2 boss
local function fighting() return S.fac_active or S.mode == "raid" or S.mode == "dough" or S.mode == "level" or S.mode == "sea2" or S.mode == "boss" or S.mode == "instinct" or S.mode == "racev2" or S.mode == "factory" or S.mode == "bartilo" or S.mode == "racev3" end

local function log(...)
    local t = {}
    for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end
    print("[bloxfarm] " .. table.concat(t, " "))
end
local function say_once()
    local last = {}
    return function(key, msg) if last[key] ~= msg then last[key] = msg; log(msg) end end
end
local say = say_once()

-- ---------------------------------------------------------------------------
-- reads
-- ---------------------------------------------------------------------------

local function prop(o, k)
    if not o then return nil end
    local ok, v = pcall(function() return o[k] end)
    if ok then return v end
    return nil
end
local function ask(o, m, ...)
    if not o then return nil end
    local args = { ... }
    local ok, v = pcall(function() return o[m](o, table.unpack(args)) end)
    if ok then return v end
    return nil
end

local function character() return lp.Character end
local function root_of(ch) return ch and ask(ch, "FindFirstChild", "HumanoidRootPart") end
local function my_root() return root_of(character()) end
local function humanoid_of(ch) return ch and ask(ch, "FindFirstChildOfClass", "Humanoid") end

local function data_value(name)
    local d = ask(lp, "FindFirstChild", "Data")
    local v = d and ask(d, "FindFirstChild", name)
    local x = v and prop(v, "Value")
    return type(x) == "number" and x or 0
end
local function level() return data_value("Level") end
local function points() return data_value("Points") end

-- ---------------------------------------------------------------------------
-- quests and spawns
-- ---------------------------------------------------------------------------

local QUESTS = nil       -- the game's Quests table
local CAND = {}          -- flat list of usable quest steps in this world
local SPAWNS = {}        -- enemy name -> { Vector3, ... }
-- The spawn parts near you can vanish from EnemySpawns (the 10 Bandit spawns were listed at the start
-- and gone later), so the starter island is also known here.
local FALLBACK = {
    Bandit = { Vector3.new(1310.66, 12, 1593.06), Vector3.new(1254.72, 12, 1623.06), Vector3.new(1280.75, 12, 1528.91),
        Vector3.new(1210.02, 12, 1673.53), Vector3.new(1114.26, 12, 1590.19), Vector3.new(1000.88, 14, 1568.19),
        Vector3.new(922.15, 13, 1528.03), Vector3.new(1203.57, 12, 1563.35), Vector3.new(1147.23, 12, 1676.81),
        Vector3.new(928.0, 13, 1597.26) },
}

-- Which sea this is: the game sets workspace attribute MAP to "Sea1" / "Sea2" / "Sea3" (the PlaceId is NOT reliable: this game
-- reports 79091703265657 in Sea 2, not the old per-sea ids). nil when the attribute is not there.
local function current_sea()
    local v = ask(workspace, "GetAttribute", "MAP")
    if type(v) == "string" then return v end
    return nil
end

local function load_quests()
    local mod = ask(RS, "FindFirstChild", "Quests")
    if not mod then return nil, "ReplicatedStorage.Quests not found" end
    local ok, src = pcall(decompile, mod)
    if not ok or type(src) ~= "string" then return nil, "decompile failed: " .. tostring(src) end
    local fn, err = loadstring(src)
    if not fn then return nil, "the quest table did not load: " .. tostring(err) end
    local ok2, t = pcall(fn)
    if not ok2 or type(t) ~= "table" then return nil, "the quest table did not run" end
    return t
end

local function load_spawns()
    local map, n = {}, 0
    local wo = ask(workspace, "FindFirstChild", "_WorldOrigin")
    local es = wo and ask(wo, "FindFirstChild", "EnemySpawns")
    if not es then return map, 0 end
    for _, c in ipairs(ask(es, "GetChildren") or {}) do
        local name = (prop(c, "Name") or ""):gsub("%s*%[Lv%.%s*%d+%].*$", "")
        local p = prop(c, "Position")
        if name ~= "" and p and p.X then
            map[name] = map[name] or {}
            table.insert(map[name], p)
            n = n + 1
        end
    end
    -- the fallback spawns are the starter island's: only in the first sea (in Sea 2 they made the Bandit quest, level 0, usable -
    -- the farm took "Defeat 5 Bandits" at level 714)
    local sea = current_sea()
    if sea == "Sea1" or (sea == nil and game.PlaceId == 2753915549) then
        for name, list in pairs(FALLBACK) do
            if not map[name] then map[name] = list; n = n + #list end
        end
    end
    return map, n
end

-- The spawn parts near you vanish from EnemySpawns (the Bandit and Pirate spawns were listed from afar and
-- gone once the player stood there), so an enemy that is alive in workspace.Enemies right now also counts
-- as present in this world, and its position is remembered as a spawn.
local function note_live_enemies()
    local added = false
    local f = ask(workspace, "FindFirstChild", "Enemies")
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        local name = prop(m, "Name")
        local r = ask(m, "FindFirstChild", "HumanoidRootPart")
        local p = r and prop(r, "Position")
        if name and p and p.X then
            SPAWNS[name] = SPAWNS[name] or {}
            if #SPAWNS[name] < 8 then
                local known = false
                for _, q in ipairs(SPAWNS[name]) do if (q - p).Magnitude < 60 then known = true; break end end
                if not known then table.insert(SPAWNS[name], p); added = true end
            end
        end
    end
    return added
end

local function build_candidates()
    CAND = {}
    if not QUESTS then return end
    note_live_enemies()
    for key, steps in pairs(QUESTS) do
        if type(steps) == "table" then
            for idx, e in ipairs(steps) do
                local mob, count = next(e.Task or {})
                -- Story quests that can be done ONCE (BartiloQuest "Swan's Raid" at level 850, CitizenQuest "Town Raid" at 1800) carry a
                -- MeetsRequirements check ("not KilledBandits"). They are the highest level quest for a long stretch, so the farm took
                -- them again and again and the server refused every time. They are not farmed.
                if type(e.MeetsRequirements) == "function" or key == "BartiloQuest" or key == "CitizenQuest" then
                    mob = nil
                end
                if mob and SPAWNS[mob] then
                    CAND[#CAND + 1] = { key = key, idx = idx, level = e.LevelReq or 0, name = e.Name or key, mob = mob, count = count or 1 }
                end
            end
        end
    end
    table.sort(CAND, function(a, b) return a.level < b.level end)
end

local function nearest_spawn(mob, from)
    local best, bd
    for _, p in ipairs(SPAWNS[mob] or {}) do
        local d = from and (p - from).Magnitude or 0
        if not bd or d < bd then best, bd = p, d end
    end
    return best, bd
end

-- the best quest step your level allows (the highest level; of equals the one whose enemies are
-- nearest) and the second best (the next lower level)
local function pick_two(lvl)
    local r = my_root()
    local from = r and prop(r, "Position")
    local el = {}
    for _, c in ipairs(CAND) do
        if c.level <= lvl then
            local _, d = nearest_spawn(c.mob, from)
            el[#el + 1] = { c = c, d = d or 1e9 }
        end
    end
    table.sort(el, function(a, b)
        if a.c.level ~= b.c.level then return a.c.level > b.c.level end
        return a.d < b.d
    end)
    local best = el[1] and el[1].c
    local second
    for i = 2, #el do
        if el[i].c.level < best.level then second = el[i].c; break end
    end
    return best, second
end

-- ---------------------------------------------------------------------------
-- enemies
-- ---------------------------------------------------------------------------

local function enemies_folder() return ask(workspace, "FindFirstChild", "Enemies") end

local function enemy_alive(m)
    local h = m and ask(m, "FindFirstChildOfClass", "Humanoid")
    local hp = h and prop(h, "Health")
    return type(hp) == "number" and hp > 0
end

-- every live enemy of the kind, with its distance from you
local function live_enemies(mob, from)
    local out = {}
    local f = enemies_folder()
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        if prop(m, "Name") == mob and enemy_alive(m) then
            local r = ask(m, "FindFirstChild", "HumanoidRootPart")
            local p = r and prop(r, "Position")
            if p and p.X then out[#out + 1] = { model = m, root = r, pos = p, d = from and (p - from).Magnitude or 0 } end
        end
    end
    table.sort(out, function(a, b) return a.d < b.d end)
    return out
end

-- ---------------------------------------------------------------------------
-- weapon, swings, stats, quests: the calls
-- ---------------------------------------------------------------------------

local MELEE_NAMES = { "Combat", "Black Leg", "Electro", "Fishman Karate", "Dragon Claw", "Superhuman", "Death Step",
    "Sharkman Karate", "Electric Claw", "Dragon Talon", "Godhuman", "Sanguine Art" }

local function find_melee()
    local ch = character()
    local function scan(parent)
        for _, t in ipairs(parent and ask(parent, "GetChildren") or {}) do
            if prop(t, "ClassName") == "Tool" then
                if prop(t, "ToolTip") == "Melee" then return t end
                local n = prop(t, "Name")
                for _, m in ipairs(MELEE_NAMES) do if n == m then return t end end
            end
        end
    end
    return scan(ch) or scan(ask(lp, "FindFirstChild", "Backpack"))
end

-- The melee tool in the character's hands. Humanoid:EquipTool is not reachable from here (the old version of this
-- call did nothing, in silence), so the tool is put into the character - the same thing, and the tool's own script
-- then sees "Equipped" and tells the server (its EquipEvent fires true). Not equipped after a few tries: the
-- hotbar key (1 is the fists, Combat) is pressed, when Roblox is in front.
local function melee_tool()
    local tool = S.melee
    if tool and prop(tool, "Parent") then
        local par = prop(tool, "Parent")
        if par == character() or par == ask(lp, "FindFirstChild", "Backpack") then return tool end
    end
    S.melee = find_melee()
    return S.melee
end

local function melee_equipped()
    local tool = melee_tool()
    return tool ~= nil and prop(tool, "Parent") == character()
end

local function equip_melee()
    local ch = character()
    local tool = melee_tool()
    if not tool then return false end
    if prop(tool, "Parent") == ch then S.equip_tries = 0; return true end
    local now = tick()
    if now - (S.equip_t or 0) < 0.4 then return false end
    S.equip_t = now
    S.equip_tries = (S.equip_tries or 0) + 1
    local h = humanoid_of(ch)
    if h then pcall(function() h:EquipTool(tool) end) end
    if prop(tool, "Parent") ~= ch then pcall(function() tool.Parent = ch end) end
    if S.equip_tries % 4 == 0 and (type(isrbxactive) ~= "function" or isrbxactive()) and prop(tool, "Parent") ~= ch then
        pcall(function() keypress(0x31); task.wait(0.05); keyrelease(0x31) end)
    end
    return prop(tool, "Parent") == ch
end

local function foreground()
    return type(isrbxactive) ~= "function" or isrbxactive()
end

local comm_busy = false
local comm_busy_t = 0          -- when comm_busy was set: a call that never comes back (InvokeServer waiting for ever) must not block the farm for ever
local function comm_locked()
    if comm_busy and tick() - comm_busy_t > 20 then
        comm_busy = false
        log("a server call (quest / stats) did not come back in 20 s - the lock is released")
    end
    return comm_busy
end
local comm_err = nil          -- why the last comm returned nil: the error, or "no CommF_"
local function comm(...)
    local args = { ... }
    local remotes = ask(RS, "FindFirstChild", "Remotes")
    local f = remotes and ask(remotes, "FindFirstChild", "CommF_")
    if not f then comm_err = "no CommF_ remote"; return nil end
    local ok, a = pcall(function() return f:InvokeServer(table.unpack(args)) end)
    if ok then comm_err = nil; return a end
    comm_err = tostring(a)
    return nil
end

local function start_quest(q)
    if comm_locked() then return end
    comm_busy, comm_busy_t = true, tick()
    spawn(function()
        local r = comm("StartQuest", q.key, q.idx)
        -- the answers, from the game's own quest dialogue (DialoguesList.Util): 0 accepted, 1 error, 2 already completed, 3 already have
        -- this quest, any other number = the level needed
        local what = ({ [0] = "accepted", [1] = "error", [2] = "already completed", [3] = "already running" })[r]
            or (type(r) == "number" and ("needs level " .. r)) or "no answer"
        log(string.format("quest %s #%d (%s x%d, level %d+): %s%s", q.key, q.idx, q.mob, q.count, q.level, what,
            comm_err and (" (error: " .. comm_err .. ")") or ""))
        comm_busy = false
    end)
end

-- Every stat is checked on its own: the points must go DOWN after the call, otherwise the stat was refused (at its cap, or the amount was
-- more than the server still has: the points value we read can be a moment old). A refused stat is tried with 1 point, then left out for
-- 60 s, and its share goes to the other stats - one capped stat used to hold the whole round up, and the same call was repeated for ever.
local stats_next = 0
local stats_skip = {}
local function add_points()
    if comm_locked() or tick() < stats_next then return end
    local p = points()
    if p <= 0 or #CFG.STATS == 0 then return end
    local active = {}
    for _, stat in ipairs(CFG.STATS) do
        if (stats_skip[stat] or 0) < tick() then active[#active + 1] = stat end
    end
    if #active == 0 then
        stats_next = tick() + 15
        say("stats_stuck", "stats: every chosen stat refused the points (at its cap?) - trying again in a minute")
        return
    end
    comm_busy, comm_busy_t = true, tick()
    spawn(function()
        local spent_any = false
        local function try(stat, amount)
            local before = points()
            local r = comm("AddPoint", stat, amount)
            local t0 = tick()
            while tick() - t0 < 4 and points() >= before do task.wait(0.2) end
            local ok = points() < before
            log(string.format("stats: %d point(s) into %s (answer %s)%s", amount, stat, tostring(r), ok and "" or " - not taken"))
            return ok
        end
        for i, stat in ipairs(active) do
            local cur = points()
            if cur <= 0 then break end
            local amount = math.min(cur, math.ceil(cur / (#active - i + 1)))
            local ok = try(stat, amount)
            if not ok and amount > 1 then ok = try(stat, 1) end
            if ok then
                spent_any = true
            else
                stats_skip[stat] = tick() + 60
                log("stats: " .. stat .. " refused the points - left out for 60 s")
            end
        end
        stats_next = tick() + (spent_any and 0.5 or 15)
        comm_busy = false
    end)
end

-- ---------------------------------------------------------------------------
-- the three loops: brain (what to do), mover (where to be), attacker (swings)
-- ---------------------------------------------------------------------------

local alive_seen = {}       -- model -> how far it was when last seen: enemies of the quest's kind that were alive near you

-- The game shows the running quest in PlayerGui.TrackedQuestFrame (a ScreenGui built by React): Frame.header.textLabel reads
-- "Defeat 8 Fishman Warriors", Frame.progress "2/8", Frame.description "Fishman Warrior". The whole ScreenGui is destroyed when
-- the quest ends or is abandoned (checked live: abandon, then the gui was gone). The old Main.Quest panel is no longer used
-- by the game (always hidden, its text stale), so it is not looked at.
-- Returns the kills of the running quest, or nil when the panel does not show this quest; the second value is true when there
-- is no quest panel at all (no quest running).
local quest_gui, quest_win = nil, nil

-- The newer HUD (read live 2026-11-30 on a second account, which never gets TrackedQuestFrame): PlayerGui.HUDRoot.Root.HUD.CoreSafeArea.
-- QuestWindow, a Frame with one label per task, Title_1 = "Defeat 5 Bandits (0/5)" (also Header.Title "QUEST", Reward_* labels).
-- Returns kills / nil like quest_progress, and true as the second value when the window is not there or hidden (no quest).
local function quest_window_progress(q)
    if not (quest_win and prop(quest_win, "Parent")) then
        quest_win = nil
        local w = ask(lp, "FindFirstChild", "PlayerGui")
        for _, n in ipairs({ "HUDRoot", "Root", "HUD", "CoreSafeArea", "QuestWindow" }) do w = w and ask(w, "FindFirstChild", n) end
        if not w then return nil, true end
        quest_win = w
    end
    if prop(quest_win, "Visible") == false then return nil, true end
    S.panel_seen = true
    for _, c in ipairs(ask(quest_win, "GetChildren") or {}) do
        local nm = prop(c, "Name")
        if type(nm) == "string" and nm:match("^Title_%d+$") then
            local txt = prop(c, "Text")
            if type(txt) == "string" then
                local cur, tot = txt:match("%((%d+)%s*/%s*(%d+)%)")
                if cur and tonumber(tot) == q.count and txt:upper():find(q.mob:upper(), 1, true) then return tonumber(cur), false end
            end
        end
    end
    return nil, false
end

local function quest_progress(q)
    if not (quest_gui and prop(quest_gui, "Parent")) then
        local pg = ask(lp, "FindFirstChild", "PlayerGui")
        quest_gui = pg and ask(pg, "FindFirstChild", "TrackedQuestFrame")
        if not quest_gui then return quest_window_progress(q) end
    end
    -- Seen 2026-11-30: some accounts never get this panel (the quest runs - StartQuest answers 3, "you already have this quest" - but no
    -- TrackedQuestFrame is ever made). "No panel" only means "no quest" once the panel has been seen on this account.
    S.panel_seen = true
    local fr = ask(quest_gui, "FindFirstChild", "Frame")
    local pr = fr and ask(fr, "FindFirstChild", "progress")
    local txt = pr and prop(pr, "Text")
    if type(txt) ~= "string" then return nil, false end
    local cur, tot = txt:match("(%d+)%s*/%s*(%d+)")
    if not cur or tonumber(tot) ~= q.count then return nil, false end
    local ds = ask(fr, "FindFirstChild", "description")
    local d = ds and prop(ds, "Text")
    if type(d) == "string" and not d:upper():find(q.mob:upper(), 1, true) then return nil, false end
    return tonumber(cur), false
end

-- Where the enemies of a kind died and when: the farm waits for the next one over the spawn that has been empty the longest (it
-- respawns first), not over the one that was just emptied. A spawn is a point; a death within 70 studs of one belongs to it.
local alive_pos = {}           -- model -> its position when last seen
local DEATHS = {}              -- mob -> list of { p = Vector3, t = tick() }, one per spawn

local function note_death(mob, p)
    if not (p and p.X) then return end
    local list = DEATHS[mob]
    if not list then list = {}; DEATHS[mob] = list end
    for _, d in ipairs(list) do
        if (d.p - p).Magnitude < 70 then d.t = tick(); return end
    end
    if #list < 12 then list[#list + 1] = { p = p, t = tick() } end
end

-- the spawn to wait over: those within 700 studs, the one whose last death is the oldest (never emptied = oldest); the nearest wins ties
local function wait_spawn(mob, from)
    local best, bscore
    local deaths = DEATHS[mob] or {}
    for _, sp in ipairs(SPAWNS[mob] or {}) do
        local d = from and (sp - from).Magnitude or 0
        if d < 700 then
            local last = -1e9
            for _, k in ipairs(deaths) do
                if (k.p - sp).Magnitude < 70 then last = k.t; break end
            end
            local score = last + d * 0.01                    -- 100 studs count as 1 s
            if not bscore or score < bscore then best, bscore = sp, score end
        end
    end
    return best or nearest_spawn(mob, from)
end

-- Boss respawn markers. The game keeps a part "<NAME> Respawn Marker" in workspace._WorldOrigin for a boss that is DEAD, with a billboard
-- (RespawnTimer.Frame.Timer, text "[16:51]") that counts down to its respawn; the part is gone while the boss is alive. Read live
-- 2026-11-15: markers for Smoke Admiral and Core were there while both were dead, from any distance (no streaming needed). So whether a boss is
-- up is not guessed from the enemies that happen to be loaded: dead = marker + seconds left; no marker = alive.
local BT = { fallback = {}, names = {} }
for _, n in ipairs({ "Diamond", "Jeremy", "Orbitus", "Smoke Admiral", "Awakened Ice Admiral", "Tide Keeper", "Saber Expert", "Mob Boss", "Core", "Don Swan",
    "Vice Admiral", "Warden", "Chief Warden", "Swan", "Magma Admiral", "Fishman Lord", "Wysper", "Thunder God", "Cyborg", "Greybeard",
    "Stone", "Hydra Leader", "Kilo Admiral", "Captain Elephant", "Beautiful Pirate", "Cake Queen", "Longma" }) do BT.names[n] = true end

-- The markers in workspace._WorldOrigin ("<NAME> Respawn Marker"), listed once a second: { name = "SMOKE ADMIRAL", part = <the part> }.
-- A boss is matched by the part's name, then by the text of its billboard (RespawnTimer.Frame.Name: "AWAKENED ICE ADMIRAL"), then loosely (one
-- name inside the other: "ICE ADMIRAL" / "AWAKENED ICE ADMIRAL"), so a marker that is named a little differently is still found.
BT.cache, BT.cache_t = {}, -99
local function bt_plain(t)
    return (tostring(t or ""):gsub("<[^>]*>", ""):gsub("^%s+", ""):gsub("%s+$", "")):upper()
end
function BT.markers()
    local now = tick()
    if now - BT.cache_t < 1 then return BT.cache end
    BT.cache_t = now
    local out = {}
    local wo = ask(workspace, "FindFirstChild", "_WorldOrigin")
    for _, m in ipairs(wo and ask(wo, "GetChildren") or {}) do
        local nm = prop(m, "Name")
        if type(nm) == "string" and nm:find("Respawn Marker", 1, true) then
            local rt = ask(m, "FindFirstChild", "RespawnTimer")
            local f = rt and ask(rt, "FindFirstChild", "Frame")
            local lab = f and ask(f, "FindFirstChild", "Name")
            out[#out + 1] = { name = bt_plain((nm:gsub("%s*Respawn Marker%s*$", ""))), label = lab and bt_plain(prop(lab, "Text")) or "", part = m }
        end
    end
    BT.cache = out
    return out
end

function BT.find(mob)
    local want = bt_plain(mob)
    local list = BT.markers()
    for _, k in ipairs(list) do if k.name == want then return k.part end end
    for _, k in ipairs(list) do if k.label == want then return k.part end end
    for _, k in ipairs(list) do
        if #k.name >= 4 and (want:find(k.name, 1, true) or k.name:find(want, 1, true)) then return k.part end
    end
    return nil
end

function BT.list()
    local t = {}
    for _, k in ipairs(BT.markers()) do t[#t + 1] = k.name end
    return table.concat(t, ", ")
end

-- seconds until the boss respawns when it is dead (0 when the marker has no readable time), nil when it is alive
function BT.left(mob)
    local m = BT.find(mob)
    if not m then return nil end
    local rt = ask(m, "FindFirstChild", "RespawnTimer")
    local f = rt and ask(rt, "FindFirstChild", "Frame")
    local tm = f and ask(f, "FindFirstChild", "Timer")
    local txt = tm and prop(tm, "Text")
    -- Seen 2026-11-30: Calamity reads every GUI text as nil at the moment (TextLabel.Text, also Visible/TextSize). With no readable timer the
    -- boss is only known to be DOWN (the marker is there): a long time is assumed, so duo farms the second quest until the marker is gone
    -- (the boss is up), instead of 0 = "respawning now", which kept the farm waiting at the boss for ever.
    if type(txt) ~= "string" then
        say("bt_notext", "duo: the boss respawn timers cannot be read (GUI text reads nil in Calamity) - a boss counts as down until its marker is gone")
        return 900
    end
    -- "[16:51]" (minutes:seconds) or "[2:25:08]" (hours:minutes:seconds - read live 2026-11-30, Greybeard; the old two-number match
    -- read that as 2 min 25 s, so duo thought a boss 2.5 hours away was about to respawn)
    local hh, mm, ss = txt:match("(%d+):(%d+):(%d+)")
    if hh then return tonumber(hh) * 3600 + tonumber(mm) * 60 + tonumber(ss) end
    mm, ss = txt:match("(%d+):(%d+)")
    if not mm then return 0 end
    return tonumber(mm) * 60 + tonumber(ss)
end

function BT.spawn(mob, from)
    return nearest_spawn(mob, from) or BT.fallback[mob]
end

local function count_kills(q, list)
    -- an enemy that was alive and is now dead is a kill; one that is gone counts only when the character was close to it
    -- (a model that is removed after its death), not one that streamed out far away
    for m, last_d in pairs(alive_seen) do
        local gone = not prop(m, "Parent")
        if gone or not enemy_alive(m) then
            alive_seen[m] = nil
            if not gone or last_d < 120 then
                note_death(q.mob, alive_pos[m])
                alive_pos[m] = nil
                S.kills = S.kills + 1
                S.total_kills = S.total_kills + 1
            end
        end
    end
    for _, e in ipairs(list) do
        if e.d < 250 then alive_seen[e.model] = e.d; alive_pos[e.model] = e.pos end
    end
end

local quest_asked_t, last_level, spawn_scan_t = -999, -1, 0

local function brain()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local lvl = level()

    -- spawn parts that stream in later join the map (quests whose enemies were not loaded at the start)
    if tick() - spawn_scan_t > 5 then
        spawn_scan_t = tick()
        local added = false
        for name, list in pairs((load_spawns())) do
            if not SPAWNS[name] then SPAWNS[name] = list; added = true end
        end
        local before = #CAND
        if note_live_enemies() then added = true end
        if added then
            build_candidates()
            if #CAND ~= before then last_level = -1 end      -- a quest became usable: pick again
        end
    end

    -- the two best quests for your level; they are picked again when the level changes
    if lvl ~= last_level or not S.best then
        last_level = lvl
        S.best, S.second = pick_two(lvl)
        S.peeking, S.arrived_t = false, nil
        if S.best then
            log(string.format("level %d -> best %s #%d (%d x %s)%s", lvl, S.best.key, S.best.idx, S.best.count, S.best.mob,
                S.second and string.format(", second %s #%d (%d x %s)", S.second.key, S.second.idx, S.second.count, S.second.mob) or ""))
        end
    end
    local q1, q2 = S.best, S.second
    if not q1 then S.quest, S.hold, S.attack, S.status = nil, nil, false, "no quest for level " .. lvl .. " in this world"; return end
    -- a running quest of a lower level than the best, with no kill on it yet, is let go (a quest taken while the world's spawns had
    -- not streamed in yet, or from a level ago): nothing is lost, and the best one is asked for instead
    if S.quest and S.kills == 0 and S.quest.level < q1.level and not (S.quest.key == q1.key and S.quest.idx == q1.idx)
        and not (q2 and S.quest.key == q2.key and S.quest.idx == q2.idx) then
        log(string.format("%s #%d is too low for level %d - taking %s #%d instead", S.quest.key, S.quest.idx, lvl, q1.key, q1.idx))
        S.quest = nil
    end

    -- Which quest is farmed. A quest that is running is FINISHED before another one is started: starting a quest
    -- while another runs cancels it, and its kills are lost. So the choice is made only between two quests:
    --   * the best quest (q1) when its enemies are there, or in single mode;
    --   * duo mode, with a second best (q2): when the best has no enemies (a boss that is not up) go and look at its
    --     spawns - at most every PEEK_EVERY seconds, and nothing is running then, so nothing is lost - and if
    --     nothing is there after PEEK_WAIT seconds farm the second best, to the end of that quest.
    -- The one thing that may be given up is a boss quest that has not had a kill yet and whose boss is not there.
    local now = tick()
    local function same(a, b) return a and b and a.key == b.key and a.idx == b.idx end
    local function flat(a, b) return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude end
    local q = S.quest
    -- one look at the enemies of a kind per tick (every look is a pass over workspace.Enemies, a lot of engine calls)
    local seen = {}
    local function live(mob)
        local l = seen[mob]
        if not l then l = live_enemies(mob, pos); seen[mob] = l end
        return l
    end
    -- Duo only means something for a boss quest: the boss is dead for a long time (its marker says how long), and the second best quest is
    -- farmed meanwhile. An ordinary quest whose enemies are all dead respawns within seconds: it is waited for on its own island, never left
    -- for a quest on another one. The way back is timed from the marker: the boss quest is taken again when the countdown is about to end
    -- (or the marker is gone: the boss is up).
    local duo = CFG.MODE == "duo" and q2 ~= nil and (BT.names[q1.mob] == true or BT.find(q1.mob) ~= nil)
    local left = duo and BT.left(q1.mob) or nil
    if duo then
        say("duo_bt", left and string.format("duo: %s is down (its respawn marker is in the world)", q1.mob)
            or string.format("duo: no respawn marker for %s - the boss counts as up (markers in the world: %s)", q1.mob, BT.list()))
    end
    local LEAVE = 75
    local function travel_s()
        local sp = BT.spawn(q1.mob, pos)
        return sp and (sp - pos).Magnitude / math.max(CFG.SPEED, 1) or 0
    end
    if q and duo then
        if same(q, q1) and S.kills == 0 and left and left > math.max(LEAVE, travel_s() + 15) then
            log(string.format("%s is down, back in %d:%02d - farming %s meanwhile", q1.mob, left // 60, left % 60, q2.mob))
            S.quest, q = nil, nil
        elseif same(q, q2) then
            if left and left > travel_s() + 15 then
                S.bt_up_t = nil
            else
                S.bt_up_t = S.bt_up_t or now
                if left or now - S.bt_up_t > 3 then          -- the countdown is nearly over, or no marker for 3 s: the boss is up
                    log(string.format("%s %s - going back to it", q1.mob, left and "is about to respawn" or "is up"))
                    S.quest, q, S.bt_up_t = nil, nil, nil
                end
            end
        else
            S.bt_up_t = nil
        end
    end
    S.peeking = false

    if not q then
        if duo and left and left > math.max(LEAVE, travel_s() + 15) then q = q2 else q = q1 end
        S.quest, S.kills, quest_asked_t, alive_seen = q, 0, -999, {}
        log(string.format("farming %s #%d: %d x %s", q.key, q.idx, q.count, q.mob))
    end

    count_kills(q, live(q.mob))
    -- the game's own count, once the quest has been asked for a few seconds (before that the panel still shows the last quest)
    if quest_asked_t >= 0 and now - quest_asked_t > 3 then
        local ui, hidden = quest_progress(q)
        if ui then
            S.kills, S.hidden_t = ui, nil
        elseif hidden and S.panel_seen and not comm_locked() then
            -- no quest panel although the quest was asked for: abandoned (by hand, or the server dropped it) or just finished.
            -- After 3 s of that the quest is asked for again, from 0
            S.hidden_t = S.hidden_t or now
            if now - S.hidden_t > 3 then
                S.hidden_t, S.kills, alive_seen = nil, 0, {}
                quest_asked_t = now
                log(string.format("the quest %s #%d is not running any more (abandoned?) - asking for it again", q.key, q.idx))
                start_quest(q)
            end
        else
            S.hidden_t = nil
        end
    end

    -- the quest: asked at its start, and again only when nothing died for a long time
    if S.kills >= q.count then
        S.quests_done = S.quests_done + 1
        log(string.format("quest done (%d kills): level %d, exp %d", S.kills, lvl, data_value("Exp")))
        S.quest, S.kills = nil, 0                  -- the next one is chosen on the next tick
        return
    end
    if (quest_asked_t < 0 or (S.kills == 0 and now - quest_asked_t > CFG.RETRY_AFTER)) and not comm_locked() then
        quest_asked_t = now
        start_quest(q)
    end

    -- the enemies: all of the kind get the big hitbox, the nearest is the target
    local list = live(q.mob)
    local t = list[1]
    if t and t.d < 600 then
        S.target = t.model
        S.hold = t.pos + Vector3.new(0, CFG.HOVER, 0)
        S.attack = true
        S.status = string.format("farming %s (%d/%d)", q.mob, S.kills, q.count)
        equip_melee()
    else
        -- none loaded near you: go to the nearest spawn of the kind and wait there
        S.target, S.attack = nil, false
        local sp = wait_spawn(q.mob, pos) or BT.fallback[q.mob]
        if sp then S.hold = sp + Vector3.new(0, CFG.HOVER, 0) end
        S.status = (q == q1 and CFG.MODE == "single") and ("waiting for " .. q.mob) or ("travelling to " .. q.mob .. " spawns")
    end

    if CFG.AUTO_STATS then add_points() end
end

-- ---------------------------------------------------------------------------
-- Chests
--
-- Read from the game's ChestListener / ClientChest (2026-11-11): the chests themselves are server parts (tagged
-- "_ChestTagged", named GoldChest / SilverChest / DiamondChest). The server tells the client about the ones within 1500
-- studs every 2 seconds (the Remotes.Chest event), and the client builds a visual model of each in workspace.ChestModels
-- (a RootPart, and a PushBox the player's touch opens). Chests farther away are not known to the client at all, so there is
-- nothing to read for them: when no chest is loaded the character visits the islands one after the other (the parts in
-- _WorldOrigin.Locations, which are always there), waits a few seconds at each for the chests around it to stream in, and
-- goes for the nearest chest as soon as one shows up - also on the way. A chest is collected by flying onto it.
-- ---------------------------------------------------------------------------

local CHEST = { roots = {}, skip = {}, visited = {}, wp = nil, arrived_t = nil, target = nil, target_t = 0, target_p = nil,
    collected = 0, locs = nil, locs_t = -99 }

local function chest_locations()
    if CHEST.locs and tick() - CHEST.locs_t < 60 then return CHEST.locs end
    local out = {}
    local wo = ask(workspace, "FindFirstChild", "_WorldOrigin")
    local lf = wo and ask(wo, "FindFirstChild", "Locations")
    for _, l in ipairs(lf and ask(lf, "GetChildren") or {}) do
        local p, nm = prop(l, "Position"), prop(l, "Name")
        -- islands only: not the "Sea" marker, nothing under the map or in space, nothing 30,000 studs away
        if p and p.X and nm ~= "Sea" and p.Y > -60 and p.Y < 2500 and math.abs(p.X) < 30000 and math.abs(p.Z) < 30000 then
            out[#out + 1] = { name = nm, pos = p, key = string.format("%s:%d,%d", tostring(nm), math.floor(p.X), math.floor(p.Z)) }
        end
    end
    CHEST.locs, CHEST.locs_t = out, tick()
    return out
end

local function loaded_chests()
    local folder = ask(workspace, "FindFirstChild", "ChestModels")
    local out = {}
    for _, m in ipairs(folder and ask(folder, "GetChildren") or {}) do
        local name = prop(m, "Name")
        if CFG.CHEST_TYPES[name] then
            local root = CHEST.roots[m]
            if not root or prop(root, "Parent") ~= m then root = ask(m, "FindFirstChild", "RootPart"); CHEST.roots[m] = root end
            local p = root and prop(root, "Position")
            if p and p.X then out[#out + 1] = { m = m, p = p, name = name } end
        end
    end
    return out
end

local function chest_brain()
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    S.attack = false

    local best, bd
    for _, c in ipairs(loaded_chests()) do
        if (CHEST.skip[c.m] or 0) < now then
            local d = (c.p - pos).Magnitude
            if not bd or d < bd then best, bd = c, d end
        end
    end

    if best then
        if CHEST.target ~= best.m then
            CHEST.target, CHEST.target_t = best.m, now
            log(string.format("chest: going to a %s, %.0f studs away", best.name, bd))
        end
        CHEST.target_p = best.p
        if now - CHEST.target_t > 15 then          -- not collected after 15 s (somebody else's, or it cannot be reached): leave it
            CHEST.skip[best.m] = now + 90
            CHEST.target = nil
            return
        end
        CHEST.wp = nil
        S.hold = best.p
        S.status = string.format("flying to a %s (%d collected)", best.name, CHEST.collected)
        return
    end

    -- the chest that was the target is gone: collected if the character was on it
    if CHEST.target then
        if CHEST.target_p and (pos - CHEST.target_p).Magnitude < 30 then
            CHEST.collected = CHEST.collected + 1
            log(string.format("chest: collected (%d)", CHEST.collected))
        end
        CHEST.target = nil
    end

    -- nothing loaded: the next island of the tour
    if not CHEST.wp then
        local pick, pd
        for _, l in ipairs(chest_locations()) do
            if now - (CHEST.visited[l.key] or -9999) > 150 then
                local d = (l.pos - pos).Magnitude
                if not pd or d < pd then pick, pd = l, d end
            end
        end
        if not pick then
            S.hold = nil
            S.status = "every island was looked at; waiting for the chests to respawn"
            return
        end
        CHEST.wp, CHEST.arrived_t = pick, nil
        log(string.format("chest: none loaded - looking around %s (%.0f studs away)", tostring(pick.name), pd))
    end
    local wp = CHEST.wp
    S.hold = wp.pos + Vector3.new(0, 60, 0)
    S.status = "looking for chests around " .. tostring(wp.name)
    local flat = Vector3.new(wp.pos.X - pos.X, 0, wp.pos.Z - pos.Z).Magnitude
    if flat < 150 then
        CHEST.arrived_t = CHEST.arrived_t or now
        if now - CHEST.arrived_t > 4 then            -- the server streams the chests around every 2 s
            CHEST.visited[wp.key] = now
            CHEST.wp = nil
        end
    else
        CHEST.arrived_t = nil
    end
end

-- ---------------------------------------------------------------------------
-- Tween to an island (the Teleport tab)
-- ---------------------------------------------------------------------------

local GOTO = { target = nil }

-- the islands: _WorldOrigin.Locations (always there, however far), the surface ones. A name that comes twice (Skylands, Desert)
-- gets a number.
local function island_list()
    local out, seen = {}, {}
    local wo = ask(workspace, "FindFirstChild", "_WorldOrigin")
    local lf = wo and ask(wo, "FindFirstChild", "Locations")
    for _, l in ipairs(lf and ask(lf, "GetChildren") or {}) do
        local p, nm = prop(l, "Position"), prop(l, "Name")
        if p and p.X and type(nm) == "string" and nm ~= "Sea" and p.Y > -100 then
            seen[nm] = (seen[nm] or 0) + 1
            out[#out + 1] = { name = seen[nm] > 1 and (nm .. " " .. seen[nm]) or nm, pos = p }
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

local function goto_brain()
    local r = my_root()
    local pos = r and prop(r, "Position")
    local g = GOTO.target
    S.attack = false
    if not (pos and g) then S.hold = nil; return end
    S.hold = g.pos + Vector3.new(0, g.exact and 0 or 60, 0)
    local flat = Vector3.new(g.pos.X - pos.X, 0, g.pos.Z - pos.Z).Magnitude
    S.status = string.format("flying to %s (%.0f studs)", g.name, flat)
    if flat < (g.exact and 5 or 40) and (not g.exact or math.abs(g.pos.Y - pos.Y) < 12) then
        log("arrived at " .. g.name)
        GOTO.target = nil
        S.goto_arrived = true
    end
end

-- ---------------------------------------------------------------------------
-- Haki, the Blox Fruit Gacha, stored fruits: small loops that run by themselves while their switch is on
-- ---------------------------------------------------------------------------

local haki_t = { buso = 0, ken = 0, race = 0, race_t0 = 0, race_n = 0, race_chars = {}, char = nil, char_t = 0 }
local function haki_tick()
    local ch = character()
    if not ch then return end
    local now = tick()
    -- a new character (respawn): its haki state and folders are not in place for a moment, so nothing is decided for 4 s
    if haki_t.char ~= ch then haki_t.char, haki_t.char_t, haki_t.race_t0 = ch, now, now end
    -- Buso: "Buso" is a SWITCH (called while it is on it turns it off), so it is called only when two signs agree that it is
    -- off: the "HasBuso" folder is missing AND the BusoEnabled attribute is not true
    if CFG.AUTO_BUSO and now - haki_t.char_t > 4 and now - haki_t.buso > 6 and not ask(ch, "FindFirstChild", "HasBuso")
        and ask(ch, "GetAttribute", "BusoEnabled") ~= true then
        haki_t.buso = now
        spawn(function() comm("Buso") end)
    end
    -- Ken. Read from the game's script StarterCharacterScripts.Observation (2026-11-15): the E key makes the CLIENT's ObservationManager
    -- active (the sense, the dodges, the vision) and only then sends CommE "Ken", <active>; the server sets the player attribute
    -- KenActive from that. The call alone sets the server's flag but the client stays inactive - Ken "looks on" and does nothing.
    -- So the call is never sent for "on"; the E key is pressed, only while Roblox is in front (a key press goes to the window in
    -- front) and only while KenActive is not true, at most every 2.5 s (the game ignores presses closer than 0.4 s).
    -- A new character starts with an inactive manager while the server's flag can still be on from before: the flag is put off
    -- once (CommE "Ken", false) and then E turns both on.
    if CFG.AUTO_KEN and now - haki_t.char_t > 3 and now - haki_t.ken > 2.5 then
        local remotes = ask(RS, "FindFirstChild", "Remotes")
        local ce = remotes and ask(remotes, "FindFirstChild", "CommE")
        local on = ask(lp, "GetAttribute", "KenActive")
        if haki_t.ken_char ~= ch then
            haki_t.ken_char, haki_t.ken = ch, now
            if on == true and ce then
                pcall(function() ce:FireServer("Ken", false) end)
                log("auto ken: new character - the server's Instinct flag was on, reset to off; the E key turns it on")
            end
        elseif on == true then
            haki_t.ken_tries, haki_t.ken_off_n = 0, 0
        else
            -- E TOGGLES, so a wrong "it is off" turns Instinct OFF (it switched itself off and on at random): the attribute must say
            -- false twice, 0.4 s apart (false is a real answer; a missing attribute / a read that failed is nil and is not enough:
            -- nil must come four ticks in a row). After a press nothing is decided for 6 s, the server needs a moment to answer.
            task.wait(0.4)
            local again = ask(lp, "GetAttribute", "KenActive")
            if again == true then
                haki_t.ken_off_n = 0
            else
                haki_t.ken_off_n = (haki_t.ken_off_n or 0) + 1
                local sure = (on == false and again == false) or haki_t.ken_off_n >= 4
                if sure and type(keypress) == "function" and foreground() then
                    haki_t.ken = now + 3.5
                    haki_t.ken_off_n = 0
                    haki_t.ken_tries = (haki_t.ken_tries or 0) + 1
                    if haki_t.ken_tries == 1 or haki_t.ken_tries % 10 == 0 then
                        log(string.format("auto ken: Instinct is off (KenActive=%s) - pressing E (try %d)", tostring(again), haki_t.ken_tries))
                    end
                    pcall(function() keypress(0x45); task.wait(0.05); keyrelease(0x45) end)
                elseif sure then
                    say("ken_fg", "auto ken: Roblox is not in front - the E key for Instinct waits")
                end
            end
        end
    end
    -- The race ability. Read from the character's RaceAbility script (2026-11-15): the T key sends CommE:FireServer("ActivateAbility"); the
    -- script only runs when the character has the ability tool of its race ("Last Resort" Human, "Agility" Mink, "Water Body" Fishman,
    -- "Heavenly Blood" Skypiea, "Heightened Senses" / "Energy Core" Cyborg, "Primordial Reign" Ghoul). The server ignores the call while the
    -- ability is running or cooling down, so it is sent every 6 s - and only in a fight (the farm swinging, or the InCombat attribute): the
    -- abilities are buffs, there is no use in wasting one on nothing.
    if CFG.AUTO_RACE and now - haki_t.char_t > 4 and now - haki_t.race > 6 then
        local fight = S.attack or ask(ch, "GetAttribute", "InCombat") == true
        if fight then
            local has = haki_t.race_chars[ch]
            if has == nil then
                has = false
                for _, n in ipairs({ "Last Resort", "Agility", "Water Body", "Heavenly Blood", "Heightened Senses", "Energy Core", "Primordial Reign" }) do
                    local bp = ask(lp, "FindFirstChild", "Backpack")
                    if (bp and ask(bp, "FindFirstChild", n)) or ask(ch, "FindFirstChild", n) then has = n; break end
                end
                haki_t.race_chars[ch] = has
                if not has then log("auto race ability: this character has no race ability tool") end
            end
            if has then
                haki_t.race = now
                haki_t.race_n = haki_t.race_n + 1
                local remotes = ask(RS, "FindFirstChild", "Remotes")
                local ce = remotes and ask(remotes, "FindFirstChild", "CommE")
                if ce then
                    pcall(function() ce:FireServer("ActivateAbility") end)
                    if haki_t.race_n == 1 or haki_t.race_n % 20 == 0 then
                        log(string.format("auto race ability: %s activated (try %d)", tostring(has), haki_t.race_n))
                    end
                end
            end
        end
    end
end

-- off: the E key again while it is on (it turns the client and the server off together), else just the flag
local function haki_ken_off()
    if ask(lp, "GetAttribute", "KenActive") == true and type(keypress) == "function" and foreground() then
        pcall(function() keypress(0x45); task.wait(0.05); keyrelease(0x45) end)
        return
    end
    local remotes = ask(RS, "FindFirstChild", "Remotes")
    local ce = remotes and ask(remotes, "FindFirstChild", "CommE")
    if ce then pcall(function() ce:FireServer("Ken", false) end) end
end

-- The Blox Fruit Gacha (Zioles) - read from the game's GachaClient / Zioles dialogue (2026-11-12):
--   GachaNetworkRF:InvokeServer({ Context = "Check", BoxName = box, SpokeNPC = "Blox Fruit Gacha" })  the requirements, the cooldown end
--   GachaNetworkRF:InvokeServer({ Context = "Purchase", BoxName = box })                               the roll (true, or false + the reason)
-- Checked live: Check answers RequirementsMet, Cooldown.TimeEnds (Unix time) and Price; Purchase while the cooldown ran answered
-- false with "You must wait ..." and cost nothing. "ZiolesGacha" costs Money (it grows with the level) once every 2 hours,
-- The server decides everything; the loop only asks when it is due.
local GACHA_BOXES = {
    { key = "ZiolesGacha", label = "Random Fruit" },
}
local gacha_next = {}
local function gacha_tick()
    local mods = ask(RS, "FindFirstChild", "Modules")
    local net = mods and ask(mods, "FindFirstChild", "Net")
    local rf = net and ask(net, "FindFirstChild", "RF/GachaNetworkRF")
    if not rf then return end
    for _, box in ipairs(GACHA_BOXES) do
        if CFG.GACHA[box.key] and (gacha_next[box.key] or 0) <= os.time() then
            local ok, res = pcall(function() return rf:InvokeServer({ Context = "Check", BoxName = box.key, SpokeNPC = "Blox Fruit Gacha" }) end)
            if not ok or type(res) ~= "table" then
                gacha_next[box.key] = os.time() + 120
            elseif res.RequirementsMet == true then
                local ok2, done, why = pcall(function() return rf:InvokeServer({ Context = "Purchase", BoxName = box.key }) end)
                if ok2 and done == true then
                    log("gacha: rolled " .. box.label)
                else
                    log("gacha: the roll was refused (" .. tostring(type(why) == "table" and why.ErrorMessage or why) .. ")")
                end
                gacha_next[box.key] = os.time() + 5       -- Check says when the next one is due
            else
                local cd = res.Cooldown
                local ends = type(cd) == "table" and cd.TimeEnds
                if type(ends) == "number" and ends > os.time() then
                    gacha_next[box.key] = ends + 2
                    say("gacha_" .. box.key, string.format("gacha: %s - next roll in %d min", box.label, math.ceil((ends - os.time()) / 60)))
                else
                    gacha_next[box.key] = os.time() + 60
                    say("gacha_" .. box.key, "gacha: " .. box.label .. " - " .. tostring(res.ErrorMessage))
                end
            end
        end
    end
end

-- Storing a fruit: CommF_:InvokeServer("StoreFruit", <the fruit's OriginalName, "Rocket-Rocket">, <the fruit Tool>). Confirmed
-- live from the game's own client on 2026-11-13: a picked-up fruit is a Tool named "Rocket Fruit" with the attribute
-- OriginalName = "Rocket-Rocket", and it lands in the CHARACTER (equipped), not the Backpack; the call answered true and the
-- tool was gone. The Tool is an Instance, which Calamity sends through remotes since 2026-11-12. The eaten fruit is a Tool named
-- like the fruit ("Magma-Magma"), never "... Fruit", so it is not touched. Every attempt is logged with the answer, and the
-- reason when there is none.
local STORE_FRUIT_SUPPORTED = true
local store_t = {}
local function store_tick()
    if not STORE_FRUIT_SUPPORTED then return end
    local now = tick()
    if now < (S.store_hold or 0) then return end             -- Auto Raid has taken a fruit out of the storage to pay with it
    for _, parent in ipairs({ character(), ask(lp, "FindFirstChild", "Backpack") }) do
        for _, tool in ipairs(parent and ask(parent, "GetChildren") or {}) do
            local nm = prop(tool, "Name")
            local base = type(nm) == "string" and nm:match("^(.+) Fruit$")
            if base and (store_t[tool] or 0) < now then
                store_t[tool] = now + 15
                spawn(function()
                    local orig = ask(tool, "GetAttribute", "OriginalName")
                    if type(orig) ~= "string" or orig == "" then orig = base .. "-" .. base end
                    local r = comm("StoreFruit", orig, tool)
                    if type(r) == "number" then
                        -- the server answers the capacity (a number) when the storage of that fruit is full
                        log(string.format("fruit: %s - the storage is full (capacity %s)%s", nm, tostring(r), CFG.DROP_FULL and ", dropping it" or ""))
                        if CFG.DROP_FULL then
                            -- the dealer's "Drop": the fruit must be held out, then EatRemote:InvokeServer("Drop") (read from DialoguesList.NPCs.EatFruit)
                            local ch = character()
                            if prop(tool, "Parent") ~= ch then
                                local h = humanoid_of(ch)
                                if h then pcall(function() h:EquipTool(tool) end) end
                                task.wait(0.5)
                            end
                            local er = ask(tool, "FindFirstChild", "EatRemote")
                            local ok, res = pcall(function() return er and er:InvokeServer("Drop") end)
                            log(string.format("fruit: drop %s -> %s", nm, ok and tostring(res) or ("error " .. tostring(res))))
                            if not (ok and res) then store_t[tool] = tick() + 300 end        -- a fruit that was stored before cannot be dropped
                        end
                        return
                    end
                    if r == nil then
                        log(string.format("fruit: %s (%s) - no answer from the server%s", nm, orig, comm_err and (": " .. comm_err) or ""))
                    else
                        log(string.format("fruit: %s stored as %s - the server answered %s", nm, orig, tostring(r)))
                    end
                end)
            end
        end
    end
end

spawn(function()
    while S.running do
        if CFG.AUTO_STORE then pcall(store_tick) end
        task.wait(2)
    end
end)
spawn(function()
    while S.running do
        if CFG.AUTO_BUSO or CFG.AUTO_KEN or CFG.AUTO_RACE then pcall(haki_tick) end
        task.wait(2)
    end
end)

-- Rejoin if kicked. A kick (AFK, an error, the server closing) leaves the client on Roblox's disconnect prompt: CoreGui.RobloxPromptGui.
-- promptOverlay gets an "ErrorPrompt". Seen there for 2 s: the hub's loader is queued for the next game (queue_on_teleport) and the player is
-- sent to a new server of the same place with TeleportService:Teleport (what Calamity's own Rejoin button does too); the saved settings (Auto Farm
-- ...) then start the farm again. Tried again every 20 s while the prompt stays (a failed teleport shows one too), 12 times at most; a
-- ban / termination message is not retried.
spawn(function()
    local st = { since = nil, last = -99, tries = 0, blind = false, said = false }
    local LOADER = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/ahakillme/calamity-hub/main/loader.lua"))()'
    while S.running do
        task.wait(3)
        if CFG.AUTO_REJOIN then
            local ok, err = pcall(function()
                local cg = ask(game, "GetService", "CoreGui")
                local rpg = cg and ask(cg, "FindFirstChild", "RobloxPromptGui")
                local ov = rpg and ask(rpg, "FindFirstChild", "promptOverlay")
                if not ov then
                    if not st.blind then st.blind = true; log("rejoin if kicked: the disconnect prompt cannot be looked at from here (no CoreGui.RobloxPromptGui) - it will not work") end
                    return
                end
                local ep = ask(ov, "FindFirstChild", "ErrorPrompt")
                if not ep then st.since, st.tries, st.said = nil, 0, false; return end
                st.since = st.since or tick()
                if tick() - st.since < 2 or tick() - st.last < 20 then return end
                local lbl = ask(ep, "FindFirstChild", "ErrorMessage", true)
                local msg = tostring(lbl and prop(lbl, "Text") or "?")
                if not st.said then st.said = true; log("rejoin if kicked: the game says \"" .. msg .. "\"") end
                local low = msg:lower()
                if low:find("ban", 1, true) or low:find("terminat", 1, true) then
                    if st.tries < 99 then st.tries = 99; log("rejoin if kicked: this looks like a ban - not rejoining") end
                    return
                end
                if st.tries >= 12 then return end
                st.tries, st.last = st.tries + 1, tick()
                log(string.format("rejoin if kicked: going to a new server (try %d)", st.tries))
                if type(queue_on_teleport) == "function" then pcall(queue_on_teleport, LOADER) end
                local ts = ask(game, "GetService", "TeleportService")
                local pid = prop(game, "PlaceId")
                if ts and pid then pcall(function() ts:Teleport(pid, lp) end) end
            end)
            if not ok then say("rejoin_err", "rejoin if kicked: " .. tostring(err)) end
        end
    end
end)
spawn(function()
    while S.running do
        if CFG.AUTO_GACHA then pcall(gacha_tick) end
        task.wait(10)
    end
end)

-- The flight (measured in this game, 2026-11-08):
--   * the root part's AssemblyLinearVelocity, set through the engine's own setter (Calamity since 2026-11-08), gives a
--     clean flight: 1,160 studs in 8 s at 150, height held, no drops, the client keeps network ownership throughout.
--     The "pulled out of the sky" drops and rubber bands of the earlier versions came from older Calamity builds writing
--     the velocity straight into memory, which the engine mostly ignored - not from the server;
--   * a velocity set through the engine stays in effect until the next one, so it is set only when it changes
--     (each set waits for a game frame);
--   * a character in the water is held by the Humanoid's swimming and ignores velocity: a stall there is cured by
--     one short hop up (teleport);
--   * swings only land when the character is not being teleported every frame.
-- So: the cruising height over long distances, and the same velocity (P-controlled) to hold above an enemy.
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

local last_pos, last_move_t = nil, tick()
local last_v, last_v_t = nil, 0

-- While the farm runs the character's parts never collide, so it cannot get stuck in a hill, a building or an
-- enemy: on the way, over the target, and while it swings. Collision comes back when the farm is switched off.
-- Per character. The core parts are checked ten times a second, the whole character (limbs, accessories, the
-- tool that was just equipped) twice a second.
local nc = { char = nil, on = false, saved = {}, parts = {}, core = {}, scan_t = -99, core_t = -99 }
local CORE = { "HumanoidRootPart", "UpperTorso", "LowerTorso", "Head", "Torso" }
local function set_noclip(on)
    local ch = character()
    if not ch then return end
    if nc.char ~= ch then nc.char, nc.on, nc.saved, nc.parts, nc.core, nc.scan_t, nc.core_t = ch, false, {}, {}, {}, -99, -99 end
    local now = tick()
    if on then
        if now - nc.scan_t > 0.5 then
            nc.scan_t, nc.core_t = now, now
            nc.parts, nc.core = {}, {}
            for _, d in ipairs(ask(ch, "GetDescendants") or {}) do
                if ask(d, "IsA", "BasePart") then
                    nc.parts[#nc.parts + 1] = d
                    local nm = prop(d, "Name")
                    for _, c in ipairs(CORE) do if nm == c then nc.core[#nc.core + 1] = d end end
                end
            end
            for _, part in ipairs(nc.parts) do
                if nc.saved[part] == nil then nc.saved[part] = prop(part, "CanCollide") end
                if prop(part, "CanCollide") then pcall(function() part.CanCollide = false end) end
            end
        elseif now - nc.core_t > 0.1 then
            nc.core_t = now
            for _, part in ipairs(nc.core) do
                if prop(part, "CanCollide") then pcall(function() part.CanCollide = false end) end
            end
        end
        nc.on = true
    elseif nc.on then
        nc.on = false
        -- The torso and the root part collide in a normal character; "what it was" is not trusted for them, because a
        -- run that was cut off while the collision was off (the script stopped, a restart) leaves it off for the next one.
        for part, was in pairs(nc.saved) do
            local nm = prop(part, "Name")
            if was or nm == "HumanoidRootPart" or nm == "UpperTorso" or nm == "LowerTorso" or nm == "Torso" then
                pcall(function() part.CanCollide = true end)
            end
        end
        nc.saved = {}
    end
end

-- A velocity set is a queued engine call in Calamity now (about 0 ms for the script, measured 2026-11-11; it used to wait
-- for a game frame, 50-160 ms in flight). So it is set on every tick that the velocity changed, and again every 0.25 s.
local perf = { sets = 0, set_s = 0, set_max = 0, ticks = 0, t = tick() }
local function set_velocity(r, v)
    local now = tick()
    if last_v and (v - last_v).Magnitude < 1 and now - last_v_t < 0.25 then return end
    last_v, last_v_t = v, now
    local t0 = tick()
    pcall(function() r.AssemblyLinearVelocity = v end)
    local d = tick() - t0
    perf.sets, perf.set_s = perf.sets + 1, perf.set_s + d
    if d > perf.set_max then perf.set_max = d end
end

-- The Humanoid's state, by name ("Swimming", "Running", "Freefall", "Climbing", ...), asked at most four times a second.
local hstate_name, hstate_t = "?", -99
local function hstate()
    local now = tick()
    if now - hstate_t >= 0.25 then
        hstate_t = now
        local h = humanoid_of(character())
        local s = h and ask(h, "GetState")
        hstate_name = s and tostring(s):gsub("Enum.HumanoidStateType.", "") or "?"
    end
    return hstate_name
end

local function jump_state()
    local h = humanoid_of(character())
    if h then pcall(function() h:ChangeState(Enum.HumanoidStateType.Jumping) end) end
end

-- Collision off is not enough to go DOWN through ground: the Humanoid in Running / Landed finds the floor under its feet
-- and holds the character above it, ignoring the velocity (measured: standing 3.5 studs over the ground for seconds,
-- commanded -60, collision off). In the Physics state it does not look for a floor, so the character sinks through.
-- It is used while travelling or going down, and left again when the character has arrived. CanAttack in the game's
-- CombatUtil does not look at the Humanoid's state, so swinging is not affected.
local function physics_state(on)
    local h = humanoid_of(character())
    if not h then return end
    pcall(function() h:ChangeState(on and Enum.HumanoidStateType.Physics or Enum.HumanoidStateType.Freefall) end)
end

-- Where it is held back: commanded fast, moving slowly for a second. Logged with what is needed to tell why.
local hb = { pos = nil, t = 0, slow_since = nil }

-- Teleporters of Sea 1. Two areas are reached through a plate that moves the character, not by flying:
--   * Underwater City (x about 61,000): the plate on the water at the Whirlpool (workspace.Map.TeleportSpawn.Entrance, 250 x 250
--     studs at x 4,050 z -1,814) moves the character to the city about a second after the touch (measured 2026-11-12); the way
--     out is the plate inside (TeleportSpawn.Exit, x 61,170 z 1,953, leads to x 3,865 z -1,926). Flying straight across went
--     the whole 57,000 studs.
--   * Upper Skylands (y about 5,500, x -8,000 to -5,000, the Shanda and Wysper quests of level 475 and 500, Royal Squad 525):
--     the plate in the Sky temple (workspace.Map.Sky.Entrance, 58 x 61 studs at x -4,208 y 1,090 z -373) leads to
--     Map.SkyArea2.EntrancePoint (x -6,024 y 5,470 z 2,203), and Map.SkyArea2.Exit (x -6,022 z 2,217) leads back to
--     Map.Sky.ExitPoint. The game's own definition of the island (Definitions.Map.DEFINITIONS.LIBRARY.Sea1.SkyArea2) asks for
--     level 450 AND the unlockable "UpperSkylandsAccess", which the server grants by its own rules. Measured 2026-11-13 on a
--     level 479 account that does not have it: standing, walking, jumping and falling onto the plate did nothing for the
--     server (no teleport, no remote event), while flying up to y 5,500 worked.
-- So a hold in another area becomes that area's plate first - and a plate that does not move the character within 4.5 s of
-- being reached is given up for 10 minutes and the old way (flying) is used, so an account without the unlock only loses
-- a few seconds once.
local gate_parts, gate_t = {}, {}
local function gate_pos(parent, name, dy)
    local key = parent .. "." .. name
    local part = gate_parts[key]
    if not (part and prop(part, "Parent")) then
        if tick() - (gate_t[key] or -99) < 5 then return nil end
        gate_t[key] = tick()
        local node = ask(workspace, "FindFirstChild", "Map")
        for _, n in ipairs({ parent, name }) do node = node and ask(node, "FindFirstChild", n) end
        gate_parts[key] = node
        part = node
    end
    local gp = part and prop(part, "Position")
    if gp and gp.X then return Vector3.new(gp.X, gp.Y + (dy or 0), gp.Z) end
end

local PORTALS = {
    uw = {
        sea = 1,
        label = "Underwater City",
        inside = function(p) return p.X > 40000 end,
        enter = { "TeleportSpawn", "Entrance", -1 }, exit = { "TeleportSpawn", "Exit", -1 },
    },
    sky2 = {
        sea = 1,
        label = "the Upper Skylands",
        inside = function(p) return p.Y > 4500 and p.X > -20000 and p.X < 0 end,
        enter = { "Sky", "Entrance", 0 }, exit = { "SkyArea2", "Exit", 0 },
    },
    -- The Ghost Ship (second sea, level 1250: Ship Deckhand / Engineer / Steward / Officer): workspace.Map.GhostShip.Teleport is the part
    -- that moves the character there (reported 2026-11-16: flying to the ship's spawns did not get anywhere, the same as the Skylands and
    -- the Underwater City). Where the ship is was not measured, so the area is recognised by its enemies' spawns (the quest enemies are
    -- there) and by where the character arrives after the plate moved it (learned the first time, `center`). The way out is guessed
    -- as GhostShip.Exit; with no such part the old way (flying) is used.
    ghost = {
        sea = 2,
        label = "the Ghost Ship",
        mobs = { "Ship Deckhand", "Ship Engineer", "Ship Steward", "Ship Officer" },
        center = nil,
        inside = function(p, g)
            if g.center and (p - g.center).Magnitude < 1200 then return true end
            for _, mob in ipairs(g.mobs) do
                for _, sp in ipairs(SPAWNS[mob] or {}) do
                    if (p - sp).Magnitude < 700 then return true end
                end
            end
            return false
        end,
        enter = { "GhostShip", "Teleport", 0 }, exit = { "GhostShip", "Exit", 0 },
    },
}
local function zone_of(p, sea)
    for name, pt in pairs(PORTALS) do if pt.sea == sea and pt.inside(p, pt) then return name end end
    return "main"
end

-- "Break the clouds first!": the Sky temple plate is closed until the clouds on its floor are broken (found 2026-11-13: the message
-- shows when the plate is touched). They are the 6 MeshParts named "cloud" in workspace.Map.Sky within 40 studs of the plate, all
-- tagged M1HitRegistry, so the remote attack breaks them like any hit (RegisterAttack, then RegisterHit with the cloud part): about
-- 6 swings each, 0.5 s, and they fade (Transparency 0.98). The character stays on the plate, all six are in reach from there.
local CLOUDS = { active = false, list = {}, i = 1, t = 0, done_t = -99 }
local function cloud_list(center)
    local out = {}
    local sky = ask(workspace, "FindFirstChild", "Map")
    sky = sky and ask(sky, "FindFirstChild", "Sky")
    for _, d in ipairs(sky and ask(sky, "GetDescendants") or {}) do
        if prop(d, "Name") == "cloud" and ask(d, "IsA", "BasePart") then
            local p = prop(d, "Position")
            if p and p.X and (p - center).Magnitude < 60 then out[#out + 1] = d end
        end
    end
    return out
end
local function cloud_gone(c)
    local tr = prop(c, "Transparency")
    return not prop(c, "Parent") or (type(tr) == "number" and tr > 0.9)
end
local portal_state = {}       -- "<area>.<enter|exit>" -> { at = when the plate was reached, blocked = until when it is given up }
local function via_portals(pos, hold)
    local cs = current_sea()
    local sea = cs == "Sea1" and 1 or cs == "Sea2" and 2 or (cs == nil and (game.PlaceId == 2753915549 and 1 or game.PlaceId == 4442272183 and 2)) or nil
    if not sea then return hold end
    if sea == 2 then
        -- learn where the Ghost Ship plate leads: the character stood on it a moment ago and is far away now
        local gg = gate_pos("GhostShip", "Teleport", 0)
        local last = portal_state.last_pos
        if gg and last and (last - gg).Magnitude < 60 and (pos - last).Magnitude > 800 and not PORTALS.ghost.center then
            PORTALS.ghost.center = pos
            log(string.format("the Ghost Ship plate moved the character to (%.0f, %.0f, %.0f)", pos.X, pos.Y, pos.Z))
        end
        portal_state.last_pos = pos
    end
    local from, to = zone_of(pos, sea), zone_of(hold, sea)
    if from == to then return hold end
    local area, dir = to, "enter"
    if from ~= "main" then area, dir = from, "exit" end                  -- out of the area first, then in
    local pt = PORTALS[area]
    local key = area .. "." .. dir
    local st = portal_state[key]
    if not st then st = {}; portal_state[key] = st end
    local now = tick()
    if st.blocked and now < st.blocked then return hold end
    local spec = pt[dir]
    local g = gate_pos(spec[1], spec[2], spec[3])
    if not g then return hold end
    -- reached the plate and still here after 4.5 s: it does not work for this account, fly instead for a while. The Sky temple
    -- first gets its clouds broken once (after 2 s on the plate), then the 4.5 s start again.
    if Vector3.new(g.X - pos.X, 0, g.Z - pos.Z).Magnitude < 15 and math.abs(g.Y - pos.Y) < 25 then
        st.at = st.at or now
        if CLOUDS.active then st.at = now end                                  -- waiting for the clouds, not for the plate
        if area == "sky2" and dir == "enter" and not st.clouds_tried and not CLOUDS.active and now - st.at > 2 then
            st.clouds_tried = true
            CLOUDS.list = cloud_list(g)
            CLOUDS.i, CLOUDS.t, CLOUDS.active = 1, tick(), #CLOUDS.list > 0
            log(string.format("Sky temple: %d clouds on the plate - breaking them", #CLOUDS.list))
            st.at = now
        end
        if now - st.at > 4.5 then
            st.blocked, st.at = now + 600, nil
            log(string.format("the plate %s %s did not move the character - flying instead for 10 minutes", dir == "enter" and "into" or "out of", pt.label))
            return hold
        end
    else
        st.at = nil
    end
    say("portal_" .. key, dir == "enter" and ("going through the teleporter into " .. pt.label .. " first") or ("leaving " .. pt.label .. " through its exit first"))
    return g
end

local function mover()
    local r = my_root()
    local hold = S.hold
    if not (r and hold) then last_pos, last_v = nil, nil; return end
    local pos = prop(r, "Position")
    if not pos then return end
    hold = via_portals(pos, hold)
    if isteleporting() then return end
    local now = tick()
    local e = hold - pos
    local horiz = Vector3.new(e.X, 0, e.Z).Magnitude

    set_noclip(true)

    -- In the water the Humanoid swims and ignores velocity (measured). The way out is the Humanoid's own
    -- Jumping state, then velocity - the moment it is swimming and has somewhere to go, not after a stall.
    if horiz > 20 and hstate() == "Swimming" and now - (S.jump_t or 0) > 0.6 then
        S.jump_t = now
        jump_state()
        last_v = nil
    end

    -- stalled although it should be moving: a Jumping state first, a short hop up if that was not enough
    if not last_pos or (pos - last_pos).Magnitude > 3 or e.Magnitude < 20 then
        last_pos, last_move_t = pos, now
    elseif now - last_move_t > 1.2 then
        last_pos, last_move_t, last_v = pos, now, nil
        if now - (S.stall_t or -99) > 5 then
            S.stall_t = now
            say("unstick", string.format("stalled at (%.0f, %.0f, %.0f) in state %s - jumping out", pos.X, pos.Y, pos.Z, hstate()))
            jump_state()
        else
            S.stall_t = now
            say("unstick", string.format("stalled again at (%.0f, %.0f, %.0f) in state %s - hopping up", pos.X, pos.Y, pos.Z, hstate()))
            teleport(Vector3.new(pos.X, pos.Y + 60, pos.Z))
        end
        return
    end

    local sp = CFG.SPEED
    local v

    -- Physics state: on while travelling (far away, or well above the hold), off at the target; re-asserted every
    -- other frame while on, since the game flips the state back (Running, Jumping) when the character touches something
    local dyh = pos.Y - hold.Y
    local want
    if S.phys then want = not (horiz < 25 and dyh < 8) else want = horiz > 40 or dyh > 12 end
    if want then
        if not S.phys or now - (S.phys_t or 0) > 0.034 then S.phys, S.phys_t = true, now; physics_state(true) end
    elseif S.phys then
        S.phys = false
        physics_state(false)
    end

    -- diagnostics: ticks and set time every 10 s, and a log line when a fast flight is held back
    perf.ticks = perf.ticks + 1
    if now - perf.t >= 10 then
        say("perf", string.format("mover %.0f ticks/s, %d velocity sets (avg %.0f ms, max %.0f ms)", perf.ticks / (now - perf.t),
            perf.sets, perf.sets > 0 and perf.set_s / perf.sets * 1000 or 0, perf.set_max * 1000))
        perf.sets, perf.set_s, perf.set_max, perf.ticks, perf.t = 0, 0, 0, 0, now
    end
    if not hb.pos or now - hb.t >= 0.5 then
        if hb.pos and horiz > 120 and last_v and last_v.Magnitude > 80 then
            local moved = (pos - hb.pos).Magnitude / (now - hb.t)
            if moved < last_v.Magnitude * 0.4 then
                hb.slow_since = hb.slow_since or now
                if now - hb.slow_since >= 1 and now - (hb.logged or 0) >= 3 then
                    hb.logged = now
                    local age = select(2, pcall(gethiddenproperty, r, "ReceiveAge"))
                    local own = select(2, pcall(isnetworkowner, r))
                    say("held", string.format("held back at (%.0f, %.0f, %.0f): moving %.0f studs/s of %.0f, state %s, owner %s (age %s), torso collides %s, noclip %s",
                        pos.X, pos.Y, pos.Z, moved, last_v.Magnitude, hstate(), tostring(own), tostring(age), tostring(prop(r, "CanCollide")), tostring(nc.on)))
                end
            else
                hb.slow_since = nil
            end
        end
        hb.pos, hb.t = pos, now
    end

    if horiz > 50 then
        -- Cruising height is CRUISE_OVER above the TARGET, not a height over the sea: on a high island the
        -- target is high too, and a fixed height would have sent the character down into the hill. Far
        -- below the cruising height it climbs first (little sideways speed), then flies level.
        local cruise_y = hold.Y + CFG.CRUISE_OVER
        local dir = Vector3.new(e.X, 0, e.Z).Unit
        local side = (pos.Y < cruise_y - 25) and 0.3 or 1
        v = Vector3.new(dir.X * sp * side, clamp((cruise_y - pos.Y) * 3, -sp, sp), dir.Z * sp * side)
    else
        v = e * 6                                                               -- close: P-control onto the hold
        if v.Magnitude > sp then v = v.Unit * sp end
    end
    set_velocity(r, v)
end

-- Swings only while the character is over an enemy: sideways within REACH_H of it, and above it by at most
-- HOVER + 8. Not on the way, not beside it.
local function above_target()
    local m, r = S.target, my_root()
    if not (m and r) then return false end
    local tr = ask(m, "FindFirstChild", "HumanoidRootPart")
    local a, b = prop(r, "Position"), tr and prop(tr, "Position")
    if not (a and b and a.X and b.X) then return false end
    local side = Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
    local dy = a.Y - b.Y
    return side <= CFG.REACH_H and dy >= 1 and dy <= CFG.HOVER + 8
end

-- How the game swings (read from its MovesetClientRunner / CombatController, 2026-11-11): the tool's own Activated event
-- runs the whole M1 - RegisterAttack, its hit test, RegisterHit with the game's session token. So nothing is faked here:
-- when Calamity can call Tool:Activate() (it cannot yet: the method reads nil) the swing is that call, no mouse and no
-- Roblox window needed; until then the swings are sent to the server (remote_swing below), with the mouse as the fallback.
local function activate_swing(tool)
    local ok, f = pcall(function() return tool.Activate end)
    if not (ok and type(f) == "function") then return false end
    return pcall(function() tool:Activate() end)
end

-- Remote attack (always on in the level farm). Protocol read from the game's CombatUtil and confirmed live with Madium
-- (2026-11-12, Desert Officers):
--   RE/RegisterHit:FireServer(token)                              once: the session token is whatever string the client
--                                                                 announces (the game builds its own from the UserId and a
--                                                                 coroutine address) - our own is accepted, and the game's
--                                                                 real M1 keeps working next to it
--   RE/RegisterAttack:FireServer(0.5, combo)                      the swing, combo 1..4 (the game sends 0.5, 0.5, 0.5, 1)
--   RE/RegisterHit:FireServer(head, {}, nil, token)               the hit on one enemy part
-- Measured: 3 s at 500 ms = 300 damage, at 250 ms = 351, at 100 ms = 451; at 30 ms 0 damage (the server drops a flood), so
-- the delay is 80 ms and nothing may send swings faster than that: every send goes through remote_fire, which keeps the
-- time. A hit report alone, or a hit without the swing before it, does nothing. The server counts a hit from a character
-- within roughly 70 studs of the enemy (the farm hovers 8 above it); the enemy's own Head is the hit part, no bigger hitbox is
-- needed. Listing the same enemy again in the report adds nothing, and client-side moves of an enemy do not reach the server.
-- Every start checks it: after REMOTE_CHECK_N sends the enemy must have lost health, if not the remote swings are given up
-- with a log line and the mouse swings take over.
--
-- Kill aura: every enemy within CFG.AURA_RANGE of the character is hit with the same remote attack - IN ONE REPORT. The game's own M1 sends
--   RE/RegisterHit:FireServer(mainPart, { { rig2, part2 }, { rig3, part3 } ... }, nil, token)
-- and the server takes every entry of the list. Measured live 2026-11-29 (Sea 3, two Serpent Hunters of 24,850 HP next to the character, nothing
-- else hitting them: 3 s of no swings = 0 damage): 12 swings with an empty list took 11,632 from the main enemy and 0 from the second; 12 swings with
-- the second one in the list took 13,217 from the main and 13,959 from the second. So the second enemy is hit as hard as the main one, without the
-- Buddha form. (The earlier belief "one enemy per swing unless Buddha", from CombatUtil.CanCharacterMeleeAoe, is only the game's own CLIENT limit;
-- the older script also sent separate reports, one per enemy, which the server answered with one hit only.) How many entries the server takes at
-- most is not known (the game's own cap with Buddha is 10, used here); if the extra enemies stop losing health the aura falls back to one enemy
-- per swing in turns and says so in the log.
local AURA = { list = {}, heads = {}, roots = setmetatable({}, { __mode = "k" }), rot = 0, turn = 0, cap = 0, cap_t = -99 }
local REMOTE = { token = nil, last = -99, combo = 0, sends = 0, hp0 = nil, mob = nil, state = "unknown" }
local REMOTE_CHECK_N = 10

-- Send log (2026-11-14, the stall hunt): the last swings and the monitor's checks, so a stall can be read afterwards instead of
-- guessed at. Entries are raw (resolved only when read, every 2 s or at a stall) so a send costs nothing extra.
local function fl(v) return type(v) == "number" and string.format("%.0f", v) or tostring(v) end
local function ring_add(e)
    local rg = REMOTE.ring
    if not rg then rg = {}; REMOTE.ring = rg end
    rg[#rg + 1] = e
    if #rg > 24 then table.remove(rg, 1) end
end
local function ring_lines(n)
    local rg, out = REMOTE.ring or {}, {}
    local t0 = tick()
    for i = math.max(1, #rg - n + 1), #rg do
        local e = rg[i]
        local txt = e.s
        if not txt then
            local par = e.head and prop(e.head, "Parent")
            local nm = par and prop(par, "Name")
            txt = string.format("send %s x%d combo %s token ...%s", nm and tostring(nm) or "HEAD HAS NO PARENT", e.n or 1, tostring(e.c), tostring(e.tk):sub(-4))
        end
        out[#out + 1] = string.format("-%.1fs %s", t0 - e.t, txt)
    end
    return out
end
local function remote_reset()
    REMOTE.token, REMOTE.sends, REMOTE.hp0, REMOTE.mob, REMOTE.state = nil, 0, nil, nil, "unknown"
end

local net_cache = {}
local function remote_net()
    local ra, rh = net_cache.ra, net_cache.rh
    if ra and rh and prop(ra, "Parent") and prop(rh, "Parent") then return ra, rh end
    local net = ask(RS, "FindFirstChild", "Modules")
    net = net and ask(net, "FindFirstChild", "Net")
    ra = net and ask(net, "FindFirstChild", "RE/RegisterAttack")
    rh = net and ask(net, "FindFirstChild", "RE/RegisterHit")
    net_cache.ra, net_cache.rh = ra, rh
    if ra and rh then return ra, rh end
end

-- the hit part of an enemy: its Head, the root part when it has none (looked up once per enemy)
local function hit_part(m)
    -- Found 2026-11-14 with the send log: instances are integers here, so a respawned enemy can get the address of a dead one and
    -- the cached head was a stale handle ("Parent" still read something, but not this model; its Position was 1759 studs away) - the
    -- swings went to nothing, and the monitor never noticed because that "enemy" was out of reach. The cache is only used while
    -- the head's parent IS this model.
    local h = AURA.heads[m]
    if h and prop(h, "Parent") == m then return h end
    h = ask(m, "FindFirstChild", "Head") or ask(m, "FindFirstChild", "HumanoidRootPart")
    AURA.heads[m] = h
    return h
end

local function hp_of(m)
    local h = m and ask(m, "FindFirstChildOfClass", "Humanoid")
    return h and prop(h, "Health")
end

-- what the farm believes about its target, for the debug state: the model, its health, the distance, whether it is still in the world,
-- and whether it is the nearest enemy of its kind (a target that is not the one under us would explain swings that land on nothing)
local function target_info()
    local m = S.target
    if not m then return "no target" end
    local par = prop(m, "Parent")
    local rp = ask(m, "FindFirstChild", "HumanoidRootPart")
    local p = rp and prop(rp, "Position")
    local r = my_root()
    local q = r and prop(r, "Position")
    local d = (p and q and p.X and q.X) and (p - q).Magnitude
    local near = ""
    if q and q.X then
        local list = live_enemies(prop(m, "Name"), q)
        near = list[1] and (list[1].model == m and " nearest of its kind" or string.format(" NOT the nearest (nearest is %s away)", fl(list[1].d))) or " (no live one of its kind)"
    end
    return string.format("%s hp=%s d=%s in world=%s%s", tostring(prop(m, "Name")), fl(hp_of(m)), d and fl(d) or "?", tostring(par ~= nil), near)
end

local DEAD = { n = 0, on = false }

-- Virtual remotes (found 2026-11-30 on a fresh account where every swing did nothing): for some accounts the game's Net module does not
-- fire RE/RegisterHit directly. Net:RemoteEvent("RegisterHit", true) returns a wrapper whose FireServer sends instead, through a hidden
-- dispatcher RemoteEvent (it has the attribute "Id" and moves between ReplicatedStorage.Util / Remotes / Assets / Common / FX, so its name
-- and place keep changing):
--     dispatcher:FireServer(name, id, ...)
--     name = "RE/RegisterHit" with every byte xor-ed by floor(workspace:GetServerTimeNow() / 10 % 10) + 1   (Net.netutil)
--     id   = bit32.bxor(dispatcher:GetAttribute("Id") + 909090, seed * 2)       seed = Net.seed:InvokeServer() (a string like "-7897708")
--     ...  = the arguments RegisterHit would have got: (part, others, nil, token), and the token alone first
-- The server only counts the hit that way for those accounts (direct RegisterHit does nothing there); RegisterAttack stays direct.
-- Live test on the alt: 12 swings through this route took a Bandit from 100 to 56.5 HP, the same swings direct took nothing. The game's own
-- module cannot be required from here (Calamity's environment lacks RunService:IsServer), so it is rebuilt.
-- Which route an account needs is learned: the first failed check switches to the other one (REMOTE.route, kept across resets).
local VR = { key = nil, busy = false, d = nil, d_t = -99 }
function VR.find()
    local _, rh = remote_net()
    local net = rh and prop(rh, "Parent")
    local places = { net }
    for _, n in ipairs({ "Util", "Remotes", "Assets", "Common", "FX" }) do places[#places + 1] = ask(RS, "FindFirstChild", n) end
    for _, p in ipairs(places) do
        for _, c in ipairs(p and ask(p, "GetChildren") or {}) do
            -- the dispatcher's name is only digits ("252", "405", "387"): cheap name test first, the attribute only for those
            local nm = prop(c, "Name")
            if type(nm) == "string" and nm:match("^%d+$") and ask(c, "GetAttribute", "Id") ~= nil then return c end
        end
    end
end
-- the scan reads a few hundred instances, and every read costs Calamity time (a scan inside the swing loop stalled it, seen 2026-11-30),
-- so it runs in its own task and the swing loop only uses the cached dispatcher
function VR.refresh()
    if VR.scan_busy or tick() - (VR.req_t or -99) < 1 then return end
    VR.scan_busy, VR.req_t = true, tick()
    spawn(function()
        local d = VR.find()
        if d then VR.d = d end
        VR.d_t, VR.scan_busy = tick(), false
    end)
end
function VR.getkey()
    if VR.key or VR.busy then return end
    VR.busy = true
    spawn(function()
        local _, rh = remote_net()
        local net = rh and prop(rh, "Parent")
        local sd = net and ask(net, "FindFirstChild", "seed")
        local ok, s = pcall(function() return sd:InvokeServer() end)
        local n = ok and tonumber(s)
        if n then VR.key = n * 2 else say("vr_key", "remote attack: the virtual route could not read the seed (" .. tostring(s) .. ")") end
        VR.busy = false
    end)
end
-- sends RegisterHit through the dispatcher; false when it cannot yet (no key / no dispatcher)
function VR.fire(...)
    local d = VR.d
    if not (d and prop(d, "Parent")) then d, VR.d = nil, nil end
    if not d or tick() - VR.d_t > 10 then VR.refresh() end
    if not VR.key then VR.getkey() end
    if not (d and VR.key) then return false end
    local id = ask(d, "GetAttribute", "Id")
    if type(id) ~= "number" then VR.d = nil; return false end
    local k = math.floor(workspace:GetServerTimeNow() / 10 % 10) + 1
    local name, o = "RE/RegisterHit", {}
    for i = 1, #name do o[i] = string.char(bit32.bxor(name:byte(i), k)) end
    local a = table.pack(...)
    local ok, e = pcall(function() d:FireServer(table.concat(o), bit32.bxor(id + 909090, VR.key), table.unpack(a, 1, a.n)) end)
    if not ok then say("vr_err", "remote attack: the virtual RegisterHit failed - " .. tostring(e)); return false end
    return true
end
-- one RegisterHit by the route the account needs
function VR.send(rh, ...)
    if REMOTE.route == "virtual" then return VR.fire(...) end
    rh:FireServer(...)
    return true
end

-- Every send: one swing and a hit on each of the heads (the first is the main one). Returns handled, sent: handled is true
-- when the remote attack took the tick (also when it is not due yet), sent when a swing really went out.
local function remote_fire(heads)
    local ra, rh = remote_net()
    if not (ra and rh) then return false, false end
    local now = tick()
    if now - REMOTE.last < (REMOTE.ms or CFG.REMOTE_MS) / 1000 then return true, false end
    REMOTE.last = now
    -- a respawned character is a new session for the server: the token is announced again
    local ch = character()
    if REMOTE.char ~= ch then REMOTE.char, REMOTE.token = ch, nil end
    -- Seen 2026-11-13 (three times, after 10 to 30 minutes of farming): the swings kept going out with an old token and did no
    -- damage at all, while the same swings with a fresh token from outside killed the enemy in 2 s - so the server drops a token
    -- after a while (how is not known). A new token is announced every 20 s, a swing lost that way costs at most that.
    if REMOTE.token and now - (REMOTE.tok_t or 0) > 20 then REMOTE.token = nil end
    if not REMOTE.token then
        -- the game's own tokens are 8 hex characters (seen 2026-11-30: "041508be"); a fresh account may check the format
        REMOTE.token = string.format("%04x%04x", math.random(0, 65535), math.random(0, 65535))
        REMOTE.tok_t = now
        ring_add({ t = now, s = "handshake " .. REMOTE.token .. " route " .. tostring(REMOTE.route or "direct") })
        if REMOTE.route == "virtual" and not VR.key then
            VR.getkey()                               -- the seed is asked for first (it yields), the handshake follows on the next tick
            REMOTE.token = nil
            return true, false
        end
        local okh, eh = pcall(function() return VR.send(rh, REMOTE.token) end)
        if not okh then say("remote_err_h", "remote attack: the token handshake failed - " .. tostring(eh)) end
        if okh and eh == false then REMOTE.token = nil end                    -- not sent (virtual route not ready): announced again next tick
        return true, false
    end
    REMOTE.combo = REMOTE.combo % 4 + 1
    local c, tk = REMOTE.combo, REMOTE.token
    local oka, ea = pcall(function() ra:FireServer(c == 4 and 1 or 0.5, c) end)
    if not oka then say("remote_err_a", "remote attack: RegisterAttack failed - " .. tostring(ea)) end
    -- one report: the first head and the others as { rig, part } pairs (what the game's own CombatUtil sends)
    -- On the virtual route the extra enemies are left out (measured 2026-11-30 on the alt: a report with extra enemies in it did NOTHING
    -- to the main target while they were out of reach, the same swings with the main target alone took 64 of its 100 health in 12 swings,
    -- and the extras that were brought next to the character took nothing either). One target per swing there.
    local extras = {}
    for i = 2, (REMOTE.route == "virtual") and 0 or #heads do
        local m = prop(heads[i], "Parent")
        if m then extras[#extras + 1] = { m, heads[i] } end
    end
    local okr, er = pcall(function() return VR.send(rh, heads[1], extras, nil, tk) end)
    if not okr then say("remote_err_r", "remote attack: RegisterHit failed - " .. tostring(er)) end
    if okr and er == false then return true, false end                    -- the virtual route is not ready yet (no dispatcher / seed): not a swing
    REMOTE.sends = REMOTE.sends + 1
    REMOTE.total = (REMOTE.total or 0) + 1
    ring_add({ t = now, head = heads[1], n = #heads, tk = tk, c = c })
    return true, true
end

-- how many enemies one swing hits (see above): 10, or 1 when the extra enemies were seen not to lose health (AURA.fail)
local function aura_cap()
    local cap = AURA.fail and 1 or 10
    if cap ~= AURA.cap then
        AURA.cap = cap
        log(cap == 1 and "kill aura: one enemy per swing - the swings take turns between the enemies in range"
            or "kill aura: up to 10 enemies per swing")
    end
    return AURA.cap
end

-- the enemies of the aura around the character, nearest first. A pass over workspace.Enemies, so it has its own loop; the root
-- parts are remembered, a pass is then one read per enemy.
local function aura_scan()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not (pos and pos.X) then AURA.list = {}; return end
    local out = {}
    local range = math.min(CFG.AURA_RANGE, 50)                           -- the server counts nothing from further than about 50 studs
    local f = enemies_folder()
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        local rp = AURA.roots[m]
        if rp and prop(rp, "Parent") ~= m then rp = nil end            -- a stale handle of a dead enemy (see hit_part)
        local p = rp and prop(rp, "Position")
        if not (p and p.X) then
            rp = ask(m, "FindFirstChild", "HumanoidRootPart")
            AURA.roots[m] = rp
            p = rp and prop(rp, "Position")
        end
        if p and p.X then
            local d = (p - pos).Magnitude
            if d <= range then
                local hp = hp_of(m)
                local head = type(hp) == "number" and hp > 0 and hit_part(m)
                if head then out[#out + 1] = { model = m, head = head, d = d } end
            end
        end
    end
    table.sort(out, function(a, b) return a.d < b.d end)
    AURA.list = out
end

-- the aura's enemies other than the farm's own target
local function aura_extra(exclude)
    local out = {}
    if not (CFG.AURA or S.mode == "raid" or (CFG.BRING and S.farm)) then return out end      -- Auto Raid and the brought enemies are hit all at once as well
    for _, e in ipairs(AURA.list) do
        if e.model ~= exclude then out[#out + 1] = e end
    end
    return out
end

-- Bring enemies. Measured live 2026-11-29 (Sea 3, calamity-lua lua_exec): every enemy reads isnetworkowner = true for the character, and an enemy's
-- root part set to a spot in front of the character stays there; the server counts the hits on it at once (10 swings = 11,632 damage, the same as an
-- enemy that stood there). A jump from up to about 190 studs held for the enemies tried in the open world, but the user's raid showed that one jump of more
-- than about 50 studs is sent back (rubber-band) - so an enemy is moved in HOPS of at most CFG.BRING_HOP studs per tick, in the direction of the spot
-- (measured: hops of 45 studs / 60 ms brought a Skull Slayer from 108 studs to 4 in 0.2 s), with its velocity set to 0 every time (without that the
-- enemy's own walking undid the hops: 3 and 6 stud steps did not move it at all). A plain velocity (AssemblyLinearVelocity towards the spot, 220 studs/s)
-- was tried first and did NOT move the enemy (the velocity read back, the position did not). The heap is one hover height BELOW the character, where the
-- melee enemies cannot reach it. Only while the farm runs and only the enemies the mode is about: all of them in a raid, the quest's kind in the level farm.
local function bring_tick()
    if not (CFG.BRING and S.farm) then return end
    local mode = S.mode
    local want
    if mode == "raid" then want = true
    elseif mode == "dough" then want = true
    elseif mode == "level" and S.quest and S.quest.mob then want = S.quest.mob
    else return end
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not (pos and pos.X) then return end
    local center = pos - Vector3.new(0, CFG.HOVER, 0)
    local f = enemies_folder()
    local n = 0
    local zero = Vector3.new(0, 0, 0)
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        if n >= 40 then break end
        if (want == true or prop(m, "Name") == want) and enemy_alive(m) then
            local rp = AURA.roots[m]
            if rp and prop(rp, "Parent") ~= m then rp = nil end          -- a stale handle (see hit_part)
            if not rp then
                rp = ask(m, "FindFirstChild", "HumanoidRootPart")
                AURA.roots[m] = rp
            end
            local cf = rp and prop(rp, "CFrame")
            local p = cf and cf.Position
            if p and p.X and (p - pos).Magnitude < CFG.BRING_RANGE then
                n = n + 1
                -- a small ring, so they do not sit inside each other
                local a = n * 2.4
                local rad = math.min(2 + n * 0.5, 9)
                local spot = center + Vector3.new(math.cos(a) * rad, 0, math.sin(a) * rad)
                local d = spot - p
                local dist = d.Magnitude
                if dist > 1.5 then
                    local np = dist <= CFG.BRING_HOP and spot or (p + d.Unit * CFG.BRING_HOP)
                    pcall(function() rp.CFrame = CFrame.new(np) * cf.Rotation end)
                end
                pcall(function() rp.AssemblyLinearVelocity = zero end)
            end
        end
    end
    if n > 0 and not AURA.bring_said then
        AURA.bring_said = true
        log(string.format("bring enemies: %d enemies are being held under the character", n))
    end
end

local function remote_swing()
    -- a remote attack given up (no damage) is tried again after 8 s with a new token: the first check can fail for reasons that
    -- pass (the target was out of the server's reach for a moment, a stale token after a respawn)
    if REMOTE.state == "broken" then
        if tick() - (REMOTE.broken_t or 0) < 8 then return false end
        remote_reset()
        -- Seen 2026-11-30 on a fresh account / a slower PC: 80 ms swings did no damage three times in a row (the server drops swings that
        -- arrive bunched up, and a laggy link bunches them). Each retry is slower: 80 -> 160 -> 250 -> 400 ms, then round again.
        REMOTE.try = (REMOTE.try or 0) + 1
        local steps = { 80, 160, 250, 400 }
        REMOTE.ms = steps[(REMOTE.try % #steps) + 1]
        -- every retry also tries the other route (direct / virtual, see remote_fire), the key may have changed as well
        REMOTE.route = (REMOTE.route == "virtual") and "direct" or "virtual"
        VR.key = nil
        log("remote attack: trying it again, swings every " .. REMOTE.ms .. " ms, route " .. REMOTE.route)
        if REMOTE.try % #steps == 0 then REMOTE.ms = nil end
        local lines = ring_lines(6)
        if #lines > 0 then log("send log: " .. table.concat(lines, " | ")) end
    end
    local m = S.target
    if not fighting() or not m then return false end
    local head = hit_part(m)
    if not head then return false end
    local heads = { head }
    local extra = aura_extra(m)
    if #extra > 0 then
        local cap = aura_cap()
        if cap == 1 then
            -- one enemy per swing: the farm's target, and in between the aura's enemies in turn
            AURA.turn = AURA.turn + 1
            if AURA.turn % 2 == 0 then
                AURA.rot = AURA.rot % #extra + 1
                heads = { extra[AURA.rot].head }
            end
        else
            for i = 1, math.min(#extra, cap - 1) do heads[#heads + 1] = extra[(AURA.rot + i - 1) % #extra + 1].head end
            AURA.rot = AURA.rot % #extra + 1
        end
    end
    local hp = nil
    if REMOTE.state ~= "works" then
        hp = hp_of(m)
        if REMOTE.mob ~= m then REMOTE.mob, REMOTE.hp0, REMOTE.sends = m, hp, 0 end
    end
    local handled, sent = remote_fire(heads)
    if not handled then return false end
    if sent and #heads > 1 and REMOTE.state == "works" then
        -- an extra enemy of the report within reach must lose health: every 12th multi swing its health is compared with the last look
        AURA.mn = (AURA.mn or 0) + 1
        local ex = prop(heads[2], "Parent")
        if AURA.mn % 12 == 1 then
            AURA.chk_m, AURA.chk_hp = ex, ex and hp_of(ex)
        elseif AURA.mn % 12 == 0 and AURA.chk_m and AURA.chk_m == ex then
            local now_hp = hp_of(ex)
            local hr = my_root()
            local a1, b1 = hr and prop(hr, "Position"), prop(heads[2], "Position")
            local reach = a1 and b1 and a1.X and b1.X and (a1 - b1).Magnitude < 60
            if reach and type(now_hp) == "number" and now_hp > 0 and type(AURA.chk_hp) == "number" and now_hp >= AURA.chk_hp then
                AURA.bad = (AURA.bad or 0) + 1
                if AURA.bad >= 3 then AURA.fail = true; log("kill aura: the extra enemies of a swing did not lose health three times - one enemy per swing from now on") end
            else
                AURA.bad = 0
            end
        end
    end
    -- Once it works it is still watched: every 6th swing the target's health is compared with the last look. Three looks in a row
    -- (about 1.5 s) without any loss, with the enemy in reach and the first target of the swing, mean the server stopped counting
    -- (a stale token, a flood drop) - the token is announced again (at most every 5 s).
    if sent and REMOTE.state == "works" and heads[1] == head then
        REMOTE.mon_n = (REMOTE.mon_n or 0) + 1
        if REMOTE.mon_n % 6 == 0 then
            local hp_now = hp_of(m)
            local r = my_root()
            local a, b = r and prop(r, "Position"), prop(head, "Position")
            local reach = (a and b and a.X and b.X) and (a - b).Magnitude < 60
            if not reach then
                AURA.heads[m] = nil
                REMOTE.far_heads = (REMOTE.far_heads or 0) + 1
                if REMOTE.far_heads <= 3 or REMOTE.far_heads % 50 == 0 then
                    log(string.format("remote attack: the head being hit is %s studs away although the farm is next to the target - the head handle was stale, looked up again (%d times)",
                        (a and b and a.X and b.X) and fl((a - b).Magnitude) or "?", REMOTE.far_heads))
                end
            end
            ring_add({ t = tick(), s = string.format("CHECK hp %s (last %s) d=%s same enemy=%s stall=%d remote=%s", fl(hp_now), fl(REMOTE.mon_hp),
                (a and b and a.X and b.X) and fl((a - b).Magnitude) or "?", tostring(REMOTE.mon_m == m), REMOTE.mon_stall or 0, tostring(REMOTE.state)) })
            if type(hp_now) == "number" and hp_now > 0 and reach and REMOTE.mon_m == m and type(REMOTE.mon_hp) == "number" and hp_now >= REMOTE.mon_hp then
                REMOTE.mon_stall = (REMOTE.mon_stall or 0) + 1
            else
                REMOTE.mon_stall = 0
            end
            REMOTE.mon_m, REMOTE.mon_hp = m, hp_now
            if (REMOTE.mon_stall or 0) >= 3 and tick() - (REMOTE.renew_t or -99) > 5 then
                REMOTE.mon_stall, REMOTE.renew_t, REMOTE.token = 0, tick(), nil
                REMOTE.renewals = (REMOTE.renewals or 0) + 1
                log("remote attack: the enemy stopped losing health - the token is announced again")
                log("send log: " .. table.concat(ring_lines(8), " | "))
                -- a new token did not bring it back twice in a row: the swings go through the game's own M1 for 8 s
                if REMOTE.renewals >= 2 then
                    REMOTE.renewals = 0
                    REMOTE.state, REMOTE.broken_t = "broken", tick()
                    log("remote attack: still no damage - the swings use the game's own attack for 8 s")
                end
            elseif REMOTE.mon_stall == 0 then
                REMOTE.renewals = 0
            end
        end
    end
    -- (only judged while the enemy is within the server's reach, about 70 studs: further away no damage is expected)
    local near = true
    if sent and REMOTE.state ~= "works" and REMOTE.sends >= REMOTE_CHECK_N then
        local r = my_root()
        local a, b = r and prop(r, "Position"), prop(head, "Position")
        near = (a and b and a.X and b.X) and (a - b).Magnitude < 60 or false
        if not near then REMOTE.sends = 0 end
    end
    if sent and near and REMOTE.state ~= "works" and REMOTE.sends >= REMOTE_CHECK_N and type(hp) == "number" and type(REMOTE.hp0) == "number" then
        if hp < REMOTE.hp0 then
            REMOTE.state = "works"
            REMOTE.route_tried = nil
            log("remote attack: works (the enemy lost health), route " .. tostring(REMOTE.route or "direct") .. ", " .. tostring(REMOTE.ms or CFG.REMOTE_MS) .. " ms per swing")
        elseif hp > 0 and not REMOTE.route_tried then
            -- the first failed check: this account may be one whose RegisterHit goes through the virtual dispatcher (see VR) - the other
            -- route is tried at once, without the 8 s wait
            REMOTE.route_tried = true
            local was = REMOTE.route or "direct"
            REMOTE.route = (was == "virtual") and "direct" or "virtual"
            log("remote attack: no damage by the " .. was .. " route - trying the " .. REMOTE.route .. " route")
            remote_reset()
            return true
        elseif hp > 0 then
            REMOTE.state, REMOTE.broken_t = "broken", tick()
            log("remote attack: no damage after " .. REMOTE.sends .. " sends - the swings use the mouse for 8 s, then it is tried again")
            return false
        end
    end
    return true
end

-- The aura on its own: when the farm is not swinging (off, travelling, another mode) this sends the swings. While the farm
-- swings, remote_swing carries the aura's hits and this stays out of the way (two senders would cut the 80 ms apart).
local function aura_tick()
    if not CFG.AURA then return end
    if not REMOTE.token then remote_fire({}); return end                  -- the token handshake is done before the first enemy
    if S.farm and fighting() and S.attack and S.target and REMOTE.state ~= "broken" then return end
    local list = AURA.list
    if #list == 0 then return end
    if not melee_equipped() then equip_melee(); return end
    local cap = aura_cap()
    local heads = {}
    for i = 1, math.min(#list, cap) do heads[i] = list[(AURA.rot + i - 1) % #list + 1].head end
    AURA.rot = AURA.rot % #list + 1
    remote_fire(heads)
end

-- The range as a sphere: a Part (Ball) with the ForceField material around the character, as big as the range. Named, so a
-- sphere left behind by a script that was stopped is found and removed at the next start.
-- Mode "weld": the sphere is welded to the character's root part (a WeldConstraint, massless, no collision), so the engine moves
-- it with the character and nothing is written per frame. Measured 2026-11-13 (Calamity writes Part0 and Part1 now), and what
-- matters, in this order:
--   * a CFrame written to a part that is not parented yet is dropped: Parent first, flush, then position it;
--   * the sphere is anchored only while it is positioned and is unanchored BEFORE the weld exists. An anchored part welded to
--     the character anchors the whole character (it froze in the first try) - so the sphere is never anchored with a weld;
--   * the weld keeps the offset the two parts had when it was made, and the steps take about 250 ms, so while the character
--     flies fast (150 studs/s) the sphere is up to 30 studs off centre, 0 to 9 when it moves slowly. A sphere that is more than
--     6 studs off while the character is nearly still (and stays so for a second) is made again, then it is centred.
-- A respawn breaks the weld (the old root part is gone): the sphere stays behind, the distance grows, it is made again. If that
-- happens twice in a row without the sphere ever staying with the character the mode becomes "cframe": an anchored sphere
-- without a weld, moved with its CFrame on every tick (measured: within a stud or two, also after 40-stud jumps).
local aura_sphere
do
local sphere, sphere_size, sphere_off, sphere_grow, sphere_mode = nil, 0, 0, 0, "weld"
local sphere_fail, sphere_ok_t, sphere_off_t, sphere_last_pos, sphere_last_t, sphere_centre = 0, nil, nil, nil, 0, 0
local function make_sphere(pos, root)
    local welded = sphere_mode == "weld"
    local ok, part = pcall(function()
        local s = Instance.new("Part")
        s.Name = "BF_AuraRange"
        s.Shape = Enum.PartType.Ball
        s.Material = Enum.Material.ForceField
        s.Color = Color3.fromRGB(80, 170, 255)
        s.Anchored = true
        s.Massless = true
        s.CanCollide = false
        s.CanQuery = false
        s.CanTouch = false
        s.CastShadow = false
        s.Size = Vector3.new(CFG.AURA_RANGE * 2, CFG.AURA_RANGE * 2, CFG.AURA_RANGE * 2)
        s.Parent = workspace
        if engineflush then pcall(engineflush) end
        local at = my_root()
        s.CFrame = CFrame.new(at and prop(at, "Position") or pos)
        if engineflush then pcall(engineflush) end
        if welded then
            s.Anchored = false                                          -- BEFORE the weld, never with it
            if engineflush then pcall(engineflush) end
            local w = Instance.new("WeldConstraint")
            w.Part0 = root
            w.Part1 = s
            w.Parent = s
            if engineflush then pcall(engineflush) end
        end
        return s
    end)
    if not ok then say("sphere", "show range: the sphere could not be made - " .. tostring(part)); return nil end
    return part
end

function aura_sphere()
    if not CFG.AURA_SHOW then
        if sphere then pcall(function() sphere:Destroy() end); sphere = nil end
        return
    end
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not (pos and pos.X) then return end
    local now = tick()
    if not (sphere and prop(sphere, "Parent")) then
        local old = ask(workspace, "FindFirstChild", "BF_AuraRange")
        if old then pcall(function() old:Destroy() end) end
        sphere = make_sphere(pos, r)
        sphere_size, sphere_off, sphere_grow, sphere_ok_t, sphere_off_t = CFG.AURA_RANGE, 0, 0, nil, nil
        sphere_last_pos, sphere_last_t = pos, now
        if sphere then say("sphere_mode", "show range: " .. (sphere_mode == "weld" and "the sphere is welded to the character" or "the sphere follows by CFrame")) end
        return
    end
    if sphere_size ~= CFG.AURA_RANGE then
        sphere_size = CFG.AURA_RANGE
        pcall(function() sphere.Size = Vector3.new(CFG.AURA_RANGE * 2, CFG.AURA_RANGE * 2, CFG.AURA_RANGE * 2) end)
    end
    local sp = prop(sphere, "Position")
    local off = (sp and sp.X) and (sp - pos).Magnitude or 0
    local dt = now - sphere_last_t
    local speed = (sphere_last_pos and dt > 0) and (pos - sphere_last_pos).Magnitude / dt or 0
    sphere_last_pos, sphere_last_t = pos, now
    local remake = false
    -- the distance keeps growing: left behind (a respawn broke the weld, a write did not take)
    if off > 12 and off > sphere_off + 1 then sphere_grow = sphere_grow + 1 else sphere_grow = 0 end
    sphere_off = off
    if sphere_grow >= 3 then
        remake = true
        if sphere_mode == "weld" then
            sphere_fail = sphere_fail + 1
            if sphere_fail >= 2 then
                sphere_mode = "cframe"
                log("show range: the weld does not keep the sphere with the character - it is moved by CFrame instead")
            end
        end
        say("sphere_moves", "show range: the sphere was left behind - it is made again at the character")
    end
    if off < 12 then sphere_ok_t = sphere_ok_t or now else sphere_ok_t = nil end
    if sphere_ok_t and now - sphere_ok_t > 1.5 then sphere_fail = 0 end
    -- weld mode: off centre while the character is nearly still (the weld keeps the offset it was made with): make it again
    if sphere_mode == "weld" and not remake then
        if off <= 6 then sphere_centre = 0 end
        if off > 6 and speed < 25 and sphere_centre < 3 then sphere_off_t = sphere_off_t or now else sphere_off_t = nil end
        if sphere_off_t and now - sphere_off_t > 1 then remake = true; sphere_centre = sphere_centre + 1 end
    end
    if remake then
        pcall(function() sphere:Destroy() end)
        sphere = make_sphere(pos, r)
        sphere_size, sphere_off, sphere_grow, sphere_ok_t, sphere_off_t = CFG.AURA_RANGE, 0, 0, nil, nil
        sphere_last_pos, sphere_last_t = pos, tick()
        return
    end
    if sphere_mode == "cframe" and off > 0.3 then pcall(function() sphere.CFrame = CFrame.new(pos) end) end
end

end -- do (range sphere)

-- NPC dialogues. Read from ReplicatedStorage.NPCManager, .NPCManager.NPC and .DialogueController (2026-12-03):
--   * a LEFT CLICK anywhere opens the dialogue of the "closest NPC" - the nearest rendered NPC (workspace.NPCs; far ones are parked in
--     ReplicatedStorage.NPCs at y -10,000) within 1 + reach studs. No key does it (E, 1 and so on are safe), only MouseButton1 / a tap;
--   * the game closes an NPC dialogue when the character gets more than 13 + reach studs from that NPC, or dies;
--   * an open dialogue is drawn in PlayerGui.DialogueGui (a React root: no children while nothing is open), and an NPC dialogue also
--     raises the player's FORCED_WALKING_STATEClient attribute (an AttributeCounter) while it runs.
-- After about 2 hours of farming the farm stood still in the "Set Home Point" dialogue (2026-12-03): the character respawns next to that
-- NPC, and the mouse fallback of the swings clicks. So: no mouse swing next to an NPC, and an open dialogue is closed by moving away.
local function npc_near(pos, radius)
    local f = ask(workspace, "FindFirstChild", "NPCs")
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        local ok, p = pcall(function() return m:GetPivot().Position end)
        if ok and typeof(p) == "Vector3" and (p - pos).Magnitude < radius then return prop(m, "Name") or "?" end
    end
    return nil
end
local function dialogue_open()
    local fw = ask(lp, "GetAttribute", "FORCED_WALKING_STATEClient")
    if type(fw) == "number" and fw > 0 then return true end
    local pg = ask(lp, "FindFirstChild", "PlayerGui")
    local g = pg and ask(pg, "FindFirstChild", "DialogueGui")
    local kids = g and ask(g, "GetChildren")
    return kids ~= nil and #kids > 0
end

local cursor_t = -99
local function attacker()
    if not S.attack then return end
    S.phase = "above_target"
    if fighting() then
        if not S.target then return end
        if not above_target() then return end           -- only while above it
    end
    S.phase = "melee_equipped"
    if not melee_equipped() then S.phase = "equip_melee"; equip_melee(); return end        -- no swings with empty hands
    S.phase = "remote_swing"
    if remote_swing() then S.phase = "swung"; return end                             -- the swings sent to the server, no mouse
    S.phase = "activate_swing"
    if activate_swing(S.melee) then return end                    -- Tool:Activate(), when Calamity has it
    S.phase = "mouse"
    if not foreground() then say("fg", "Roblox is not in front - the swings wait"); return end
    say("fg", "Roblox is in front")
    -- a click next to an NPC opens its dialogue (see npc_near above): no mouse swing there
    local r = my_root()
    local pos = r and prop(r, "Position")
    local npc = pos and npc_near(pos, 30)
    if npc then say("npc_click", "no mouse swing next to the NPC " .. npc .. " - a click would open its dialogue"); return end
    say("npc_click", "no NPC next to the character")
    -- the cursor in the middle of the view: a click there lands in the game, not on a menu
    if tick() - cursor_t > 2 then
        cursor_t = tick()
        local cam = ask(workspace, "FindFirstChild", "CurrentCamera")
        local vp = cam and prop(cam, "ViewportSize")
        if vp and vp.X and vp.X > 100 then pcall(mousemoveabs, math.floor(vp.X * 0.5), math.floor(vp.Y * 0.45)) end
    end
    mouse1press()
    task.wait(0.04)
    mouse1release()
end

-- Every loop writes a heartbeat; a watchdog (at the end of the file) starts a loop again when its heartbeat stopped while the farm
-- is on - a call that never came back would otherwise leave that loop dead for good (the farm kept flying but did not swing:
-- seen 2026-11-13, with no error in the log). The old thread, if it ever wakes up, leaves by itself (its generation is old).
local beat, gens, defs = {}, {}, {}
local function run(fn, wait_s, label)
    gens[label] = (gens[label] or 0) + 1
    defs[label] = { fn, wait_s }
    local gen = gens[label]
    beat[label] = tick()
    spawn(function()
        local errs = 0
        while S.running and gens[label] == gen do
            beat[label] = tick()
            if S.farm then
                local ok, err = pcall(fn)
                if not ok then
                    errs = errs + 1
                    say("err_" .. label, label .. " error: " .. tostring(err))
                end
            end
            task.wait(type(wait_s) == "function" and wait_s() or wait_s)
        end
    end)
end

-- ---------------------------------------------------------------------------
-- the window
-- ---------------------------------------------------------------------------

-- the window needs Drawing; a headless run (no overlay) still gets the loops, driven through _G.__bloxfarm
local okl, Lib = pcall(function()
    return loadstring(game:HttpGet("https://raw.githubusercontent.com/ars240/256-UI/refs/heads/main/src.lua"))() or UI256
end)
if not okl then Lib = nil end
local win

-- A flight speed over 200 is allowed but flagged: the game's anti-cheat has more to look at the faster the character moves.
local speed_warn_t = -99
local function speed_warning(v)
    if (v or CFG.SPEED) <= 200 or tick() - speed_warn_t < 5 then return end
    speed_warn_t = tick()
    log("High speeds might cause rubber-banding")
    pcall(notify, "Blox Fruits", "High speeds might cause rubber-banding", 8)
end

-- ---------------------------------------------------------------------------
-- Auto Sea 2. The game's own flow (read from DialoguesList.Detective / .TravelDressrosa, 2026-11-13):
--   CommF_("DressrosaQuestProgress", "Detective")  the Military Detective: 0 = the quest starts (he gives the key), 1 = it is
--                                                  running, 2 = the Ice Admiral is done; anything else = level under 700
--   the Ice Admiral (Lv. 700 boss, spawn at the Frozen Village, x 1212 y 20 z -1430) is defeated
--   CommF_("DressrosaQuestProgress", "Dressrosa") == 0, then CommF_("TravelDressrosa")  the captain takes the player to Sea 2
-- ---------------------------------------------------------------------------
local SEA1_ID = 2753915549
local SEA2 = { phase = "ask", tries = 0, t = -99, busy = false, progress = nil, travel_t = -99,
    door = "go", door_t = nil, door_tries = 0, no_key_said = false }
local ICE_ADMIRAL_SPAWN = Vector3.new(1212, 20, -1430)
-- The Ice Castle is shut: the boss cannot be hurt until the door is opened with the Key (the detective's tool, in the backpack
-- after his first answer). Holding the Key at the door opens it - the point in front of it is the one the game's players have
-- always used (x 1347.7 y 37.4 z -1325.6); the door itself is the MeshPart workspace.Map.Ice.Door (x 1289 y 36 z -1361, 41 x 45
-- x 6). The Key is held at both for a few seconds. If the boss still takes no damage afterwards, the door is tried again.
local ICE_DOOR_POINT = Vector3.new(1347.7, 37.4, -1325.6)

local function key_tool()
    local ch = character()
    local t1 = ch and ask(ch, "FindFirstChild", "Key")
    if t1 and ask(t1, "IsA", "Tool") then return t1 end
    local bp = ask(lp, "FindFirstChild", "Backpack")
    local t2 = bp and ask(bp, "FindFirstChild", "Key")
    if t2 and ask(t2, "IsA", "Tool") then return t2 end
end

-- the Key into the character's hands (the same way as the melee tool: the tool's own script sees "Equipped")
local function equip_key()
    local ch = character()
    local tool = key_tool()
    if not (ch and tool) then return false end
    if prop(tool, "Parent") == ch then return true end
    local h = humanoid_of(ch)
    if h then pcall(function() h:EquipTool(tool) end) end
    if prop(tool, "Parent") ~= ch then pcall(function() tool.Parent = ch end) end
    return prop(tool, "Parent") == ch
end

local function door_part()
    local m = ask(workspace, "FindFirstChild", "Map")
    local ice = m and ask(m, "FindFirstChild", "Ice")
    return ice and ask(ice, "FindFirstChild", "Door")
end

local function find_boss(name)
    local f = enemies_folder()
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        if prop(m, "Name") == name and enemy_alive(m) then
            local rp = ask(m, "FindFirstChild", "HumanoidRootPart")
            local p = rp and prop(rp, "Position")
            if p and p.X then return m, p end
        end
    end
end

local function sea2_stop(msg)
    S.attack, S.target, S.hold = false, nil, nil
    log("auto sea 2: " .. msg)
    S.sea2_done = true
end

local function sea2_brain()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not (pos and pos.X) then return end
    local now = tick()
    local sea = current_sea()
    if (sea and sea ~= "Sea1") or (not sea and game.PlaceId ~= SEA1_ID) then return sea2_stop("this is not the first sea, nothing to do here") end
    if level() < 700 then return sea2_stop(string.format("level %d, the second sea needs level 700", level())) end
    if SEA2.phase == "ask" and SEA2.tries >= 6 then return sea2_stop("the detective's answer was not understood six times - stopping") end

    -- what the detective says decides the phase; asked every 4 s until the boss is done (the first answer starts the quest)
    if SEA2.phase ~= "travel" and not SEA2.busy and now - SEA2.t > 4 then
        SEA2.busy, SEA2.t = true, now
        spawn(function()
            local a = comm("DressrosaQuestProgress", "Detective")
            SEA2.busy = false
            if a ~= SEA2.progress then log("auto sea 2: the detective answered " .. tostring(a)); SEA2.progress = a end
            if a == 2 then SEA2.phase, SEA2.tries = "travel", 0
            elseif a == 0 or a == 1 then SEA2.phase, SEA2.tries = "boss", 0
            else SEA2.tries = SEA2.tries + 1 end
        end)
    end

    if SEA2.phase == "boss" and SEA2.door ~= "open" then
        -- opening the Ice Castle door: the Key in the hands, at the point before the door, then at the door
        S.target, S.attack = nil, false
        if not key_tool() then
            if not SEA2.no_key_said then
                SEA2.no_key_said = true
                log("auto sea 2: no Key in the backpack - the detective gives it with his first answer; ask him again")
            end
            SEA2.progress = nil                                      -- the next question is logged again
            SEA2.t = -99
            S.hold = ICE_DOOR_POINT
            S.status = "waiting for the key"
        else
            equip_key()
            local door = door_part()
            local dp = door and prop(door, "Position")
            local target = ICE_DOOR_POINT
            if SEA2.door == "at_door" and dp and dp.X then target = dp end
            S.hold = target
            S.status = "opening the Ice Castle door with the key"
            local near = (target - pos).Magnitude < 12
            if near then
                SEA2.door_t = SEA2.door_t or now
                if now - SEA2.door_t > 3 then
                    SEA2.door_t = nil
                    if SEA2.door == "go" then
                        SEA2.door = "at_door"
                        log("auto sea 2: waited at the point before the door with the key - now at the door itself")
                    else
                        SEA2.door = "open"
                        log("auto sea 2: held the key at the door - going for the Ice Admiral")
                    end
                end
            else
                SEA2.door_t = nil
            end
        end
    elseif SEA2.phase == "boss" then
        local m, p = find_boss("Ice Admiral")
        -- no damage on the boss although we are on it: the door was not open after all - the whole door step again (3 times)
        if m and REMOTE.state == "broken" and tick() - (REMOTE.broken_t or 0) < 1 then
            SEA2.door_tries = SEA2.door_tries + 1
            if SEA2.door_tries <= 3 then
                SEA2.door, SEA2.door_t = "go", nil
                log(string.format("auto sea 2: the Ice Admiral takes no damage - opening the door again (%d of 3)", SEA2.door_tries))
            end
        end
        if m then
            S.target, S.attack = m, true
            S.hold = p + Vector3.new(0, CFG.HOVER, 0)
            S.status = "fighting the Ice Admiral"
            equip_melee()
        else
            -- not up (or not loaded yet): over its spawn at the Frozen Village, waiting
            S.target, S.attack = nil, false
            S.hold = ICE_ADMIRAL_SPAWN + Vector3.new(0, 40, 0)
            S.status = "waiting for the Ice Admiral at the Frozen Village"
        end
    elseif SEA2.phase == "travel" then
        S.target, S.attack, S.hold = nil, false, nil
        S.status = "sailing to the second sea"
        if not SEA2.busy and now - SEA2.travel_t > 20 then
            SEA2.busy, SEA2.travel_t = true, now
            spawn(function()
                local ready = comm("DressrosaQuestProgress", "Dressrosa")
                log("auto sea 2: the captain's check answered " .. tostring(ready))
                if ready == 0 then
                    local ans = comm("TravelDressrosa")
                    log("auto sea 2: TravelDressrosa answered " .. tostring(ans))
                else
                    SEA2.phase = "ask"                  -- not ready after all: ask the detective again
                end
                SEA2.busy = false
            end)
        end
    else
        S.status = "asking the detective"
    end
end

-- ---------------------------------------------------------------------------
-- Sea 1 boss farm. The spawns of the bosses are in workspace._WorldOrigin.EnemySpawns as "Vice Admiral [Lv. 130] [Boss]" (read live
-- 2026-11-15); the spawn part can carry an older name than the boss itself (Magma General / Magma Admiral, Lightning God / Thunder God),
-- so a live boss is looked for under both names. Bosses that have a quest (a "Defeat 1 ..." step) get it asked for once per boss life.
-- The farm flies over the spawn, waits for the boss, hits it with the farm's own swings, and goes on waiting for the next one.
-- ---------------------------------------------------------------------------
local BOSSES = {
    { label = "The Gorilla King", mob = "The Gorilla King", spawn = "The Gorilla King", quest = { "JungleQuest", 3 } },
    { label = "Chef", mob = "Chef", spawn = "Chef" },
    { label = "Yeti", mob = "Yeti", spawn = "Yeti" },
    { label = "Mob Boss", mob = "Mob Boss", spawn = "Mob Boss" },
    { label = "Vice Admiral", mob = "Vice Admiral", spawn = "Vice Admiral", quest = { "MarineQuest2", 2 } },
    { label = "Saber Expert", mob = "Saber Expert", spawn = "Saber Expert" },
    { label = "Magma Admiral", mob = "Magma Admiral", spawn = "Magma General", quest = { "MagmaQuest", 3 } },
    { label = "Fishman Lord", mob = "Fishman Lord", spawn = "Fishman Lord", quest = { "FishmanQuest", 3 } },
    { label = "Sky Warlord", mob = "Sky Warlord", spawn = "Sky Warlord" },
    { label = "Thunder God", mob = "Thunder God", spawn = "Lightning God", quest = { "SkyExp2Quest", 3 } },
    { label = "Cyborg", mob = "Cyborg", spawn = "Cyborg" },
}
-- Where the bosses spawn (read from workspace._WorldOrigin.EnemySpawns, 2026-11-15). The spawn parts that are near the character are
-- missing from that folder while the character is there, and a boss is only loaded when the character is near its spawn, so a boss that
-- is not in the world is looked for at these points (EnemySpawns first, when it has the part).
local BOSS = { b = BOSSES[1], seen = false, asked = false, last_d = 1e9, kills = 0, q = nil,
    fallback = {
        ["Diamond"] = Vector3.new(-1711, 206, -97), ["Jeremy"] = Vector3.new(2338, 451, 700), ["Orbitus"] = Vector3.new(-2138, 75, -4326),
        ["Smoke Admiral"] = Vector3.new(-4857, 233, -5583), ["Awakened Ice Admiral"] = Vector3.new(6551, 325, -6989),
        ["Tide Keeper"] = Vector3.new(-3760, 78, -11585), ["Saber Expert"] = Vector3.new(-1527, 34, -33),
        ["Mob Boss"] = Vector3.new(-2880, 7, 5430), ["Core"] = Vector3.new(428, 183, -429),
        -- Sea 3
        ["Stone"] = Vector3.new(-1110, 53, 6812), ["Hydra Leader"] = Vector3.new(5889, 1020, -118), ["Kilo Admiral"] = Vector3.new(2998, 509, -7344),
        ["Captain Elephant"] = Vector3.new(-13365, 326, -8485), ["Beautiful Pirate"] = Vector3.new(5367, 26, -65), ["Longma"] = Vector3.new(-10156, 343, -9446),
        ["Cake Queen"] = Vector3.new(-709, 381, -11011),         -- not measured (no spawn part loaded): the usual place of the Cake Land palace
    } }
BT.fallback = BOSS.fallback

local function boss_live(b, from)
    local list = live_enemies(b.mob, from)
    if #list == 0 and b.spawn ~= b.mob then list = live_enemies(b.spawn, from) end
    for _, alias in ipairs(b.alias or {}) do
        if #list > 0 then break end
        list = live_enemies(alias, from)
    end
    return list
end

-- spawn markers of the bosses that have no EnemySpawns part of their own (Sea 2: the Factory Core, Don Swan)
local function add_marker_spawns()
    -- the respawn markers are at the bosses' spawns: a boss with no EnemySpawns part of its own (Sea 2: the Factory Core, Don Swan;
    -- Sea 3: Captain Elephant, Longma) gets the marker's place
    for name in pairs(BT.names) do
        local m = BT.find(name)
        local mp = m and prop(m, "Position")
        if mp and mp.X and not SPAWNS[name] then SPAWNS[name] = { mp } end
    end
end

local function boss_brain()
    local b = BOSS.b
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not (b and pos) then S.hold, S.attack, S.target, S.status = nil, false, nil, "no boss picked"; return end
    local t = boss_live(b, pos)[1]
    if t then
        if not BOSS.seen then
            BOSS.seen = true
            log(string.format("boss farm: %s is up, %d studs away", b.label, math.floor(t.d)))
        end
        BOSS.last_d = t.d
        if BOSS.q and not BOSS.asked and not comm_locked() then
            BOSS.asked = true
            start_quest(BOSS.q)
        end
        S.target, S.hold, S.attack = t.model, t.pos + Vector3.new(0, CFG.HOVER, 0), true
        S.status = "fighting " .. b.label
        equip_melee()
    else
        if BOSS.seen then
            BOSS.seen, BOSS.asked = false, false
            -- gone while close by: dead (one that streamed out far away is not counted)
            if BOSS.last_d < 150 then
                BOSS.kills = BOSS.kills + 1
                log(string.format("boss farm: %s is down (%d so far)", b.label, BOSS.kills))
            end
        end
        S.target, S.attack = nil, false
        local sp = nearest_spawn(b.spawn, pos) or nearest_spawn(b.mob, pos) or BOSS.fallback[b.spawn] or BOSS.fallback[b.mob]
        if sp then
            S.hold = sp + Vector3.new(0, CFG.HOVER, 0)
            S.status = "waiting for " .. b.label
        else
            S.hold = nil
            S.status = b.label .. ": no spawn known in this world"
        end
    end
    if CFG.AUTO_STATS then add_points() end
end

-- ---------------------------------------------------------------------------
-- Buying, with the calls the game's own NPCs make (CommF_, read from DialoguesList.Library / .NPCs.HakiTeacher, 2026-11-15):
--   abilities: InvokeServer("BuyHaki", "Geppo" | "Buso" | "Soru") -> 1 learned, 0 not enough money, 2 already known
--   styles:    InvokeServer("Buy<Style>", true) asks (0 not owned, 1 owned, 3 not possible yet, a string = the teacher's refusal, nil =
--              not sold in this world), InvokeServer("Buy<Style>") buys (1 bought, 0 not enough money, 2 owned, 3 requirement)
-- Black Leg, Electro and Fishman Karate are the styles of this sea; Dragon Claw answered nothing here.
-- ---------------------------------------------------------------------------
local function buy_run(job)
    if comm_locked() then log("buy: another server call is still running - try again in a moment"); return end
    comm_busy, comm_busy_t = true, tick()
    spawn(function()
        local ok, err = pcall(job)
        if not ok then log("buy failed: " .. tostring(err)) end
        comm_busy = false
    end)
end

local function buy_ability(arg, label)
    buy_run(function()
        local r = comm("BuyHaki", arg)
        local text = r == 1 and "learned" or r == 0 and "not enough beli" or r == 2 and "already known"
            or ("no usable answer: " .. tostring(r) .. (comm_err and (" (" .. comm_err .. ")") or ""))
        log(string.format("buy %s (%s): %s", label, arg, text))
    end)
end

local function buy_style(label, remote, price)
    buy_run(function()
        local c = comm(remote, true)
        if c == nil then log(string.format("buy %s: not sold in this world (%s)", label, comm_err or "no answer")); return end
        if type(c) == "string" then log(string.format("buy %s: the teacher says \"%s\"", label, c)); return end
        if c == 1 then log(string.format("buy %s: you already have it", label)); return end
        if c == 3 then log(string.format("buy %s: not possible yet (answer 3 - a requirement is missing)", label)); return end
        local r = comm(remote)
        local text
        if r == 1 then text = "bought"
        elseif r == 2 then text = "already owned"
        elseif r == 3 then text = "a requirement is missing (level?)"
        elseif remote == "BuyElectro" and r == 3 then text = "not enough beli"
        elseif remote == "BuyElectro" and r == 4 then text = "you are in combat"
        elseif r == 0 then
            -- 0 is "no" - for Electro it means the Lightning Bolt is missing; for the others it is a requirement
            if remote == "BuyElectro" then
                text = "a Lightning Bolt is missing - switch on Auto Electro"
            elseif price and data_value("Beli") >= price then
                text = string.format("refused although you have the %d beli - a requirement is missing", price)
            else
                text = "not enough beli"
            end
        else text = "answer " .. tostring(r) end
        log(string.format("buy %s: %s", label, text))
    end)
end

-- ---------------------------------------------------------------------------
-- Auto Electro. Read from the Mad Scientist's dialogue (DialoguesList.ElectroTeacher) and a call log of a real run, 2026-11-15:
--   CommF_ "ElectroQuestState" -> 0 / 5 not started: "AcceptElectroQuest" (1 = taken), 1 started and empty-handed (go and find the bolt),
--                                 3 / 4 bolt in hand: "DeliverLightningBolt" (1 = ok), anything else: ready to buy, 2 = bought
--   CommF_ "BuyElectro", true -> 1 owned;  "BuyElectro" -> 1 learned, 2 known, 3 not enough money, 4 in combat, 0 a Lightning Bolt is missing
-- The bolt: the Skylands moment "Electric Fighting Teacher" charges ONE cloud of workspace.Map.Sky at a time for about 15 s (then 5 s
-- of nothing, then another cloud, 1000+ studs away). A charged cloud has a Sound child "Cloud_Rumble_Indicator_Loop_01". Punching it
-- (M1HitRegistry tag) splits it into pieces that pop with the next punches; the last one breaks it and gives the bolt (6 s, 13 clicks).
-- ---------------------------------------------------------------------------
local ELECTRO = { t = -99, busy = false, state = nil, tries = 0, clouds = {}, clouds_t = -99, scan_t = -99, cloud = nil, said = nil, talk = nil }

local electro_brain
do
local function electro_stop(msg)
    S.attack, S.target, S.hold = false, nil, nil
    log("auto electro: " .. msg)
    S.electro_done = true
end

local function electro_talk()
    local npcs = ask(workspace, "FindFirstChild", "NPCs")
    local npc = npcs and ask(npcs, "FindFirstChild", "Mad Scientist")
    local rem = ask(RS, "FindFirstChild", "Remotes")
    local ev = rem and ask(rem, "FindFirstChild", "OnTalkToNPC")
    if npc and ev then pcall(function() ev:FireServer(npc) end) end
end

-- the charged cloud: the one carrying the rumble Sound. The list of clouds is read again every 30 s, the sounds every 0.8 s.
local function electro_scan()
    local now = tick()
    if now - ELECTRO.clouds_t > 30 then
        ELECTRO.clouds_t = now
        local map = ask(workspace, "FindFirstChild", "Map")
        local sky = map and ask(map, "FindFirstChild", "Sky")
        ELECTRO.clouds = {}
        for _, c in ipairs(sky and ask(sky, "GetChildren") or {}) do
            if prop(c, "Name") == "cloud" then ELECTRO.clouds[#ELECTRO.clouds + 1] = c end
        end
    end
    local found
    for _, c in ipairs(ELECTRO.clouds) do
        if ask(c, "FindFirstChild", "Cloud_Rumble_Indicator_Loop_01") then found = c; break end
    end
    ELECTRO.cloud = found
    ELECTRO.scan_t = now
end

local function electro_step()
    -- one step of the state machine, on its own thread (every call to the server yields)
    local owned = comm("BuyElectro", true)
    if owned == nil then
        ELECTRO.tries = ELECTRO.tries + 1
        if ELECTRO.tries >= 5 then electro_stop("the server did not answer (" .. tostring(comm_err) .. ")") end
        return
    end
    if owned == 1 then electro_stop("you already have Electric - nothing to do"); return end
    local st = comm("ElectroQuestState")
    if st ~= ELECTRO.state then
        log("auto electro: quest state " .. tostring(st))
        ELECTRO.state = st
    end
    if st == 0 or st == 5 then
        electro_talk()
        log("auto electro: the quest was asked for, the Mad Scientist answered " .. tostring(comm("AcceptElectroQuest")))
    elseif st == 1 then
        ELECTRO.hunting = true                                   -- the brain goes for the clouds
        return
    elseif st == 3 or st == 4 then
        electro_talk()
        log("auto electro: handing the bolt over: " .. tostring(comm("DeliverLightningBolt")))
    else
        -- the call sequence of the game's own dialogue: guide claim, talk, then the purchase
        local rem = ask(RS, "FindFirstChild", "Modules")
        local net = rem and ask(rem, "FindFirstChild", "Net")
        local guide = net and ask(net, "FindFirstChild", "RF/BonusMomentsGuide")
        if guide then pcall(function() return guide:InvokeServer("InteractQuestGiver", "SkyElectroTeacher") end) end
        electro_talk()
        local r = comm("BuyElectro")
        local text = r == 1 and "bought - Electric is yours" or r == 2 and "already known" or r == 3 and "not enough beli ($500,000)"
            or r == 4 and "you are in combat - waiting" or r == 0 and "the server wants a Lightning Bolt" or ("answer " .. tostring(r))
        log("auto electro: buying Electric: " .. text)
        if r == 1 or r == 2 or r == 3 then electro_stop(r == 3 and "stopping, no money" or "done") end
    end
    ELECTRO.hunting = false
end

function electro_brain()
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    if not ELECTRO.busy and now - ELECTRO.t > 2 then
        ELECTRO.busy, ELECTRO.t = true, now
        spawn(function()
            local ok, err = pcall(electro_step)
            if not ok then log("auto electro: step failed: " .. tostring(err)) end
            ELECTRO.busy = false
        end)
    end
    if ELECTRO.hunting then
        if now - ELECTRO.scan_t > 0.8 then electro_scan() end
        local c = ELECTRO.cloud
        local cp = c and prop(c, "Position")
        if cp and cp.X then
            if ELECTRO.said ~= c then ELECTRO.said = c; log(string.format("auto electro: a cloud is charged, %d studs away - going in", (cp - pos).Magnitude)) end
            S.hold = cp
            S.attack = (cp - pos).Magnitude < 45
            S.status = "punching the charged cloud"
        else
            ELECTRO.said = nil
            S.attack = false
            S.hold = nil
            S.status = "waiting for a cloud to charge"
        end
    else
        S.attack, S.hold = false, nil
        S.status = "talking to the Mad Scientist"
    end
end

end -- do (electro)

-- ---------------------------------------------------------------------------
-- Auto Instinct (Observation Haki). Read from the game's own client script PlayerScripts.QuestPro, the Instinct Teacher's dialogue
-- (DialoguesList.KenTeacher) and a real run, 2026-11-15. The Instinct Teacher teaches it ("KenTalk","Start" -> 1 can learn, 0 known,
-- nothing = not yet; "KenTalk","Buy" -> 0 learned, $750,000) after the Saber puzzle; its progress is CommF "ProQuestProgress" (no
-- argument) -> { Plates = {1..5}, UsedTorch, UsedCup, TalkedSon, KilledMob, UsedRelic, KilledShanks }. The steps (the game's client
-- calls each remote after a Touched, so the character goes to the part, then the call is made):
--   1. Map.Jungle.QuestPlates.Plate1..5.Button (touch)       "ProQuestProgress","Plate",N
--   2. Map.Jungle.Torch (touch)                               "ProQuestProgress","GetTorch"  -> tool "Torch"
--   3. Torch handle on Map.Desert.Burn.Fire, 5 s              "ProQuestProgress","DestroyTorch"      (UsedTorch)
--   4. Map.Desert "Cup" (touch)                               "ProQuestProgress","GetCup"    -> tool "Cup"
--   5. Cup handle on Map.Ice.ParticleDrop.Water               "ProQuestProgress","FillCup", cup
--   6. Sick Man (Frozen Village)                              "ProQuestProgress","SickMan"  (0 = taken)
--   7. Rich Man (Pirate Village)                              "ProQuestProgress","RichSon"  (0 = task, later 1 = the Relic)
--   8. kill the Mob Boss (Lv 120)                             KilledMob
--   9. Relic handle on the Jungle door (model "Final")        "ProQuestProgress","PlaceRelic"
--  10. kill the Saber Expert (Lv 200)                         KilledShanks
-- The map around the Desert / Frozen Village only exists while the character is near, so the script flies to the island first.
-- ---------------------------------------------------------------------------
local INST = { t = -99, busy = false, pq = nil, ken = nil, said = nil, once = {}, filled = false, sick = false, sick_tries = 0,
    burn_t = nil, errs = 0 }
local inst_brain, racev2_brain, racev2_reset, factory_brain
local AUTO = {}
do
local INST_AT = {                              -- islands (workspace._WorldOrigin.Locations), to get the streamed map in
    desert = Vector3.new(1066, 90, 4430), frozen = Vector3.new(1276, 120, -1472), jungle = Vector3.new(-1516, 90, -130),
    pirate = Vector3.new(-1133, 60, 4199),
}
local INST_SICK = Vector3.new(1503, 77, -1298)
local INST_RICH = Vector3.new(-940, 26, 4114)

local function inst_stop(msg)
    S.attack, S.target, S.hold = false, nil, nil
    log("auto instinct: " .. msg)
    S.instinct_done = true
end

local function inst_step(msg)
    if INST.said ~= msg then INST.said = msg; log("auto instinct: " .. msg) end
    S.status = "instinct: " .. msg
end

-- a call that is made at most every `gap` seconds per key, on its own thread
local function inst_once(key, gap, fn)
    local now = tick()
    if INST.once[key] and now - INST.once[key] < gap then return end
    INST.once[key] = now
    spawn(function()
        local ok, err = pcall(fn)
        if not ok then log("auto instinct: " .. key .. " failed: " .. tostring(err)) end
    end)
end

local function inst_tool(name)
    local bp = ask(lp, "FindFirstChild", "Backpack")
    local t = bp and ask(bp, "FindFirstChild", name)
    if t then return t end
    local ch = character()
    return ch and ask(ch, "FindFirstChild", name)
end

local function inst_equip(tool)
    local ch = character()
    if not (tool and ch) then return false end
    if prop(tool, "Parent") == ch then return true end
    local h = humanoid_of(ch)
    if h then pcall(function() h:EquipTool(tool) end) end
    if prop(tool, "Parent") ~= ch then pcall(function() tool.Parent = ch end) end
    return prop(tool, "Parent") == ch
end

-- fly to p; true once within `near` studs
local function inst_goto(p, near)
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not (pos and p) then return false end
    S.hold, S.attack, S.target = p, false, nil
    return (pos - p).Magnitude <= (near or 6)
end

local function part_pos(o)
    local p = o and prop(o, "Position")
    if p and p.X then return p end
    return nil
end

local function inst_talk(npc_name)
    local npcs = ask(workspace, "FindFirstChild", "NPCs")
    local npc = npcs and ask(npcs, "FindFirstChild", npc_name)
    local rem = ask(RS, "FindFirstChild", "Remotes")
    local ev = rem and ask(rem, "FindFirstChild", "OnTalkToNPC")
    if npc and ev then pcall(function() ev:FireServer(npc) end) end
end

local function inst_map(...)
    local o = ask(workspace, "FindFirstChild", "Map")
    for _, name in ipairs({ ... }) do o = o and ask(o, "FindFirstChild", name) end
    return o
end

local function inst_boss(label)
    for _, b in ipairs(BOSSES) do if b.label == label then BOSS.b = b; BOSS.q = nil; return end end
end

function inst_brain()
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end

    -- the progress, every 2.5 s, on its own thread
    if not INST.busy and now - INST.t > 2.5 then
        INST.busy, INST.t = true, now
        spawn(function()
            local pq = comm("ProQuestProgress")
            if type(pq) == "table" then INST.pq, INST.errs = pq, 0 else INST.errs = INST.errs + 1 end
            INST.ken = comm("KenTalk", "Start")
            INST.busy = false
        end)
    end
    local pq = INST.pq
    if not pq then
        if INST.errs >= 5 then inst_stop("the server did not answer the progress question (" .. tostring(comm_err) .. ")") end
        S.status = "reading the Saber progress"
        return
    end

    -- the end: learn it
    if INST.ken == 0 then inst_stop("you know Instinct - done"); return end
    if INST.ken == 1 then
        inst_step("the teacher will teach Instinct - paying $750,000")
        S.hold, S.attack, S.target = nil, false, nil
        inst_once("kenbuy", 4, function()
            local a = comm("KenTalk", "Buy")
            log("auto instinct: KenTalk Buy answered " .. tostring(a) .. (a == 0 and " - learned" or " - not learned (money?)"))
            if a ~= 0 and a ~= nil then S.instinct_fail = (S.instinct_fail or 0) + 1 end
        end)
        if (S.instinct_fail or 0) >= 3 then inst_stop("the teacher did not take the payment three times - stopping") end
        return
    end

    -- 1. the plates
    for i = 1, 5 do
        if not (pq.Plates and pq.Plates[i]) then
            local btn = inst_map("Jungle", "QuestPlates", "Plate" .. i, "Button")
            local bp = part_pos(btn)
            if not bp then
                inst_step("flying to the Jungle (the plates are not loaded yet)")
                inst_goto(INST_AT.jungle, 30)
                return
            end
            inst_step(string.format("plate %d of 5", i))
            if inst_goto(bp + Vector3.new(0, 1.5, 0), 5) then
                inst_once("plate" .. i, 3, function() log(string.format("auto instinct: plate %d answered %s", i, tostring(comm("ProQuestProgress", "Plate", i)))) end)
            end
            return
        end
    end

    -- 2 + 3. the torch, burnt on the Desert fire
    if not pq.UsedTorch then
        local torch = inst_tool("Torch")
        if not torch then
            local tp = part_pos(inst_map("Jungle", "Torch"))
            if not tp then inst_step("flying to the Jungle (the torch is not loaded yet)"); inst_goto(INST_AT.jungle, 30); return end
            inst_step("taking the torch in the Jungle")
            if inst_goto(tp + Vector3.new(0, 1.5, 0), 5) then
                inst_once("gettorch", 6, function() log("auto instinct: GetTorch answered " .. tostring(comm("ProQuestProgress", "GetTorch"))) end)
            end
            return
        end
        inst_equip(torch)
        local fire = inst_map("Desert", "Burn", "Fire")
        local fp = part_pos(fire)
        if not fp then inst_step("flying to the Desert (the fire is not loaded yet)"); inst_goto(INST_AT.desert, 40); return end
        inst_step("burning the curtain with the torch")
        if inst_goto(fp + Vector3.new(0, 1, 0), 4) then
            INST.burn_t = INST.burn_t or now
            if now - INST.burn_t > 7 then
                inst_once("destroytorch", 8, function() log("auto instinct: DestroyTorch answered " .. tostring(comm("ProQuestProgress", "DestroyTorch"))) end)
            end
        else
            INST.burn_t = nil
        end
        return
    end

    -- 4 + 5 + 6. the cup, filled under the Frozen Village stalactite, given to the Sick Man
    local need_sick = (pq.UsedCup or INST.filled) and not pq.TalkedSon and not INST.sick and INST.sick_tries < 4
    if not pq.UsedCup and not INST.filled then
        local cup = inst_tool("Cup")
        if not cup then
            local cp = part_pos(ask(inst_map("Desert"), "FindFirstChild", "Cup", true))
            if not cp then inst_step("flying to the Desert (the cup is not loaded yet)"); inst_goto(INST_AT.desert, 40); return end
            inst_step("taking the cup in the Desert")
            if inst_goto(cp + Vector3.new(0, 1.5, 0), 5) then
                inst_once("getcup", 6, function() log("auto instinct: GetCup answered " .. tostring(comm("ProQuestProgress", "GetCup"))) end)
            end
            return
        end
        inst_equip(cup)
        local wp = part_pos(ask(inst_map("Ice", "ParticleDrop"), "FindFirstChild", "Water"))
        if not wp then inst_step("flying to the Frozen Village cave (the water is not loaded yet)"); inst_goto(INST_AT.frozen, 40); return end
        inst_step("filling the cup under the dripping ice")
        if inst_goto(wp + Vector3.new(0, 1, 0), 4) then
            inst_once("fillcup", 6, function()
                local a = comm("ProQuestProgress", "FillCup", cup)
                log("auto instinct: FillCup answered " .. tostring(a))
                INST.filled = true
            end)
        end
        return
    end
    if need_sick then
        inst_step("giving the water to the Sick Man")
        if inst_goto(INST_SICK + Vector3.new(0, 3, 0), 12) then
            inst_once("sick", 5, function()
                inst_talk("Sick Man")
                local a = comm("ProQuestProgress", "SickMan")
                INST.sick_tries = INST.sick_tries + 1
                log("auto instinct: SickMan answered " .. tostring(a))
                if a == 0 then INST.sick = true end
            end)
        end
        return
    end

    -- 7. the Rich Man's task
    if not pq.TalkedSon then
        inst_step("talking to the Rich Man")
        if inst_goto(INST_RICH + Vector3.new(0, 3, 0), 12) then
            inst_once("richson", 5, function()
                inst_talk("Rich Man")
                log("auto instinct: RichSon answered " .. tostring(comm("ProQuestProgress", "RichSon")))
            end)
        end
        return
    end

    -- 8. the Mob Boss
    if not pq.KilledMob then
        inst_boss("Mob Boss")
        inst_step("fighting the Mob Boss")
        boss_brain()
        return
    end

    -- 9. the Relic, put on the Jungle door
    if not pq.UsedRelic then
        local relic = inst_tool("Relic")
        if not relic then
            inst_step("taking the Relic from the Rich Man")
            if inst_goto(INST_RICH + Vector3.new(0, 3, 0), 12) then
                inst_once("richrelic", 5, function()
                    inst_talk("Rich Man")
                    log("auto instinct: RichSon (relic) answered " .. tostring(comm("ProQuestProgress", "RichSon")))
                end)
            end
            return
        end
        inst_equip(relic)
        local door
        local jungle = inst_map("Jungle")
        for _, c in ipairs(jungle and ask(jungle, "GetChildren") or {}) do
            if prop(c, "Name") == "Final" and not ask(c, "FindFirstChild", "Invis") then door = c; break end
        end
        local dp = part_pos(door and ask(door, "FindFirstChild", "Part"))
        if not dp then inst_step("flying to the Jungle (the door is not loaded yet)"); inst_goto(INST_AT.jungle, 30); return end
        inst_step("putting the Relic on the door")
        if inst_goto(dp, 4) then
            inst_once("placerelic", 5, function() log("auto instinct: PlaceRelic answered " .. tostring(comm("ProQuestProgress", "PlaceRelic"))) end)
        end
        return
    end

    -- 10. the Saber Expert
    if not pq.KilledShanks then
        inst_boss("Saber Expert")
        inst_step("fighting the Saber Expert")
        boss_brain()
        return
    end

    inst_step("the puzzle is done - waiting for the teacher's answer")
    S.hold, S.attack, S.target = nil, false, nil
end

-- ---------------------------------------------------------------------------
-- Auto Race V2 (Sea 2). The Alchemist (workspace.NPCs.Alchemist, Green Zone) - his dialogue (DialoguesList.NPCs.Alchemist), 2026-11-15:
--   CommF_ "Alchemist","1"  the state: 0 not started, 1 collecting the flowers, 2 has all three (pay), -1 short of $500,000,
--                           -2 done, 5 "What are you?" (not for this race), anything else "not ready yet"
--   "Alchemist","2" takes the quest (needs to be done BEFORE the flowers count), "Alchemist","3" pays $500,000 and starts the potion.
-- The flowers: workspace.Flower1 (blue: only at night, a few spots on Cave / Graveyard / Remote Island), workspace.Flower2 (red, around the
-- Kingdom of Rose and Green Zone) are Parts with a TouchInterest: the character touches them. The yellow one (Flower3) is dropped by any enemy of the
-- second sea (Swan Pirates at the Kingdom of Rose are the fastest) - it may be a Part in the workspace or a tool in the backpack.
-- The flowers are lost when the character dies or leaves the server.
-- ---------------------------------------------------------------------------
local RACE = { t = -99, busy = false, state = nil, errs = 0, said = nil, swan = { label = "Swan Pirate", mob = "Swan Pirate", spawn = "Swan Pirate" } }
RACE.alch = Vector3.new(-2774, 71, -3568)

local function race_have(n)
    local colour = n == 1 and "blue" or n == 2 and "red" or "yellow"
    local function scan(parent)
        for _, t in ipairs(parent and ask(parent, "GetChildren") or {}) do
            if prop(t, "ClassName") == "Tool" then
                local nm = tostring(prop(t, "Name") or ""):lower()
                if nm:find("flower", 1, true) and (nm:find(tostring(n), 1, true) or nm:find(colour, 1, true)) then return true end
            end
        end
        return false
    end
    return scan(ask(lp, "FindFirstChild", "Backpack")) or scan(character())
end

function racev2_reset()
    RACE.t, RACE.busy, RACE.state, RACE.errs, RACE.said = -99, false, nil, 0, nil
end

local function race_step(msg)
    if RACE.said ~= msg then RACE.said = msg; log("auto race v2: " .. msg) end
    S.status = "race v2: " .. msg
end

local function race_stop(msg)
    S.attack, S.target, S.hold = false, nil, nil
    log("auto race v2: " .. msg)
    S.race_done = true
end

function racev2_brain()
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local sea = current_sea()
    if sea and sea ~= "Sea2" then race_stop("this works in the second sea only (this is " .. tostring(sea) .. ")"); return end

    if not RACE.busy and now - RACE.t > 3 then
        RACE.busy, RACE.t = true, now
        spawn(function()
            local st = comm("Alchemist", "1")
            if st == nil then RACE.errs = RACE.errs + 1 else RACE.errs = 0 end
            if st ~= RACE.state and st ~= nil then log("auto race v2: the Alchemist's state is " .. tostring(st)) end
            RACE.state = st
            RACE.busy = false
        end)
    end
    local st = RACE.state
    if st == nil then
        if RACE.errs >= 5 then race_stop("the server did not answer (" .. tostring(comm_err) .. ")") end
        S.status = "asking the Alchemist"
        return
    end
    if st == -2 then race_stop("done - the Alchemist has his money and your race is awakening"); return end
    if st == 5 then race_stop("the Alchemist says \"What are you?\" - this race cannot do the quest"); return end
    if st == -1 then race_stop("you are short of $500,000"); return end

    if st == 0 or st == 2 then
        race_step(st == 0 and "taking the quest from the Alchemist" or "paying the Alchemist $500,000")
        if inst_goto(RACE.alch + Vector3.new(0, 3, 0), 12) then
            inst_once("racetalk" .. st, 6, function()
                inst_talk("Alchemist")
                local a = comm("Alchemist", st == 0 and "2" or "3")
                log("auto race v2: the Alchemist answered: " .. tostring(a))
            end)
        end
        return
    end
    if st ~= 1 then race_stop("the Alchemist says you are not ready (answer " .. tostring(st) .. ")"); return end

    -- 1: the flowers - one that is lying in the world and is not carried yet; the yellow one is hunted when nothing lies there
    for n = 1, 3 do
        if not race_have(n) then
            local f = ask(workspace, "FindFirstChild", "Flower" .. n)
            local fp = f and prop(f, "Position")
            if fp and fp.X then
                race_step(string.format("going to the %s flower", n == 1 and "blue" or n == 2 and "red" or "yellow"))
                inst_goto(fp, 3)
                return
            end
        end
    end
    if not race_have(3) then
        BOSS.b, BOSS.q = RACE.swan, nil
        race_step("hunting Swan Pirates for the yellow flower")
        boss_brain()
        return
    end
    S.hold, S.attack, S.target = nil, false, nil
    race_step("waiting for the blue (night) / red flower to show up in the world")
end

-- ---------------------------------------------------------------------------
-- Auto Factory (Sea 2). The Factory (Locations "Factory", about 430,238,-433) has a CORE Respawn Marker at 428,183,-429: the Core boss (model "Core")
-- shows there when the Factory raid is on. While it is not up, the Factory Staff (Lv 800) around the building are farmed; the moment a Core is
-- alive the farm goes to it and does not leave until it is down.
-- ---------------------------------------------------------------------------

local FAC = { core = { label = "Core", mob = "Core", spawn = "Core", alias = { "CORE", "The Core" } },
    staff = { label = "Factory Staff", mob = "Factory Staff", spawn = "Factory Staff" }, said = nil, modes = { level = true, boss = true, chests = true },
    t = -99, up = false, seen = false, n = 0, active = false, t0 = 0, core_seen = false, cool = 0, prev_b = nil, prev_q = nil }

function factory_brain(force_core)
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local sea = current_sea()
    if sea and sea ~= "Sea2" then
        S.attack, S.target, S.hold = false, nil, nil
        log("auto factory: this works in the second sea only (this is " .. tostring(sea) .. ")")
        S.factory_done = true
        return
    end
    BOSS.q = nil
    if force_core or #boss_live(FAC.core, pos) > 0 then
        if FAC.said ~= "core" then FAC.said = "core"; log("auto factory: the Core is up - going for it") end
        BOSS.b = FAC.core
    else
        if FAC.said ~= "staff" then FAC.said = "staff"; log("auto factory: no Core yet - farming the Factory Staff while waiting") end
        BOSS.b = FAC.staff
    end
    boss_brain()
end

-- Auto Factory next to the other modes: the farm that is running (level, boss, chests) goes on until the Factory raid brings the Core -
-- its respawn marker is gone then (see BT) - and is interrupted AT ONCE: the character flies to the Core, kills it, and the farm continues
-- from where it was. A farm of any other kind (the puzzles, Sea 2 ...) is left alone.

function AUTO.fac_end(why)
    FAC.active, S.fac_active = false, false
    BOSS.b, BOSS.q = FAC.prev_b or BOSS.b, FAC.prev_q
    BOSS.seen, BOSS.asked, BOSS.last_d = false, false, 1e9
    S.attack, S.target, S.hold = false, nil, nil
    log("auto factory: " .. why .. " - back to the farm")
end

function AUTO.fac_poll(pos)
    local now = tick()
    if now - FAC.t < 1 then return end
    FAC.t = now
    local left = BT.left("Core")
    local up = false
    if left then
        FAC.seen = true
    else
        local any = FAC.seen
        if not any then
            local wo = ask(workspace, "FindFirstChild", "_WorldOrigin")
            for _, m in ipairs(wo and ask(wo, "GetChildren") or {}) do
                local nm = prop(m, "Name")
                if type(nm) == "string" and nm:find("Respawn Marker", 1, true) then any = true; break end
            end
        end
        local live = #boss_live(FAC.core, pos) > 0
        if live then FAC.core_seen = true end
        up = any or live
    end
    FAC.up = up
    FAC.n = up and FAC.n + 1 or 0
end

function AUTO.factory_off()
    if FAC.active then AUTO.fac_end("Auto Factory is off") end
end

-- true when this tick belongs to the Core
function AUTO.factory_event()
    if FAC.active and not S.fac_active then AUTO.fac_end("the farm was switched") end
    if not FAC.modes[S.mode] then
        if FAC.active then AUTO.fac_end("another mode started") end
        return false
    end
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then return FAC.active end
    local sea = current_sea()
    if sea and sea ~= "Sea2" then
        if FAC.active then AUTO.fac_end("this is not the second sea") end
        return false
    end
    AUTO.fac_poll(pos)
    if FAC.active then
        if not FAC.up then AUTO.fac_end("the Core is down"); return false end
        -- at the Factory and no Core in the world: it is not up (a marker is missing for another reason) - not looked for again for 10 minutes
        local cp = BOSS.fallback["Core"]
        if not FAC.core_seen and cp and (cp - pos).Magnitude < 250 then
            FAC.near_t = FAC.near_t or tick()
            if tick() - FAC.near_t > 8 then
                FAC.cool, FAC.near_t = tick() + 600, nil
                AUTO.fac_end("no Core at the Factory (looking again in 10 minutes)")
                return false
            end
        else
            FAC.near_t = nil
        end
        if not FAC.core_seen and tick() - FAC.t0 > 240 then
            FAC.cool = tick() + 600
            AUTO.fac_end("the Core did not show up in 4 minutes (looking again in 10)")
            return false
        end
        return true
    end
    if FAC.n >= 2 and tick() >= FAC.cool then
        FAC.active, FAC.t0, FAC.core_seen = true, tick(), false
        FAC.prev_b, FAC.prev_q = BOSS.b, BOSS.q
        S.fac_active = true
        BOSS.seen, BOSS.asked, BOSS.last_d = false, false, 1e9
        S.attack, S.target = false, nil
        log("auto factory: the Core is up - the farm is interrupted, flying to the Factory")
        return true
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Boat fly (Misc tab). Read from the game's own ShipService / ShipController and measured live on a Dinghy (2026-11-16, Calamity lua_exec):
-- a boat is a Model in workspace.Boats with a VehicleSeat; the boat is driven by the CLIENT of the player at the helm, which owns it
-- (isnetworkowner(seat) true while sitting; Humanoid.SeatPart and the seat's Occupant read nil here, the sign of sitting is the seat's SeatWeld,
-- Part1 = the character's HumanoidRootPart). The game holds the seat with BodyPosition (water height, spring P / D) and BodyVelocity (the
-- horizontal drive): with the spring P / D at 0 and the BodyVelocity's MaxForce at 0, writing the seat's AssemblyLinearVelocity moves the boat at
-- that speed in any direction, accurate up to about 500 studs/s; above about 600 the server puts the boat back. An instant jump of the boat or
-- of the character (a PivotTo / teleport of thousands of studs) is sent back by the server as well, so only the velocity is used.
-- (Bring boat / Teleport boat were built and worked - flying the character into the helm to sit, then cruising the boat - and were removed
-- on request 2026-11-16 to keep only the fly.)
-- ---------------------------------------------------------------------------
AUTO.boat = { cache = nil, cache_t = -99, busy = false, fly_last = nil, hold = nil }

function AUTO.boat_seated(b)
    local seat = b and ask(b, "FindFirstChild", "VehicleSeat")
    local sw = seat and ask(seat, "FindFirstChild", "SeatWeld")
    local p1 = sw and prop(sw, "Part1")
    return p1 ~= nil and p1 == my_root()
end

function AUTO.boat_find()
    local B = AUTO.boat
    local now = tick()
    if B.cache and now - B.cache_t < 1 and prop(B.cache, "Parent") then return B.cache end
    B.cache_t = now
    local bf = ask(workspace, "FindFirstChild", "Boats")
    local found, how
    local list = {}
    local me = prop(lp, "Name")
    for _, b in ipairs(bf and ask(bf, "GetChildren") or {}) do
        if ask(b, "FindFirstChild", "VehicleSeat") then
            list[#list + 1] = b
            if not found and AUTO.boat_seated(b) then found, how = b, "you sit in it" end
            if not found then
                local ov = ask(b, "FindFirstChild", "Owner")
                local v = ov and prop(ov, "Value")
                local a = ask(b, "GetAttribute", "Owner")
                if v == lp or v == me or a == me or a == lp or a == prop(lp, "UserId") then found, how = b, "it is marked as yours" end
            end
        end
    end
    if not found and #list > 0 then
        local r = my_root()
        local pos = r and prop(r, "Position")
        local bd
        for _, b in ipairs(list) do
            local sp = prop(ask(b, "FindFirstChild", "VehicleSeat"), "Position")
            local d = (pos and sp and sp.X) and (sp - pos).Magnitude or 1e9
            if not bd or d < bd then found, bd = b, d end
        end
        how = #list == 1 and "the only boat in the world" or "no owner mark found, the nearest of several"
    end
    if found and B.cache ~= found then
        local names = {}
        for _, c in ipairs(ask(found, "GetChildren") or {}) do names[#names + 1] = tostring(prop(c, "Name")) end
        log(string.format("boat: using %s (%s) - %s", tostring(prop(found, "Name")), table.concat(names, ", "), how or "?"))
    end
    if found and B.cache ~= found then
        local bps = ask(found, "FindFirstChild", "VehicleSeat")
        local bpp = bps and ask(bps, "FindFirstChild", "BodyPosition")
        if bpp and prop(bpp, "P") == 0 and not B.spring then
            pcall(function() bpp.P = 10000; bpp.D = 300 end)
            log("boat: the water-height spring was left off by an earlier run - put back")
        end
    end
    B.cache = found
    return found
end

-- the boat Model moved to pos (its rotation stays) and the seat's BodyPosition told to hold it there
-- The game's own holding forces on the seat, off for the flight and on again after: BodyPosition (water height, spring P / D) and
-- BodyVelocity (the horizontal drive; its MaxForce 0 lets the seat's own velocity through). Measured live 2026-11-16: with both off, writing
-- the seat's AssemblyLinearVelocity moves the boat at that speed in any direction (200 -> 182 studs/s, 100 up -> 98, diagonal 235) and it
-- stays owned. MaxForce is not readable with .MaxForce here, gethiddenproperty reads it.
function AUTO.boat_spring(b, on)
    local B = AUTO.boat
    local seat = b and ask(b, "FindFirstChild", "VehicleSeat")
    local bp = seat and ask(seat, "FindFirstChild", "BodyPosition")
    local bv = seat and ask(seat, "FindFirstChild", "BodyVelocity")
    if not bp then return end
    if on then
        if B.spring and B.spring.bp == bp then
            pcall(function() bp.P = B.spring.P; bp.D = B.spring.D end)
            if bv and B.spring.mf then pcall(function() bv.MaxForce = B.spring.mf end) end
            B.spring = nil
        end
    else
        if B.spring and B.spring.bp == bp and tick() - B.spring.t < 2 then return end      -- set again every 2 s, not every tick
        if not B.spring then
            local okm, mf = false, nil
            if bv then okm, mf = pcall(gethiddenproperty, bv, "MaxForce") end
            if not (okm and mf and mf.X) then mf = Vector3.new(1e8, 0, 1e8) end
            B.spring = { bp = bp, P = prop(bp, "P") or 10000, D = prop(bp, "D") or 300, mf = mf }
        end
        B.spring.t = tick()
        pcall(function() bp.P = 0; bp.D = 0 end)
        if bv then pcall(function() bv.MaxForce = Vector3.new(0, 0, 0) end) end
    end
end

function AUTO.boat_fly_tick()
    local B = AUTO.boat
    if not CFG.BOAT_FLY then
        if B.spring and not B.busy then AUTO.boat_spring(B.cache, true); log("boat fly: off - the boat settles back onto the water") end
        B.fly_last, B.hold = nil, nil
        return
    end
    local now = tick()
    local dt = B.fly_last and math.min(now - B.fly_last, 0.1) or 0.03
    B.fly_last = now
    local b = AUTO.boat_find()
    if not b then say("boat_fly", "boat fly: no boat of yours in the world"); return end
    if not AUTO.boat_seated(b) then
        if B.spring then AUTO.boat_spring(b, true) end
        B.hold = nil
        say("boat_fly", "boat fly: sit at the helm of your boat first")
        return
    end
    AUTO.boat_spring(b, false)
    local seat = ask(b, "FindFirstChild", "VehicleSeat")
    if not seat then return end
    local cam = workspace.CurrentCamera
    local cf = cam and prop(cam, "CFrame")
    local d = Vector3.new(0, 0, 0)
    if cf and foreground() and type(iskeydown) == "function" then
        local look, right = cf.LookVector, cf.RightVector
        if iskeydown(0x57) then d = d + look end
        if iskeydown(0x53) then d = d - look end
        if iskeydown(0x44) then d = d + right end
        if iskeydown(0x41) then d = d - right end
        if iskeydown(0x20) then d = d + Vector3.new(0, 1, 0) end
        if iskeydown(0xA2) then d = d - Vector3.new(0, 1, 0) end
    end
    -- the velocity itself, every tick (zero when no key is down: the boat stays where it is)
    local vel = d.Magnitude > 0.01 and d.Unit * math.min(CFG.BOAT_SPEED, 500) or Vector3.new(0, 0, 0)       -- above ~600 the server puts the boat back
    pcall(function() seat.AssemblyLinearVelocity = vel end)
    say("boat_fly", string.format("boat fly: on (%d studs/s)", CFG.BOAT_SPEED))
end

-- ---------------------------------------------------------------------------
-- Auto Raid (Sea 3), read from the game and from one real raid, 2026-11-29:
--   * the chip: CommF_ "RaidsNpc","Select",<theme> answers 1 and puts a "Special Microchip" Tool in the backpack ($100,000, or a fruit; the
--     Mysterious Scientist says once every 2 hours); a string answer is the reason it was refused. Themes: Flame Ice Quake Light Dark Spider
--     Magma Buddha Sand (Raids module); "RaidsNpc","Check" answers (true, { Dough = true, Phoenix = false } - the advanced ones unlocked).
--   * the start: the ClickDetector of workspace.Map["Boat Castle"].RaidSummon2.Button.Main (fireclickdetector worked from 76 studs).
--     About 3 s later the character is moved to RaidIsland1 (workspace.Map.RaidMap.RaidIsland1, x about 71,700, z about 4,560) and the player
--     attribute IslandRaiding is true until the raid is over (false before and after).
--   * the enemies (Bladesmith, Sorcerer: about 7,000 HP) appear in workspace.Enemies one by one over the first 20 s.
--   * Remotes.Raids events: "StartTimer" (seconds, started at) and "Finished".
-- A whole raid, watched 2026-11-29 (352 s): RaidIsland1..5 appear one after the other in workspace.Map.RaidMap, each about 1,200-1,500 studs
-- further along z (z 4,560 / 6,000 / 7,500 / 8,700 ...), with water in between (the character swims there and the velocity does nothing: it is
-- flown high between the islands); nothing moves the character, it has to fly on when no enemy is alive. The enemies come in waves
-- (3 to 19 alive at once). IslandRaiding turns false when the raid is over. A second chip is refused with "You must wait 01:48 hours to buy
-- another Special Microchip for $100,000. Use a physical fruit to ignore this cooldown." - a physical fruit (a Tool "<Name> Fruit") held in the
-- hand pays for the chip instead.
-- ---------------------------------------------------------------------------
-- the fruits of the game (ReplicatedStorage.FruitInfo, 42 of them, 2026-11-29) in the order of their usual shop price, the cheapest first: the
-- game does not give the prices to the client, these are the usual beli prices (Rocket 5k ... Kitsune 8M, Dragon 15M). The names are the game's
-- (Lightning, Tiger, Gas and Magnet are new names; the old Rumble and Leopard do not exist any more).
AUTO.raid_fruits = { "Rocket-Rocket", "Spin-Spin", "Blade-Blade", "Spring-Spring", "Bomb-Bomb", "Smoke-Smoke", "Spike-Spike", "Flame-Flame", "Ice-Ice",
    "Sand-Sand", "Dark-Dark", "Eagle-Eagle", "Diamond-Diamond", "Light-Light", "Rubber-Rubber", "Ghost-Ghost", "Magma-Magma", "Quake-Quake", "Buddha-Buddha",
    "Love-Love", "Creation-Creation", "Spider-Spider", "Sound-Sound", "Phoenix-Phoenix", "Portal-Portal", "Lightning-Lightning", "Pain-Pain", "Blizzard-Blizzard",
    "Gravity-Gravity", "Mammoth-Mammoth", "T-Rex-T-Rex", "Dough-Dough", "Shadow-Shadow", "Venom-Venom", "Control-Control", "Gas-Gas", "Spirit-Spirit",
    "Yeti-Yeti", "Tiger-Tiger", "Magnet-Magnet", "Kitsune-Kitsune", "Dragon-Dragon" }
AUTO.raid = { started = false, busy = false, chip_t = -99, fails = 0, click_t = -99, empty_since = nil, said = nil, isl = {}, started_t = nil }

function AUTO.raid_reset()
    local R = AUTO.raid
    R.started, R.busy, R.chip_t, R.fails, R.click_t, R.empty_since, R.said, R.isl, R.started_t = false, false, -99, 0, -99, nil, nil, {}, nil
    R.host_t0, R.travel, R.bought_t = nil, nil, nil
end

local function raid_step(msg)
    local R = AUTO.raid
    if R.said ~= msg then R.said = msg; log("auto raid: " .. msg) end
    S.status = "raid: " .. msg
end

local function raid_have_chip()
    for _, parent in ipairs({ ask(lp, "FindFirstChild", "Backpack"), character() }) do
        if parent and ask(parent, "FindFirstChild", "Special Microchip") then return true end
    end
    return false
end

-- every live enemy, nearest first (in a raid the world's own enemies are far away, only the raid's are near)
local function raid_enemies(from, around)
    local out = {}
    local f = enemies_folder()
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        if enemy_alive(m) then
            local rt = ask(m, "FindFirstChild", "HumanoidRootPart")
            local p = rt and prop(rt, "Position")
            if p and p.X and (not around or (p - around).Magnitude < 550) then out[#out + 1] = { model = m, pos = p, d = (p - from).Magnitude } end
        end
    end
    table.sort(out, function(a, b) return a.d < b.d end)
    return out
end

-- The highest-numbered island in workspace.Map.RaidMap and the middle of its parts. An island streams in part by part: its centre is
-- recomputed every second while the number of parts grows, and the island counts as LOADED (the 4th value) only when it has 10 parts or more and
-- the number has not changed for 1.5 s (RaidIsland1 has 36). Before, the centre was taken from the first parts that were there and kept - a
-- wrong one sent the character circling over the water.
local function raid_newest_island()
    local R = AUTO.raid
    local now = tick()
    local map = ask(workspace, "FindFirstChild", "Map")
    local rm = map and ask(map, "FindFirstChild", "RaidMap")
    local best, bn, names = nil, -1, {}
    for _, c in ipairs(rm and ask(rm, "GetChildren") or {}) do
        local nm = prop(c, "Name")
        if type(nm) == "string" then
            names[#names + 1] = nm
            local n = tonumber(nm:match("(%d+)$")) or 0
            if n > bn then best, bn = c, n end
        end
    end
    if not best then return nil, nil, names, false end
    local nm = prop(best, "Name")
    local rec = R.isl[nm]
    if not rec then rec = { n = 0, t_change = now, t_calc = -99, c = nil }; R.isl[nm] = rec end
    if now - rec.t_calc >= 1 then
        rec.t_calc = now
        local xs, zs, ys, ps = {}, {}, {}, {}
        for _, part in ipairs(ask(best, "GetChildren") or {}) do
            local pp = ask(part, "IsA", "BasePart") and prop(part, "Position")
            if pp and pp.X then ps[#ps + 1] = pp; xs[#xs + 1] = pp.X; zs[#zs + 1] = pp.Z; ys[#ys + 1] = pp.Y end
        end
        if #ps ~= rec.n then rec.n, rec.t_change = #ps, now end
        if #ps > 0 then
            table.sort(xs); table.sort(zs); table.sort(ys)
            local mx, mz = xs[(#xs + 1) // 2], zs[(#zs + 1) // 2]
            local sum, cnt = Vector3.new(0, 0, 0), 0
            for _, pp in ipairs(ps) do
                if math.abs(pp.X - mx) < 700 and math.abs(pp.Z - mz) < 700 then sum, cnt = sum + pp, cnt + 1 end
            end
            rec.c = cnt > 0 and sum / cnt or Vector3.new(mx, ys[(#ys + 1) // 2], mz)
        end
    end
    return rec.c, nm, names, (rec.n >= 10 and now - rec.t_change >= 1.5), rec.n
end

function AUTO.raid_brain()
    local R = AUTO.raid
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local sea = current_sea()
    if sea and sea ~= "Sea3" then
        log("auto raid: this works in the third sea only (this is " .. tostring(sea) .. ")")
        S.attack, S.target, S.hold = false, nil, nil
        S.raid_done = true
        return
    end

    if ask(lp, "GetAttribute", "IslandRaiding") == true then
        -- ---- in the raid: the nearest enemy, always
        if not R.started then R.started, R.started_t = true, now; log("auto raid: the raid is on") end
        local ip, iname, names, loaded, nparts = raid_newest_island()
        local list = raid_enemies(pos, ip)
        local t = list[1]
        if #list > 2 then
            -- the enemy with the most others around it: one swing hits everything within about 65 studs of the character, so the middle of a
            -- group is the best place to hover
            local bs
            for _, e in ipairs(list) do
                if e.d < 250 then
                    local n = 0
                    for _, o in ipairs(list) do
                        if o ~= e and (o.pos - e.pos).Magnitude < 45 then n = n + 1 end
                    end
                    local score = n * 30 - e.d * 0.1
                    if not bs or score > bs then bs, t = score, e end
                end
            end
        end
        if t then
            R.empty_since, R.travel = nil, nil
            S.target = t.model
            S.hold = t.pos + Vector3.new(0, CFG.HOVER, 0)
            S.attack = true
            equip_melee()
            raid_step(string.format("fighting (%d enemies)", #list))
        else
            S.target, S.attack = nil, false
            R.empty_since = R.empty_since or now
            if now - R.empty_since <= 1.2 or not ip then
                raid_step("no enemy alive yet")
            elseif not loaded then
                -- the island is still streaming in: stay where it is safe and wait (its centre is not known well yet)
                S.hold = Vector3.new(pos.X, math.max(pos.Y, ip.Y + 40), pos.Z)
                raid_step(string.format("waiting for %s to load (%d parts so far)", tostring(iname), nparts or 0))
            else
                local flat = Vector3.new(ip.X - pos.X, 0, ip.Z - pos.Z).Magnitude
                local cruise = ip.Y + 110
                local tr = R.travel
                if not tr or tr.name ~= iname then tr = { name = iname, leg = flat > 150 and "climb" or "descend" }; R.travel = tr end
                -- three legs: up (over the water nothing but air), across at that height, down over the island - a straight diagonal dipped into
                -- the sea between the islands and the character swam
                if tr.leg == "climb" then
                    S.hold = Vector3.new(pos.X, cruise, pos.Z)
                    if pos.Y > cruise - 25 then tr.leg = "cross" end
                    raid_step("no enemy alive - climbing to cross to " .. tostring(iname))
                elseif tr.leg == "cross" then
                    S.hold = Vector3.new(ip.X, cruise, ip.Z)
                    if flat < 150 then tr.leg = "descend" end
                    raid_step("no enemy alive - crossing to " .. tostring(iname))
                else
                    S.hold = ip + Vector3.new(0, 25, 0)
                    raid_step("on " .. tostring(iname) .. " - waiting for the next wave (map: " .. table.concat(names, ", ") .. ")")
                end
            end
        end
        return
    end

    if R.started then
        log(string.format("auto raid: the raid is over (%.0f s)", now - (R.started_t or now)))
        S.attack, S.target, S.hold = false, nil, nil
        S.raid_done = true
        return
    end

    -- ---- not in a raid: the button's place first when joining, else a chip, then the button
    local with = (tostring(CFG.RAID_WITH):find("Host", 1, true)) and "Host" or "Solo"
    -- The chip is used up at the click and the character is moved about 3 s later: in that time there is no chip and no raid yet, and a new chip was
    -- bought (a second $100,000, or a second fruit). So: no buying within 25 s of a click, and none while a purchase is still arriving.
    if now - R.click_t < 25 then
        S.target, S.attack = nil, false
        raid_step("the raid button was clicked - waiting for the raid to start")
        return
    end
    if R.bought_t and now - R.bought_t < 8 and not raid_have_chip() then
        raid_step("waiting for the chip to arrive")
        return
    end
    if not raid_have_chip() then
        S.attack, S.target, S.hold = false, nil, nil
        if R.fails >= 3 then
            log("auto raid: no Special Microchip could be bought - stopping")
            S.raid_done = true
            return
        end
        if not R.busy and now - R.chip_t > 6 then
            R.busy, R.chip_t = true, now
            raid_step("buying a Special Microchip (" .. tostring(CFG.RAID_THEME) .. ", " .. tostring(CFG.RAID_PAY) .. ")")
            spawn(function()
                -- paying with a fruit: the physical fruit (a Tool "<Name> Fruit") is held out first and is used up by the trade
                local function with_fruit()
                    local tool
                    for _, parent in ipairs({ character(), ask(lp, "FindFirstChild", "Backpack") }) do
                        for _, t in ipairs(parent and ask(parent, "GetChildren") or {}) do
                            local nm = prop(t, "Name")
                            if not tool and type(nm) == "string" and nm:match("^.+ Fruit$") then tool = t end
                        end
                    end
                    if not tool then
                        -- Auto Store Fruit puts every physical fruit away at once, so the fruit is taken out of the storage ("LoadFruit" - what the
                        -- inventory's equip does; an answer of true = it is in the backpack now), the cheapest first; the store is paused meanwhile
                        S.store_hold = tick() + 40
                        for _, nm in ipairs(AUTO.raid_fruits) do
                            local r = comm("LoadFruit", nm)
                            if r == true then
                                log("auto raid: took " .. nm .. " out of the storage to pay with")
                                break
                            end
                        end
                        local t1 = tick()
                        while not tool and tick() - t1 < 3 do
                            task.wait(0.2)
                            for _, parent in ipairs({ character(), ask(lp, "FindFirstChild", "Backpack") }) do
                                for _, t in ipairs(parent and ask(parent, "GetChildren") or {}) do
                                    local nm = prop(t, "Name")
                                    if not tool and type(nm) == "string" and nm:match("^.+ Fruit$") then tool = t end
                                end
                            end
                        end
                    end
                    if not tool then S.store_hold = tick() + 2; log("auto raid: no fruit to pay with (none in the hands, none in the storage)"); return nil end
                    log("auto raid: paying with " .. tostring(prop(tool, "Name")) .. " (it is used up)")
                    local h = humanoid_of(character())
                    if prop(tool, "Parent") ~= character() and h then pcall(function() h:EquipTool(tool) end) end
                    local t0 = tick()
                    while prop(tool, "Parent") ~= character() and tick() - t0 < 3 do task.wait(0.1) end
                    return comm("RaidsNpc", "Select", CFG.RAID_THEME)
                end
                local pay = tostring(CFG.RAID_PAY)
                if pay:find("then a fruit", 1, true) then pay = "Both" end
                local a
                if pay == "Fruit" then
                    a = with_fruit()
                else
                    a = comm("RaidsNpc", "Select", CFG.RAID_THEME)
                    if a ~= 1 and pay == "Both" and type(a) == "string" and a:lower():find("fruit", 1, true) then
                        log("auto raid: the chip is on cooldown - " .. a)
                        a = with_fruit()
                    end
                end
                log("auto raid: the Mysterious Scientist answered " .. tostring(a) .. (comm_err and (" (error: " .. comm_err .. ")") or ""))
                if a ~= 1 then R.fails = R.fails + 1 else R.bought_t = tick() end
                S.store_hold = tick() + 4              -- a fruit that was not used up goes back into the storage after that
                R.busy = false
            end)
        end
        return
    end

    local map = ask(workspace, "FindFirstChild", "Map")
    local castle = map and ask(map, "FindFirstChild", "Boat Castle")
    local summon = castle and ask(castle, "FindFirstChild", "RaidSummon2")
    local button = summon and ask(summon, "FindFirstChild", "Button")
    local main = button and ask(button, "FindFirstChild", "Main")
    local cd = main and ask(main, "FindFirstChild", "ClickDetector")
    local bp = main and prop(main, "Position")
    if not (cd and bp and bp.X) then
        raid_step("the raid button is not loaded - flying to the Boat Castle")
        S.hold = Vector3.new(-5048, 330, -2967)
        return
    end
    S.target, S.attack = nil, false
    S.hold = bp + Vector3.new(0, 6, 0)
    if (bp - pos).Magnitude < 60 then
        if with == "Host" then
            R.host_t0 = R.host_t0 or now
            local near = 0
            for _, pl in ipairs(ask(game:GetService("Players"), "GetPlayers") or {}) do
                if pl ~= lp then
                    local ch = prop(pl, "Character")
                    local rt = ch and ask(ch, "FindFirstChild", "HumanoidRootPart")
                    local pp = rt and prop(rt, "Position")
                    if pp and pp.X and (pp - bp).Magnitude < 120 then near = near + 1 end
                end
            end
            if now - R.host_t0 < 30 then
                raid_step(string.format("waiting for other players at the button (%d s left, %d near)", 30 - (now - R.host_t0), near))
                return
            end
        end
        raid_step("starting the raid")
        if now - R.click_t > 6 then
            R.click_t = now
            if type(fireclickdetector) == "function" then pcall(fireclickdetector, cd) else log("auto raid: fireclickdetector is missing") end
        end
    else
        raid_step("flying to the raid button")
    end
end

-- ---------------------------------------------------------------------------
-- Auto Dough Prince (Sea 3, Cake Land), read from the game 2026-11-30:
--   * the NPC next to the Cake Land entrance (workspace.NPCs, the model with the player-like name, about -2138, 69, -12326) answers
--     CommF_:InvokeServer("CakePrinceSpawner") with "We still need to defeat <Color=Yellow>488<Color=/> more enemies before the portal opens!"
--     - the number is the count of Cake Land enemies still to kill (500 in all). Asking is free and changes nothing.
--   * when the count is 0 a black portal opens behind the NPC. NOT SEEN YET: what the call answers then, where the portal is and what comes out
--     of it. So after the 500 the script asks again, logs the answer in full, looks for a Cake Prince / Dough King boss and for a portal near the NPC,
--     and fights the boss when it finds one - the log says what it saw so the rest can be built from it.
-- The 500 are killed with the farm's remote attack (one report hits up to 10 enemies, "Bring enemies" gathers them): the Cake Land enemies
-- Cookie Crafter, Cake Guard, Baking Staff, Head Baker are hunted, nearest first.
-- ---------------------------------------------------------------------------
AUTO.dough = { mobs = { ["Cookie Crafter"] = true, ["Cake Guard"] = true, ["Baking Staff"] = true, ["Head Baker"] = true },
    npc = Vector3.new(-2138, 69, -12326), left = nil, text = nil, t = -99, busy = false, said = nil, ready_t = nil, ask_t = -99, boss_said = false }

function AUTO.dough_reset()
    local D = AUTO.dough
    D.left, D.text, D.t, D.busy, D.said, D.ready_t, D.ask_t, D.boss_said = nil, nil, -99, false, nil, nil, -99, false
end

local function dough_step(msg)
    local D = AUTO.dough
    if D.said ~= msg then D.said = msg; log("auto dough prince: " .. msg) end
    S.status = "dough prince: " .. msg
end

function AUTO.dough_brain()
    local D = AUTO.dough
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local sea = current_sea()
    if sea and sea ~= "Sea3" then
        log("auto dough prince: this works in the third sea only (this is " .. tostring(sea) .. ")")
        S.attack, S.target, S.hold = false, nil, nil
        S.dough_done = true
        return
    end
    -- the count, asked every 5 s
    if not D.busy and now - D.t > 5 then
        D.busy, D.t = true, now
        spawn(function()
            local a = comm("CakePrinceSpawner")
            if type(a) == "string" then
                D.text = a
                local n = a:match("<Color=Yellow>(%d+)<Color=/>")
                D.left = n and tonumber(n) or 0
            end
            D.busy = false
        end)
    end
    if D.left == nil then dough_step("asking the NPC how many enemies are left"); return end

    if D.left > 0 then
        -- ---- the 500: the nearest Cake Land enemy
        local best, bd
        local f = enemies_folder()
        for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
            if D.mobs[prop(m, "Name")] and enemy_alive(m) then
                local rt = ask(m, "FindFirstChild", "HumanoidRootPart")
                local p = rt and prop(rt, "Position")
                if p and p.X then
                    local d = (p - pos).Magnitude
                    if not bd or d < bd then best, bd = { model = m, pos = p }, d end
                end
            end
        end
        if best then
            S.target = best.model
            S.hold = best.pos + Vector3.new(0, CFG.HOVER, 0)
            S.attack = true
            equip_melee()
            dough_step(string.format("%d enemies left to defeat", D.left))
        else
            S.target, S.attack = nil, false
            S.hold = D.npc + Vector3.new(0, 40, 0)
            dough_step(string.format("%d left - no Cake Land enemy loaded, going to the NPC's side of the island", D.left))
        end
        return
    end

    -- ---- the count is 0
    D.ready_t = D.ready_t or now
    S.target, S.attack = nil, false
    -- a boss that came out of the portal
    local f = enemies_folder()
    for _, m in ipairs(f and ask(f, "GetChildren") or {}) do
        local nm = prop(m, "Name")
        if type(nm) == "string" and (nm:find("Cake Prince", 1, true) or nm:find("Dough King", 1, true)) and enemy_alive(m) then
            local rt = ask(m, "FindFirstChild", "HumanoidRootPart")
            local p = rt and prop(rt, "Position")
            if p and p.X then
                if not D.boss_said then D.boss_said = true; log("auto dough prince: " .. nm .. " is up - fighting it") end
                S.target, S.hold, S.attack = m, p + Vector3.new(0, CFG.HOVER, 0), true
                equip_melee()
                dough_step("fighting " .. nm)
                return
            end
        end
    end
    S.hold = D.npc + Vector3.new(0, 6, 0)
    if now - D.ask_t > 8 then
        D.ask_t = now
        spawn(function()
            local a = comm("CakePrinceSpawner")
            log("auto dough prince: the 500 are done - the NPC answers: " .. tostring(a))
            local near = {}
            local map = ask(workspace, "FindFirstChild", "Map")
            for _, c in ipairs(map and ask(map, "GetDescendants") or {}) do
                local nm = prop(c, "Name")
                if type(nm) == "string" and nm:lower():find("portal", 1, true) then
                    local pp = ask(c, "IsA", "BasePart") and prop(c, "Position")
                    if pp and pp.X and (pp - D.npc).Magnitude < 150 then near[#near + 1] = nm .. " " .. tostring(pp) end
                end
            end
            log("auto dough prince: portal-like parts within 150 studs of the NPC: " .. (#near > 0 and table.concat(near, ", ") or "none"))
        end)
    end
    dough_step("the 500 are done - waiting at the NPC for the portal / the boss")
    if now - D.ready_t > 300 then
        log("auto dough prince: nothing came out in 5 minutes - stopping")
        S.dough_done = true
    end
end

-- ---------------------------------------------------------------------------
-- Auto Bartilo quest (Sea 2; also what opens the Colosseum cells). Read from DialoguesList.Bartilo and PlayerScripts.BartiloQuestPro, 2026-11-15:
--   CommF_ "BartiloQuestProgress"          -> { KilledBandits, KilledSpring, DidPlates }
--   CommF_ "BartiloQuestProgress","Bartilo" -> 0 not done (take the quest), 1 the 50 Swan Pirates are down (Jeremy next), 2 Jeremy is down (the plates),
--                                              3 done
--   1. StartQuest "BartiloQuest",1 : "Swan's Raid", 50 Swan Pirates     2. kill Jeremy (Spring-Spring, Lv 850)
--   3. Map.Dressrosa.BartiloPlates.Plate1..Plate8: stepped on in the order 1..8 (a wrong order resets after the eighth), then
--      CommF_ "BartiloQuestProgress","DidPlates" -> true
-- ---------------------------------------------------------------------------
local BART = { t = -99, busy = false, pq = nil, st = nil, errs = 0, asked = nil, hidden_t = nil, plate_i = 1, plate_t = nil, tries = 0, said = nil,
    q = { key = "BartiloQuest", idx = 1, level = 850, name = "Swan's Raid", mob = "Swan Pirate", count = 50 },
    jeremy = { label = "Jeremy", mob = "Jeremy", spawn = "Jeremy" } }
BART.plates = { Vector3.new(-1850, 13, 1750), Vector3.new(-1858, 19, 1712), Vector3.new(-1803, 16, 1750), Vector3.new(-1858, 16, 1724),
    Vector3.new(-1869, 15, 1681), Vector3.new(-1800, 16, 1684), Vector3.new(-1819, 14, 1717), Vector3.new(-1813, 14, 1724) }

local function bart_step(msg)
    if BART.said ~= msg then BART.said = msg; log("auto bartilo: " .. msg) end
    S.status = "bartilo: " .. msg
end
local function bart_stop(msg)
    S.attack, S.target, S.hold = false, nil, nil
    log("auto bartilo: " .. msg)
    S.bartilo_done = true
end

function AUTO.bartilo_reset()
    BART.t, BART.busy, BART.pq, BART.st, BART.errs, BART.asked, BART.hidden_t = -99, false, nil, nil, 0, nil, nil
    BART.plate_i, BART.plate_t, BART.tries, BART.said = 1, nil, 0, nil
end

function AUTO.bartilo()
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local sea = current_sea()
    if sea and sea ~= "Sea2" then bart_stop("this works in the second sea only (this is " .. tostring(sea) .. ")"); return end

    if not BART.busy and now - BART.t > 2.5 then
        BART.busy, BART.t = true, now
        spawn(function()
            local pq = comm("BartiloQuestProgress")
            local st = comm("BartiloQuestProgress", "Bartilo")
            if type(pq) == "table" then BART.pq, BART.errs = pq, 0 else BART.errs = BART.errs + 1 end
            if st ~= BART.st and st ~= nil then log("auto bartilo: Bartilo's state is " .. tostring(st)) end
            BART.st = st
            BART.busy = false
        end)
    end
    local pq = BART.pq
    if not pq then
        if BART.errs >= 5 then bart_stop("the server did not answer (" .. tostring(comm_err) .. ")") end
        S.status = "reading the Bartilo quest"
        return
    end
    if (pq.KilledBandits and pq.KilledSpring and pq.DidPlates) or BART.st == 3 then bart_stop("the Bartilo quest is done"); return end

    -- 1. the Swan Pirates
    if not pq.KilledBandits then
        if not BART.asked then
            BART.asked = now
            log("auto bartilo: taking \"Swan's Raid\" (50 Swan Pirates)")
            start_quest(BART.q)
        elseif now - BART.asked > 8 then
            local ui, hidden = quest_progress(BART.q)
            if ui then
                S.kills, BART.hidden_t = ui, nil
            elseif hidden and S.panel_seen and not comm_locked() then
                BART.hidden_t = BART.hidden_t or now
                if now - BART.hidden_t > 6 then
                    BART.hidden_t, BART.asked = nil, now
                    log("auto bartilo: the quest panel is gone - asking for the quest again")
                    start_quest(BART.q)
                end
            else
                BART.hidden_t = nil
            end
        end
        BOSS.b, BOSS.q = RACE.swan, nil
        bart_step("defeating 50 Swan Pirates")
        boss_brain()
        return
    end

    -- 2. Jeremy
    if not pq.KilledSpring then
        BOSS.b, BOSS.q = BART.jeremy, nil
        bart_step("fighting Jeremy")
        boss_brain()
        return
    end

    -- 3. the plates, in order
    if not pq.DidPlates then
        local plates = inst_map("Dressrosa", "BartiloPlates")
        local i = BART.plate_i
        if i <= 8 then
            local pl = plates and ask(plates, "FindFirstChild", "Plate" .. i)
            local pp = pl and prop(pl, "Position")
            if not (pp and pp.X) then pp = BART.plates[i] end
            bart_step(string.format("plate %d of 8", i))
            if inst_goto(pp + Vector3.new(0, 1.5, 0), 3) then
                BART.plate_t = BART.plate_t or now
                if now - BART.plate_t > 0.8 then BART.plate_i, BART.plate_t = i + 1, nil end
            else
                BART.plate_t = nil
            end
        else
            S.hold = nil
            inst_once("bartplates", 4, function()
                local a = comm("BartiloQuestProgress", "DidPlates")
                log("auto bartilo: DidPlates answered " .. tostring(a))
                BART.tries = BART.tries + 1
                if a ~= true then
                    BART.plate_i = 1                                      -- a wrong order / a missed step: again from the first plate
                    if BART.tries >= 3 then bart_stop("the plates were refused three times - stopping") end
                end
            end)
        end
        return
    end
    bart_step("waiting for the server to confirm")
end

-- ---------------------------------------------------------------------------
-- Auto Race V3 (Sea 2). Read from DialoguesList.NPCs.Wenlocktoad ("arowe"), 2026-11-15:
--   CommF_ "Wenlocktoad","1" -> the state: 0 not started, 1 task running ("Wenlocktoad","info" = its text), 2 task done (pay $2,000,000), -1 short of
--   the money, -2 done, 5 "What are you?", nothing = not possible (Race V2 first); "2" takes the task, "3" pays.
-- The task depends on the race and it starts over in every server, so it is taken first thing (state 0 -> "2"):
--   Human: defeat Diamond, Jeremy and Orbitus     Mink: collect 30 chests     Fishman: defeat a naturally spawned Sea Beast
--   Angel (the race is called "Skypiea" in the game's data): kill a player of the Angel race
-- ---------------------------------------------------------------------------
local R3 = { t = -99, busy = false, st = nil, errs = 0, info = nil, done = {}, cur = nil, kills0 = 0, said = nil,
    human = { { label = "Diamond", mob = "Diamond", spawn = "Diamond" }, { label = "Jeremy", mob = "Jeremy", spawn = "Jeremy" },
        { label = "Orbitus", mob = "Orbitus", spawn = "Orbitus" } } }

local function r3_step(msg)
    if R3.said ~= msg then R3.said = msg; log("auto race v3: " .. msg) end
    S.status = "race v3: " .. msg
end
local function r3_stop(msg)
    S.attack, S.target, S.hold = false, nil, nil
    log("auto race v3: " .. msg)
    S.racev3_done = true
end
local function my_race()
    local d = ask(lp, "FindFirstChild", "Data")
    local v = d and ask(d, "FindFirstChild", "Race")
    local x = v and prop(v, "Value")
    return type(x) == "string" and x or nil
end

function AUTO.racev3_reset()
    R3.t, R3.busy, R3.st, R3.errs, R3.info, R3.done, R3.cur, R3.said = -99, false, nil, 0, nil, {}, nil, nil
end

function AUTO.racev3()
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not pos then S.hold, S.attack, S.status = nil, false, "no character"; return end
    local sea = current_sea()
    if sea and sea ~= "Sea2" then r3_stop("this works in the second sea only (this is " .. tostring(sea) .. ")"); return end

    if not R3.busy and now - R3.t > 3 then
        R3.busy, R3.t = true, now
        spawn(function()
            local st = comm("Wenlocktoad", "1")
            if st == nil then R3.errs = R3.errs + 1 else R3.errs = 0 end
            if st ~= R3.st and st ~= nil then log("auto race v3: arowe's state is " .. tostring(st)) end
            R3.st = st
            if st == 1 then
                local info = comm("Wenlocktoad", "info")
                if info ~= R3.info then R3.info = info; log("auto race v3: the task: " .. tostring(info)) end
            end
            R3.busy = false
        end)
    end
    local st = R3.st
    if st == nil then
        if R3.errs >= 4 then r3_stop("the server did not answer (" .. tostring(comm_err) .. ") - Race V3 needs Race V2 first (the Alchemist)") end
        S.status = "asking arowe"
        return
    end
    if st == -2 then r3_stop("done - Race V3 is yours"); return end
    if st == -1 then r3_stop("you are short of $2,000,000"); return end
    if st == 5 then r3_stop("arowe says \"What are you?\" - this race cannot do the quest"); return end
    if st == 0 or st == 2 then
        r3_step(st == 0 and "taking the task from arowe" or "paying arowe $2,000,000")
        S.hold, S.attack, S.target = nil, false, nil
        inst_once("r3talk" .. st, 6, function()
            inst_talk("Wenlocktoad")
            local a = comm("Wenlocktoad", st == 0 and "2" or "3")
            log("auto race v3: arowe answered: " .. tostring(a))
        end)
        return
    end
    if st ~= 1 then r3_stop("arowe says you are not prepared (answer " .. tostring(st) .. ")"); return end

    local race = my_race()
    if race == "Human" then
        -- the three bosses; the one that is up first, else the first one that is not down yet
        local pick
        for _, b in ipairs(R3.human) do
            if not R3.done[b.label] and #boss_live(b, pos) > 0 then pick = b; break end
        end
        if not pick then
            local best
            for _, b in ipairs(R3.human) do
                if not R3.done[b.label] then
                    local sp = nearest_spawn(b.spawn, pos) or BOSS.fallback[b.spawn]
                    local d = sp and (sp - pos).Magnitude or 1e8
                    if not best or d < best then pick, best = b, d end
                end
            end
        end
        if not pick then
            S.hold, S.attack, S.target = nil, false, nil
            r3_step("the three bosses are down - waiting for arowe to confirm")
            return
        end
        if R3.cur ~= pick then R3.cur, R3.kills0 = pick, BOSS.kills end
        BOSS.b, BOSS.q = pick, nil
        r3_step("defeating " .. pick.label)
        boss_brain()
        if BOSS.kills > R3.kills0 then
            R3.done[pick.label] = true
            R3.cur = nil
            log("auto race v3: " .. pick.label .. " is down")
        end
    elseif race == "Mink" then
        r3_step("collecting chests (30)")
        chest_brain()
    elseif race == "Fishman" then
        local folder = ask(workspace, "FindFirstChild", "SeaBeasts")
        local beast
        for _, m in ipairs(folder and ask(folder, "GetChildren") or {}) do
            local rp = ask(m, "FindFirstChild", "HumanoidRootPart") or ask(m, "FindFirstChild", "RootPart")
            if rp and enemy_alive(m) then beast = { m = m, p = prop(rp, "Position") }; break end
        end
        if beast and beast.p and beast.p.X then
            r3_step("fighting a Sea Beast")
            S.target, S.hold, S.attack = beast.m, beast.p + Vector3.new(0, CFG.HOVER + 10, 0), true
            equip_melee()
        else
            S.target, S.hold, S.attack = nil, nil, false
            r3_step("waiting for a Sea Beast to spawn on its own (they come at sea; a boat / the sea is where they are)")
        end
    elseif race == "Skypiea" then
        local victim
        for _, pl in ipairs(ask(Players, "GetPlayers") or {}) do
            if pl ~= lp then
                local d = ask(pl, "FindFirstChild", "Data")
                local rv = d and ask(d, "FindFirstChild", "Race")
                if rv and prop(rv, "Value") == "Skypiea" then
                    local ch = prop(pl, "Character")
                    local rp = ch and ask(ch, "FindFirstChild", "HumanoidRootPart")
                    local pp = rp and prop(rp, "Position")
                    if pp and pp.X and enemy_alive(ch) then victim = { name = prop(pl, "Name"), ch = ch, p = pp }; break end
                end
            end
        end
        if victim then
            r3_step("hunting the Angel player " .. tostring(victim.name))
            S.target, S.hold, S.attack = victim.ch, victim.p + Vector3.new(0, CFG.HOVER, 0), true
            equip_melee()
        else
            S.target, S.hold, S.attack = nil, nil, false
            r3_step("no Angel (Skypiea) player in this server - waiting (a server hop brings new ones)")
        end
    else
        r3_stop("the race \"" .. tostring(race) .. "\" has no task I know")
    end
end
end

local function set_farm(on, mode)
    S.farm = on and true or false
    S.fac_active = false
    if S.farm then speed_warning(); remote_reset() end
    S.mode = mode or "level"
    if S.farm and S.mode == "chests" then
        S.started_t, S.hold, S.attack = tick(), nil, false
        CHEST.wp, CHEST.target, CHEST.arrived_t = nil, nil, nil
        log("chest farm on")
        return
    end
    if S.farm and S.mode == "sea2" then
        S.started_t, S.hold, S.attack, S.target, S.sea2_done = tick(), nil, false, nil, false
        SEA2.phase, SEA2.tries, SEA2.t, SEA2.busy, SEA2.progress = "ask", 0, -99, false, nil
        SEA2.door, SEA2.door_t, SEA2.door_tries, SEA2.no_key_said = "go", nil, 0, false
        log("auto sea 2 on")
        return
    end
    if S.farm and (S.mode == "bartilo" or S.mode == "racev3") then
        if not QUESTS then
            local t = load_quests()
            if t then QUESTS = t end
        end
        SPAWNS = load_spawns()
        note_live_enemies()
        add_marker_spawns()
        S.started_t, S.hold, S.attack, S.target = tick(), nil, false, nil
        S.bartilo_done, S.racev3_done = false, false
        BOSS.seen, BOSS.asked, BOSS.last_d, BOSS.q = false, false, 1e9, nil
        S.quest, S.kills = nil, 0
        if S.mode == "bartilo" then AUTO.bartilo_reset() else AUTO.racev3_reset() end
        log("auto " .. S.mode .. " on")
        return
    end
    if S.farm and S.mode == "raid" then
        S.started_t, S.hold, S.attack, S.target, S.raid_done = tick(), nil, false, nil, false
        AUTO.raid_reset()
        log("auto raid on")
        return
    end
    if S.farm and S.mode == "dough" then
        S.started_t, S.hold, S.attack, S.target, S.dough_done = tick(), nil, false, nil, false
        AUTO.dough_reset()
        log("auto dough prince on")
        return
    end
    if S.farm and S.mode == "factory" then
        SPAWNS = load_spawns()
        note_live_enemies()
        add_marker_spawns()
        S.started_t, S.hold, S.attack, S.target, S.factory_done = tick(), nil, false, nil, false
        BOSS.seen, BOSS.asked, BOSS.last_d, BOSS.q = false, false, 1e9, nil
        S.quest, S.kills = nil, 0
        log("auto factory on")
        return
    end
    if S.farm and S.mode == "racev2" then
        if not QUESTS then
            local t = load_quests()
            if t then QUESTS = t end
        end
        SPAWNS = load_spawns()
        note_live_enemies()
        S.started_t, S.hold, S.attack, S.target, S.race_done = tick(), nil, false, nil, false
        racev2_reset()
        BOSS.seen, BOSS.asked, BOSS.last_d, BOSS.q = false, false, 1e9, nil
        S.quest, S.kills = nil, 0
        log("auto race v2 on")
        return
    end
    if S.farm and S.mode == "instinct" then
        if not QUESTS then
            local t = load_quests()
            if t then QUESTS = t end
        end
        SPAWNS = load_spawns()
        note_live_enemies()
        S.started_t, S.hold, S.attack, S.target, S.instinct_done, S.instinct_fail = tick(), nil, false, nil, false, 0
        INST.t, INST.busy, INST.pq, INST.ken, INST.said, INST.once, INST.filled, INST.sick, INST.sick_tries = -99, false, nil, nil, nil, {}, false, false, 0
        INST.burn_t, INST.errs = nil, 0
        BOSS.seen, BOSS.asked, BOSS.last_d, BOSS.q = false, false, 1e9, nil
        S.quest, S.kills = nil, 0
        log("auto instinct on")
        return
    end
    if S.farm and S.mode == "electro" then
        S.started_t, S.hold, S.attack, S.target, S.electro_done = tick(), nil, false, nil, false
        ELECTRO.t, ELECTRO.busy, ELECTRO.state, ELECTRO.tries, ELECTRO.hunting, ELECTRO.cloud, ELECTRO.said = -99, false, nil, 0, false, nil, nil
        ELECTRO.clouds_t = -99
        log("auto electro on")
        return
    end
    if S.farm and S.mode == "boss" then
        if not QUESTS then
            local t = load_quests()
            if t then QUESTS = t end
        end
        SPAWNS = load_spawns()
        note_live_enemies()
        add_marker_spawns()
        local b = BOSS.b
        BOSS.q, BOSS.seen, BOSS.asked, BOSS.last_d = nil, false, false, 1e9
        if b and b.quest and QUESTS and QUESTS[b.quest[1]] and QUESTS[b.quest[1]][b.quest[2]] then
            local e = QUESTS[b.quest[1]][b.quest[2]]
            local mob, count = next(e.Task or {})
            BOSS.q = { key = b.quest[1], idx = b.quest[2], level = e.LevelReq or 0, name = e.Name or b.label, mob = mob or b.mob, count = count or 1 }
        end
        S.quest, S.kills = nil, 0                     -- the level farm picks its own quest again when it is switched on
        S.started_t, S.hold, S.attack, S.target = tick(), nil, false, nil
        log(string.format("boss farm on: %s%s", b and b.label or "?", BOSS.q and "" or " (no quest for this one)"))
        return
    end
    if S.farm and S.mode == "goto" then
        S.started_t, S.hold, S.attack, S.goto_arrived = tick(), nil, false, false
        log("tween to " .. tostring(GOTO.target and GOTO.target.name))
        return
    end
    if S.farm then
        if not QUESTS then
            local t, why = load_quests()
            if not t then log("cannot start: " .. tostring(why)); S.farm = false; return end
            QUESTS = t
        end
        SPAWNS = load_spawns()
        build_candidates()
        if #CAND == 0 then log("no usable quests here (enemy spawns: none matched)"); S.farm = false; return end
        -- The quest that is running stays: StartQuest again would reset its progress. Only the picks are made again,
        -- and a quest that is the same pick is carried on. The time spent off does not count towards the
        -- "nothing died for RETRY_AFTER seconds" re-ask, and kills of enemies seen before the pause are forgotten.
        S.started_t, last_level, S.best = tick(), -1, nil
        if S.off_t and quest_asked_t >= 0 then quest_asked_t = quest_asked_t + (tick() - S.off_t) end
        alive_seen = {}
        log(string.format("farm on: %d quest steps usable in this world, level %d%s", #CAND, level(),
            S.quest and string.format(" (continuing %s #%d, %d/%d)", S.quest.key, S.quest.idx, S.kills, S.quest.count) or ""))
    else
        S.hold, S.attack, S.target = nil, false, nil
        S.off_t = tick()
        S.status = "off"
        if S.phys then S.phys = false; pcall(physics_state, false) end
        -- the last flight velocity stays in effect when nothing sets another (measured: the character drifted on at 100 studs/s)
        local rr = my_root()
        if rr then pcall(function() rr.AssemblyLinearVelocity = Vector3.new(0, 0, 0) end) end
        last_v = nil
        pcall(set_noclip, false)
        log("farm off")
    end
end

-- ---------------------------------------------------------------------------
-- Discord webhook: a message when it starts, the stats every few minutes, and one when a fruit is picked up
-- The numbers are the player's own Data values (Beli, Fragments, Level, Exp, DevilFruit, FruitCap) and the Bounty/Honor of
-- the leaderstats, with what they changed by since the script started. The URL stays on this machine and is only used to
-- post to it while the switch is on.
-- ---------------------------------------------------------------------------
local HttpService = game:GetService("HttpService")
local WEB = { on = false, url = "", start = true, stats = true, fruit = true, every = 300,
    start_sent = false, last = 0, seen = nil, base = nil }

local function data_text(name)
    local d = ask(lp, "FindFirstChild", "Data")
    local v = d and ask(d, "FindFirstChild", name)
    local x = v and prop(v, "Value")
    return type(x) == "string" and x or nil
end

local function bounty_honor()
    local ls = ask(lp, "FindFirstChild", "leaderstats")
    local v = ls and ask(ls, "FindFirstChild", "Bounty/Honor")
    local x = v and prop(v, "Value")
    return type(x) == "number" and x or nil
end

local function group3(n)
    local s = tostring(math.floor(math.abs(n)))
    local r = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    r = r:gsub("^,", "")
    return (n < 0 and "-" or "") .. r
end
local function with_gain(now_v, base_v)
    local g = now_v - (base_v or now_v)
    return group3(now_v) .. (g ~= 0 and string.format("   %s%s", g > 0 and "+" or "", group3(g)) or "")
end

local function web_base()
    if not WEB.base then
        WEB.base = { beli = data_value("Beli"), level = level(), exp = data_value("Exp"), t = tick() }
    end
    return WEB.base
end
web_base()

local function web_valid()
    local u = WEB.url
    return type(u) == "string" and (u:find("discord.com/api/webhooks/", 1, true) or u:find("discordapp.com/api/webhooks/", 1, true)) ~= nil
end

-- always posts: the callers check the switch
local function web_post(payload)
    if not web_valid() then return end
    local url = WEB.url
    spawn(function()
        local ok, err = pcall(request, {
            Url = url, Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = HttpService:JSONEncode(payload),
        })
        if not ok then say("webhook_err", "webhook: the post failed - " .. tostring(err)) end
    end)
end

local function web_stats_embed(title)
    local b = web_base()
    local fruit = data_text("DevilFruit")
    local honor = bounty_honor()
    local up = tick() - b.t
    local lvl = level()
    local fields = {
        { name = "Level", value = with_gain(lvl, b.level), inline = true },
        { name = "Beli", value = with_gain(data_value("Beli"), b.beli), inline = true },
        { name = "Fragments", value = group3(data_value("Fragments")), inline = true },
        { name = "Exp", value = with_gain(data_value("Exp"), b.exp), inline = true },
        { name = "Bounty / Honor", value = honor and group3(honor) or "?", inline = true },
        { name = "Fruit", value = (fruit and fruit ~= "") and fruit or "none eaten", inline = true },
        { name = "Free stat points", value = tostring(points()), inline = true },
        { name = "Session", value = string.format("%d:%02d:%02d up, %d quests, %d kills", math.floor(up / 3600), math.floor(up % 3600 / 60), math.floor(up % 60), S.quests_done or 0, S.total_kills or 0), inline = false },
        { name = "Doing", value = tostring(S.status or "idle"), inline = false },
    }
    return { title = title, color = 5793266, fields = fields, footer = { text = "Calamity Hub" } }
end

local function web_title()
    local nm = prop(lp, "Name")
    return "Blox Fruits - " .. (type(nm) == "string" and nm or "?")
end

-- fruits in the character or backpack ("Rocket Fruit"): a new one is reported once
local function fruit_names()
    local out = {}
    for _, parent in ipairs({ character(), ask(lp, "FindFirstChild", "Backpack") }) do
        for _, tool in ipairs(parent and ask(parent, "GetChildren") or {}) do
            local nm = prop(tool, "Name")
            if type(nm) == "string" and nm:match("^.+ Fruit$") then out[nm] = true end
        end
    end
    return out
end

local function web_tick()
    if not (WEB.on and web_valid()) then WEB.seen = nil; return end
    local now = tick()
    if WEB.start and not WEB.start_sent then
        WEB.start_sent = true
        WEB.last = now
        web_post({ embeds = { web_stats_embed(web_title() .. " - started") } })
    end
    if WEB.stats and now - WEB.last >= WEB.every then
        WEB.last = now
        web_post({ embeds = { web_stats_embed(web_title()) } })
    end
    if WEB.fruit then
        local cur = fruit_names()
        if WEB.seen then
            for nm in pairs(cur) do
                if not WEB.seen[nm] then
                    web_post({ embeds = { { title = web_title(), color = 15844367, description = "Picked up **" .. nm .. "**", footer = { text = "Calamity Hub" } } } })
                end
            end
        end
        WEB.seen = cur
    end
end

spawn(function()
    while S.running do
        pcall(web_tick)
        task.wait(4)
    end
end)

-- a row marked like this is left out of the saved settings (see the auto save at the end of build_ui)
local function nosave(row)
    if row then
        row.NoSave = true
        S.ns_rows = S.ns_rows or {}
        S.ns_rows[#S.ns_rows + 1] = row
    end
    return row
end

-- Sharkman Karate. The Sharkman Master only talks to you (RF/SharkmanMaster "Check" -> QuestData.CanTalk) once the Underwater City moment
-- "Fishman Karate" is done. Its Complete is trusted by the server: BonusMomentsRemoteFunction:InvokeServer("Fishman Karate", "Complete")
-- answers true the first time and false after (it is done then). Needs the Fishman Karate style, as the moment is its quest.
local unlock_sharkman
do
local sharkman_busy = false
local function sharkman_can_talk()
    local net = ask(RS, "FindFirstChild", "Modules")
    net = net and ask(net, "FindFirstChild", "Net")
    local rf = net and ask(net, "FindFirstChild", "RF/SharkmanMaster")
    if not rf then return nil, "RF/SharkmanMaster not found" end
    local ok, r = pcall(function() return rf:InvokeServer("Check") end)
    if not ok then return nil, tostring(r) end
    local qd = type(r) == "table" and r.QuestData
    if type(qd) ~= "table" then return nil, "no QuestData in the answer" end
    return qd.CanTalk == true
end

function unlock_sharkman()
    if sharkman_busy then return end
    sharkman_busy = true
    spawn(function()
        local before, berr = sharkman_can_talk()
        if before then
            log("sharkman karate: the Sharkman Master already talks to you - nothing to do")
            sharkman_busy = false
            return
        end
        if before == nil then log("sharkman karate: could not check first (" .. tostring(berr) .. ") - trying anyway") end
        local rem = ask(RS, "FindFirstChild", "Remotes")
        local f = rem and ask(rem, "FindFirstChild", "BonusMomentsRemoteFunction")
        if not f then
            log("sharkman karate: BonusMomentsRemoteFunction not found")
            sharkman_busy = false
            return
        end
        local ok, r = pcall(function() return f:InvokeServer("Fishman Karate", "Complete") end)
        log(string.format("sharkman karate: the Fishman Karate moment answered %s%s", tostring(r), ok and "" or " (error)"))
        task.wait(1)
        local after, aerr = sharkman_can_talk()
        if after then
            log("sharkman karate: unlocked - the Sharkman Master talks to you now (he is in the Underwater City)")
        elseif after == false then
            log("sharkman karate: the Sharkman Master still says no - the moment may need you in the Underwater City, or the Fishman Karate style")
        else
            log("sharkman karate: could not check afterwards (" .. tostring(aerr) .. ")")
        end
        sharkman_busy = false
    end)
end

end -- do (sharkman)

local function build_ui()
    if not Lib then log("no window (the UI library did not load) - use _G.__bloxfarm.set_farm(true)"); return end
    win = Lib:CreateWindow({ title = "Blox Fruits", subtitle = "Calamity Hub", size = Vector2.new(640, 440) })
    local tab = win:Tab("Farm", "crosshair")

    -- only one of the modes runs at a time: switching one on switches the others off
    local modes = {}
    local function only(me)
        for name, tg in pairs(modes) do
            if name ~= me and tg and tg:Get() then tg:Set(false) end
        end
    end

    local a = tab:Section("Auto Farm", "Left")
    -- the one switch that IS saved with the other settings: the farm comes back on after a restart of the script when it was on
    modes.farm = a:Toggle("Auto Farm", false, function(on)
        if on then only("farm") end
        set_farm(on)
    end, "Quest, fly above the enemies, swing, repeat"):AddKeybind(nil, "Toggle")
    a:Dropdown("Quest mode", { "Duo" }, { "Duo", "Single" }, false, function(v)
        local m = v and v[1]
        if m then
            CFG.MODE = m == "Single" and "single" or "duo"
            S.peeking, S.arrived_t = false, nil
            log("quest mode: " .. CFG.MODE)
        end
    end, "Single: only the best quest your level allows. Duo: when the best quest is a boss that is dead (its respawn timer is read), the second best is farmed until the boss is about to respawn")

    local c = tab:Section("Auto Farm Configs", "Left")
    c:Slider("Height above enemy", CFG.HOVER, 1, 3, 14, "", function(v) CFG.HOVER = v end)
    c:Slider("Flight speed", CFG.SPEED, 5, 40, 250, "", function(v) CFG.SPEED = v; speed_warning(v) end,
        "High speeds might cause rubber-banding")
    c:Label(function() return CFG.SPEED > 200 and "High speeds might cause rubber-banding" or "" end)

    local st = tab:Section("Stats", "Right")
    st:Toggle("Auto invest points", CFG.AUTO_STATS, function(on) CFG.AUTO_STATS = on end)
    st:Dropdown("Put points into", { "Melee" }, { "Melee", "Defense", "Sword", "Gun", "Demon Fruit" }, true, function(v)
        if type(v) == "table" then CFG.STATS = v end
    end, "Pick one or several; the points are shared equally")

    local ch = tab:Section("Chests", "Right")
    modes.chests = ch:Toggle("Auto chests", false, function(on)
        if on then only("chests") end
        set_farm(on, "chests")
    end, "Flies onto every chest it knows of. Chests far away are not loaded, so with none in sight it visits the islands one after the other"):AddKeybind(nil, "Toggle")
    ch:Dropdown("Chest types", { "Silver", "Gold", "Diamond" }, { "Silver", "Gold", "Diamond" }, true, function(v)
        if type(v) ~= "table" then return end
        local set = {}
        for _, name in ipairs(v) do set[name .. "Chest"] = true end
        CFG.CHEST_TYPES = set
    end, "Which chests are collected")

    -- ---- the tabs, in this order: Farm, Misc, Sea 1, Sea 2, Sea 3 (a tab shows in the order it is made; the Misc rows come below) ----
    local misc = win:Tab("Misc", "eye")

    -- ---- Sea 1: left, the way on and the styles; right, bosses, haki and abilities ----
    local sea1 = win:Tab("Sea 1", "map")

    local s2 = sea1:Section("Sail to Sea 2", "Left")
    modes.sea2 = nosave(s2:Toggle("Auto Sea 2", false, function(on)
        if on then only("sea2") end
        set_farm(on, "sea2")
    end, "Level 700 and the first sea: takes the military detective's quest, defeats the Ice Admiral at the Frozen Village and sails to the second sea"):AddKeybind(nil, "Toggle"))

    local fs = sea1:Section("Fighting styles", "Left")
    fs:Button("Buy Black Leg", function() buy_style("Black Leg", "BuyBlackLeg", 150000) end)
    fs:Button("Buy Electro", function() buy_style("Electro", "BuyElectro", 500000) end)
    fs:Button("Buy Fishman Karate", function() buy_style("Fishman Karate", "BuyFishmanKarate", 750000) end)
    modes.electro = nosave(fs:Toggle("Auto Electro", false, function(on)
        if on then only("electro") end
        set_farm(on, "electro")
    end, "Takes the Mad Scientist's quest, flies to the charged dark cloud of the Skylands and punches it for the Lightning Bolt, hands it in and buys Electric ($500,000). Start it anywhere; it stops when done"):AddKeybind(nil, "Toggle"))
    fs:Button("Unlock Sharkman Karate", unlock_sharkman)

    local bf = sea1:Section("Boss farm", "Right")
    local boss_labels = {}
    local b1_pick = BOSSES[1]
    for _, b in ipairs(BOSSES) do boss_labels[#boss_labels + 1] = b.label end
    bf:Dropdown("Boss", { BOSSES[1].label }, boss_labels, false, function(v)
        local m = v and v[1]
        for _, b in ipairs(BOSSES) do
            if b.label == m then
                b1_pick = b
                BOSS.b = b
                if S.farm and S.mode == "boss" then set_farm(true, "boss") end      -- switched while running: the new boss is taken on
            end
        end
    end, "Flies over the spawn of the boss, waits for it, hits it and waits for the next one. Bosses that have a quest get it asked for")
    modes.boss = bf:Toggle("Auto boss", false, function(on)
        if on then only("boss"); BOSS.b = b1_pick end
        set_farm(on, "boss")
    end, "The server decides if your level is enough for the boss quest"):AddKeybind(nil, "Toggle")

    local ab = sea1:Section("Haki and abilities", "Right")
    modes.instinct = nosave(ab:Toggle("Auto Observation Haki", false, function(on)
        if on then only("instinct") end
        set_farm(on, "instinct")
    end, "Instinct: does the whole Saber puzzle (plates, torch, cup, Sick Man, Rich Man, Mob Boss, Relic, Saber Expert) and pays the Instinct Teacher $750,000. Needs level 200 and the money; it can take a while"):AddKeybind(nil, "Toggle"))
    ab:Button("Buy Geppo", function() buy_ability("Geppo", "Skyjump") end)
    ab:Button("Buy Buso", function() buy_ability("Buso", "Enhancement") end)
    ab:Button("Buy Soru", function() buy_ability("Soru", "Flash Step") end)

    local sea2 = win:Tab("Sea 2", "map")
    local bosses2 = {
        { label = "Diamond", mob = "Diamond", spawn = "Diamond" },
        { label = "Jeremy", mob = "Jeremy", spawn = "Jeremy" },
        { label = "Orbitus", mob = "Orbitus", spawn = "Orbitus" },
        { label = "Don Swan", mob = "Don Swan", spawn = "Don Swan" },
        { label = "Smoke Admiral", mob = "Smoke Admiral", spawn = "Smoke Admiral", quest = { "IceSideQuest", 3 } },
        { label = "Awakened Ice Admiral", mob = "Awakened Ice Admiral", spawn = "Awakened Ice Admiral", quest = { "FrostQuest", 3 } },
        { label = "Tide Keeper", mob = "Tide Keeper", spawn = "Tide Keeper", quest = { "ForgottenQuest", 3 } },
    }
    local b2 = sea2:Section("Boss farm", "Right")
    local b2_labels = {}
    local b2_pick = bosses2[1]
    for _, b in ipairs(bosses2) do b2_labels[#b2_labels + 1] = b.label end
    b2:Dropdown("Boss", { bosses2[1].label }, b2_labels, false, function(v)
        local m = v and v[1]
        for _, b in ipairs(bosses2) do
            if b.label == m then
                b2_pick = b
                BOSS.b = b
                if S.farm and S.mode == "boss" then set_farm(true, "boss") end
            end
        end
    end, "Flies over the spawn of the boss, waits for it, hits it and waits for the next one. Bosses that have a quest get it asked for")
    modes.boss2 = b2:Toggle("Auto boss", false, function(on)
        if on then only("boss2"); BOSS.b = b2_pick end
        set_farm(on, "boss")
    end, "The server decides if your level is enough for the boss quest"):AddKeybind(nil, "Toggle")

    local fc = sea2:Section("Factory", "Right")
    fc:Toggle("Auto Factory", false, function(on)
        S.factory_bg = on
        if on then
            -- next to Auto Farm (and the boss / chest farms): it watches, and takes over the moment the Core is up. On its own it farms the staff
            if not S.farm then set_farm(true, "factory") end
        else
            AUTO.factory_off()
            if S.mode == "factory" and S.farm then set_farm(false) end
        end
    end, "Switch it on together with Auto Farm: the farm goes on until the Factory raid brings the Core, is interrupted at once, the character flies to the Core and kills it, then the farm continues. Alone it farms the Factory Staff and waits for the Core"):AddKeybind(nil, "Toggle")

    local bq = sea2:Section("Bartilo quest", "Left")
    modes.bartilo = nosave(bq:Toggle("Auto Bartilo quest", false, function(on)
        if on then only("bartilo") end
        set_farm(on, "bartilo")
    end, "The quest Race V2 needs: 50 Swan Pirates, then Jeremy, then the eight Colosseum plates in order (which frees the gladiators)"):AddKeybind(nil, "Toggle"))

    local rv2 = sea2:Section("Race V2", "Left")
    modes.racev2 = nosave(rv2:Toggle("Auto Race V2", false, function(on)
        if on then only("racev2") end
        set_farm(on, "racev2")
    end, "Takes the Alchemist's quest, collects the blue (night), red and yellow (Swan Pirate drop) flowers and pays him $500,000. Keep the character alive: the flowers are lost when it dies. The log tells every step"):AddKeybind(nil, "Toggle"))

    local rv3 = sea2:Section("Race V3", "Left")
    modes.racev3 = nosave(rv3:Toggle("Auto Race V3", false, function(on)
        if on then only("racev3") end
        set_farm(on, "racev3")
    end, "Takes arowe's task for your race first (it starts over in every server): Human - Diamond, Jeremy, Orbitus; Mink - 30 chests; Fishman - a Sea Beast; Angel - kill an Angel player. Then pays $2,000,000"):AddKeybind(nil, "Toggle"))
    local sea3 = win:Tab("Sea 3", "map")
    -- the quests of these bosses are the third step of their quest keys (the Quests table, read live 2026-11-27)
    local bosses3 = {
        { label = "Stone", mob = "Stone", spawn = "Stone", quest = { "PiratePortQuest", 3 } },
        { label = "Hydra Leader", mob = "Hydra Leader", spawn = "Hydra Leader", quest = { "VenomCrewQuest", 3 } },
        { label = "Kilo Admiral", mob = "Kilo Admiral", spawn = "Kilo Admiral", quest = { "MarineTreeIsland", 3 } },
        { label = "Captain Elephant", mob = "Captain Elephant", spawn = "Captain Elephant", quest = { "DeepForestIsland", 3 } },
        { label = "Beautiful Pirate", mob = "Beautiful Pirate", spawn = "Beautiful Pirate", quest = { "DeepForestIsland2", 3 } },
        { label = "Cake Queen", mob = "Cake Queen", spawn = "Cake Queen", quest = { "IceCreamIslandQuest", 3 } },
        { label = "Longma", mob = "Longma", spawn = "Longma" },
    }
    local b3 = sea3:Section("Boss farm", "Left")
    local b3_labels = {}
    local b3_pick = bosses3[1]
    for _, b in ipairs(bosses3) do b3_labels[#b3_labels + 1] = b.label end
    b3:Dropdown("Boss", { bosses3[1].label }, b3_labels, false, function(v)
        local m = v and v[1]
        for _, b in ipairs(bosses3) do
            if b.label == m then
                b3_pick = b
                BOSS.b = b
                if S.farm and S.mode == "boss" then set_farm(true, "boss") end
            end
        end
    end, "Flies over the spawn of the boss, waits for it, hits it and waits for the next one. Bosses that have a quest get it asked for")
    modes.boss3 = b3:Toggle("Auto boss", false, function(on)
        if on then only("boss3"); BOSS.b = b3_pick end
        set_farm(on, "boss")
    end, "The server decides if your level is enough for the boss quest"):AddKeybind(nil, "Toggle")
    b3:Label(function() return "Auto Farm, chests and the Misc tab work here as well" end)

    local rd = sea3:Section("Raid", "Right")
    rd:Dropdown("Raid theme", { CFG.RAID_THEME }, { "Flame", "Ice", "Quake", "Light", "Dark", "Spider", "Magma", "Buddha", "Sand" }, false, function(v)
        local m = v and v[1]
        if m then CFG.RAID_THEME = m end
    end, "The theme of the Special Microchip that is bought")
    rd:Dropdown("Chip payment", { CFG.RAID_PAY }, { "Beli", "Both", "Fruit" }, false, function(v)
        local m = v and v[1]
        if m then CFG.RAID_PAY = m end
    end, "Beli: $100,000, one chip every 2 hours. Both: the same, and when the chip is on cooldown a fruit is used up instead. Fruit: always a fruit. The fruit is a physical one from your hands or backpack, else the cheapest one in your storage; it is USED UP. Auto Store Fruit is paused while it is taken out")
    rd:Dropdown("Raid with", { CFG.RAID_WITH }, { "Solo", "Host" }, false, function(v)
        local m = v and v[1]
        if m then CFG.RAID_WITH = m end
    end, "Solo: starts at once. Host: waits 30 s at the button so other players can stand there, then starts (not tested with a second player)")
    local dp = sea3:Section("Dough Prince", "Right")
    modes.dough = nosave(dp:Toggle("Auto Dough Prince", false, function(on)
        if on then only("dough") end
        set_farm(on, "dough")
    end, "Kills the 500 Cake Land enemies (the NPC's counter is read), then waits at the NPC for the portal and fights what comes out. The part after the 500 was never seen, so the log says what it finds. Switch on Bring enemies to go faster"):AddKeybind(nil, "Toggle"))

    modes.raid = nosave(rd:Toggle("Auto Raid", false, function(on)
        if on then only("raid") end
        set_farm(on, "raid")
    end, "Buys a Special Microchip ($100,000 - the Mysterious Scientist sells one every 2 hours), flies to the Boat Castle button, starts the raid and kills every enemy of it. It stops when the raid is over. Sea 3 only"):AddKeybind(nil, "Toggle"))

    -- ---- the Misc tab: tween to an island, haki, gacha, fruits ----
    local islands = island_list()
    local names = {}
    for _, i in ipairs(islands) do names[#names + 1] = i.name end
    local pick = names[1]
    local ka = misc:Section("Kill Aura", "Left")
    ka:Toggle("Kill aura", CFG.AURA, function(on)
        CFG.AURA = on
        AURA.list, AURA.cap, AURA.cap_t = {}, 0, -99
        log("kill aura " .. (on and "on" or "off"))
    end, "Hits every enemy within the range with the remote attack, with the farm or on its own. One swing hits every enemy in range (up to 10): the server takes them all in one hit report (measured), no Buddha form needed"):AddKeybind(nil, "Toggle")
    ka:Slider("Range", math.min(CFG.AURA_RANGE, 50), 1, 5, 50, "", function(v) CFG.AURA_RANGE = math.min(v, 50) end,
        "Studs, at most 50: further than that the server does not count the hit (seen on a second account, 2026-11-30)")
    ka:Toggle("Show range", CFG.AURA_SHOW, function(on) CFG.AURA_SHOW = on end,
        "A force field sphere around you, as big as the range")
    ka:Toggle("Bring enemies", CFG.BRING, function(on)
        CFG.BRING = on
        AURA.bring_said = false
        log("bring enemies " .. (on and "on" or "off"))
    end, "While Auto Farm or Auto Raid runs, the enemies of that farm (all of them in a raid, the quest's kind in the level farm) are moved in hops to a heap under you, where one swing hits them all. Works because you own the enemies near you; they walk off again when you switch it off"):AddKeybind(nil, "Toggle")

    local ts = misc:Section("Tween to an island", "Left")
    ts:Dropdown("Island", { names[1] or "-" }, #names > 0 and names or { "-" }, false, function(v)
        local m = v and v[1]
        if m then pick = m end
    end, "The island markers of the game; the character flies there and lands")
    ts:Button("Tween there", function()
        local target
        for _, i in ipairs(islands) do if i.name == pick then target = i end end
        if not target then log("no island picked"); return end
        only(nil)
        GOTO.target = target
        set_farm(true, "goto")
    end)
    ts:Button("Stop", function()
        if S.mode == "goto" and S.farm then GOTO.target = nil; set_farm(false) end
    end)

    local fr = misc:Section("Fruits", "Left")
    fr:Toggle("Auto store fruit", CFG.AUTO_STORE, function(on)
        CFG.AUTO_STORE = on
        log("auto store fruit " .. (on and "on" or "off"))
    end, "Puts picked-up fruits into the inventory. The answer of the server is in the log for every fruit")
    fr:Toggle("Drop fruit when storage is full", CFG.DROP_FULL, function(on) CFG.DROP_FULL = on end,
        "A fruit that cannot be stored because that fruit's storage is full is dropped on the ground (it is held out first). A fruit that was stored before cannot be dropped")

    local bt = misc:Section("Boat", "Left")
    bt:Toggle("Boat fly", CFG.BOAT_FLY, function(on)
        CFG.BOAT_FLY = on
        log("boat fly " .. (on and "on" or "off"))
    end, "Fly the boat you sit in: W/S/A/D along the camera, Space up, Ctrl down. Roblox has to be in front"):AddKeybind(nil, "Toggle")
    bt:Slider("Boat fly speed", CFG.BOAT_SPEED, 10, 20, 500, "", function(v) CFG.BOAT_SPEED = v end,
        "The speed of the boat fly (the boat's velocity). Measured: up to 500 studs/s the boat goes as fast as set; above about 600 the server puts the boat back, it seems to stand still")

    local rj = misc:Section("Rejoin", "Left")
    rj:Toggle("Rejoin if kicked", CFG.AUTO_REJOIN, function(on)
        CFG.AUTO_REJOIN = on
        log("rejoin if kicked " .. (on and "on" or "off"))
    end, "When the game kicks or disconnects you (AFK, a server shutdown), goes to a new server of the same game and starts this script again. With Auto Farm saved on, the farm carries on by itself")

    local hk = misc:Section("Haki", "Right")
    hk:Toggle("Auto Buso", CFG.AUTO_BUSO, function(on) CFG.AUTO_BUSO = on; log("auto buso " .. (on and "on" or "off")) end,
        "Armament haki. Switched on whenever it is off, after a respawn too")
    hk:Toggle("Auto Ken", CFG.AUTO_KEN, function(on)
        CFG.AUTO_KEN = on
        if not on then haki_ken_off() end
        log("auto ken " .. (on and "on" or "off"))
    end, "Observation haki, kept on")
    hk:Toggle("Auto Race Ability", CFG.AUTO_RACE, function(on)
        CFG.AUTO_RACE = on
        log("auto race ability " .. (on and "on" or "off"))
    end, "Uses your race ability (the T key: Last Resort, Agility, Water Body ...) whenever you are in a fight; the game ignores it while the ability is running or cooling down")

    local gc = misc:Section("Blox Fruit Gacha", "Right")
    gc:Toggle("Auto gacha roll", CFG.AUTO_GACHA, function(on) CFG.AUTO_GACHA = on; gacha_next = {}; log("auto gacha " .. (on and "on" or "off")) end,
        "Rolls as soon as the cooldown is over. The Random Fruit roll COSTS MONEY, more the higher your level")

    local wh = misc:Section("Discord webhook", "Right")
    -- the window's text boxes cannot paste, so the URL comes in through a button that reads the clipboard
    local url_box = wh:Textbox("Webhook URL", "", function(text) WEB.url = text or "" end)
    local function take_url(text, from)
        text = tostring(text or ""):gsub("%s+", "")
        if text == "" then log("webhook: " .. from .. " is empty"); return end
        pcall(function() url_box:Set(text) end)
        WEB.url = text
        log("webhook: URL taken from " .. from .. (web_valid() and "" or " (this does not look like a Discord webhook URL)"))
    end
    wh:Button("Paste URL from clipboard", function()
        local ok, text = pcall(getclipboard)
        take_url(ok and text or "", "the clipboard")
    end)
    wh:Toggle("Enable webhook", false, function(on)
        WEB.on = on
        WEB.start_sent, WEB.seen = false, nil
        log("webhook " .. (on and "on" or "off"))
    end, "Sends the stats to your Discord webhook: beli, level, exp, fragments, bounty, fruit and the session")
    wh:Toggle("Send a startup message", WEB.start, function(on) WEB.start = on end)
    wh:Toggle("Send periodic stats", WEB.stats, function(on) WEB.stats = on end)
    wh:Toggle("Message when a fruit is picked up", WEB.fruit, function(on) WEB.fruit = on; WEB.seen = nil end)
    wh:Slider("Stats interval s", WEB.every, 10, 30, 3600, "s", function(v) WEB.every = v end)
    wh:Button("Send test stats now", function()
        if not web_valid() then log("webhook: not a Discord webhook URL"); return end
        web_post({ embeds = { web_stats_embed(web_title() .. " - test") } })
        log("webhook: test sent")
    end)

    win:AddSettingsTab("cog")

    -- Auto save and load of every setting in the window (toggles, sliders, dropdowns, text boxes such as the webhook URL, the
    -- keybinds, the theme): the settings are loaded once now and written again whenever one changes (checked every 2 s). The file
    -- is the library's own config "autosave" (folder "256UI_Blox Fruits" in the workspace, JSON), written by the library. The rows that
    -- START a puzzle or a purchase (Auto Sea 2, Auto Electro, Auto Observation Haki, Auto Bartilo, Auto Race V2 / V3) are not saved, so a script never
    -- begins one by itself at launch; the farms (Auto Farm, chests, bosses, Factory, gacha) are. The library saves per row name
    -- (Tab.Section.Row) and skips a NoSave row WITH its keybind - the file below keeps those keybinds.
    -- (after the library's own auto-load of a config chosen in the settings tab, which runs one tick after the window is made,
    -- so what was saved here is what ends up applied)
    -- The library leaves a NoSave row out WITH its keybind, so the keybinds of those rows are kept in a file of their own next to the config
    -- ("_binds.json": the library lists configs without a leading underscore only). Key: the row's name, #n for the n-th row of that name.
    local BINDS_FILE = "256UI_Blox Fruits/_binds.json"
    local function bind_snapshot()
        local out, count = {}, {}
        for _, row in ipairs(S.ns_rows or {}) do
            local nm = tostring(row.Name)
            count[nm] = (count[nm] or 0) + 1
            if row.Bind then out[nm .. "#" .. count[nm]] = { row.Bind.Value, row.Bind.Mode } end
        end
        return out
    end
    local function binds_load()
        if not isfile(BINDS_FILE) then return end
        local d = HttpService:JSONDecode(readfile(BINDS_FILE))
        local count = {}
        for _, row in ipairs(S.ns_rows or {}) do
            local nm = tostring(row.Name)
            count[nm] = (count[nm] or 0) + 1
            local b = d[nm .. "#" .. count[nm]]
            if b and row.Bind then row.Bind.Value, row.Bind.Mode = b[1], b[2] end
        end
    end
    spawn(function()
        task.wait(0.5)
        pcall(function() Lib:LoadConfig("autosave") end)
        pcall(binds_load)
        local last_cfg, last_binds = nil, nil
        pcall(function() last_cfg = Lib:ExportConfig() end)
        pcall(function() last_binds = HttpService:JSONEncode(bind_snapshot()) end)
        while S.running do
            task.wait(2)
            local ok, code = pcall(function() return Lib:ExportConfig() end)
            if ok and type(code) == "string" and code ~= last_cfg then
                last_cfg = code
                pcall(function() Lib:SaveConfig("autosave") end)
            end
            local okb, enc = pcall(function() return HttpService:JSONEncode(bind_snapshot()) end)
            if okb and type(enc) == "string" and enc ~= last_binds then
                last_binds = enc
                pcall(function()
                    if not isfolder("256UI_Blox Fruits") then makefolder("256UI_Blox Fruits") end
                    writefile(BINDS_FILE, enc)
                end)
            end
        end
    end)
end

local function stop()
    pcall(function() if AUTO.boat and AUTO.boat.cache then AUTO.boat_spring(AUTO.boat.cache, true) end end)
    S.running, S.farm = false, false
    CFG.AURA_SHOW = false
    pcall(aura_sphere)
    S.hold, S.attack = nil, false
    pcall(set_noclip, false)
    if S.phys then S.phys = false; pcall(physics_state, false) end
    if Lib then pcall(function() Lib:Destroy() end) end
end

_G.__bloxfarm = { stop = stop, state = S, cfg = CFG, set_farm = set_farm }

-- Calamity runs this when the script is stopped from outside (Restart VM, Calamity closing) and puts back what the script wrote
-- to CanCollide, Anchored, Size and so on, zeroes the velocities it set and destroys the Instances it made (onscriptstop, 2026-11-13).
if type(onscriptstop) == "function" then pcall(onscriptstop, stop) end

local okui, uerr = pcall(build_ui)
if not okui then log("window failed to build: " .. tostring(uerr)) end

run(function()
    if S.factory_bg and S.mode ~= "factory" and AUTO.factory_event() then
        factory_brain(true)
        return
    end
    if S.mode == "goto" then
        goto_brain()
        if S.goto_arrived then S.goto_arrived = false; set_farm(false) end      -- arrived: the farm stops, the character lands
    elseif S.mode == "chests" then chest_brain()
    elseif S.mode == "boss" then boss_brain()
    elseif S.mode == "bartilo" then
        AUTO.bartilo()
        if S.bartilo_done then S.bartilo_done = false; set_farm(false) end
    elseif S.mode == "racev3" then
        AUTO.racev3()
        if S.racev3_done then S.racev3_done = false; set_farm(false) end
    elseif S.mode == "raid" then
        AUTO.raid_brain()
        if S.raid_done then S.raid_done = false; set_farm(false) end
    elseif S.mode == "dough" then
        AUTO.dough_brain()
        if S.dough_done then S.dough_done = false; set_farm(false) end
    elseif S.mode == "factory" then
        factory_brain()
        if S.factory_done then S.factory_done = false; set_farm(false) end
    elseif S.mode == "racev2" then
        racev2_brain()
        if S.race_done then S.race_done = false; set_farm(false) end
    elseif S.mode == "instinct" then
        inst_brain()
        if S.instinct_done then S.instinct_done = false; set_farm(false) end
    elseif S.mode == "electro" then
        electro_brain()
        if S.electro_done then S.electro_done = false; set_farm(false) end
    elseif S.mode == "sea2" then
        sea2_brain()
        if S.sea2_done then S.sea2_done = false; set_farm(false) end
    else brain() end
end, 0.15, "brain")
run(mover, 0, "mover")
run(attacker, function() return CFG.CLICK end, "attacker")

-- the kill aura and its range sphere run on their own, farm or not
local function own_loop(fn, wait_s, label)
    spawn(function()
        while S.running do
            local ok, err = pcall(fn)
            if not ok then say("err_" .. label, label .. " error: " .. tostring(err)) end
            task.wait(wait_s)
        end
    end)
end
own_loop(function() if CFG.AURA or S.mode == "raid" or (CFG.BRING and S.farm) then aura_scan() end end, 0.1, "aura scan")
own_loop(aura_tick, 0.04, "aura")
own_loop(aura_sphere, 0.05, "aura sphere")
own_loop(bring_tick, 0.06, "bring")
own_loop(function() AUTO.boat_fly_tick() end, 0.03, "boat fly")

-- An NPC dialogue that opened while the farm runs (see npc_near / dialogue_open) is closed the way the game closes it: the character
-- goes 60 studs up, past the walk-away distance (13 + reach). Up to 3 hops; a dialogue still open 12 s later is ended by a character
-- reset (the game closes every dialogue on death), at most once in 5 minutes.
local dlg = { since = nil, hops = 0, t = -99, reset_t = -999 }
own_loop(function()
    if not S.farm then dlg.since, dlg.hops = nil, 0; return end
    if not dialogue_open() then
        if dlg.since then log(string.format("the dialogue is closed after %.1f s - the farm goes on", tick() - dlg.since)) end
        dlg.since, dlg.hops = nil, 0
        return
    end
    local now = tick()
    local r = my_root()
    local pos = r and prop(r, "Position")
    if not dlg.since then
        dlg.since = now
        log("a dialogue opened during the farm (NPC near: " .. tostring(pos and npc_near(pos, 40) or "none") .. ") - closing it by moving away")
        return
    end
    if now - dlg.since < 1 or now - dlg.t < 2 or not pos then return end
    dlg.t = now
    if dlg.hops < 3 then
        dlg.hops = dlg.hops + 1
        last_v = nil
        pcall(teleport, Vector3.new(pos.X, pos.Y + 60, pos.Z))
        log(string.format("dialogue still open - hop %d of 3, 60 studs up", dlg.hops))
    elseif now - dlg.since > 12 and now - dlg.reset_t > 300 then
        dlg.reset_t = now
        local h = humanoid_of(character())
        log("the dialogue is still open after 3 hops - resetting the character (the game closes dialogues on death)")
        if h then pcall(function() h.Health = 0 end) end
    end
end, 0.5, "dialogue guard")

-- (defined here, after remote_fire)
local function cloud_tick()
    if not CLOUDS.active then return end
    local c = CLOUDS.list[CLOUDS.i]
    if not c then CLOUDS.active, CLOUDS.done_t = false, tick(); log("the clouds of the Sky temple are broken"); return end
    if cloud_gone(c) or tick() - CLOUDS.t > 3 then CLOUDS.i, CLOUDS.t = CLOUDS.i + 1, tick(); return end
    if not melee_equipped() then equip_melee(); return end
    remote_fire({ c })
end

own_loop(cloud_tick, 0.04, "clouds")

-- a newer copy of the script started (another run, the hub loaded again): this one steps aside
spawn(function()
    while S.running do
        task.wait(1)
        if type(shared) == "table" and tonumber(shared.bloxfarm_gen) ~= GEN then
            log("a newer copy of the script is running - this one stops")
            pcall(stop)
            break
        end
    end
end)

-- watchdog: restarts a loop that stopped ticking, and says why the farm is not swinging
spawn(function()
    local last_total, last_t = -1, tick()
    while S.running do
        task.wait(2)
        local now = tick()
        for label, t0 in pairs(beat) do
            if S.farm and now - t0 > 5 then
                log(string.format("the %s loop stopped ticking (last step: %s) - starting it again", label, tostring(S.phase)))
                beat[label] = now
                local d = defs[label]
                if d then run(d[1], d[2], label) end
            end
        end
        -- the state is published in `shared` (plain data every run can read): a lua_exec from outside can look into this running
        -- copy with `print(shared.bf_dbg ...)` when the farm stalls
        if type(shared) == "table" then
            local okd, above, equipped = pcall(function() return above_target(), melee_equipped() end)
            local ages = {}
            for label, t0 in pairs(beat) do ages[label] = math.floor((now - t0) * 10) / 10 end
            local hum = humanoid_of(character())
            local chp = hum and prop(hum, "Health")
            if type(chp) == "number" then
                if chp <= 0 and not DEAD.on then
                    DEAD.on, DEAD.n = true, DEAD.n + 1
                    log(string.format("the character died (%d so far) while: %s", DEAD.n, tostring(S.status)))
                elseif chp > 0 then
                    DEAD.on = false
                end
            end
            local okt, tinfo = pcall(target_info)
            shared.bf_dbg = {
                tgt = okt and tinfo or ("target_info failed: " .. tostring(tinfo)), sendlog = ring_lines(10), deaths = DEAD.n, char_hp = type(chp) == "number" and chp or -1,
                t = now, farm = S.farm and true or false, mode = tostring(S.mode), attack = S.attack and true or false,
                target = S.target ~= nil, hold = S.hold ~= nil, status = tostring(S.status), step = tostring(S.phase),
                above = okd and above == true, melee = okd and equipped == true,
                remote = tostring(REMOTE.state), token = REMOTE.token ~= nil, sends = REMOTE.total or 0,
                kills = S.kills or 0, aura = CFG.AURA and true or false, loops = ages,
                mon_stall = REMOTE.mon_stall or 0, mon_hp = type(REMOTE.mon_hp) == "number" and REMOTE.mon_hp or -1,
                renewals = REMOTE.renewals or 0, token_age = math.floor(now - (REMOTE.tok_t or now)),
            }
        end
        if S.farm and fighting() and S.attack and S.target then
            if (REMOTE.total or 0) ~= last_total then
                last_total, last_t = REMOTE.total or 0, now
            elseif now - last_t > 6 then
                last_t = now
                local ok, above, equipped = pcall(function() return above_target(), melee_equipped() end)
                log(string.format("the farm is not swinging: above the target=%s, melee in hand=%s, remote=%s, token=%s, step=%s%s",
                    ok and tostring(above) or "?", ok and tostring(equipped) or "?", tostring(REMOTE.state), tostring(REMOTE.token ~= nil),
                    tostring(S.phase), ok and "" or (" (" .. tostring(above) .. ")")))
            end
        else
            last_total, last_t = REMOTE.total or 0, now
        end
    end
end)

log("loaded - Auto Farm is on the Farm tab (starts off)")
