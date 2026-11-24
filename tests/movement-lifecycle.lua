-- Run from the mod directory: lua tests/movement-lifecycle.lua
-- Each VM has a fresh environment and module cache. Only engine/storage state
-- crosses reloads, unlike calling on_load inside an already-loaded Lua module.
local Fake = dofile("tests/support/fake-factorio.lua")
-- Lua 5.3+ dropped math.atan2 for a two-argument math.atan.
local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end

local function engine(interval)
  local state = {storage = {}, tick = 0, next_path = 0, requests = {}, objects = {}}
  state.global_settings = {["c2m-update-interval"] = {value = interval or 1}}
  state.player_settings = Fake.player_settings()
  local surface = {index = 1}
  surface.request_path = function(params)
    state.next_path = state.next_path + 1
    state.requests[state.next_path] = params
    return state.next_path
  end
  state.surface = surface
  state.character = {
    valid = true, type = "character", position = {x = 0, y = 0}, surface = surface,
    character_running_speed = 0.15, walking_state = {walking = false, direction = 0},
    prototype = {collision_box = {left_top = {x = -0.2, y = -0.2}, right_bottom = {x = 0.2, y = 0.2}}, collision_mask = {layers = {player = true}}}
  }
  state.character.get_inventory = Fake.armor_inventory(state)
  state.player = Fake.player(state, {character = state.character, surface = surface, color = {r = 0.3, g = 0.7, b = 0.2}})
  return state
end

local function vm(state)
  local runtime = Fake.vm(state)
  runtime.command = function(x, y, queue) runtime.command_at({x = x, y = y or 0}, queue) end
  runtime.tick = function(amount) runtime.advance(amount or 1) end
  runtime.path = function(id, path)
    runtime.events[runtime.env.defines.events.on_script_path_request_finished]({id = id, path = path})
  end
  return runtime
end

local tests = {}
local function test(name, body) tests[#tests + 1] = {name, body} end

test("fresh VM load keeps active paths, pending callbacks and rendering handles", function()
  local state = engine()
  local first = vm(state); first.init()
  first.command(100); first.command(200, 0, true)
  first.path(1, {{position = {x = 100, y = 0}}})
  first.tick()
  local original = first.pd.get_all()[1]
  local markers = original.goals[1].rendering
  local loaded = vm(state)
  loaded.env.game = nil -- Factorio does not expose game during on_load.
  loaded.load()
  assert(loaded.pd.get_all()[1] == original and original.goals[1].rendering == markers)
  loaded.env.game = Fake.game(state)
  loaded.path(2, {{position = {x = 200, y = 0}}})
  assert(original.goals[2].path, "saved pending request index was lost")
  loaded.tick()
  assert(state.character.walking_state.walking)
end)

test("fresh VM reload retains braking until a car actually settles", function()
  local state = engine(10)
  local vehicle = {valid = true, name = "car", type = "car", position = {x = 0, y = 0},
    speed = 0.2, orientation = 0.25, surface = state.surface, prototype = state.character.prototype}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  local first = vm(state); first.init(); first.command(2)
  first.path(1, {{position = {x = 2, y = 0}}}); first.tick(10)
  local data = first.pd.get_all()[1]
  assert(data.vehicle_arrival)
  local loaded = vm(state); loaded.env.game = nil; loaded.load()
  loaded.env.game = Fake.game(state)
  assert(loaded.events[loaded.env.defines.events.on_tick], "braking scheduler was not rebound")
  loaded.tick(); assert(vehicle.riding_state.acceleration == 2 and loaded.pd.get_all()[1])
  vehicle.speed = 0
  for _ = 1, 10 do loaded.tick() end
  assert(not loaded.pd.get_all()[1] and not loaded.events[loaded.env.defines.events.on_tick])
end)

test("configuration migration keeps valid routes and disabled preferences", function()
  local state = engine(); local runtime = vm(state); runtime.init(); runtime.command(100)
  local data = runtime.pd.get_all()[1]
  state.enabled = false
  runtime.migrate()
  assert(not state.enabled and runtime.pd.get_all()[1] == data)
  state.character.valid = false
  runtime.migrate()
  assert(not runtime.pd.get_all()[1] and not state.player.gui.top.c2m_root_flow)
  for _, object in ipairs(state.objects) do assert(not object.valid) end
end)

test("manual character takeover clears the whole queue and preserves input", function()
  local state = engine(); local runtime = vm(state); runtime.init()
  runtime.command(100); runtime.command(200, 0, true)
  runtime.path(1, {{position = {x = 100, y = 0}}}); runtime.tick()
  state.character.walking_state = {walking = true, direction = 12}
  runtime.events["c2m-manual-move-left"]({player_index = 1})
  assert(not runtime.pd.get_all()[1] and state.character.walking_state.direction == 12)
  runtime.tick(); assert(state.character.walking_state.direction == 12)
end)

test("remote-view panning keeps character routes", function()
  local state = engine(); local runtime = vm(state); runtime.init(); runtime.command(100)
  state.player.controller_type = 2
  local data = runtime.pd.get_all()[1]
  runtime.events["c2m-manual-move-left"]({player_index = 1})
  assert(runtime.pd.get_all()[1] == data)
end)

test("flight queues survive landing and return to pathfinding", function()
  local state = engine(); state.flying = true
  local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
  local data = runtime.pd.get_all()[1]
  assert(#data.goals == 2 and state.next_path == 0 and data.is_straight_line_move)
  runtime.tick(); state.flying = false; runtime.tick()
  assert(#data.goals == 2 and not data.is_straight_line_move and state.next_path == 2)
  assert(not state.character.walking_state.walking)
  runtime.path(1, {{position = {x = 100, y = 0}}}); runtime.tick()
  assert(state.character.walking_state.walking and #data.goals == 2)
end)

test("flight completion keeps following queued flight destinations", function()
  local state = engine(); state.flying = true
  local runtime = vm(state); runtime.init(); runtime.command(1); runtime.command(200, 0, true)
  runtime.tick()
  local data = runtime.pd.get_all()[1]
  assert(#data.goals == 1 and data.is_straight_line_move and state.next_path == 0)
  runtime.tick(); assert(state.character.walking_state.walking)
end)

test("vehicle commands clear a surviving flight mode", function()
  local state = engine(); state.flying = true
  local runtime = vm(state); runtime.init(); runtime.command(100)
  local vehicle = {valid = true, name = "car", type = "car", position = {x = 0, y = 0},
    speed = 0, orientation = 0.25, surface = state.surface, prototype = state.character.prototype}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  runtime.command(200)
  local data = runtime.pd.get_all()[1]
  assert(data.move_entity == vehicle and not data.is_straight_line_move)
  runtime.path(1, {{position = {x = 200, y = 0}}}); runtime.tick()
  assert(vehicle.riding_state.acceleration == 1)
end)

test("pending car paths receive brakes every tick only while needed", function()
  local state = engine(60)
  local vehicle = {valid = true, name = "car", type = "car", position = {x = 0, y = 0},
    speed = 0.2, orientation = 0.25, surface = state.surface, prototype = state.character.prototype}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  local runtime = vm(state); runtime.init()
  assert(not runtime.events[runtime.env.defines.events.on_tick])
  runtime.command(100)
  for _ = 1, 5 do vehicle.riding_state = {acceleration = 0}; runtime.tick(); assert(vehicle.riding_state.acceleration == 2) end
  runtime.path(1, {{position = {x = 100, y = 0}}})
  assert(not runtime.events[runtime.env.defines.events.on_tick])
end)

test("progress timeout and recovery duration use game ticks at intervals 1, 10, 60", function()
  for _, interval in ipairs({1, 10, 60}) do
    local state = engine(interval); local runtime = vm(state); runtime.init(); runtime.command(0, -100)
    runtime.path(1, {{position = {x = 0, y = -100}}})
    local data = runtime.pd.get_all()[1]
    for _ = 1, math.floor(60 / interval) + 2 do runtime.tick(interval) end
    assert(data.stuck_state == "sliding", "timeout scaled with scheduler interval")
    assert(data.slide_direction == 4 or data.slide_direction == 12, "slide was not perpendicular")
    local start = state.tick
    while data.stuck_state == "sliding" do runtime.tick(interval) end
    assert(state.tick - start >= 30 and state.tick - start < 30 + interval)
    assert(data.goals[1].path_id and not state.character.walking_state.walking)
  end
end)

test("slide and reverse input start immediately and repeat for 30/60 game ticks", function()
  for _, interval in ipairs({1, 10, 60}) do
    for _, kind in ipairs({"character", "car"}) do
      local state = engine(interval)
      local entity = state.character
      if kind == "car" then
        entity = {valid = true, name = "car", type = "car", position = {x = 0, y = 0},
          speed = 0, orientation = 0.25, surface = state.surface, prototype = state.character.prototype}
        entity.get_driver = function() return state.character end
        state.player.vehicle, state.player.physical_vehicle = entity, entity
      end
      local runtime = vm(state); runtime.init(); runtime.command(1000)
      runtime.path(1, {{position = {x = 1000, y = 0}}})
      local data = runtime.pd.get_all()[1]
      while data.stuck_state == "none" do runtime.tick(interval) end
      local duration = kind == "car" and 60 or 30
      local function assert_recovery_input()
        if kind == "car" then assert(entity.riding_state.acceleration == 3)
        else assert(entity.walking_state.walking and entity.walking_state.direction == data.slide_direction) end
      end
      assert_recovery_input()
      for _ = 1, duration - 1 do
        entity.walking_state = {walking = false}
        entity.riding_state = {acceleration = 0}
        runtime.tick()
        assert_recovery_input()
      end
      runtime.tick()
      assert(data.stuck_state == "none" and data.goals[1].path_id)
      if kind == "car" then assert(entity.riding_state.acceleration == 2)
      else assert(not entity.walking_state.walking) end
    end
  end
end)

test("ground paths are discarded when a flying queue later lands", function()
  local state = engine(); local runtime = vm(state); runtime.init()
  runtime.command(100); runtime.command(200, 0, true)
  runtime.path(1, {{position = {x = 0, y = 0}}, {position = {x = 50, y = 0}}, {position = {x = 100, y = 0}}})
  state.flying = true; runtime.command(300, 0, true)
  local data = runtime.pd.get_all()[1]
  assert(data.is_straight_line_move and not data.goals[1].path)
  runtime.path(2, {{position = {x = 200, y = 0}}}) -- Callback from the cancelled ground queue.
  assert(not data.goals[2].path)
  state.character.position.x = 70; runtime.tick(); state.flying = false; runtime.tick()
  assert(not data.is_straight_line_move and #data.goals == 3)
  assert(state.requests[3].start.x == 70 and not state.character.walking_state.walking)
end)

test("unsupported vehicle commands are ignored without creating a route", function()
  local state = engine()
  local locomotive = {valid = true, type = "locomotive", surface = state.surface}
  state.player.vehicle, state.player.physical_vehicle = locomotive, locomotive
  local runtime = vm(state); runtime.init(); runtime.command(100)
  assert(not runtime.pd.get_all()[1] and state.next_path == 0)
end)

test("repeated character recovery alternates perpendicular sides deterministically", function()
  local state = engine(); local runtime = vm(state); runtime.init(); runtime.command(0, -100)
  runtime.path(1, {{position = {x = 0, y = -100}}})
  local data = runtime.pd.get_all()[1]
  local sides = {}
  for attempt = 1, 2 do
    while data.stuck_state == "none" do runtime.tick() end
    sides[attempt] = data.slide_direction
    while data.stuck_state == "sliding" do runtime.tick() end
    runtime.path(data.goals[1].path_id, {{position = {x = 0, y = -100}}})
  end
  assert(sides[1] == 4 and sides[2] == 12)
end)

local function arrive(runtime, state, x, path_id)
  runtime.path(path_id, {{position = {x = x, y = 0}}})
  state.character.position = {x = x, y = 0}
  runtime.tick()
end

local function printed_key(state, key)
  for _, message in ipairs(state.printed) do
    if type(message) == "table" and message[1] == key then return true end
  end
  return false
end

test("disable on arrival turns the mode off only after the last queued goal", function()
  local state = engine()
  state.player_settings = Fake.player_settings({["c2m-disable-on-arrival"] = true})
  local runtime = vm(state); runtime.init()
  runtime.command(100); runtime.command(200, 0, true)
  arrive(runtime, state, 100, 1)
  assert(state.enabled and #runtime.pd.get_all()[1].goals == 1, "an intermediate goal disabled the mode")
  arrive(runtime, state, 200, 2)
  assert(not runtime.pd.get_all()[1] and state.enabled == false)
  assert(printed_key(state, "click2move.disabled-on-arrival"))
  runtime.command(300)
  assert(not runtime.pd.get_all()[1], "a disabled mode accepted a movement click")
end)

test("disable on arrival leaves the mode on when the setting is off", function()
  local state = engine(); local runtime = vm(state); runtime.init()
  runtime.command(100); arrive(runtime, state, 100, 1)
  assert(not runtime.pd.get_all()[1] and state.enabled and not printed_key(state, "click2move.disabled-on-arrival"))
end)

test("disable on arrival ignores cancelled and unreachable routes", function()
  local state = engine()
  state.player_settings = Fake.player_settings({["c2m-disable-on-arrival"] = true})
  local runtime = vm(state); runtime.init()
  runtime.command(100); runtime.tick()
  runtime.events[runtime.env.defines.events.on_gui_click]({player_index = 1,
    element = {valid = true, name = "c2m_cancel_button"}})
  assert(not runtime.pd.get_all()[1] and state.enabled, "GUI cancel disabled the mode")
  runtime.command(200)
  runtime.path(2, {})
  assert(not runtime.pd.get_all()[1] and state.enabled, "an unreachable goal disabled the mode")
  assert(printed_key(state, "click2move.no-path-found"))
end)

test("disable on arrival also applies to straight-line flight", function()
  local state = engine(); state.flying = true
  state.player_settings = Fake.player_settings({["c2m-disable-on-arrival"] = true})
  local runtime = vm(state); runtime.init(); runtime.command(1)
  runtime.tick()
  assert(not runtime.pd.get_all()[1] and state.enabled == false)
end)

local function spider_engine(interval)
  local state = engine(interval)
  local spider = {valid = true, type = "spider-vehicle", position = {x = 0, y = 0},
    surface = state.surface, walking_state = {walking = false, direction = 0}, writes = 0}
  setmetatable(spider, {
    __index = function(self, key)
      if key == "autopilot_destination" then return self.destinations[1] end
      if key == "autopilot_destinations" then return self.destinations end
      if key == "follow_target" then return self.following end
    end,
    __newindex = function(self, key, value)
      if key == "follow_target" then rawset(self, "following", value); return end
      assert(key == "autopilot_destination", "unexpected spider write " .. tostring(key))
      rawset(self, "destinations", value and {{x = value.x, y = value.y}} or {})
      rawset(self, "writes", self.writes + 1)
    end
  })
  rawset(spider, "destinations", {})
  state.player.vehicle, state.player.physical_vehicle = spider, spider
  state.player.spidertron_remote_selection = {}
  return state, spider
end

-- Native spiders finish under two tiles short, remove the finished destination,
-- then raise the event; the event does not say which destination finished.
local function finish_spider_command(runtime, spider)
  local destination = table.remove(spider.destinations, 1)
  spider.position = {x = destination.x - 1.9, y = destination.y}
  runtime.events[runtime.env.defines.events.on_spider_command_completed]({vehicle = spider})
end

local function use_remote(runtime, state, spider, position, selected)
  rawset(spider, "destinations", selected and {position} or spider.destinations)
  state.player.spidertron_remote_selection = selected and {spider} or {}
  runtime.events[runtime.env.defines.events.on_player_used_spidertron_remote]({player_index = 1, position = position})
end

test("occupied spidertron takeover clears autopilot and preserves walking input", function()
  local state, spider = spider_engine()
  spider.walking_state = {walking = true, direction = 12}
  local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
  runtime.tick(); assert(spider.autopilot_destination)
  state.player.controller_type = 2
  runtime.events["c2m-manual-move-left"]({player_index = 1})
  assert(runtime.pd.get_all()[1] and spider.autopilot_destination)
  state.player.controller_type = 1
  runtime.events["c2m-manual-move-left"]({player_index = 1})
  assert(not runtime.pd.get_all()[1] and not spider.autopilot_destination)
  assert(spider.walking_state.walking and spider.walking_state.direction == 12)
end)

test("spidertrons follow their autopilot until on_spider_command_completed", function()
  local state, spider = spider_engine(60)
  state.player_settings = Fake.player_settings({["c2m-disable-on-arrival"] = true})
  local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
  assert(spider.autopilot_destination.x == 100 and spider.writes == 1, "the click did not command the spider")
  spider.position = {x = 97, y = 0} -- Inside the old 6-tile radius; the autopilot has not finished.
  for _ = 1, 120 do runtime.tick() end
  assert(spider.writes == 1, "autopilot destination was rewritten")
  assert(#runtime.pd.get_all()[1].goals == 2, "spider stopped before its autopilot finished")
  finish_spider_command(runtime, spider); runtime.tick()
  assert(#runtime.pd.get_all()[1].goals == 1 and spider.autopilot_destination.x == 200)
  finish_spider_command(runtime, spider); runtime.tick()
  assert(not runtime.pd.get_all()[1] and state.enabled == false)
end)

test("a completed remote command cannot restart the replaced spider route", function()
  for _, remote_event in ipairs({true, false}) do
    local state, spider = spider_engine(60)
    local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
    runtime.tick(); local writes = spider.writes
    local remote = {x = 40, y = 40}
    if remote_event then use_remote(runtime, state, spider, remote, true)
    else rawset(spider, "destinations", {remote}) end -- Another mod's script command.
    finish_spider_command(runtime, spider)
    for _ = 1, 120 do runtime.tick() end
    assert(not runtime.pd.get_all()[1] and state.enabled, "replaced route survived")
    assert(spider.writes == writes and #spider.destinations == 0, "old route moved the spider after the remote command")
  end
end)

test("a remote command before the first movement update is never overwritten", function()
  local state, spider = spider_engine(60)
  local runtime = vm(state); runtime.init(); runtime.command(100)
  local writes = spider.writes
  use_remote(runtime, state, spider, {x = -50, y = 0}, true)
  for _ = 1, 120 do runtime.tick() end
  assert(not runtime.pd.get_all()[1] and spider.writes == writes and spider.autopilot_destination.x == -50)
end)

test("remote commands for other spiders and queued remote stops keep or end routes correctly", function()
  local state, spider = spider_engine(60)
  local runtime = vm(state); runtime.init(); runtime.command(100)
  use_remote(runtime, state, spider, {x = -50, y = 0}, false)
  assert(runtime.pd.get_all()[1], "another spider's remote command cancelled this route")
  spider.destinations[2] = {x = 300, y = 0} -- Queued behind ours by script.
  finish_spider_command(runtime, spider)
  runtime.tick()
  assert(not runtime.pd.get_all()[1] and spider.autopilot_destination.x == 300, "a queued foreign stop was overwritten")
end)

test("a destination assigned after our completion is never overwritten", function()
  for _, interval in ipairs({1, 60}) do
    local state, spider = spider_engine(interval)
    local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
    runtime.tick(); local writes = spider.writes
    finish_spider_command(runtime, spider)
    assert(runtime.pd.get_all()[1].spider_arrived, "our own completion was rejected")
    rawset(spider, "destinations", {{x = -50, y = 0}}) -- Another mod's completion handler.
    for _ = 1, 120 do runtime.tick() end
    assert(not runtime.pd.get_all()[1], "route survived a newer foreign destination")
    assert(spider.writes == writes and spider.autopilot_destination.x == -50, "foreign destination was overwritten")
  end
end)

test("a foreign command finishing near our goal is not accepted as arrival", function()
  local state, spider = spider_engine(60)
  local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
  runtime.tick(); local writes = spider.writes
  rawset(spider, "destinations", {{x = 96, y = 0}}) -- Script command inside the 6-tile vehicle radius.
  finish_spider_command(runtime, spider) -- Stops at x = 94, six tiles short of our goal.
  assert(not runtime.pd.get_all()[1].spider_arrived, "foreign completion was accepted")
  for _ = 1, 120 do runtime.tick() end
  assert(not runtime.pd.get_all()[1] and spider.writes == writes and #spider.destinations == 0)
end)

test("a foreign command finishing just outside the native completion radius is rejected", function()
  local state, spider = spider_engine(1)
  local runtime = vm(state); runtime.init(); runtime.command(40); runtime.command(80, 0, true)
  runtime.tick(); local writes = spider.writes
  -- Native reproduction: at x = 37.355 another mod sends the spider half a tile
  -- ahead, which the engine completes at once, 2.645 tiles from our goal.
  spider.position = {x = 37.355, y = 0}
  rawset(spider, "destinations", {})
  runtime.events[runtime.env.defines.events.on_spider_command_completed]({vehicle = spider})
  assert(not runtime.pd.get_all()[1].spider_arrived, "foreign completion 2.645 tiles away was accepted")
  runtime.tick()
  assert(not runtime.pd.get_all()[1] and spider.writes == writes and #spider.destinations == 0)
end)

test("a remote for another spider does not cancel a completed leg", function()
  local state, spider = spider_engine(60)
  local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
  runtime.tick()
  finish_spider_command(runtime, spider)
  use_remote(runtime, state, spider, {x = -50, y = 0}, false)
  assert(runtime.pd.get_all()[1], "unrelated remote cancelled a pending completion")
  for _ = 1, 60 do runtime.tick() end
  local data = runtime.pd.get_all()[1]
  assert(data and #data.goals == 1 and spider.autopilot_destination.x == 200)
end)

test("disconnect and migration cleanup never erase a newer foreign spider command", function()
  for _, cleanup in ipairs({"disconnect", "migration"}) do
    local state, spider = spider_engine(1)
    local runtime = vm(state); runtime.init(); runtime.command(40); runtime.command(80, 0, true)
    runtime.tick(); local writes = spider.writes
    rawset(spider, "destinations", {{x = -50, y = 0}}) -- Another script takes over.
    state.player.connected = false
    if cleanup == "disconnect" then runtime.tick() else runtime.migrate() end
    assert(not runtime.pd.get_all()[1], cleanup .. " kept the route")
    assert(spider.writes == writes and spider.autopilot_destination.x == -50, cleanup .. " erased the foreign command")
  end
end)

test("cleanup still stops Click2Move's own spider command, including 0.1.14 routes", function()
  for _, saved in ipairs({"current", "0.1.14"}) do
    local state, spider = spider_engine(1)
    local runtime = vm(state); runtime.init(); runtime.command(40)
    runtime.tick()
    if saved == "0.1.14" then runtime.pd.get_all()[1].spider_destination = nil end
    state.player.connected = false
    runtime.migrate()
    assert(not runtime.pd.get_all()[1] and #spider.destinations == 0, saved .. " route left the spider walking")
  end
end)

-- 0.1.14 sent the current goal to the autopilot without recording it.
local function legacy_spider_route(runtime, spider)
  local data = runtime.pd.get_all()[1]
  data.spider_destination = nil
  rawset(spider, "destinations", {{x = 40, y = 0}})
  return data
end

test("0.1.14 spider routes adopt an autopilot still following their goal", function()
  for _, upgrade in ipairs({"first update", "migration"}) do
    local state, spider = spider_engine(1)
    local runtime = vm(state); runtime.init(); runtime.command(40); runtime.command(80, 0, true)
    local data = legacy_spider_route(runtime, spider); local writes = spider.writes
    if upgrade == "migration" then runtime.migrate() end
    runtime.tick()
    assert(runtime.pd.get_all()[1] == data and data.spider_destination.x == 40, upgrade .. " did not adopt the command")
    assert(spider.writes == writes, upgrade .. " rewrote the adopted command")
    finish_spider_command(runtime, spider); runtime.tick()
    assert(#data.goals == 1 and spider.autopilot_destination.x == 80)
  end
end)

test("0.1.14 spider routes replaced by a newer command are removed without overwriting it", function()
  for _, upgrade in ipairs({"first update", "migration"}) do
    local state, spider = spider_engine(1)
    local runtime = vm(state); runtime.init(); runtime.command(40); runtime.command(80, 0, true)
    legacy_spider_route(runtime, spider)
    rawset(spider, "destinations", {{x = -50, y = 0}})
    local writes = spider.writes
    if upgrade == "migration" then
      runtime.migrate()
      assert(not runtime.pd.get_all()[1], "migration kept the stale route until the next update")
    end
    for _ = 1, 5 do runtime.tick() end
    assert(not runtime.pd.get_all()[1], upgrade .. " kept the stale route")
    assert(spider.writes == writes and spider.autopilot_destination.x == -50, upgrade .. " overwrote the newer command")
  end
end)

test("a follow order is foreign during a leg, after its completion and during cleanup", function()
  for _, moment in ipairs({"en route", "after completion", "before disconnect"}) do
    local state, spider = spider_engine(1)
    local runtime = vm(state); runtime.init(); runtime.command(40); runtime.command(80, 0, true)
    runtime.tick()
    local leader = {valid = true, type = "character"}
    if moment == "after completion" then finish_spider_command(runtime, spider) end
    -- Native follow orders leave the destination queue empty.
    rawset(spider, "destinations", {}); rawset(spider, "following", leader)
    local writes = spider.writes
    if moment == "before disconnect" then state.player.connected = false end
    for _ = 1, 5 do runtime.tick() end
    assert(not runtime.pd.get_all()[1], moment .. ": route survived a follow order")
    assert(spider.follow_target == leader and spider.writes == writes, moment .. ": follow order was overwritten")
  end
end)

test("a new click overrides a follow order the player gave earlier", function()
  local state, spider = spider_engine(1)
  rawset(spider, "following", {valid = true, type = "character"})
  local runtime = vm(state); runtime.init(); runtime.command(40)
  runtime.tick()
  assert(runtime.pd.get_all()[1] and not spider.follow_target and spider.autopilot_destination.x == 40)
end)

test("migration rebuilds markers for an active flight route", function()
  local state = engine(); state.flying = true
  local runtime = vm(state); runtime.init(); runtime.command(100)
  local data = runtime.pd.get_all()[1]
  local markers = data.goals[1].rendering
  markers.number, markers.numbers = markers.numbers[1], nil -- The 0.1.14 layout.
  runtime.migrate()
  local numbers = data.goals[1].rendering.numbers
  assert(numbers and #numbers == 2 and numbers[2].spec.render_mode == "chart", "flight markers were not rebuilt")
  assert(data.is_straight_line_move and #data.goals == 1)
end)

test("fresh VM reload rebuilds the same vehicle curve without losing its progress", function()
  local Trajectory = dofile("scripts/vehicle-trajectory.lua")
  for _, margin in ipairs({0, 2}) do
    local state = engine(10)
    state.player_settings = Fake.player_settings({["c2m-vehicle-path-margin"] = margin})
    local vehicle = {valid = true, name = "car", type = "car", speed = .05, orientation = .25,
      position = {x = 0, y = 0}, surface = state.surface,
      prototype = {braking_force = 10000 / 3, weight = 700, rotation_speed = .015,
        friction_force = .002, terrain_friction_modifier = 1,
        collision_box = {left_top = {x = -.7, y = -1}, right_bottom = {x = .7, y = 1}}}}
    vehicle.get_driver = function() return state.character end
    state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
    local first = vm(state)
    first.env.prototypes = {tile = {concrete = {vehicle_friction_modifier = .8}}}
    first.init(); first.command(40, 40)
    local path = {}
    for x = 0, 40 do path[#path + 1] = {position = {x = x, y = 0}} end
    for y = 1, 40 do path[#path + 1] = {position = {x = 40, y = y}} end
    first.path(1, path)
    local data = first.pd.get_all()[1]
    local geometry = first.vehicle_speed.trajectory(vehicle, path, margin)
    local tangent
    vehicle.position, tangent = Trajectory.sample(geometry, geometry.waypoint_s[41])
    vehicle.orientation = atan2(tangent.x, -tangent.y) / (2 * math.pi)
    data.current_waypoint = 41
    local before = {first.vehicle_speed.control(vehicle, path, 41, margin, .5, data)}
    local progress = data.vehicle_trajectory.s
    local loaded = vm(state)
    loaded.env.prototypes = first.env.prototypes
    loaded.env.game = nil; loaded.load(); loaded.env.game = Fake.game(state)
    local after = {loaded.vehicle_speed.control(vehicle, path, 41, margin, .5, data)}
    assert(math.abs(before[1] - after[1]) < 1e-10, "reload changed the braking profile")
    assert(math.abs(data.vehicle_trajectory.s - progress) < 1e-10, "reload lost projection progress")
    assert(before[4] == after[4], "reload changed waypoint advancement")
    if margin == 0 then
      assert(not after[2] and after[4] == 41, "zero clearance invented curve progress")
    else
      assert(after[2] and math.abs(before[2].x - after[2].x) < 1e-10
        and math.abs(before[2].y - after[2].y) < 1e-10, "reload changed the steering reference")
    end
    loaded.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
    assert(not data.vehicle_trajectory, "cancellation retained curve progress")
  end
end)

local function setting(runtime, state, name, value)
  state.player_settings[name] = {value = value}
  runtime.events[runtime.env.defines.events.on_runtime_mod_setting_changed]({player_index = 1, setting = name})
end

test("preview never walks, survives reload, and disabling requires a fresh click", function()
  local state = engine(10)
  state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true, ["c2m-debug-margins"] = true})
  local runtime = vm(state); runtime.init()
  state.character.walking_state = {walking = true, direction = 4}
  runtime.command(100)
  assert(not state.character.walking_state.walking, "preview retained previous walking input")
  local path = {{position = {x = 0, y = 0}}, {position = {x = 100, y = 0}}}
  runtime.path(1, path)
  local data = runtime.pd.get_all()[1]
  for _ = 1, 100 do runtime.tick() end
  assert(data.preview and not state.character.walking_state.walking and data.current_waypoint == 1)
  local loaded = vm(state); loaded.env.game = nil; loaded.load(); loaded.env.game = Fake.game(state)
  for _ = 1, 100 do loaded.tick() end
  assert(data.preview and not state.character.walking_state.walking)
  setting(loaded, state, "c2m-debug-preview", false)
  for _ = 1, 100 do loaded.tick() end
  assert(data.preview and not state.character.walking_state.walking, "setting change started a saved preview")
  loaded.command(200, 0, true) -- A mismatched queue command must replace the preview.
  assert(not data.preview and #data.goals == 1 and data.goals[1].position.x == 200)
  loaded.path(2, {{position = {x = 0, y = 0}}, {position = {x = 200, y = 0}}})
  loaded.tick(10)
  assert(state.character.walking_state.walking)
end)

test("enabling preview stops active walking and margin edits reject stale paths", function()
  local state = engine(); local runtime = vm(state); runtime.init(); runtime.command(100)
  runtime.path(1, {{position = {x = 0, y = 0}}, {position = {x = 100, y = 0}}}); runtime.tick()
  assert(state.character.walking_state.walking)
  setting(runtime, state, "c2m-debug-preview", true)
  local data = runtime.pd.get_all()[1]
  assert(data.preview and not state.character.walking_state.walking)
  setting(runtime, state, "c2m-character-margin", 1)
  local stale = state.next_path
  assert(state.requests[stale].bounding_box.right_bottom.x == 1.2)
  setting(runtime, state, "c2m-character-margin", 2)
  runtime.path(stale, {{position = {x = 999, y = 999}}})
  assert(not data.goals[1].path, "stale preview callback widened the new corridor")
  runtime.path(state.next_path, {{position = {x = 0, y = 0}}, {position = {x = 100, y = 0}}})
  assert(data.goals[1].path_clearance == 2)
  for _ = 1, 100 do runtime.tick() end
  assert(not state.character.walking_state.walking)
end)

test("preview never starts flight or spider autopilot, including migration", function()
  for _, kind in ipairs({"flight", "spider"}) do
    local state, spider
    if kind == "spider" then state, spider = spider_engine(10) else state = engine(10); state.flying = true end
    state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true,
      ["c2m-debug-margins"] = true, ["c2m-debug-curve"] = true})
    local runtime = vm(state); runtime.init(); runtime.command(100)
    local data = runtime.pd.get_all()[1]
    if spider then assert(not spider.autopilot_destination, "preview immediately commanded spider") end
    runtime.migrate()
    for _ = 1, 120 do runtime.tick() end
    assert(data.preview and runtime.pd.get_all()[1] == data)
    if spider then assert(not spider.autopilot_destination) else assert(not state.character.walking_state.walking) end
    assert(state.next_path == 0, "flight/spider preview requested an ordinary ground path")
  end
end)

test("car preview draws recorded and usable margins and the exact curve without driving", function()
  local state = engine(10)
  state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true,
    ["c2m-debug-margins"] = true, ["c2m-debug-curve"] = true})
  local vehicle = {valid = true, name = "car", type = "car", speed = 0, orientation = .25,
    position = {x = 0, y = 0}, surface = state.surface,
    prototype = {braking_force = 10000 / 3, weight = 700, rotation_speed = .015,
      friction_force = .002, terrain_friction_modifier = 1,
      collision_box = {left_top = {x = -.7, y = -1}, right_bottom = {x = .7, y = 1}}}}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  local runtime = vm(state); runtime.env.prototypes = {tile = {concrete = {vehicle_friction_modifier = .8}}}
  runtime.init(); runtime.command(40, 40)
  local path = {{position = {x = 0, y = 0}}, {position = {x = 40, y = 0}}, {position = {x = 40, y = 40}}}
  runtime.path(1, path)
  local data = runtime.pd.get_all()[1]
  local rendered = data.goals[1].rendering.path_objects
  runtime.pathfinding.request_paths_for_player(1, true)
  assert(data.goals[1].rendering.path_objects == rendered, "first preview refresh rebuilt the committed curve")
  local geometry, available, tracking = runtime.vehicle_speed.trajectory(vehicle, path, 2)
  local cyan, orange, magenta = 0, 0, 0
  for _, object in ipairs(data.goals[1].rendering.path_objects) do
    local spec = object.spec
    assert(spec.players[1] == state.player and spec.surface == state.surface)
    if spec.radius and spec.color.b == 1 then assert(spec.radius == 2); cyan = cyan + 1 end
    if spec.radius and spec.color.g == .45 then
      assert(math.abs(spec.radius - (available - tracking)) < 1e-10); orange = orange + 1
    end
    if spec.from and spec.color.g == .15 then magenta = magenta + 1 end
  end
  assert(cyan == 6 and orange == 6 and magenta > #geometry.segments, "curve or margin layers missing")
  for _ = 1, 100 do runtime.tick() end
  assert(not data.vehicle_trajectory and data.current_waypoint == 1, "drawing advanced controller progress")
  assert(not vehicle.riding_state or (vehicle.riding_state.acceleration ~= 1 and vehicle.riding_state.acceleration ~= 3), "preview drove the car")
  local objects = data.goals[1].rendering.path_objects
  setting(runtime, state, "c2m-debug-margins", false)
  for _, object in ipairs(objects) do assert(not object.valid, "toggle leaked old overlay") end
  local refreshed = data.goals[1].rendering.path_objects
  local before = #state.objects
  runtime.pathfinding.request_paths_for_player(1, true)
  assert(#state.objects == before, "unchanged refresh rebuilt persistent overlay")
  setting(runtime, state, "c2m-debug-curve", false)
  setting(runtime, state, "c2m-debug-bezier", true)
  local green = 0
  local bezier_objects = data.goals[1].rendering.path_objects
  for _, object in ipairs(bezier_objects) do
    local spec = object.spec
    assert(spec.players[1] == state.player and spec.surface == state.surface)
    if spec.from and spec.color.g == 1 and spec.color.b == .25 then green = green+1 end
  end
  assert(green > 2, "standalone Bezier toggle did not draw the experimental curve")
  assert(not data.vehicle_trajectory and data.current_waypoint == 1, "Bezier preview changed driving progress")
  setting(runtime, state, "c2m-debug-bezier", false)
  for _, object in ipairs(bezier_objects) do assert(not object.valid, "Bezier toggle leaked rendering") end
  runtime.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
  for _, object in ipairs(refreshed) do assert(not object.valid, "cancel leaked overlay") end
  setting(runtime, state, "c2m-debug-preview", false)
  setting(runtime, state, "c2m-debug-bezier", true)
  runtime.command(50, 50)
  runtime.path(state.next_path, {{position = {x = 0, y = 0}}, {position = {x = 50, y = 0}}, {position = {x = 50, y = 50}}})
  local moving = runtime.pd.get_all()[1]
  assert(not moving.preview and not moving.goals[1].vehicle_reference,
    "normal debug drawing committed a driving reference")
  for _ = 1, 10 do runtime.tick() end
  local committed = moving.goals[1].vehicle_reference
  assert(committed, "controller did not commit its reference")
  assert(moving.goals[1].rendering.curve_reference == committed, "overlay retained a pre-control curve")
  setting(runtime, state, "c2m-debug-bezier", false)
  assert(moving.goals[1].vehicle_reference == committed, "debug toggle changed the committed route")
end)

test("preview never adopts or cancels a foreign spider command matching its goal", function()
  for _, action in ipairs({"cancel", "migrate"}) do
    local state, spider = spider_engine(10)
    state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true})
    rawset(spider, "destinations", {{x = 100, y = 0}})
    local runtime = vm(state); runtime.init(); runtime.command(100)
    assert(spider.writes == 0 and spider.autopilot_destination.x == 100)
    if action == "cancel" then
      runtime.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
    else
      runtime.migrate()
    end
    assert(spider.writes == 0 and spider.autopilot_destination.x == 100, action .. " erased foreign autopilot")
  end
end)

test("moving Hovercraft preview monitors zero crossing across reload without following its path", function()
  local state = engine(10)
  state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true})
  local vehicle = {valid = true, name = "hovercraft", type = "car", speed = .02, orientation = .25,
    position = {x = 0, y = 0}, surface = state.surface, prototype = state.character.prototype}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  local runtime = vm(state)
  runtime.env.settings.startup["hovercraft-drifting"] = {value = "new"}
  runtime.init(); runtime.command(100)
  local data = runtime.pd.get_all()[1]
  assert(data.preview_braking and runtime.events[runtime.env.defines.events.on_tick])
  runtime.path(1, {{position = {x = 0, y = 0}}, {position = {x = 100, y = 0}}})
  assert(data.preview_braking, "path response discarded pending stop")
  local loaded = vm(state); loaded.env.settings.startup["hovercraft-drifting"] = {value = "new"}
  loaded.env.game = nil; loaded.load(); loaded.env.game = Fake.game(state)
  vehicle.speed = -.006 -- Scripted reverse thrust crossed zero between updates.
  loaded.tick()
  assert(vehicle.speed == 0 and vehicle.riding_state.acceleration == 0)
  for _ = 1, 120 do loaded.tick() end
  assert(not data.preview_braking and not loaded.events[loaded.env.defines.events.on_tick])
  assert(data.preview and data.current_waypoint == 1 and #data.goals == 1)
  assert(vehicle.riding_state.acceleration == 0, "settled preview retained braking thrust")
end)

test("debug colors survive queue renumbering and old paths retain their recorded margin", function()
  local state = engine()
  state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true, ["c2m-debug-margins"] = true})
  local runtime = vm(state); runtime.init(); runtime.command(100); runtime.command(200, 0, true)
  runtime.path(1, {{position = {x = 0, y = 0}}, {position = {x = 100, y = 0}}})
  runtime.path(2, {{position = {x = 100, y = 0}}, {position = {x = 200, y = 0}}})
  local data = runtime.pd.get_all()[1]
  local successor = data.goals[2]
  local objects = successor.rendering.path_objects
  local colors = {}
  for index, object in ipairs(objects) do colors[index] = object.color end
  runtime.pathfinding.remove_goal(1, 1, true)
  assert(data.goals[1] == successor and successor.rendering.numbers[1].text == "1")
  for index, object in ipairs(objects) do assert(object.valid and object.color == colors[index]) end
  -- Turning preview off cannot silently reinterpret this already-cleared route.
  setting(runtime, state, "c2m-debug-preview", false)
  assert(data.preview and successor.path_clearance == .45)
end)

test("large debug overlays cap extra objects and label partial output", function()
  local state = engine()
  state.player_settings = Fake.player_settings({["c2m-debug-preview"] = true, ["c2m-debug-margins"] = true})
  local runtime = vm(state); runtime.init(); runtime.command(1500)
  local path = {}
  for index = 1, 1500 do path[index] = {position = {x = index, y = index % 2}} end
  runtime.path(1, path)
  local objects = runtime.pd.get_all()[1].goals[1].rendering.path_objects
  assert(#objects == 2 * 1499 + 4096 + 2, "debug overlay exceeded object budget")
  local legend = objects[#objects].spec.text
  assert(legend[4][1] == "click2move.debug-overlay-limit", "partial overlay was not labeled")
  runtime.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
  for _, object in ipairs(objects) do assert(not object.valid, "large preview leaked rendering") end
end)

test("debug settings ignore an actor destroyed before scheduled cleanup", function()
  local state = engine(10); local runtime = vm(state); runtime.init(); runtime.command(100)
  state.character.valid = false
  state.character.type = nil
  setmetatable(state.character, {__index = function(_, key) error("invalid entity read: " .. key) end})
  setting(runtime, state, "c2m-debug-preview", true)
  setting(runtime, state, "c2m-debug-margins", true)
  runtime.tick(10)
  assert(not runtime.pd.get_all()[1])
end)

test("legacy anchors without curve geometry recover from the current raw leg", function()
  local state = engine()
  local vehicle = {valid = true, name = "car", type = "car", speed = .1, orientation = .25,
    position = {x = 5, y = 0}, surface = state.surface,
    prototype = {braking_force = 10000 / 3, weight = 700, rotation_speed = .015,
      friction_force = .002, collision_box = state.character.prototype.collision_box}}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  local runtime = vm(state); runtime.env.prototypes = {tile = {}}; runtime.init(); runtime.command(40, 40)
  local path = {{position = {x = 0, y = 0}}, {position = {x = 40, y = 0}}, {position = {x = 40, y = 40}}}
  runtime.path(1, path)
  local data = runtime.pd.get_all()[1]
  local expected = {runtime.vehicle_speed.control(vehicle, path, 1, 2, .1, data)}
  local expected_progress = data.vehicle_trajectory.s
  local current_revision = dofile("scripts/vehicle-trajectory.lua").REVISION
  for _, revision in ipairs({false, 2, 3, 4, current_revision - 1}) do
    data.vehicle_trajectory = {path = path, entity = vehicle, s = 10000, revision = revision or nil}
    local actual = {runtime.vehicle_speed.control(vehicle, path, 1, 2, .1, data)}
    assert(math.abs(actual[1] - expected[1]) < 1e-10)
    assert(math.abs(actual[2].x - expected[2].x) < 1e-10 and math.abs(actual[2].y - expected[2].y) < 1e-10)
    assert(math.abs(data.vehicle_trajectory.s - expected_progress) < 1e-10)
    assert(data.vehicle_trajectory.revision == current_revision)
  end
end)

local function invalid_upgrade(name, speed, bad_heading, drift_mode)
  local state = engine(10)
  local tank = name == "tank"
  local vehicle = {valid = true, name = name, type = "car", speed = speed, orientation = bad_heading and .75 or .25,
    position = {x = 10, y = bad_heading and 0 or 5}, surface = state.surface,
    prototype = {braking_force = (tank and 40000 or 10000) / 3, weight = tank and 20000 or 700,
      rotation_speed = tank and .0035 or .015, friction_force = .002,
      collision_box = state.character.prototype.collision_box}}
  vehicle.get_driver = function() return state.character end
  state.player.vehicle, state.player.physical_vehicle = vehicle, vehicle
  local runtime = vm(state); runtime.env.prototypes = {tile = {}}
  if drift_mode then runtime.env.settings.startup["hovercraft-drifting"] = {value = drift_mode} end
  runtime.init(); runtime.command(40)
  local path = {{position = {x = 0, y = 0}}, {position = {x = 40, y = 0}}}
  runtime.path(1, path)
  local data = runtime.pd.get_all()[1]
  data.current_waypoint = 2
  data.vehicle_trajectory = {path = path, entity = vehicle, s = 100, revision = 5, source = 10}
  return state, runtime, vehicle, data
end

local function reload_upgrade(state, runtime)
  local loaded = vm(state)
  loaded.env.settings.startup = runtime.env.settings.startup
  loaded.env.game = nil; loaded.load(); loaded.env.game = Fake.game(state)
  assert(loaded.events[loaded.env.defines.events.on_tick], "repath braking scheduler was not rebound")
  return loaded
end

local function assert_settled_repath(state, vehicle, data)
  assert(state.next_path == 2, "settling did not schedule a new path")
  local request = state.requests[2]
  assert(request.start.x == vehicle.position.x and request.start.y == vehicle.position.y
    and request.goal == data.goals[1].position, "repath did not use the settled pose")
  assert(not data.vehicle_trajectory and not data.goals[1].path and data.current_waypoint == 1)
  assert(data.stuck_state == "none" and not data.vehicle_repath_stop, "repath left stale braking state")
end

test("invalid revision upgrades brake straight and repath promptly for cars and tanks", function()
  for _, name in ipairs({"car", "tank"}) do
    local state, runtime, vehicle, data = invalid_upgrade(name, .25, name == "tank")
    runtime.tick(10)
    local riding = runtime.env.defines.riding
    assert(vehicle.riding_state.acceleration == riding.acceleration.braking
      and vehicle.riding_state.direction == riding.direction.straight)
    assert(state.next_path == 1, "repath started while the vehicle was still rolling")
    local loaded = reload_upgrade(state, runtime)
    vehicle.position, vehicle.speed = {x = 11, y = vehicle.position.y}, 0
    for _ = 1, 10 do loaded.tick(); assert(state.next_path == 1) end
    loaded.tick()
    assert_settled_repath(state, vehicle, data)
  end
end)

test("Old-mode revision recovery waits for lateral drift to settle across reload", function()
  local state, runtime, vehicle, data = invalid_upgrade("hovercraft", 0, false, "old")
  runtime.tick(10)
  assert(state.next_path == 1, "zero native speed triggered a repath without observing drift")
  -- Old mode decays a lateral drift impulse even with no native motion.
  local drift = .12 * .95
  local drift_ticks = 0
  while drift > .001 do
    vehicle.position.y = vehicle.position.y + drift
    runtime.tick()
    assert(state.next_path == 1, "repath started while the hovercraft was drifting sideways")
    drift = drift * .95
    drift_ticks = drift_ticks + 1
    if drift_ticks == 20 then
      -- A config migration can revoke a legacy path during the stop.
      data.goals[1].path_clearance = nil
      runtime.migrate()
      assert(not data.goals[1].path and state.next_path == 1, "migration restarted the moving leg")
    end
  end
  assert(vehicle.position.y > 7, "fixture did not reproduce substantial drift")
  for _ = 1, 5 do runtime.tick() end
  local loaded = reload_upgrade(state, runtime)
  for _ = 1, 4 do loaded.tick(); assert(state.next_path == 1) end
  loaded.tick()
  assert_settled_repath(state, vehicle, data)
end)

test("New-mode revision recovery cuts brake impulses that cross zero across reload", function()
  local state, runtime, vehicle, data = invalid_upgrade("electric-hovercraft", .015, false, "new")
  runtime.tick(10)
  local riding = runtime.env.defines.riding
  assert(vehicle.riding_state.acceleration == riding.acceleration.braking and state.next_path == 1)
  local loaded = reload_upgrade(state, runtime)
  vehicle.speed = -.013 -- Scripted brake crossed zero without reporting zero.
  vehicle.position.y = vehicle.position.y + 1 / 32
  loaded.tick()
  assert(vehicle.speed == 0 and vehicle.riding_state.acceleration == riding.acceleration.nothing
    and vehicle.riding_state.direction == riding.direction.straight, "zero crossing kept applying reverse thrust")
  for _ = 1, 119 do loaded.tick(); assert(state.next_path == 1, "repath skipped New-mode settling") end
  loaded.tick()
  assert_settled_repath(state, vehicle, data)
end)

local function drift_for(state, runtime, vehicle, ticks)
  local requests = state.next_path
  for _ = 1, ticks do
    vehicle.position.y = vehicle.position.y + .02
    runtime.tick()
    assert(state.next_path == requests, "continued drift started a path before settling")
  end
end

test("revision recovery pauses once and preserves queued goals, rendering and requests", function()
  local state, runtime, vehicle, data = invalid_upgrade("hovercraft", 0, false, "old")
  runtime.command(80, 0, true)
  local first, second = data.goals[1], data.goals[2]
  local first_render, second_render = first.rendering, second.rendering
  runtime.tick(10)
  drift_for(state, runtime, vehicle, 599)
  assert(not data.repath_pause and #state.printed == 0)
  drift_for(state, runtime, vehicle, 1)
  assert(data.repath_pause.reason == "settle-timeout" and data.stuck_state == "repathing")
  assert(runtime.pd.get_all()[1] == data and #data.goals == 2
    and data.goals[1] == first and data.goals[2] == second)
  assert(first.rendering == first_render and second.rendering == second_render)
  assert(first_render.markers[1].valid and second_render.markers[1].valid)
  assert(vehicle.riding_state.acceleration == runtime.env.defines.riding.acceleration.nothing)
  assert(#state.printed == 1 and state.printed[1][1] == "click2move.vehicle-repath-paused")
  assert(state.storage.c2m_path_requests[2].goal == second)
  runtime.path(2, {{position = {x = 40, y = 0}}, {position = {x = 80, y = 0}}})
  assert(second.path and data.repath_pause, "prefetch callback interrupted the pause")

  first.path_clearance = nil
  runtime.migrate()
  assert(first.path and first.rendering == first_render and data.repath_pause,
    "migration revoked the paused route")
  drift_for(state, runtime, vehicle, 60)
  assert(#state.printed == 1)
end)

test("low-rate Old-mode drift prevents an automatic retry after pausing", function()
  local state, runtime, vehicle, data = invalid_upgrade("hovercraft", 0, false, "old")
  runtime.tick(10)
  drift_for(state, runtime, vehicle, 600)
  assert(data.repath_pause and vehicle.speed == 0)
  for tick = 1, 100 do
    if tick % 10 == 0 then vehicle.position.y = vehicle.position.y + 1 / 256 end
    runtime.tick()
    assert(data.repath_pause and state.next_path == 1, "slow drift started a path before settling")
  end
  assert(#state.printed == 1)
end)

test("a paused revision recovery retries after 30 stable ticks and stays paused at a second timeout", function()
  local state, runtime, vehicle, data = invalid_upgrade("hovercraft", 0, false, "old")
  runtime.tick(10)
  drift_for(state, runtime, vehicle, 600)
  assert(data.repath_pause and #state.printed == 1)
  vehicle.speed = -.01
  for _ = 1, 35 do runtime.tick() end
  assert(state.next_path == 1 and data.repath_pause, "native speed did not prevent a retry")
  vehicle.speed = 0
  for _ = 1, 15 do runtime.tick() end
  local loaded = reload_upgrade(state, runtime)
  for _ = 1, 14 do loaded.tick(); assert(state.next_path == 1) end
  loaded.tick()
  assert_settled_repath(state, vehicle, data)
  assert(not data.repath_pause and data.goals[1].repath_retried)

  -- Another invalid trajectory on the replacement path exercises the real
  -- recovery entry point and callback reset with the same queued goal.
  loaded.env.prototypes = {tile = {}}
  local path = {{position = {x = 0, y = 0}}, {position = {x = 40, y = 0}}}
  loaded.path(2, path)
  data.current_waypoint = 2
  data.vehicle_trajectory = {path = path, entity = vehicle, s = 100, revision = 5, source = 10}
  for _ = 1, 10 do loaded.tick() end
  assert(data.vehicle_repath_stop)
  drift_for(state, loaded, vehicle, 600)
  assert(data.repath_pause and loaded.pd.get_all()[1] == data)
  assert(#state.printed == 2 and state.printed[2][1] == "click2move.vehicle-repath-paused")
  assert(not loaded.events[loaded.env.defines.events.on_tick], "exhausted pause kept the per-tick handler")
  for _ = 1, 620 do loaded.tick() end
  assert(data.repath_pause and state.next_path == 2 and #state.printed == 2)
  assert(vehicle.riding_state.acceleration == loaded.env.defines.riding.acceleration.nothing)
end)

test("manual input, cancel and exiting the vehicle clear a paused revision recovery", function()
  local exit_vehicle = Fake.defines().events.on_player_driving_changed_state
  for _, action in ipairs({"c2m-manual-move-up", "c2m-cancel-command", exit_vehicle}) do
    local state, runtime, vehicle, data = invalid_upgrade("hovercraft", 0, false, "old")
    runtime.tick(10)
    drift_for(state, runtime, vehicle, 600)
    assert(data.repath_pause)
    if action == exit_vehicle then state.player.vehicle, state.player.physical_vehicle = nil, nil end
    runtime.events[action]({player_index = 1, input_name = action})
    assert(not data.repath_pause and not runtime.pd.get_all()[1])
  end
end)

for _, entry in ipairs(tests) do entry[2](); print("PASS " .. entry[1]) end
print(#tests .. " movement/lifecycle tests passed")
