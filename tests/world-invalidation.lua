-- Run from the mod directory: lua tests/world-invalidation.lua
-- Tests world-change route invalidation: chunk indexing, dynamic subscriptions,
-- immediate braking within stopping distance, 30-tick chunk coalescing,
-- asynchronous background repath swaps, multi-player chunks, and stuck fallback.
local Fake = dofile("tests/support/fake-factorio.lua")
local Sim = dofile("tests/support/vehicle-sim.lua")

local function equal(actual, expected, reason)
  assert(actual == expected, (reason or "values differ") .. ": " .. tostring(actual) .. " ~= " .. tostring(expected))
end
local function point(x, y) return {x = x, y = y or 0} end
local function to_path(points)
  local out = {}
  for i, p in ipairs(points) do out[i] = {position = {x = p.x, y = p.y}} end
  return out
end
local function make_box(x, y, half)
  half = half or 0.5
  return {left_top = {x = x - half, y = y - half}, right_bottom = {x = x + half, y = y + half}}
end

local WALL_PROTO = {name = "stone-wall", collision_mask = {layers = {object = true, player = true}}}
local GATE_PROTO = {name = "gate", collision_mask = {layers = {object = true, player = true}}}
local ASSEMBLER_PROTO = {name = "assembling-machine-1", collision_mask = {layers = {object = true, player = true}}}
local CAR_PROTO = {}
for k, v in pairs(Sim.CAR) do CAR_PROTO[k] = v end
CAR_PROTO.collision_mask = {layers = {player = true, train = true, object = true}}

local function make_entity(name, etype, surface, x, y, half, proto)
  return {
    valid = true, name = name, type = etype, surface = surface,
    position = point(x, y), bounding_box = make_box(x, y, half or 0.5),
    prototype = proto or WALL_PROTO
  }
end

local function make_vehicle(surface, driver, x, y, speed, orientation)
  local v = {
    valid = true, name = "car", type = "car", surface = surface,
    position = point(x or 0, y or 0), speed = speed or 0, orientation = orientation or 0.25,
    prototype = CAR_PROTO, riding_state = {acceleration = 0, direction = 0}
  }
  v.get_driver = function() return driver end
  v.burner = {currently_burning = {name = Sim.FUELS.nuclear_leg.proto, quality = {level = 5}}, remaining_burning_fuel = 1e9}
  local inv = {}
  for slot = 1, 5 do inv[slot] = {valid_for_read = true, prototype = Sim.FUELS.nuclear_leg.proto, quality = {level = 5}} end
  v.get_fuel_inventory = function() return inv end
  return v
end

local function fixture(opts)
  opts = opts or {}
  local tiles_tbl = opts.tiles or Sim.TILES_SPACE_AGE
  local tile_map = opts.tile_map or {}
  local default_tile = opts.default_tile or "concrete"
  local state = {storage = {}, tick = 0, next_path = 0, requests = {}, active_mods = {base = "2.1.24"}}
  state.surface = {
    index = 1, valid = true,
    request_path = function(params)
      state.next_path = state.next_path + 1
      state.requests[state.next_path] = params
      return state.next_path
    end,
    get_tile = function(a, b)
      local x, y = type(a) == "table" and (a.x or a[1]) or a, type(a) == "table" and (a.y or a[2]) or b
      local tx, ty = math.floor(x), math.floor(y)
      local key = tx .. "," .. ty
      local tname = tile_map[key] or default_tile
      local proto = tiles_tbl[tname]
      return {valid = proto ~= nil, name = tname, prototype = proto}
    end
  }
  state.tile_map = tile_map
  state.character = {
    valid = true, name = "character", type = "character", position = point(0, 0),
    surface = state.surface, character_running_speed = 0.2,
    walking_state = {walking = false, direction = 0},
    prototype = {collision_box = make_box(0, 0, 0.2), collision_mask = {layers = {player = true}}}
  }
  state.character.get_inventory = Fake.armor_inventory(state)
  if opts.kind ~= "character" then
    state.vehicle = make_vehicle(state.surface, state.character, 0, 0, opts.speed or 0, opts.orientation or 0.25)
    state.entity = state.vehicle
    state.player = Fake.player(state, {character = state.character, surface = state.surface,
      vehicle = state.vehicle, physical_vehicle = state.vehicle})
  else
    state.entity = state.character
    state.player = Fake.player(state, {character = state.character, surface = state.surface})
  end
  state.global_settings = {["c2m-update-interval"] = {value = opts.interval or 1}}
  state.player_settings = Fake.player_settings({
    ["c2m-vehicle-path-margin"] = opts.margin ~= nil and opts.margin or 2,
    ["c2m-vehicle-proximity-threshold"] = 6
  })
  local runtime = Fake.vm(state)
  runtime.env.prototypes = {tile = tiles_tbl}
  runtime.init()
  runtime.path_done = function(id, pts)
    runtime.events[runtime.env.defines.events.on_script_path_request_finished]({
      id = id, path = pts and to_path(pts) or nil
    })
  end
  runtime.route = function(pts, player_index)
    player_index = player_index or 1
    runtime.events["c2m-move-command"]({
      player_index = player_index, input_name = "c2m-move-command", cursor_position = pts[#pts]
    })
    local data = runtime.pd.get_all()[player_index]
    runtime.path_done(data.goals[1].path_id, pts)
    return data
  end
  return state, runtime
end

local tests = {}
local function test(name, body) tests[#tests + 1] = {name, body} end

test("world-change events stay unregistered while idle and rebind across save/load", function()
  local state, runtime = fixture()
  local ev = runtime.env.defines.events
  equal(runtime.events[ev.on_built_entity], nil, "idle mod must not subscribe to world events")
  equal(runtime.events[ev.on_player_built_tile], nil)
  local data = runtime.route(Sim.densify({point(0, 0), point(80, 0)}))
  assert(runtime.events[ev.on_built_entity], "active route must subscribe to world events")
  assert(runtime.events[ev.script_raised_set_tiles], "active route must subscribe to script tile events")
  -- Reload fresh VM and verify world events are restored without touching game.
  local reloaded = Fake.vm(state)
  reloaded.env.prototypes = {tile = Sim.TILES_SPACE_AGE}
  reloaded.env.game = nil
  reloaded.load()
  assert(reloaded.events[ev.on_built_entity], "reload must restore world event handlers for active routes")
  reloaded.env.game = Fake.game(state)
  reloaded.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
  equal(reloaded.events[ev.on_built_entity], nil, "cancelling last route must unregister world events")
  equal(reloaded.pd.get_all()[1], nil)
  assert(data ~= nil)
end)

test("wall built ahead of a fast car inside braking distance brakes immediately and repaths without cache", function()
  local state, runtime = fixture({speed = 1.0, margin = 2})
  local ev = runtime.env.defines.events
  local pts = Sim.densify({point(0, 0), point(120, 0)})
  local data = runtime.route(pts)
  equal(state.requests[1].pathfind_flags.cache, true, "initial vehicle route keeps cache enabled")
  runtime.advance(1)
  -- Car is near x=0 at speed 1.0 (stopping distance > 20 tiles). Build wall at x=15 (well inside braking distance).
  local wall = make_entity("stone-wall", "wall", state.surface, 15, 0, 0.5, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = wall})
  equal(data.stuck_state, "repathing", "fast car must enter repath braking immediately")
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.braking,
    "brakes must be applied on the exact build tick")
  equal(state.next_path, 1, "must wait until settled before requesting repath")
  -- Simulate settling to rest over 10 stationary ticks.
  state.entity.speed = 0
  for _ = 1, 12 do runtime.advance(1) end
  equal(state.next_path, 2, "settled car must request replacement path")
  equal(state.requests[2].pathfind_flags.cache, false, "invalidated repath must bypass pathfinder cache")
end)

test("wall built behind a moving car is ignored", function()
  local state, runtime = fixture({speed = 0.8, margin = 2})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(120, 0)}))
  state.entity.position = point(40, 0)
  data.current_waypoint = 41
  runtime.advance(1)
  local wall = make_entity("stone-wall", "wall", state.surface, 10, 0, 0.5, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = wall})
  equal(data.stuck_state, "none", "wall behind car must not trigger braking")
  for _ = 1, 35 do runtime.advance(1) end
  equal(state.next_path, 1, "wall behind car must not trigger background repath")
end)

test("removing a gate triggers a coalesced background repath and swaps only on matching generation and destination", function()
  local state, runtime = fixture({speed = 0.4, margin = 2})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(100, 0)}))
  runtime.advance(1)
  local gate = make_entity("gate", "gate", state.surface, 70, 0, 0.5, GATE_PROTO)
  runtime.events[ev.on_player_mined_entity]({entity = gate})
  equal(data.stuck_state, "none", "removing a gate must not slam on brakes")
  -- Still coalescing during first 29 ticks.
  for _ = 1, 29 do runtime.advance(1) end
  equal(state.next_path, 1, "background repath waits for 30-tick chunk coalesce window")
  runtime.advance(1)
  equal(state.next_path, 2, "coalesced flush must request background repath at tick +30")
  equal(state.requests[2].pathfind_flags.cache, false, "background repath must bypass cache")
  assert(data.goals[1].path ~= nil, "current path stays active while background repath is in flight")
  assert(data.goals[1].bg_path_id == 2)
  -- Move car forward while background path is computing, then deliver replacement.
  state.entity.position = point(5, 0)
  local detour = Sim.densify({point(0, 0), point(50, 4), point(100, 0)})
  runtime.path_done(2, detour)
  equal(data.goals[1].bg_path_id, nil)
  equal(data.goals[1].path[51].position.y, 4, "matching background path must swap in atomically")
  assert(data.current_waypoint >= 5, "background swap must sync waypoint ahead of current position")

  -- Now verify stale generation/destination rejects a background callback.
  local gate2 = make_entity("gate", "gate", state.surface, 72, 0, 0.5, GATE_PROTO)
  runtime.events[ev.on_robot_mined_entity]({entity = gate2})
  for _ = 1, 30 do runtime.advance(1) end
  equal(state.next_path, 3)
  local old_path = data.goals[1].path
  data.goals[1].path_generation = (data.goals[1].path_generation or 0) + 1
  runtime.path_done(3, Sim.densify({point(0, 0), point(50, -10), point(100, 0)}))
  equal(data.goals[1].path, old_path, "stale generation must reject background swap")
end)

test("concrete to smooth-ice tile change inside braking distance brakes and invalidates speed cache without repathing", function()
  local state, runtime = fixture({speed = 0.9, margin = 2, default_tile = "concrete"})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(120, 0)}))
  runtime.advance(1)
  -- Place smooth-ice tiles ahead inside braking distance.
  for x = 12, 20 do state.tile_map[x .. ",0"] = "smooth-ice" end
  local changed = {}
  for x = 12, 20 do
    changed[#changed + 1] = {position = point(x, 0), old_tile = Sim.TILES_SPACE_AGE.concrete}
  end
  runtime.events[ev.on_player_built_tile]({
    surface_index = 1, tile = Sim.TILES_SPACE_AGE["smooth-ice"], tiles = changed
  })
  equal(data.stuck_state, "none", "passable ice must not enter repathing state")
  equal(data.corner_approach, true, "severe grip drop must wake per-tick speed control")
  equal(data.goals[1].vehicle_reference, nil, "cached concrete trajectory reference must be invalidated")
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.braking)
  assert(not runtime.route_invalidation.has_pending_flush(), "passable tile change must not queue chunk repath")
  for _ = 1, 35 do runtime.advance(1) end
  equal(state.next_path, 1, "passable ice must never trigger a useless pathfinder repath")
end)

test("large blueprint and concrete paving coalesce per chunk over 30 ticks without request spam", function()
  local state, runtime = fixture({speed = 0.3, margin = 2, interval = 10})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(160, 0)}))
  runtime.advance(10)
  -- Ghosts from stamping a huge blueprint must be completely ignored.
  for x = 10, 150 do
    local ghost = make_entity("entity-ghost", "entity-ghost", state.surface, x, 0, 0.5, WALL_PROTO)
    runtime.events[ev.on_built_entity]({entity = ghost})
  end
  equal(data.stuck_state, "none")
  assert(not runtime.route_invalidation.has_pending_flush(), "ghosts must not queue chunk invalidation")

  -- Now lay 100 concrete tiles and 20 walls across chunk (3, 0) (x = 96..127, far past braking distance).
  for tick = 1, 20 do
    local tiles = {}
    for k = 0, 4 do
      tiles[#tiles + 1] = {position = point(96 + ((tick * 5 + k) % 30), 0), old_tile = Sim.TILES_SPACE_AGE["grass-1"]}
    end
    runtime.events[ev.on_player_built_tile]({
      surface_index = 1, tile = Sim.TILES_SPACE_AGE.concrete, tiles = tiles
    })
    local wall = make_entity("stone-wall", "wall", state.surface, 100 + tick, 1, 0.5, WALL_PROTO)
    runtime.events[ev.on_robot_built_entity]({entity = wall})
    runtime.advance(1)
  end
  -- Still within the 30-tick window since the first change in chunk (3, 0).
  equal(state.next_path, 1, "multiple changes in the same chunk must coalesce during 30 ticks")
  -- Finish remaining 10 ticks to reach tick +30 even though update_interval = 10.
  for _ = 1, 10 do runtime.advance(1) end
  equal(state.next_path, 2, "all 120 changes in one chunk must produce exactly one background repath")
  equal(state.requests[2].pathfind_flags.cache, false)
end)

test("robot building inside a curve triggers urgent braking and repaths around the obstacle", function()
  local state, runtime = fixture({speed = 0.6, margin = 3})
  local ev = runtime.env.defines.events
  local curve = Sim.densify({point(0, 0), point(20, 0), point(20, 40)})
  local data = runtime.route(curve)
  state.entity.position = point(10, 0)
  data.current_waypoint = 11
  runtime.advance(1)
  -- Robot builds an assembling machine on the corner corridor at (20, 2) while car is entering the bend.
  local asm = make_entity("assembling-machine-1", "assembling-machine", state.surface, 20, 2, 1.5, ASSEMBLER_PROTO)
  runtime.events[ev.on_robot_built_entity]({entity = asm})
  equal(data.stuck_state, "repathing", "robot building in the active curve must trigger immediate braking")
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.braking)
end)

test("script changes with events trigger invalidation while silent script changes fall back to stuck recovery", function()
  -- Part A: script_raised_built / script_raised_set_tiles with event.
  local state, runtime = fixture({speed = 0.2, margin = 2})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(120, 0)}))
  runtime.advance(1)
  local wall = make_entity("stone-wall", "wall", state.surface, 90, 0, 0.5, WALL_PROTO)
  runtime.events[ev.script_raised_built]({entity = wall})
  for _ = 1, 30 do runtime.advance(1) end
  equal(state.next_path, 2, "script_raised_built must trigger coalesced background repath")
  equal(state.requests[2].pathfind_flags.cache, false)

  -- script_raised_set_tiles placing smooth-ice inside braking distance brakes without repathing.
  state.entity.speed = 0.9
  state.entity.riding_state.acceleration = runtime.env.defines.riding.acceleration.accelerating
  data.corner_approach = false
  runtime.events[ev.script_raised_set_tiles]({
    surface_index = 1, tiles = {{name = "smooth-ice", position = point(12, 0)}}
  })
  equal(data.stuck_state, "none", "script_raised_set_tiles with passable ice must not enter repathing")
  equal(data.corner_approach, true, "script_raised_set_tiles with ice must wake per-tick speed control")
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.braking)

  -- Part B: silent script obstacle without event falls back to stuck recovery.
  local state2, runtime2 = fixture({speed = 0, margin = 0})
  local data2 = runtime2.route(Sim.densify({point(0, 0), point(40, 0)}))
  -- Entity stays blocked at (0, 0) because another mod placed an obstacle silently without raising events.
  for _ = 1, 65 do runtime2.advance(1) end
  equal(data2.stuck_state, "reversing", "silent world mutation without events must still trigger stuck recovery")
  for _ = 1, 61 do runtime2.advance(1) end
  equal(state2.next_path, 2, "stuck recovery must request a fresh path")
end)

test("two players sharing a chunk are invalidated independently according to each route's intersection and braking horizon", function()
  local state, runtime = fixture({speed = 0.9, margin = 2})
  local ev = runtime.env.defines.events
  -- Add Player 2 on the same surface in a slower car crossing the same chunk (1, 0) (x = 32..63) at y = 10.
  local char2 = {
    valid = true, name = "character", type = "character", position = point(0, 10),
    surface = state.surface, character_running_speed = 0.2,
    walking_state = {walking = false, direction = 0},
    prototype = state.character.prototype
  }
  char2.get_inventory = Fake.armor_inventory(state)
  local car2 = make_vehicle(state.surface, char2, 0, 10, 0.2, 0.25)
  local p2 = Fake.player(state, {index = 2, character = char2, surface = state.surface,
    vehicle = car2, physical_vehicle = car2})
  state.players = {[1] = state.player, [2] = p2}
  runtime.env.game.players[2] = p2

  local data1 = runtime.route(Sim.densify({point(0, 0), point(100, 0)}), 1)
  local data2 = runtime.route(Sim.densify({point(0, 10), point(100, 10)}), 2)
  runtime.advance(1)

  -- Wall at (20, 0) intersects Player 1's corridor inside braking distance, NOT Player 2's (y=10).
  local wall1 = make_entity("stone-wall", "wall", state.surface, 20, 0, 0.5, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = wall1})
  equal(data1.stuck_state, "repathing", "player 1 must brake for wall on its route")
  equal(data2.stuck_state, "none", "player 2 must not be affected by wall off its corridor")

  -- Now build a large entity spanning y = 10 at x = 55 in chunk (1, 0) (past player 2's braking distance).
  local wall2 = make_entity("stone-wall", "wall", state.surface, 55, 10, 0.5, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = wall2})
  equal(data2.stuck_state, "none", "distant wall for slow player 2 coalesces for background repath")
  for _ = 1, 30 do runtime.advance(1) end
  assert(data2.goals[1].bg_path_id ~= nil, "player 2 must receive its own background repath in the shared chunk")
end)

test("entity rotation into a corridor and pending 30-tick chunk flushes survive save/load", function()
  local state, runtime = fixture({speed = 0.2, margin = 2, interval = 60})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(120, 0)}))
  -- Rectangular entity at (70, 4) with half-width 2, half-height 0.5: unrotated doesn't touch y=0 (margin 2+1=3),
  -- but rotated 90 degrees reaches y=2..6, intersecting the corridor [y=-3..3].
  local pump = {
    valid = true, name = "pump", type = "pump", surface = state.surface,
    position = point(70, 4),
    bounding_box = {left_top = point(68, 3.5), right_bottom = point(72, 4.5)},
    prototype = WALL_PROTO
  }
  runtime.events[ev.on_player_rotated_entity]({entity = pump})
  assert(runtime.route_invalidation.has_pending_flush(), "rotation intersecting corridor must queue flush")
  assert(runtime.events[ev.on_tick], "pending flush must keep on_tick active at interval 60")
  for _ = 1, 15 do runtime.advance(1) end
  equal(state.next_path, 1)
  -- Reload fresh VM mid-coalesce window.
  local reloaded = Fake.vm(state)
  reloaded.env.prototypes = {tile = Sim.TILES_SPACE_AGE}
  reloaded.env.game = nil
  reloaded.load()
  assert(reloaded.events[ev.on_tick], "reload must keep on_tick bound for pending chunk flush")
  reloaded.env.game = Fake.game(state)
  for _ = 1, 15 do reloaded.advance(1) end
  equal(state.next_path, 2, "reloaded VM must flush coalesced chunk at tick +30")
  assert(data.goals[1].bg_path_id == 2)
  -- Failed background repath must NOT destroy the active route; car keeps driving
  -- under threat monitoring / stuck recovery rather than aborting on an outdated pose.
  local active_path = data.goals[1].path
  reloaded.events[ev.on_script_path_request_finished]({id = 2, path = nil})
  equal(reloaded.pd.get_all()[1], data, "failed background repath must preserve active goal")
  equal(data.goals[1].path, active_path, "active path must remain intact after failed background repath")
  equal(data.goals[1].bg_path_id, nil)
  equal(#state.printed, 0, "failed background repath must not print no-path-found")
end)

test("approaching obstacle escalates to urgent braking during 30-tick coalesce window and in-flight background repath", function()
  local state, runtime = fixture({speed = 1.0, margin = 2, interval = 60})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(240, 0)}))
  runtime.advance(1)
  local stop_dist = runtime.vehicle_speed.stopping_distance(state.entity, 1.0)
  -- Place wall just beyond initial braking horizon (which includes interval+2 ticks at interval=60)
  -- so it coalesces instead of immediate braking, while keeping on_tick active for threat checks.
  local wall_x = math.ceil(stop_dist + 80)
  local wall = make_entity("stone-wall", "wall", state.surface, wall_x, 0, 0.5, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = wall})
  equal(data.stuck_state, "none", "wall past braking horizon must start coalescing")
  assert(runtime.events[ev.on_tick], "recorded route threat must keep on_tick active at interval 60")
  -- Drive forward 18 tiles over 18 ticks (well before tick +30 coalesce flush and interval 60).
  local escalated_tick
  for step = 1, 20 do
    state.entity.position = point(step, 0)
    runtime.advance(1)
    if data.stuck_state == "repathing" then escalated_tick = step; break end
  end
  assert(escalated_tick and escalated_tick < 25,
    "approaching threat must escalate during 30-tick coalesce window, got: " .. tostring(escalated_tick))
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.braking)

  -- Part B: a newer obstacle arriving while a background repath is already in flight
  -- survives the earlier swap (recorded_tick > request.tick) and escalates if still ahead.
  local state2, rt2 = fixture({speed = 0.8, margin = 2})
  local data2 = rt2.route(Sim.densify({point(0, 0), point(200, 0)}))
  rt2.advance(1)
  local gate = make_entity("gate", "gate", state2.surface, 150, 0, 0.5, GATE_PROTO)
  rt2.events[ev.on_player_mined_entity]({entity = gate})
  for _ = 1, 30 do rt2.advance(1) end
  equal(data2.goals[1].bg_path_id, 2, "background repath must now be in flight")
  local stop2 = rt2.vehicle_speed.stopping_distance(state2.entity, 0.8)
  local wall2_x = math.ceil(stop2 + 20)
  local wall2 = make_entity("stone-wall", "wall", state2.surface, wall2_x, 0, 0.5, WALL_PROTO)
  rt2.events[ev.on_built_entity]({entity = wall2})
  equal(data2.stuck_state, "none")
  -- Deliver background path #2 (computed BEFORE wall2 existed) still passing through wall2_x.
  rt2.path_done(2, Sim.densify({point(0, 0), point(200, 0)}))
  equal(data2.stuck_state, "none")
  -- As the car advances toward wall2 on the swapped path, the retained threat must still escalate.
  local esc2
  for step = 1, 20 do
    state2.entity.position = point(step, 0)
    rt2.advance(1)
    if data2.stuck_state == "repathing" then esc2 = step; break end
  end
  assert(esc2 ~= nil, "threat recorded while background repath was in flight must survive swap and escalate")
end)

test("background swap validates live corridor and heading, coalesces dirty flushes, and preserves no_cache across retries", function()
  local state, runtime = fixture({speed = 0.5, margin = 2, orientation = 0.25})
  local ev = runtime.env.defines.events
  local orig_pts = Sim.densify({point(0, 0), point(120, 0)})
  local data = runtime.route(orig_pts)
  local orig_path = data.goals[1].path
  runtime.advance(1)

  -- Trigger a background repath from x=0.
  local gate = make_entity("gate", "gate", state.surface, 90, 0, 0.5, GATE_PROTO)
  runtime.events[ev.on_player_mined_entity]({entity = gate})
  for _ = 1, 30 do runtime.advance(1) end
  equal(data.goals[1].bg_path_id, 2)

  -- While bg_path_id=2 is in flight, a second distant chunk flushes: must mark bg_dirty, NOT cancel #2.
  local gate2 = make_entity("gate", "gate", state.surface, 100, 0, 0.5, GATE_PROTO)
  runtime.events[ev.on_robot_mined_entity]({entity = gate2})
  for _ = 1, 30 do runtime.advance(1) end
  equal(data.goals[1].bg_path_id, 2, "concurrent flush must not cancel or starve in-flight background request")
  equal(data.goals[1].bg_dirty, true, "concurrent flush must mark bg_dirty for follow-up")

  -- Move car to (50, 0) while stale path #2 detours immediately to y=30 (outside live corridor at (50, 0)).
  state.entity.position = point(50, 0)
  runtime.path_done(2, Sim.densify({point(0, 0), point(0, 30), point(120, 30), point(120, 0)}))
  equal(data.goals[1].path, orig_path, "unreachable background detour must be rejected without corrupting active path")
  equal(data.goals[1].bg_path_id, 3, "rejected swap must request fresh background repath from live position")
  equal(state.requests[3].start.x, 50, "fresh retry must start from live actor position")

  -- Heading check: eastbound moving car at (50, 0) must reject a path running westbound through (50, 0).
  runtime.path_done(3, Sim.densify({point(60, 0), point(40, 0), point(40, 20), point(120, 0)}))
  equal(data.goals[1].path, orig_path, "opposite-heading background entry must be rejected")
  equal(data.goals[1].bg_path_id, 4, "heading rejection retries once more within MAX_BG_RETRIES")

  -- try_again_later on background request schedules a bounded retry (dispatched after PATH_RETRY_DELAY_TICKS = 60).
  data.goals[1].bg_retry_count = 0
  runtime.events[ev.on_script_path_request_finished]({id = 4, path = nil, try_again_later = true})
  assert(data.goals[1].bg_retry_at ~= nil, "background try_again_later must schedule retry")
  for step = 1, 60 do
    state.entity.position = point(50 + step * 0.1, 0)
    runtime.advance(1)
  end
  equal(data.goals[1].bg_path_id, 5, "scheduled background retry must dispatch")

  -- Deliver a valid forward background path with bg_dirty still set -> swaps and launches one clean follow-up.
  data.goals[1].bg_dirty = true
  runtime.path_done(5, Sim.densify({point(50, 0), point(120, 0)}))
  assert(data.goals[1].path ~= orig_path, "valid forward background path must swap in")
  equal(data.goals[1].bg_dirty, nil)
  equal(data.goals[1].bg_path_id, 6, "bg_dirty must dispatch one follow-up after swap")

  -- Urgent repath with try_again_later must preserve no_cache=true across retry.
  local wall = make_entity("stone-wall", "wall", state.surface, 62, 0, 0.5, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = wall})
  equal(data.stuck_state, "repathing")
  state.entity.speed = 0
  for _ = 1, 12 do runtime.advance(1) end
  local urgent_id = data.goals[1].path_id
  equal(state.requests[urgent_id].pathfind_flags.cache, false)
  runtime.events[ev.on_script_path_request_finished]({id = urgent_id, path = nil, try_again_later = true})
  for _ = 1, 60 do runtime.advance(1) end
  local retry_id = data.goals[1].path_id
  assert(retry_id and retry_id > urgent_id, "urgent try_again_later must dispatch retry")
  equal(state.requests[retry_id].pathfind_flags.cache, false, "no_cache must survive try_again_later retries")
end)

test("benign tiles, units and unused straight clearance avoid false brakes while mixed water and compat ice trigger properly", function()
  local tiles = {
    concrete = {name = "concrete", vehicle_friction_modifier = 0.8},
    ["grass-1"] = {name = "grass-1", vehicle_friction_modifier = 1.6},
    ["sand-1"] = {name = "sand-1", vehicle_friction_modifier = 1.8},
    ["modded-slick"] = {name = "modded-slick", vehicle_friction_modifier = 1.0},
    water = {name = "water", vehicle_friction_modifier = 1.0, collision_mask = {layers = {water_tile = true, player = true}}}
  }
  local state, runtime = fixture({speed = 0.9, margin = 3, default_tile = "grass-1", tiles = tiles})
  local ev = runtime.env.defines.events
  local data = runtime.route(Sim.densify({point(0, 0), point(140, 0)}))
  runtime.advance(1)

  -- 1. Paving grass-1 -> concrete and sand-1 inside braking distance must NOT brake or repath.
  state.entity.riding_state.acceleration = runtime.env.defines.riding.acceleration.accelerating
  runtime.events[ev.on_player_built_tile]({
    surface_index = 1, tile = tiles.concrete,
    tiles = {{position = point(10, 0), old_tile = tiles["grass-1"]}}
  })
  runtime.events[ev.on_player_built_tile]({
    surface_index = 1, tile = tiles["sand-1"],
    tiles = {{position = point(12, 0), old_tile = tiles.concrete}}
  })
  equal(data.stuck_state, "none", "benign concrete/sand tiles must not brake or repath")
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.accelerating)
  assert(not runtime.route_invalidation.has_pending_flush(), "benign tiles must not queue chunk flush")

  -- 2. Biter (unit) dying right on the road must be completely ignored.
  local biter = make_entity("small-biter", "unit", state.surface, 10, 0, 0.5, WALL_PROTO)
  runtime.events[ev.on_entity_died]({entity = biter})
  equal(data.stuck_state, "none")
  assert(not runtime.route_invalidation.has_pending_flush(), "dying biter must be ignored")

  -- 3. Power pole placed inside unused straight-road clearance (y=3, outside tight half+0.5=1.5, inside margin+half=4.0)
  --    must coalesce for background repath without slamming emergency brakes.
  local pole = make_entity("small-electric-pole", "electric-pole", state.surface, 15, 3, 0.4, WALL_PROTO)
  runtime.events[ev.on_built_entity]({entity = pole})
  equal(data.stuck_state, "none", "obstacle in unused straight clearance must not slam emergency brakes")
  assert(runtime.route_invalidation.has_pending_flush(), "obstacle in corridor clearance must still coalesce")

  -- 4. Modded tile with CompatProfiles friction_multiplier = 0.1 alerts speed control without repathing.
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "modded-slick", friction_multiplier = 0.1
  }))
  data.corner_approach = false
  state.entity.riding_state.acceleration = runtime.env.defines.riding.acceleration.accelerating
  runtime.events[ev.on_player_built_tile]({
    surface_index = 1, tile = tiles["modded-slick"],
    tiles = {{position = point(14, 0), old_tile = tiles.concrete}}
  })
  equal(data.stuck_state, "none", "modded slick passable tile must not enter repathing")
  equal(data.corner_approach, true, "modded slick compat profile must wake speed control")
  equal(state.entity.riding_state.acceleration, runtime.env.defines.riding.acceleration.braking)

  -- 5. Mixed script_raised_set_tiles (benign concrete first, impassable water second in same chunk)
  --    must inspect every tile and trigger urgent braking + repath for the water tile.
  runtime.events[ev.script_raised_set_tiles]({
    surface_index = 1,
    tiles = {
      {name = "concrete", position = point(11, 0)},
      {name = "water", position = point(16, 0)}
    }
  })
  equal(data.stuck_state, "repathing", "impassable water tile after concrete in script_raised_set_tiles must brake and repath")
end)

test("on_load preserves world-event registration parity even when move_entity became invalid before next tick", function()
  local state, runtime = fixture({speed = 0.2, margin = 2, interval = 60})
  local ev = runtime.env.defines.events
  runtime.route(Sim.densify({point(0, 0), point(80, 0)}))
  assert(runtime.events[ev.on_built_entity] ~= nil, "host subscribed world events")
  -- Entity becomes invalid between nth_tick updates; host still has events bound.
  state.entity.valid = false
  local reloaded = Fake.vm(state)
  reloaded.env.prototypes = {tile = Sim.TILES_SPACE_AGE}
  reloaded.env.game = nil
  reloaded.load()
  assert(reloaded.events[ev.on_built_entity] ~= nil,
    "reloaded client must preserve world-event binding parity with host until cleanup runs")
end)

for _, entry in ipairs(tests) do entry[2](); print("PASS " .. entry[1]) end
print(#tests .. " world invalidation tests passed")
