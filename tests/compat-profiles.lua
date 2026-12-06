-- Run from the mod directory: lua tests/compat-profiles.lua
-- Tests the public `click2move` remote compatibility interface for modded
-- vehicles and tiles: declarative validation, Factorio line filtering,
-- safe deceleration / rotation / speed limit / drift tolerances, tile grip and
-- speed limits, save/load persistence, and cache invalidation on config change.
local Fake = dofile("tests/support/fake-factorio.lua")
local Sim = dofile("tests/support/vehicle-sim.lua")

local function equal(actual, expected, reason)
  assert(actual == expected, (reason or "values differ") .. ": " .. tostring(actual) .. " ~= " .. tostring(expected))
end
local function near(actual, expected, tol, reason)
  assert(math.abs(actual - expected) <= tol, (reason or "not near") .. ": " .. tostring(actual) .. " ~= " .. tostring(expected))
end
local function point(x, y) return {x = x, y = y or 0} end
local function to_path(points)
  local out = {}
  for i, p in ipairs(points) do out[i] = {position = {x = p.x, y = p.y}} end
  return out
end

local function fixture(opts)
  opts = opts or {}
  local tiles_tbl = opts.tiles or {
    concrete = {vehicle_friction_modifier = 0.8},
    ["grass-1"] = {vehicle_friction_modifier = 1.6},
    ["asphalt-wet"] = {vehicle_friction_modifier = 1.0},
    ["slow-road"] = {vehicle_friction_modifier = 1.2}
  }
  local tile_fn = opts.tile_fn or function() return "concrete" end
  local state = {
    storage = {}, tick = 0, next_path = 0, requests = {},
    active_mods = {base = opts.base or "2.1.24"}
  }
  state.surface = {
    index = 1, valid = true,
    request_path = function(params)
      state.next_path = state.next_path + 1
      state.requests[state.next_path] = params
      return state.next_path
    end,
    get_tile = function(a, b)
      local x, y = type(a) == "table" and (a.x or a[1]) or a, type(a) == "table" and (a.y or a[2]) or b
      local name = tile_fn(math.floor(x), math.floor(y))
      local proto = tiles_tbl[name]
      return {valid = proto ~= nil, name = name, prototype = proto}
    end
  }
  state.character = {
    valid = true, name = "character", type = "character", position = point(0, 0),
    surface = state.surface, character_running_speed = 0.2,
    walking_state = {walking = false, direction = 0},
    prototype = {collision_box = {left_top = point(-0.2, -0.2), right_bottom = point(0.2, 0.2)},
      collision_mask = {layers = {player = true}}}
  }
  state.character.get_inventory = Fake.armor_inventory(state)
  local proto = opts.prototype or Sim.CAR
  state.vehicle = {
    valid = true, name = opts.vehicle_name or proto.name or "car", type = "car",
    surface = state.surface, position = point(0, 0), speed = opts.speed or 0,
    orientation = 0.25, prototype = proto,
    riding_state = {acceleration = 0, direction = 0}
  }
  state.vehicle.get_driver = function() return state.character end
  state.player = Fake.player(state, {
    character = state.character, surface = state.surface,
    vehicle = state.vehicle, physical_vehicle = state.vehicle
  })
  state.global_settings = {["c2m-update-interval"] = {value = 1}}
  state.player_settings = Fake.player_settings({["c2m-vehicle-path-margin"] = 2})
  local runtime = Fake.vm(state)
  runtime.env.prototypes = {tile = tiles_tbl, entity = opts.entities}
  runtime.init()
  return state, runtime
end

local tests = {}
local function test(name, body) tests[#tests + 1] = {name, body} end

test("remote interface exposes expected methods and rejects unknown names", function()
  local _, runtime = fixture()
  local iface = runtime.env.remote.interfaces["click2move"]
  assert(iface, "click2move remote interface must be registered")
  for _, method in ipairs({"register_vehicle_profile", "register_tile_profile", "invalidate_profiles",
      "unregister_vehicle_profile", "unregister_tile_profile", "get_vehicle_profile", "get_tile_profile"}) do
    assert(type(iface[method]) == "function", "missing remote method: " .. method)
  end
  local ok = pcall(runtime.env.remote.call, "click2move", "does_not_exist")
  assert(not ok, "unknown remote method must raise an error")
end)

test("invalid vehicle and tile profiles are rejected and caller tables are copied defensively", function()
  local state, runtime = fixture()
  local call = runtime.env.remote.call
  local nan = 0 / 0

  local ok_nil, reason_nil = call("click2move", "register_vehicle_profile", nil)
  assert(not ok_nil and type(reason_nil) == "string", "nil vehicle profile must be rejected")

  for _, bad in ipairs({
    "not-a-table", {},
    {prototype = "", speed_limit = 0.5},
    {prototype = false, name = "car", speed_limit = 0.5},
    {prototype = "car"}, -- empty profile
    {prototype = "car", safe_deceleration = 0},
    {prototype = "car", safe_deceleration = -0.1},
    {prototype = "car", safe_deceleration = nan},
    {prototype = "car", safe_deceleration = math.huge},
    {prototype = "car", rotation_speed = 0},
    {prototype = "car", speed_limit = -1},
    {prototype = "car", drift_tolerance = -0.01},
    {prototype = "car", drift_tolerance = 5},
    {prototype = "car", drift_tolerance = {position = 0.05, stationary_ticks = 1.5}},
    {prototype = "car", factorio_line = "invalid"},
    {prototype = "car", factorio_line = false, speed_limit = 0.5},
    {prototype = "car", speed_limit = 0.5, callback = function() end},
    setmetatable({prototype = "car", speed_limit = 0.5}, {})
  }) do
    local ok, reason = call("click2move", "register_vehicle_profile", bad)
    assert(not ok and type(reason) == "string", "invalid vehicle profile must be rejected")
  end

  local ok_tnil, reason_tnil = call("click2move", "register_tile_profile", nil)
  assert(not ok_tnil and type(reason_tnil) == "string", "nil tile profile must be rejected")

  for _, bad in ipairs({
    "not-a-table", {}, {tile = ""}, {tile = false, name = "asphalt-wet", speed_limit = 0.5},
    {tile = "asphalt-wet"},
    {tile = "asphalt-wet", friction_multiplier = -0.1},
    {tile = "asphalt-wet", friction_multiplier = nan},
    {tile = "asphalt-wet", factorio_line = false, speed_limit = 0.5},
    {tile = "asphalt-wet", speed_limit = 0},
    {tile = "asphalt-wet", speed_limit = 0.5, hook = function() end}
  }) do
    local ok, reason = call("click2move", "register_tile_profile", bad)
    assert(not ok and type(reason) == "string", "invalid tile profile must be rejected")
  end

  -- Rejected profiles must leave the default conservative model intact.
  equal(call("click2move", "get_vehicle_profile", "car"), nil)
  equal(call("click2move", "get_tile_profile", "asphalt-wet"), nil)
  local path = to_path(Sim.densify({point(0, 0), point(50, 0)}))
  local default_limit = runtime.vehicle_speed.limit(state.vehicle, path, 1, 2, 0)
  assert(default_limit and default_limit > 0.3, "default car model must remain active after invalid registrations")

  -- Defensive copy: mutating input table or returned copy cannot corrupt internal state.
  local spec = {prototype = "car", speed_limit = 0.4, factorio_line = {"2.0", "2.1"}}
  local ok = call("click2move", "register_vehicle_profile", spec)
  assert(ok)
  spec.speed_limit = 99
  spec.factorio_line[1] = "9.9"
  local stored = call("click2move", "get_vehicle_profile", "car")
  equal(stored.speed_limit, 0.4, "mutating input table must not alter stored profile")
  equal(stored.factorio_lines[1], "2.0")
  stored.speed_limit = 88
  equal(call("click2move", "get_vehicle_profile", "car").speed_limit, 0.4, "mutating returned copy must not alter stored profile")
end)

test("factorio_line filters vehicle and tile registrations to the active Factorio version", function()
  local _, rt21 = fixture({base = "2.1.24"})
  local ok20, reason20 = rt21.env.remote.call("click2move", "register_vehicle_profile",
    {prototype = "rover", factorio_line = "2.0", speed_limit = 0.4})
  assert(not ok20 and reason20 == "unsupported-factorio-line")
  local ok21 = rt21.env.remote.call("click2move", "register_vehicle_profile",
    {prototype = "rover", factorio_line = "2.1", speed_limit = 0.4})
  assert(ok21)

  local _, rt20 = fixture({base = "2.0.77"})
  local ok20_on_20 = rt20.env.remote.call("click2move", "register_vehicle_profile",
    {prototype = "rover", factorio_line = "2.0", speed_limit = 0.4})
  assert(ok20_on_20)
  local ok_both = rt20.env.remote.call("click2move", "register_tile_profile",
    {tile = "asphalt-wet", factorio_line = {"2.0", "2.1"}, friction_multiplier = 0.5})
  assert(ok_both)
end)

test("vehicle profile enables braking, turning and speed limits for prototypes lacking native physics", function()
  local broken_proto = {
    name = "modded-buggy",
    braking_force = 0, weight = 0, rotation_speed = 0, friction_force = 0,
    collision_box = {left_top = point(-0.7, -1), right_bottom = point(0.7, 1)},
    collision_mask = {layers = {}}
  }
  local state, runtime = fixture({prototype = broken_proto, vehicle_name = "modded-buggy"})
  local path = to_path(Sim.densify({point(0, 0), point(80, 0)}))
  -- Without a profile, broken prototype is unmodelled (conservative fallback).
  equal(runtime.vehicle_speed.limit(state.vehicle, path, 1, 2, 0), nil)
  equal(runtime.vehicle_speed.stopping_distance(state.vehicle, 0.5), nil)

  -- Register declarative safe deceleration, rotation speed, and speed limit.
  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "modded-buggy",
    safe_deceleration = 0.02,
    rotation_speed = 0.012,
    speed_limit = 0.45
  }))
  -- Stopping distance from v=0.4 at decel=0.02 with zero friction: v^2/(2a) = 0.16/0.04 = 4.0 tiles.
  near(runtime.vehicle_speed.stopping_distance(state.vehicle, 0.4), 4.0, 1e-6,
    "constant safe deceleration stopping distance mismatch")
  local lim = runtime.vehicle_speed.limit(state.vehicle, path, 1, 2, 0)
  assert(lim ~= nil and lim <= 0.45 + 1e-9, "registered speed_limit must cap cruise speed: got " .. tostring(lim))
  -- Near destination (4 tiles left), speed must drop to stop within remaining distance.
  state.vehicle.position = point(76, 0)
  local near_lim = runtime.vehicle_speed.limit(state.vehicle, path, 77, 2, 0)
  assert(near_lim < 0.42, "vehicle must brake for destination under declared safe_deceleration: got " .. tostring(near_lim))
end)

test("scripted_movement and drift_tolerance integrate with VehicleBraking and conservative speed limits", function()
  local skiff_proto = {
    name = "hover-skiff",
    braking_force = 10000 / 3, weight = 700, rotation_speed = 0.015, friction_force = 0.002,
    collision_box = {left_top = point(-0.7, -1), right_bottom = point(0.7, 1)},
    collision_mask = {layers = {}}
  }
  local state, runtime = fixture({prototype = skiff_proto, vehicle_name = "hover-skiff", speed = 0.3})
  local braking = runtime.vehicle_braking
  equal(braking.drifts(state.vehicle), false)

  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "hover-skiff",
    scripted_movement = true,
    drift_tolerance = {speed = 0.002, position = 0.03, stationary_ticks = 45},
    speed_limit = 0.35
  }))
  equal(braking.drifts(state.vehicle), true, "scripted_movement profile must enable drift handling")
  local sp, pos, ticks = braking.stop_tolerances(state.vehicle)
  equal(sp, 0.002); equal(pos, 0.03); equal(ticks, 45)
  -- Scripted vehicle without safe_deceleration does not claim native stopping_distance,
  -- yet still enforces its declared speed_limit.
  equal(runtime.vehicle_speed.stopping_distance(state.vehicle, 0.3), nil)
  local path = to_path(Sim.densify({point(0, 0), point(50, 0)}))
  equal(runtime.vehicle_speed.limit(state.vehicle, path, 1, 2, 0), 0.35)
end)

test("tile profile applies conservative friction multiplier and brakes ahead of speed-limited tiles", function()
  local tile_fn = function(x)
    if x >= 30 and x <= 50 then return "slow-road" end
    return "asphalt-wet"
  end
  local state, runtime = fixture({tile_fn = tile_fn, speed = 0.7})
  local path = to_path(Sim.densify({point(0, 0), point(80, 0)}))
  local base_stop = runtime.vehicle_speed.stopping_distance(state.vehicle, 0.7)

  -- Register slippery conservative friction_modifier alias (0.15 < prototype 1.0) on asphalt-wet.
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "asphalt-wet",
    friction_modifier = 0.15
  }))
  equal(runtime.env.remote.call("click2move", "get_tile_profile", "asphalt-wet").friction_multiplier, 0.15)
  local wet_stop = runtime.vehicle_speed.stopping_distance(state.vehicle, 0.7)
  assert(wet_stop > base_stop, "lower conservative tile friction_multiplier must lengthen stopping distance")

  -- Register a recommended speed_limit on slow-road (x = 30..50).
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "slow-road",
    friction_multiplier = 0.8,
    speed_limit = 0.2
  }))
  -- On slow-road itself (x = 35): limit must be <= 0.2.
  state.vehicle.position = point(35, 0)
  local on_tile_lim = runtime.vehicle_speed.limit(state.vehicle, path, 36, 2, 0)
  assert(on_tile_lim <= 0.2 + 1e-9, "tile speed_limit must cap speed on the tile: got " .. tostring(on_tile_lim))
  -- Approaching slow-road at x = 27 (3 tiles before x = 30): must already slow below cruise to reach 0.2 in time.
  state.vehicle.position = point(27, 0)
  local approach_lim = runtime.vehicle_speed.limit(state.vehicle, path, 28, 2, 0)
  assert(approach_lim < 0.55 and approach_lim >= 0.2,
    "vehicle must brake in advance before entering speed-limited tile: got " .. tostring(approach_lim))
end)

test("profiles persist across save/load and rebuild caches and prune stale entries on configuration change", function()
  local tiles = {
    concrete = {vehicle_friction_modifier = 0.8},
    ["asphalt-wet"] = {vehicle_friction_modifier = 1.0},
    ["removed-road"] = {vehicle_friction_modifier = 1.0}
  }
  local entities = {["car"] = true, ["removed-car"] = true}
  local state, runtime = fixture({tiles = tiles, entities = entities})
  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "car", speed_limit = 0.5
  }))
  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "removed-car", speed_limit = 0.4
  }))
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "asphalt-wet", friction_multiplier = 0.3
  }))
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "removed-road", friction_multiplier = 0.2
  }))

  -- Save & reload fresh VM (game is nil during on_load).
  local reloaded = Fake.vm(state)
  reloaded.env.prototypes = {tile = tiles, entity = entities}
  reloaded.env.game = nil
  reloaded.load()
  reloaded.env.game = Fake.game(state)
  equal(reloaded.env.remote.call("click2move", "get_vehicle_profile", "car").speed_limit, 0.5,
    "registered vehicle profile must survive reload")
  equal(reloaded.env.remote.call("click2move", "get_tile_profile", "asphalt-wet").friction_multiplier, 0.3,
    "registered tile profile must survive reload")

  -- Simulate mod removal + on_configuration_changed: removed prototypes/tiles must be pruned.
  reloaded.env.prototypes = {
    tile = {concrete = {vehicle_friction_modifier = 0.8}, ["asphalt-wet"] = {vehicle_friction_modifier = 1.0}},
    entity = {["car"] = true}
  }
  reloaded.migrate()
  assert(reloaded.env.remote.call("click2move", "get_vehicle_profile", "car") ~= nil)
  equal(reloaded.env.remote.call("click2move", "get_vehicle_profile", "removed-car"), nil,
    "removed vehicle prototype must be pruned on configuration change")
  assert(reloaded.env.remote.call("click2move", "get_tile_profile", "asphalt-wet") ~= nil)
  equal(reloaded.env.remote.call("click2move", "get_tile_profile", "removed-road"), nil,
    "removed tile prototype must be pruned on configuration change")

  -- Explicit invalidate_profiles works after unregistering too.
  assert(reloaded.env.remote.call("click2move", "unregister_vehicle_profile", "car"))
  reloaded.env.remote.call("click2move", "invalidate_profiles")
  local path = to_path(Sim.densify({point(0, 0), point(80, 0)}))
  local uncapped = reloaded.vehicle_speed.limit(state.vehicle, path, 1, 2, 0)
  assert(uncapped > 0.5, "unregister + invalidate_profiles must restore uncapped speed: got " .. tostring(uncapped))
end)

test("partial profile for built-in hovercraft preserves drift detection unless explicitly overridden", function()
  local state, runtime = fixture({vehicle_name = "hovercraft", speed = 0.3})
  local braking = runtime.vehicle_braking
  equal(braking.drifts(state.vehicle), true, "built-in hovercraft drifts by default")

  -- Partial profile setting only speed_limit must NOT disable built-in drift handling.
  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "hovercraft",
    speed_limit = 0.5
  }))
  equal(braking.drifts(state.vehicle), true, "partial hovercraft profile must preserve built-in drift detection")

  -- Explicitly setting scripted_movement = false overrides built-in drift detection.
  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "hovercraft",
    scripted_movement = false
  }))
  equal(braking.drifts(state.vehicle), false, "explicit scripted_movement = false must override built-in drift")
end)

test("tile speed_limit beyond the 80-tile scan ceiling still caps fast vehicles conservatively", function()
  local tile_fn = function(x)
    if x >= 85 and x <= 140 then return "slow-road" end
    return "asphalt-wet"
  end
  -- High-speed prototype with modest braking so stopping distance exceeds 80 tiles.
  local fast_proto = {}
  for k, v in pairs(Sim.CAR) do fast_proto[k] = v end
  fast_proto.name = "fast-car"
  fast_proto.braking_force = 300 -- weak brakes so braking distance > 85 tiles at speed 1.0
  local state, runtime = fixture({
    tile_fn = tile_fn, prototype = fast_proto, vehicle_name = "fast-car", speed = 1.0
  })
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "asphalt-wet", friction_multiplier = 0.05
  }))
  assert(runtime.env.remote.call("click2move", "register_tile_profile", {
    tile = "slow-road", speed_limit = 0.2
  }))
  local path = to_path(Sim.densify({point(0, 0), point(200, 0)}))
  local stop_dist = runtime.vehicle_speed.stopping_distance(state.vehicle, 1.0)
  assert(stop_dist and stop_dist > 90, "expected stopping distance > 90 tiles, got " .. tostring(stop_dist))
  local lim = runtime.vehicle_speed.limit(state.vehicle, path, 1, 2, 0)
  assert(lim ~= nil and lim < 0.95,
    "truncated 80-tile scan must hand off conservatively to min tile speed_limit: got " .. tostring(lim))
end)

test("mid-route vehicle profile change remaps trajectory progress by source distance when curve length changes", function()
  local Trajectory = dofile("scripts/vehicle-trajectory.lua")
  local state, runtime = fixture({speed = 0.4})
  state.vehicle.burner = {
    currently_burning = {name = Sim.FUELS.nuclear_leg.proto, quality = {level = 5}},
    remaining_burning_fuel = 1e9
  }
  state.player_settings["c2m-vehicle-path-margin"].value = 4
  runtime.events[runtime.env.defines.events.on_runtime_mod_setting_changed]({
    setting = "c2m-vehicle-path-margin", player_index = 1
  })
  local pts = Sim.densify(Sim.make_detour10())
  runtime.events["c2m-move-command"]({
    player_index = 1, input_name = "c2m-move-command", cursor_position = pts[#pts]
  })
  local data = runtime.pd.get_all()[1]
  local goal = data.goals[1]
  runtime.events[runtime.env.defines.events.on_script_path_request_finished]({
    id = goal.path_id, path = to_path(pts)
  })
  local path = goal.path
  -- Place car on the exit straightaway past the detour so smoothed vs conservative arc lengths differ by > 5 tiles.
  local wp = #path - 10
  state.vehicle.position = point(path[wp].position.x, path[wp].position.y)
  runtime.vehicle_speed.control(state.vehicle, path, wp, 4, 0.4, data, nil, goal)
  local before = data.vehicle_trajectory
  assert(before and before.total_length and before.source, "expected recorded trajectory progress with length & source")
  local old_s = before.s
  local old_len = before.total_length
  local old_source = before.source

  -- Register a slower, tighter-turning profile mid-route: control.lua's change handler
  -- invalidates VehicleSpeed caches and clears goal.vehicle_reference automatically.
  assert(runtime.env.remote.call("click2move", "register_vehicle_profile", {
    prototype = "car",
    rotation_speed = 0.08,
    speed_limit = 0.05
  }))
  equal(goal.vehicle_reference, nil, "profile update must clear committed vehicle_reference on active goals")
  local new_geom = runtime.vehicle_speed.trajectory(state.vehicle, path, 4, nil, goal)
  assert(new_geom and math.abs(new_geom.total_length - old_len) > 4.0,
    "expected profile change to rebuild curve with different total_length: " .. tostring(old_len) .. " vs " .. tostring(new_geom and new_geom.total_length))
  local expected_s = Trajectory.at_source(new_geom, old_source)
  assert(math.abs(expected_s - old_s) > 4.0,
    "expected remapped s to differ significantly from old s: " .. tostring(old_s) .. " vs " .. tostring(expected_s))

  -- Next control update at the same pose must remap reference_s via history.source instead of reusing stale s.
  runtime.vehicle_speed.control(state.vehicle, path, wp, 4, 0.4, data, nil, goal)
  local after = data.vehicle_trajectory
  near(after.total_length, new_geom.total_length, 1e-6, "updated trajectory must record new curve length")
  equal(after.segment_count, #new_geom.segments, "updated trajectory must record new segment count")
  near(after.s, expected_s, 0.25, "trajectory progress s must remap cleanly to the rebuilt geometry")
end)

for _, entry in ipairs(tests) do entry[2](); print("PASS " .. entry[1]) end
print(#tests .. " compatibility profile tests passed")
