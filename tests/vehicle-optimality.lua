-- Run from the mod directory:
--   lua tests/vehicle-optimality.lua          (safety + regression suite)
--   lua tests/vehicle-optimality.lua --bench  (print full BEFORE/AFTER benchmark table)
--   lua tests/vehicle-optimality.lua --strict (enable strict optimality thresholds)
--
-- Tick-by-tick Factorio 2.0/2.1 vehicle physics simulator, geometric & physical
-- lower-bound benchmarks, and strict corridor/tracking/arrival assertions.

local Fake = dofile("tests/support/fake-factorio.lua")
local Trajectory = dofile("scripts/vehicle-trajectory.lua")

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
local TAU = 2 * math.pi

local BENCH = false
local STRICT = true
if arg then
  for _, flag in ipairs(arg) do
    if flag == "--bench" then BENCH = true
    elseif flag == "--strict" then STRICT = true
    elseif flag == "--no-strict" then STRICT = false end
  end
end

local function point(x, y) return {x = x, y = y or 0} end

local function copy_points(points)
  local out = {}
  for i, p in ipairs(points) do out[i] = {x = p.x, y = p.y} end
  return out
end

local function to_path(points)
  local out = {}
  for i, p in ipairs(points) do out[i] = {position = {x = p.x, y = p.y}} end
  return out
end

-- Densify corner polyline into ~1-tile pathfinder-style nodes.
local function densify(corners, step)
  step = step or 1
  local out = {point(corners[1].x, corners[1].y)}
  for i = 2, #corners do
    local a, b = corners[i - 1], corners[i]
    local dx, dy = b.x - a.x, b.y - a.y
    local len = math.sqrt(dx * dx + dy * dy)
    local n = math.max(1, math.floor(len / step + 0.5))
    for k = 1, n do
      local t = k / n
      out[#out + 1] = point(a.x + dx * t, a.y + dy * t)
    end
  end
  return out
end

local function polyline_length(points)
  local total = 0
  for i = 2, #points do
    local dx = points[i].x - points[i - 1].x
    local dy = points[i].y - points[i - 1].y
    total = total + math.sqrt(dx * dx + dy * dy)
  end
  return total
end

local function segment_distance_sq(px, py, a, b)
  local dx, dy = b.x - a.x, b.y - a.y
  local len_sq = dx * dx + dy * dy
  local t = len_sq > 0 and math.max(0, math.min(1, ((px - a.x) * dx + (py - a.y) * dy) / len_sq)) or 0
  local ex, ey = px - a.x - t * dx, py - a.y - t * dy
  return ex * ex + ey * ey
end

local function polyline_distance(p, points)
  local best = math.huge
  for i = 1, #points - 1 do
    local d2 = segment_distance_sq(p.x, p.y, points[i], points[i + 1])
    if d2 < best then best = d2 end
  end
  return math.sqrt(best)
end

-- Prototypes matching Factorio 2.0/2.1 vanilla car & tank.
local CAR = {
  name = "car",
  braking_force = 10000 / 3,
  weight = 700,
  rotation_speed = 0.015,
  friction_force = 0.002,
  consumption = 2500,
  effectivity = 0.6,
  burner_prototype = {effectivity = 0.6},
  terrain_friction_modifier = 1,
  tank_driving = false,
  collision_box = {left_top = point(-0.7, -1), right_bottom = point(0.7, 1)},
  collision_mask = {layers = {}}
}

local TANK = {
  name = "tank",
  braking_force = 40000 / 3,
  weight = 20000,
  rotation_speed = 0.0035,
  friction_force = 0.002,
  consumption = 10000,
  effectivity = 0.9,
  burner_prototype = {effectivity = 0.9},
  terrain_friction_modifier = 0.2,
  tank_driving = true,
  collision_box = {left_top = point(-0.9, -1.3), right_bottom = point(0.9, 1.3)},
  collision_mask = {layers = {}}
}

local function prototype_padding(proto)
  local box = proto.collision_box
  local x = math.max(-box.left_top.x, box.right_bottom.x)
  local y = math.max(-box.left_top.y, box.right_bottom.y)
  return math.sqrt(x * x + y * y) - math.min(x, y)
end

local FUELS = {
  coal = {
    name = "coal",
    proto = {
      fuel_acceleration_multiplier = 1.0,
      fuel_acceleration_multiplier_quality_bonus = 0,
      fuel_top_speed_multiplier = 1.0,
      fuel_top_speed_multiplier_quality_bonus = 0
    },
    quality = 0
  },
  rocket = {
    name = "rocket-fuel",
    proto = {
      fuel_acceleration_multiplier = 1.8,
      fuel_acceleration_multiplier_quality_bonus = 0.3,
      fuel_top_speed_multiplier = 1.15,
      fuel_top_speed_multiplier_quality_bonus = 0.045
    },
    quality = 0
  },
  nuclear_leg = {
    name = "nuclear-fuel",
    proto = {
      fuel_acceleration_multiplier = 2.5,
      fuel_acceleration_multiplier_quality_bonus = 0.45,
      fuel_top_speed_multiplier = 1.15,
      fuel_top_speed_multiplier_quality_bonus = 0.045
    },
    quality = 5
  }
}

local TILES_VANILLA = {
  concrete = {vehicle_friction_modifier = 0.8},
  ["grass-1"] = {vehicle_friction_modifier = 1.6},
  ["sand-1"] = {vehicle_friction_modifier = 1.8}
}

local TILES_SPACE_AGE = {
  concrete = {vehicle_friction_modifier = 0.8},
  ["grass-1"] = {vehicle_friction_modifier = 1.6},
  ["sand-1"] = {vehicle_friction_modifier = 1.8},
  ["smooth-ice"] = {vehicle_friction_modifier = 0.1}
}

local function fuel_multipliers(fuel_spec)
  local p, lvl = fuel_spec.proto, fuel_spec.quality or 0
  local a = (p.fuel_acceleration_multiplier or 1) + (p.fuel_acceleration_multiplier_quality_bonus or 0) * lvl
  local t = (p.fuel_top_speed_multiplier or 1) + (p.fuel_top_speed_multiplier_quality_bonus or 0) * lvl
  return a, t
end

local function effective_friction(proto, tile_mod, entity_friction_mod)
  local terrain = math.max(0, 1 + (tile_mod - 1) * (proto.terrain_friction_modifier or 1))
  return (proto.friction_force or 0) * (entity_friction_mod or 1) * terrain
end

local function physics_params(proto, fuel_spec, tile_mod, grid_bonus)
  local a_mult, t_mult = fuel_multipliers(fuel_spec)
  local bonus = grid_bonus or 0
  local eff = proto.effectivity or (proto.burner_prototype and proto.burner_prototype.effectivity) or 1
  local accel = (proto.consumption or 0) * eff / (3600 * proto.weight) * a_mult * (1 + bonus) * t_mult * t_mult
  local brake = proto.braking_force / (3600 * proto.weight) * t_mult * t_mult
  local f = effective_friction(proto, tile_mod, 1)
  local v_max = (f > 0 and accel > 0) and ((1 - f) * math.sqrt(2 * accel / (f * (2 - f)))) or math.huge
  local rot = proto.rotation_speed
  if proto.tank_driving then
    rot = rot * math.max(0.75, 0.75 + 0.25 * a_mult * (1 + bonus))
  end
  local r_crit
  if v_max == math.huge then
    r_crit = math.huge
  elseif proto.tank_driving then
    r_crit = v_max / (TAU * rot * 0.9)
  else
    r_crit = math.sqrt(v_max) / (TAU * rot * 0.9)
  end
  return {accel = accel, brake = brake, f = f, v_max = v_max, rot = rot, tank = proto.tank_driving,
    a_mult = a_mult, t_mult = t_mult, r_crit = r_crit}
end

local function turning_cap(params, radius, safety)
  safety = safety or 0.9
  local turn = TAU * params.rot * safety * radius
  return math.max(0.03, params.tank and turn or turn * turn)
end

-- Exact Factorio 2.0/2.1 single-tick vehicle kinematics & energy update.
local function step_vehicle(entity, proto, fuel_spec, tile_fn, tiles_tbl, defines)
  local pos = entity.position
  local tile_name = tile_fn(pos.x, pos.y)
  local tile_mod = tiles_tbl[tile_name].vehicle_friction_modifier
  local bonus = entity.grid and entity.grid.movement_bonus or 0
  local p = physics_params(proto, fuel_spec, tile_mod, bonus)
  local f = effective_friction(proto, tile_mod, entity.friction_modifier or 1)
  local riding = entity.riding_state or {acceleration = 0, direction = 0}
  local acc = riding.acceleration or 0
  local dir = riding.direction or 0
  local v = entity.speed or 0
  local o = entity.orientation or 0

  local ACC_ACCEL = defines.riding.acceleration.accelerating
  local ACC_BRAKE = defines.riding.acceleration.braking
  local ACC_REV = defines.riding.acceleration.reversing

  if acc == ACC_ACCEL then
    if v >= 0 then
      v = math.sqrt(v * v + 2 * p.accel)
    else
      local v2 = v * v - 2 * p.brake
      v = v2 > 0 and -math.sqrt(v2) or math.sqrt(math.max(0, -v2))
    end
  elseif acc == ACC_REV then
    if v <= 0 then
      v = -math.sqrt(v * v + 2 * p.accel * 0.7)
    else
      local v2 = v * v - 2 * p.brake
      v = v2 > 0 and math.sqrt(v2) or 0
    end
  elseif acc == ACC_BRAKE then
    if v > 0 then
      local v2 = v * v - 2 * p.brake
      v = v2 > 0 and math.sqrt(v2) or 0
    elseif v < 0 then
      local v2 = v * v - 2 * p.brake
      v = v2 > 0 and -math.sqrt(v2) or 0
    end
  end

  v = v * (1 - f)
  if math.abs(v) < 1e-9 then v = 0 end

  local steer = (dir == defines.riding.direction.right) and 1
    or (dir == defines.riding.direction.left) and -1 or 0
  if steer ~= 0 then
    if proto.tank_driving then
      o = (o + steer * p.rot) % 1
    elseif v ~= 0 then
      local rate = proto.rotation_speed * math.sqrt(math.abs(v))
      local sign = v > 0 and 1 or -1
      o = (o + steer * sign * rate) % 1
    end
  end

  local rad = o * TAU
  pos.x = pos.x + math.sin(rad) * v
  pos.y = pos.y - math.cos(rad) * v
  entity.speed = v
  entity.orientation = o
end

-- Physical lower-bound travel time (ticks) along a given trajectory `plan`.
-- Uses exact forward (accel + local friction) and backward (brake + local friction)
-- speed envelopes with turning_cap(R, 0.9), stopping within proximity threshold.
local function curve_lower_bound(plan, proto, fuel_spec, tile_fn, tiles_tbl, prox)
  if not plan or plan.total_length <= 0 then return 10 end
  prox = prox or 3.0
  local L = plan.total_length
  local ds = 0.5
  local n = math.max(2, math.ceil(L / ds))
  local step = L / n
  local cap = {}
  local f_at = {}
  local accel_at = {}
  local brake_at = {}

  for i = 0, n do
    local s = i * step
    local pos, _, curv = Trajectory.sample(plan, s)
    local tile_name = tile_fn(pos.x, pos.y)
    local tile_mod = tiles_tbl[tile_name].vehicle_friction_modifier
    local pp = physics_params(proto, fuel_spec, tile_mod, 0)
    f_at[i], accel_at[i], brake_at[i] = pp.f, pp.accel, pp.brake
    local c = math.abs(curv or 0)
    local turn_v = c > 1e-9 and turning_cap(pp, 1 / c, 0.9) or math.huge
    cap[i] = math.min(pp.v_max, turn_v)
  end

  -- Backward pass: must reach v = 0 at L - prox (stops inside arrival circle).
  local stop_idx = math.max(1, math.floor(math.max(0, L - prox) / step))
  local vb = {}
  for i = stop_idx, n do vb[i] = 0 end
  for i = stop_idx - 1, 0, -1 do
    local v_next = vb[i + 1]
    local f = f_at[i]
    local b = brake_at[i]
    -- Approximate 1-step energy change over distance `step`:
    -- dv^2/ds = -2*(b/v + f*v) => solve via midpoint iteration.
    local v_est = math.max(v_next, 0.05)
    for _ = 1, 4 do
      local v_mid = 0.5 * (v_next + v_est)
      local decel = b / math.max(v_mid, 0.02) + f * v_mid
      v_est = math.sqrt(v_next * v_next + 2 * decel * step)
    end
    vb[i] = math.min(cap[i], v_est)
  end

  -- Forward pass from rest.
  local vf = {[0] = 0}
  for i = 0, stop_idx - 1 do
    local v_cur = vf[i]
    local f = f_at[i]
    local a = accel_at[i]
    local v_est = math.max(v_cur, 0.05)
    for _ = 1, 4 do
      local v_mid = 0.5 * (v_cur + v_est)
      local net = a / math.max(v_mid, 0.03) - f * v_mid
      local v2 = math.max(0, v_cur * v_cur + 2 * net * step)
      v_est = math.sqrt(v2)
    end
    vf[i + 1] = math.min(cap[i + 1], v_est)
  end

  local ticks = 10 -- 10 stationary settlement ticks in VehicleBraking.apply
  for i = 0, stop_idx - 1 do
    local v0 = math.min(vf[i], vb[i])
    local v1 = math.min(vf[i + 1], vb[i + 1])
    local vm = math.max(0.03, 0.5 * (v0 + v1))
    ticks = ticks + step / vm
  end
  return ticks
end

local function install_fuel(entity, fuel_spec)
  entity.burner = {
    currently_burning = {name = fuel_spec.proto, quality = {level = fuel_spec.quality or 0}},
    remaining_burning_fuel = 1e9
  }
  local inv = {}
  for slot = 1, 5 do
    inv[slot] = {valid_for_read = true, prototype = fuel_spec.proto, quality = {level = fuel_spec.quality or 0}}
  end
  entity.get_fuel_inventory = function() return inv end
end

local function plan_metrics(plan, raw_points)
  local min_r = math.huge
  local arcs = 0
  for _, seg in ipairs(plan.segments) do
    if seg.radius then
      arcs = arcs + 1
      if seg.radius < min_r then min_r = seg.radius end
    end
  end
  local max_err = 0
  local prev_src = -1
  local mono_ok = true
  local g1_ok = true
  local samples = math.min(2000, math.max(200, #raw_points * 4))
  for step = 0, samples do
    local s = plan.total_length * step / samples
    local p = Trajectory.sample(plan, s)
    local d = polyline_distance(p, raw_points)
    if d > max_err then max_err = d end
    local src = Trajectory.source_distance(plan, s)
    if src < prev_src - 1e-6 then mono_ok = false end
    prev_src = src
  end
  for i = 2, #plan.segments do
    local prev, cur = plan.segments[i - 1], plan.segments[i]
    local dx, dy = prev.b.x - cur.a.x, prev.b.y - cur.a.y
    if dx * dx + dy * dy > 1e-10 then g1_ok = false end
  end
  return {
    min_r = min_r,
    arcs = arcs,
    segments = #plan.segments,
    plan_len = plan.total_length,
    raw_len = polyline_length(raw_points),
    max_err = max_err,
    mono_ok = mono_ok,
    g1_ok = g1_ok,
    build_work = plan.build_work or 0,
    work_limit = plan.work_limit or Trajectory.WORK_LIMIT
  }
end

-- Run full closed-loop tick-by-tick simulation through production Click2Move handlers.
local function simulate(spec)
  local proto = spec.proto or CAR
  local fuel_spec = spec.fuel or FUELS.nuclear_leg
  local margin = spec.margin or 3
  local interval = spec.interval or 1
  local tiles_tbl = spec.tiles or TILES_VANILLA
  local tile_fn = spec.tile_fn or function() return "grass-1" end
  local raw_points = spec.points
  local max_ticks = spec.max_ticks or 4000

  local start = raw_points[1]
  local next_p = raw_points[2] or raw_points[1]
  local init_o = spec.orientation
  if not init_o then
    local dx, dy = next_p.x - start.x, next_p.y - start.y
    init_o = (atan2(dx, -dy) / TAU) % 1
  end

  local state = {storage = {}, tick = 0, next_path = 0, requests = {}}
  state.surface = {
    index = 1,
    valid = true,
    request_path = function(params)
      state.next_path = state.next_path + 1
      state.requests[state.next_path] = params
      return state.next_path
    end,
    get_tile = function(a, b)
      local x, y
      if type(a) == "table" then
        x = a.x or a[1]
        y = a.y or a[2]
      else
        x, y = a, b
      end
      local tname = tile_fn(x, y)
      local tproto = tiles_tbl[tname]
      if not tproto then return {valid = false, name = tname} end
      return {valid = true, name = tname, prototype = tproto}
    end
  }
  state.character = {valid = true, name = "character", type = "character",
    position = point(start.x, start.y), surface = state.surface}
  state.entity = {
    valid = true,
    name = proto.name,
    type = "car",
    position = point(start.x, start.y),
    surface = state.surface,
    speed = spec.initial_speed or 0,
    orientation = init_o,
    prototype = proto,
    riding_state = {acceleration = 0, direction = 0}
  }
  state.entity.get_driver = function() return state.character end
  install_fuel(state.entity, fuel_spec)

  state.player = Fake.player(state, {
    character = state.character,
    surface = state.surface,
    vehicle = state.entity,
    physical_vehicle = state.entity
  })
  state.global_settings = {["c2m-update-interval"] = {value = interval}}
  state.player_settings = Fake.player_settings({["c2m-vehicle-path-margin"] = margin})

  local runtime = Fake.vm(state)
  runtime.env.prototypes = {tile = tiles_tbl}
  runtime.init()

  local goal_pt = raw_points[#raw_points]
  runtime.command_at(goal_pt)
  local data = runtime.pd.get_all()[1]
  local path_nodes = to_path(raw_points)
  runtime.events[2]({id = data.goals[1].path_id, path = path_nodes})

  local defines = runtime.env.defines
  local ACC_NOTHING = defines.riding.acceleration.nothing
  local ACC_BRAKE = defines.riding.acceleration.braking

  local padding = prototype_padding(proto)
  local available = math.max(0, margin - padding)
  local tracking_reserve = math.min(0.4, available * 0.25)

  local plan = nil
  local max_corridor = 0
  local max_track = 0
  local max_arc_track = 0
  local coast_ticks = 0
  local brake_ticks = 0
  local crawl_ticks = 0
  local reapproach = 0
  local was_reapproach = false
  local stuck_events = 0
  local failed = false
  local peak_speed = 0
  local arrived_tick = nil
  local prev_s = 0

  for tick = 1, max_ticks do
    local pre_speed = math.abs(state.entity.speed or 0)
    runtime.advance(1)
    local post_control_speed = math.abs(state.entity.speed or 0)
    local clamped_brake = post_control_speed < pre_speed - 1e-9
    local active = runtime.pd.get_all()[1]
    if not active then
      arrived_tick = tick
      break
    end
    if active.goal_failed then failed = true end
    if active.stuck_state ~= "none" or (active.goals[1] and (active.goals[1].recovery_attempts or 0) > 0) then
      stuck_events = stuck_events + 1
    end
    if active.vehicle_reapproach and not was_reapproach then
      reapproach = reapproach + 1
      was_reapproach = true
    elseif not active.vehicle_reapproach then
      was_reapproach = false
    end
    if not plan and active.goals[1] and active.goals[1].vehicle_reference then
      plan = active.goals[1].vehicle_reference.geometry
    end

    step_vehicle(state.entity, proto, fuel_spec, tile_fn, tiles_tbl, defines)

    local pos = state.entity.position
    local spd = math.abs(state.entity.speed)
    if spd > peak_speed then peak_speed = spd end

    local corr_d = polyline_distance(pos, raw_points)
    if corr_d > max_corridor then max_corridor = corr_d end

    local gdx, gdy = pos.x - goal_pt.x, pos.y - goal_pt.y
    local dist_goal = math.sqrt(gdx * gdx + gdy * gdy)

    local acc = state.entity.riding_state and state.entity.riding_state.acceleration or 0
    if not active.vehicle_arrival then
      if clamped_brake or acc == ACC_BRAKE then
        brake_ticks = brake_ticks + 1
      elseif acc == ACC_NOTHING and spd > 0.05 and dist_goal > 15 then
        coast_ticks = coast_ticks + 1
      end
      if tick > 30 and spd < 0.15 and dist_goal > 12 then
        crawl_ticks = crawl_ticks + 1
      end
    end

    if plan and #plan.segments > 0 and not active.vehicle_arrival then
      local s, off, seg_i = Trajectory.project(plan, pos, active.current_waypoint or 1, nil, prev_s)
      prev_s = s
      if off > max_track then max_track = off end
      local seg = plan.segments[seg_i]
      if seg and seg.radius and off > max_arc_track then
        max_arc_track = off
      end
    end
  end

  if not plan then
    plan = runtime.vehicle_speed.trajectory(state.entity, path_nodes, margin)
  end

  local pm = plan and plan_metrics(plan, raw_points) or {min_r = 0, plan_len = 0, raw_len = polyline_length(raw_points),
    max_err = 0, mono_ok = false, g1_ok = false, build_work = 0, segments = 0, arcs = 0}
  local lb = curve_lower_bound(plan, proto, fuel_spec, tile_fn, tiles_tbl, 3.0)
  local end_dx = state.entity.position.x - goal_pt.x
  local end_dy = state.entity.position.y - goal_pt.y
  local end_dist = math.sqrt(end_dx * end_dx + end_dy * end_dy)
  local arrived = (arrived_tick ~= nil) and (not failed) and (end_dist <= 6.5)

  return {
    name = spec.name or "unnamed",
    arrived = arrived,
    ticks = arrived_tick or max_ticks,
    lb_ticks = lb,
    ratio = (arrived_tick or max_ticks) / math.max(1, lb),
    min_r = pm.min_r,
    plan_len = pm.plan_len,
    raw_len = pm.raw_len,
    segments = pm.segments,
    arcs = pm.arcs,
    geom_err = pm.max_err,
    mono_ok = pm.mono_ok,
    g1_ok = pm.g1_ok,
    build_work = pm.build_work,
    max_corridor = max_corridor,
    available = available,
    max_track = max_track,
    max_arc_track = max_arc_track,
    tracking_reserve = tracking_reserve,
    coast_ticks = coast_ticks,
    brake_ticks = brake_ticks,
    crawl_ticks = crawl_ticks,
    reapproach = reapproach,
    stuck = stuck_events,
    peak_speed = peak_speed,
    end_dist = end_dist,
    plan = plan
  }
end

-- Scenario geometry generators.
local function load_native_hairpin()
  local file = assert(io.open("tests/engine/build-profile.lua", "r"))
  local src = file:read("*a")
  file:close()
  local trace = assert(src:match("local hairpin_trace = %[%[(.-)%]%]"), "missing hairpin_trace")
  local pts = {}
  for x, y in trace:gmatch("([%-%d%.]+),([%-%d%.]+)") do
    pts[#pts + 1] = point(tonumber(x), tonumber(y))
  end
  return pts
end

local function make_turn90(leg1, leg2)
  return densify({point(0, 0), point(leg1 or 200, 0), point(leg1 or 200, leg2 or 100)})
end

local function make_turn45(leg1, leg2)
  leg1, leg2 = leg1 or 200, leg2 or 100
  local c = math.sqrt(0.5)
  return densify({point(0, 0), point(leg1, 0), point(leg1 + leg2 * c, leg2 * c)})
end

local function make_sbend(mid, leg)
  leg = leg or 150
  return densify({point(0, 0), point(leg, 0), point(leg, mid), point(leg * 2, mid)})
end

local function make_uturn(gap, leg)
  leg = leg or 150
  return densify({point(0, 0), point(leg, 0), point(leg, gap), point(0, gap)})
end

local function make_grid_jog_90(approach)
  approach = approach or 60
  return {
    point(0, 0),
    point(approach, 0),
    point(approach + 2, 2),
    point(approach + 5, 2),
    point(approach + 5, 60)
  }
end

local function make_chamfer90(k, leg)
  leg = leg or 150
  if k == 0 then
    return {point(0, 0), point(leg, 0), point(leg, leg)}
  end
  return {point(0, 0), point(leg - k, 0), point(leg, k), point(leg, leg)}
end

local function make_detour10()
  return {point(0, 0), point(50, 0), point(50, 10), point(90, 10), point(90, 0), point(140, 0)}
end

local function make_slalom15()
  return {
    point(0, 0), point(45, 0), point(45, 15), point(75, 15), point(75, 0),
    point(105, 0), point(105, 15), point(135, 15), point(135, 0),
    point(165, 0), point(165, 15), point(210, 15)
  }
end

local function make_staircase(nodes)
  local pts = {point(0, 0)}
  local x, y = 0, 0
  for i = 1, nodes - 1 do
    if i % 2 == 1 then x = x + 1 else y = y + 1 end
    pts[#pts + 1] = point(x, y)
  end
  return pts
end

local function make_straight(length)
  return densify({point(0, 0), point(length, 0)})
end

-- Geometry helper: build trajectory via production VehicleSpeed.trajectory for a given vehicle/fuel/margin.
local function build_via_speed(points, proto, fuel_spec, margin, tiles_tbl)
  local state = {storage = {}, tick = 0, next_path = 0, requests = {}}
  state.surface = {index = 1, valid = true, request_path = function() return 1 end,
    get_tile = function()
      local t = (tiles_tbl or TILES_VANILLA)["grass-1"]
      return {valid = true, name = "grass-1", prototype = t}
    end}
  state.character = {valid = true, name = "character", type = "character", position = point(0), surface = state.surface}
  state.entity = {valid = true, name = proto.name, type = "car", position = point(0),
    surface = state.surface, speed = 0, orientation = 0.25, prototype = proto,
    riding_state = {acceleration = 0, direction = 0}}
  state.entity.get_driver = function() return state.character end
  install_fuel(state.entity, fuel_spec)
  state.player = Fake.player(state, {character = state.character, surface = state.surface,
    vehicle = state.entity, physical_vehicle = state.entity})
  state.global_settings = {["c2m-update-interval"] = {value = 1}}
  state.player_settings = Fake.player_settings({["c2m-vehicle-path-margin"] = margin})
  local runtime = Fake.vm(state)
  runtime.env.prototypes = {tile = tiles_tbl or TILES_VANILLA}
  runtime.init()
  local path_nodes = to_path(points)
  local goal = {path = path_nodes}
  local plan, avail, track = runtime.vehicle_speed.trajectory(state.entity, path_nodes, margin, nil, goal, true)
  return plan, avail, track
end

-- Measure maximum outside swing on a turn from East (+x) to South (+y) or SE (+x,+y):
-- outside is y < 0 (before the turn).
local function measure_outside_swing(plan)
  local swing = 0
  local n = 1000
  for i = 0, n do
    local p = Trajectory.sample(plan, plan.total_length * i / n)
    if p.y < 0 and -p.y > swing then swing = -p.y end
  end
  return swing
end

-- Measure max y on detour-10 (ideal cuts inward well below y = 10).
local function measure_max_y(plan)
  local my = -math.huge
  for i = 0, 1000 do
    local p = Trajectory.sample(plan, plan.total_length * i / 1000)
    if p.y > my then my = p.y end
  end
  return my
end

local function fmt_r(r)
  if not r or r == math.huge then return "inf" end
  return string.format("%.2f", r)
end

-- ============================================================================
-- BENCHMARK MODE (--bench)
-- ============================================================================
local function run_bench()
  local hairpin = load_native_hairpin()
  print("## Physics Simulation Benchmarks")
  print("| Scenario | Ticks | LB | Ratio | minR | PlanLen | MaxCorr/Avail | MaxTrk/Res | Coast | Reapp | Stuck | Work | Status |")
  print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|")

  local sim_cases = {
    -- Turns (coal vs nuclear, margins 2, 3, 5)
    {name = "turn90-nuc-m2", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 2},
    {name = "turn90-nuc-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn90-nuc-m5", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "turn90-coal-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.coal, margin = 3},
    {name = "turn90-rocket-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.rocket, margin = 3},
    {name = "turn90-tank-m3", points = make_turn90(200, 100), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn45-nuc-m3", points = make_turn45(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn45-coal-m3", points = make_turn45(200, 100), proto = CAR, fuel = FUELS.coal, margin = 3},
    -- S-bend dead zone sweep at margin 3
    {name = "sbend-8-m3", points = make_sbend(8, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-12-m3", points = make_sbend(12, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-16-m3", points = make_sbend(16, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-20-m3", points = make_sbend(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-25-m3", points = make_sbend(25, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-30-m3", points = make_sbend(30, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    -- U-turns / hairpins
    {name = "uturn-8-m3", points = make_uturn(8, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "uturn-14-m3", points = make_uturn(14, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "uturn-14-m5", points = make_uturn(14, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "uturn-20-m3", points = make_uturn(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    -- Grid-jog, chamfer, detour, native hairpin, slalom, staircase
    {name = "gridjog90-m3", points = make_grid_jog_90(150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "chamfer-k0-m3", points = make_chamfer90(0, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "chamfer-k5-m3", points = make_chamfer90(5, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "detour10-m3", points = make_detour10(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "detour10-m5", points = make_detour10(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "hairpin-nat-m2", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 2},
    {name = "hairpin-nat-m3", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "hairpin-nat-m4", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 4},
    {name = "hairpin-nat-m5", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "slalom15-m3", points = make_slalom15(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "stair256-m3", points = make_staircase(256), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    -- Terrain friction & transitions & coasting trap
    {name = "grass-sa-turn90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end},
    {name = "concrete-turn90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_VANILLA, tile_fn = function() return "concrete" end},
    {name = "sand-turn90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_VANILLA, tile_fn = function() return "sand-1" end},
    {name = "grass2conc-t90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_VANILLA, tile_fn = function(x) return x < 170 and "grass-1" or "concrete" end},
    {name = "grass2ice-t90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function(x) return x < 150 and "grass-1" or "smooth-ice" end},
    -- Update interval = 10 & goal arrival straight runs
    {name = "turn90-i10-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "sbend20-i10-m3", points = make_sbend(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "straight300-nuc", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight600-nuc", points = make_straight(600), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight300-sa", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end},
    {name = "straight300-i10", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "straight300-tnk", points = make_straight(300), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3}
  }

  for _, spec in ipairs(sim_cases) do
    local r = simulate(spec)
    local flags = {}
    if not r.arrived then flags[#flags + 1] = "NO_ARR" end
    if r.max_corridor > r.available + 1e-4 then flags[#flags + 1] = "CORR!" end
    if r.stuck > 0 then flags[#flags + 1] = "STUCK" end
    local status = #flags == 0 and "OK" or table.concat(flags, ",")
    print(string.format("| %s | %d | %.0f | %.2fx | %s | %.1f | %.2f/%.2f | %.2f/%.2f | %d | %d | %d | %d | %s |",
      r.name, r.ticks, r.lb_ticks, r.ratio, fmt_r(r.min_r), r.plan_len,
      r.max_corridor, r.available, r.max_arc_track, r.tracking_reserve,
      r.coast_ticks, r.reapproach, r.stuck, r.build_work, status))
  end

  print("\n## Geometry Sweep (Margin 3, geom_c ≈ 2.08)")
  print("### S-bend Sweep (`mid = 6..40`)")
  print("| mid | m1 minR | m2 minR | m3 minR | m4 minR | m5 minR | m3 PlanLen |")
  print("|---:|---:|---:|---:|---:|---:|---:|")
  for _, mid in ipairs({6, 8, 10, 12, 16, 20, 25, 30, 40}) do
    local pts = make_sbend(mid, 150)
    local rs, len3 = {}, 0
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = plan_metrics(plan, pts)
      rs[m] = fmt_r(pm.min_r)
      if m == 3 then len3 = pm.plan_len end
    end
    print(string.format("| %d | %s | %s | %s | %s | %s | %.1f |", mid, rs[1], rs[2], rs[3], rs[4], rs[5], len3))
  end

  print("\n### U-turn Sweep (`gap = 8, 10, 14, 20`)")
  print("| gap | m1 minR | m2 minR | m3 minR | m4 minR | m5 minR |")
  print("|---:|---:|---:|---:|---:|---:|")
  for _, gap in ipairs({8, 10, 14, 20}) do
    local pts = make_uturn(gap, 150)
    local rs = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      rs[m] = fmt_r(plan_metrics(plan, pts).min_r)
    end
    print(string.format("| %d | %s | %s | %s | %s | %s |", gap, rs[1], rs[2], rs[3], rs[4], rs[5]))
  end

  print("\n### Chamfered 90-deg (`k = 0..12`), Grid-Jog, Detour-10, Native Hairpin, Turns Outside Swing")
  print("| Case | m1 | m2 | m3 | m4 | m5 |")
  print("|---|---|---|---|---|---|")
  for _, k in ipairs({0, 3, 5, 8, 12}) do
    local pts = make_chamfer90(k, 150)
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = plan_metrics(plan, pts)
      cols[m] = fmt_r(pm.min_r)
    end
    print(string.format("| chamfer-k%d minR | %s | %s | %s | %s | %s |", k, cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  do
    local pts = make_grid_jog_90(60)
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      cols[m] = fmt_r(plan_metrics(plan, pts).min_r)
    end
    print(string.format("| grid-jog+90 minR | %s | %s | %s | %s | %s |", cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  do
    local pts = make_detour10()
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = plan_metrics(plan, pts)
      cols[m] = string.format("L=%.1f y=%.2f", pm.plan_len, measure_max_y(plan))
    end
    print(string.format("| detour-10 | %s | %s | %s | %s | %s |", cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  do
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(hairpin, CAR, FUELS.nuclear_leg, m)
      cols[m] = fmt_r(plan_metrics(plan, hairpin).min_r)
    end
    print(string.format("| native-hairpin minR | %s | %s | %s | %s | %s |", cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  for _, tc in ipairs({
    {"turn45-nuc swing", make_turn45(200, 100), FUELS.nuclear_leg},
    {"turn90-coal swing", make_turn90(200, 100), FUELS.coal},
    {"turn90-nuc swing", make_turn90(200, 100), FUELS.nuclear_leg}
  }) do
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(tc[2], CAR, tc[3], m)
      cols[m] = string.format("sw=%.2f L=%.1f", measure_outside_swing(plan), plan.total_length)
    end
    print(string.format("| %s | %s | %s | %s | %s | %s |", tc[1], cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
end

if BENCH then
  run_bench()
  os.exit(0)
end

-- ============================================================================
-- AUTOMATED TEST SUITE
-- ============================================================================
local tests = {}
local function test(name, body) tests[#tests + 1] = {name, body} end

local function assert_safe_geometry(plan, raw_points, geom_clearance, label)
  local pm = plan_metrics(plan, raw_points)
  assert(pm.max_err <= geom_clearance + 1e-6,
    string.format("%s left geometric corridor: %.6f > %.6f", label, pm.max_err, geom_clearance))
  assert(pm.mono_ok, label .. " source_distance is not monotonic")
  assert(pm.g1_ok, label .. " has segment position discontinuity")
  assert(pm.build_work <= pm.work_limit,
    string.format("%s exceeded work budget: %d > %d", label, pm.build_work, pm.work_limit))
  return pm
end

local function assert_safe_sim(r, label)
  assert(r.arrived, string.format("%s did not arrive (ticks=%d, end_dist=%.2f)", label, r.ticks, r.end_dist))
  assert(r.stuck == 0, string.format("%s entered stuck recovery (%d ticks)", label, r.stuck))
  assert(r.max_corridor <= r.available + 1e-3,
    string.format("%s breached corridor: %.4f > %.4f", label, r.max_corridor, r.available))
  assert(r.mono_ok, label .. " trajectory source mapping was non-monotonic")
  assert(r.build_work <= Trajectory.WORK_LIMIT, label .. " exceeded trajectory work limit")
end

test("physics simulator matches Factorio 2.0/2.1 energy equilibrium and turning laws", function()
  -- Verify car on legendary nuclear fuel on grass-1 approaches ~1.29 tiles/tick
  -- and reaches >= 1.24 tiles/tick within 500 ticks, matching native measurements.
  local defines = Fake.defines()
  local entity = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = defines.riding.acceleration.accelerating, direction = 0}}
  local grass = function() return "grass-1" end
  for _ = 1, 500 do
    step_vehicle(entity, CAR, FUELS.nuclear_leg, grass, TILES_VANILLA, defines)
  end
  assert(entity.speed > 1.24 and entity.speed < 1.31,
    "legendary nuclear car grass top speed mismatch: " .. tostring(entity.speed))
  -- Verify coal car on grass-1 reaches ~0.43 tiles/tick.
  local coal_car = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = defines.riding.acceleration.accelerating, direction = 0}}
  for _ = 1, 800 do
    step_vehicle(coal_car, CAR, FUELS.coal, grass, TILES_VANILLA, defines)
  end
  assert(coal_car.speed > 0.41 and coal_car.speed < 0.45,
    "coal car grass top speed mismatch: " .. tostring(coal_car.speed))
  -- Verify tank turns while stationary, car does not.
  local tank_e = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = 0, direction = defines.riding.direction.right}}
  step_vehicle(tank_e, TANK, FUELS.nuclear_leg, grass, TILES_VANILLA, defines)
  assert(tank_e.orientation > 0.25, "tank must rotate in place")
  local car_e = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = 0, direction = defines.riding.direction.right}}
  step_vehicle(car_e, CAR, FUELS.nuclear_leg, grass, TILES_VANILLA, defines)
  assert(car_e.orientation == 0.25, "stationary car must not rotate")
end)

test("90-deg and 45-deg turns stay strictly inside corridor across margins 1..5", function()
  local t90 = make_turn90(200, 100)
  local t45 = make_turn45(200, 100)
  for m = 1, 5 do
    for _, case in ipairs({
      {"turn90-nuc", t90, FUELS.nuclear_leg},
      {"turn90-coal", t90, FUELS.coal},
      {"turn45-nuc", t45, FUELS.nuclear_leg},
      {"turn45-coal", t45, FUELS.coal}
    }) do
      local plan, avail, track = build_via_speed(case[2], CAR, case[3], m)
      local geom_c = avail - track
      assert_safe_geometry(plan, case[2], geom_c, case[1] .. "-m" .. m)
      if STRICT and m >= 3 then
        -- When inside fillet already exceeds R_crit, do not waste distance swinging outside.
        if case[1] == "turn45-nuc" or case[1] == "turn45-coal" then
          assert(measure_outside_swing(plan) <= 0.15,
            case[1] .. "-m" .. m .. " unnecessarily swung outside: " .. measure_outside_swing(plan))
        end
        if case[1] == "turn90-coal" and m >= 4 then
          assert(measure_outside_swing(plan) <= 0.15,
            case[1] .. "-m" .. m .. " unnecessarily swung outside for coal car: " .. measure_outside_swing(plan))
        end
      end
    end
  end
  for _, spec in ipairs({
    {name = "turn90-nuc-m3", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn90-coal-m3", points = t90, proto = CAR, fuel = FUELS.coal, margin = 3},
    {name = "turn45-nuc-m3", points = t45, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn90-tank-m3", points = t90, proto = TANK, fuel = FUELS.nuclear_leg, margin = 3}
  }) do
    assert_safe_sim(simulate(spec), spec.name)
  end
end)

test("S-bend sweep (mid=6..40) stays safe across margins 1..5 and avoids dead zone", function()
  for _, mid in ipairs({6, 8, 10, 12, 16, 20, 25, 30, 40}) do
    local pts = make_sbend(mid, 150)
    for m = 1, 5 do
      local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, pts, avail - track, "sbend-" .. mid .. "-m" .. m)
      if STRICT and m == 3 and mid >= 10 and mid <= 30 then
        assert(pm.min_r >= 10.1,
          string.format("sbend-%d-m3 fell into dead zone: minR=%.2f", mid, pm.min_r))
      end
    end
  end
  for _, mid in ipairs({8, 12, 20, 30}) do
    local r = simulate({name = "sbend-" .. mid .. "-m3", points = make_sbend(mid, 150),
      proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
    assert_safe_sim(r, r.name)
  end
end)

test("U-turn / hairpin sweep (gap=8,10,14,20) stays safe across margins 1..5", function()
  for _, gap in ipairs({8, 10, 14, 20}) do
    local pts = make_uturn(gap, 150)
    local prev_r = 0
    for m = 1, 5 do
      local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, pts, avail - track, "uturn-" .. gap .. "-m" .. m)
      if STRICT and m >= 3 then
        local geom_c = avail - track
        local target_r = gap * 0.5 + geom_c * 0.6
        assert(pm.min_r >= math.min(target_r, 13.0),
          string.format("uturn-%d-m%d underused outer wall: minR=%.2f < %.2f", gap, m, pm.min_r, target_r))
        assert(pm.min_r >= prev_r - 0.1,
          string.format("uturn-%d non-monotonic at m%d: %.2f < %.2f", gap, m, pm.min_r, prev_r))
      end
      prev_r = pm.min_r
    end
  end
  for _, gap in ipairs({8, 14, 20}) do
    local r = simulate({name = "uturn-" .. gap .. "-m3", points = make_uturn(gap, 150),
      proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
    assert_safe_sim(r, r.name)
  end
end)

test("grid-jog + 90-deg and chamfer monotonicity (k=0..12) stay safe across margins 1..5", function()
  local jog_short = make_grid_jog_90(60)
  for m = 1, 5 do
    local plan, avail, track = build_via_speed(jog_short, CAR, FUELS.nuclear_leg, m)
    local pm = assert_safe_geometry(plan, jog_short, avail - track, "gridjog-m" .. m)
    if STRICT and m == 3 then
      assert(pm.min_r >= 10.5, string.format("grid-jog+90 starved corner radius at m3: minR=%.2f", pm.min_r))
    end
  end
  assert_safe_sim(simulate({name = "gridjog90-m3", points = make_grid_jog_90(150),
    proto = CAR, fuel = FUELS.nuclear_leg, margin = 3}), "gridjog90-m3")

  for m = 1, 5 do
    local r_k0
    for _, k in ipairs({0, 3, 5, 8, 12}) do
      local pts = make_chamfer90(k, 150)
      local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, pts, avail - track, "chamfer-k" .. k .. "-m" .. m)
      if k == 0 then r_k0 = pm.min_r end
      if STRICT and m >= 3 and k > 0 then
        assert(pm.min_r >= math.min(r_k0 - 0.2, 13.0),
          string.format("chamfer-k%d-m%d regressed below k=0: %.2f < %.2f", k, m, pm.min_r, r_k0))
      end
    end
  end
end)

test("obstacle detour (detour-10) stays safe and cuts corner-to-corner at high margins", function()
  local pts = make_detour10()
  for m = 1, 5 do
    local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
    assert_safe_geometry(plan, pts, avail - track, "detour10-m" .. m)
    if STRICT and m == 5 then
      local max_y = measure_max_y(plan)
      assert(max_y < 10 - (avail - track) * 0.4,
        string.format("detour10-m5 stayed pinned near centreline: max_y=%.2f", max_y))
    end
  end
  local r3 = simulate({name = "detour10-m3", points = pts, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
  local r5 = simulate({name = "detour10-m5", points = pts, proto = CAR, fuel = FUELS.nuclear_leg, margin = 5})
  assert_safe_sim(r3, "detour10-m3")
  assert_safe_sim(r5, "detour10-m5")
  if STRICT then
    assert(r3.ticks <= 265 and r3.min_r >= 10.0,
      string.format("detour10-m3 was not optimized: ticks=%d minR=%.2f", r3.ticks, r3.min_r))
    assert(r5.ticks <= r3.ticks and r5.plan_len < 143.0,
      string.format("detour10-m5 did not cut corner-to-corner: ticks=%d len=%.1f", r5.ticks, r5.plan_len))
  end
end)

test("native hairpin trace stays safe and monotonic across margins 2, 3, 4, 5", function()
  local hairpin = load_native_hairpin()
  local prev_r = 0
  local prev_ticks = math.huge
  for m = 2, 5 do
    local plan, avail, track = build_via_speed(hairpin, CAR, FUELS.nuclear_leg, m)
    local pm = assert_safe_geometry(plan, hairpin, avail - track, "hairpin-m" .. m)
    local r = simulate({name = "hairpin-m" .. m, points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = m})
    assert_safe_sim(r, r.name)
    if STRICT then
      assert(pm.min_r >= 5.0 and pm.min_r >= prev_r - 0.25,
        string.format("native hairpin collapsed at m%d: minR=%.2f (prev %.2f)", m, pm.min_r, prev_r))
      if prev_ticks < math.huge then
        assert(r.ticks <= prev_ticks + 10,
          string.format("native hairpin got slower at m%d: %d > %d ticks", m, r.ticks, prev_ticks))
      end
    end
    prev_r = pm.min_r
    prev_ticks = r.ticks
  end
end)

test("multi-bend factory slalom (15-tile blocks) and >128-node diagonal staircases stay smooth and safe", function()
  local slalom = make_slalom15()
  for m = 1, 5 do
    local plan, avail, track = build_via_speed(slalom, CAR, FUELS.nuclear_leg, m)
    assert_safe_geometry(plan, slalom, avail - track, "slalom15-m" .. m)
  end
  assert_safe_sim(simulate({name = "slalom15-m3", points = slalom, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3}),
    "slalom15-m3")

  for _, count in ipairs({256, 512}) do
    local stair = make_staircase(count)
    for m = 1, 5 do
      local plan, avail, track = build_via_speed(stair, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, stair, avail - track, "stair" .. count .. "-m" .. m)
      if STRICT and m >= 2 then
        assert(pm.segments <= 3,
          string.format("stair%d-m%d kept chunk seam artifacts: %d segments", count, m, pm.segments))
      end
    end
  end
  assert_safe_sim(simulate({name = "stair256-m3", points = make_staircase(256),
    proto = CAR, fuel = FUELS.nuclear_leg, margin = 3}), "stair256-m3")
end)

test("terrain friction transitions (grass->concrete, grass->ice) are safe and grass avoids coasting trap", function()
  local t90 = make_turn90(250, 80)
  local grass_sa = simulate({
    name = "grass-sa-turn90", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end
  })
  assert_safe_sim(grass_sa, grass_sa.name)
  if STRICT then
    assert(grass_sa.coast_ticks < 60,
      "grass coasting trap under Space Age tiles: coast_ticks=" .. grass_sa.coast_ticks)
  end

  local grass2conc = simulate({
    name = "grass2conc-t90", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = TILES_VANILLA, tile_fn = function(x) return x < 170 and "grass-1" or "concrete" end
  })
  assert_safe_sim(grass2conc, grass2conc.name)

  local grass2ice = simulate({
    name = "grass2ice-t90", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = TILES_SPACE_AGE, tile_fn = function(x) return x < 150 and "grass-1" or "smooth-ice" end
  })
  assert_safe_sim(grass2ice, grass2ice.name)

  local grass2ice_i10 = simulate({
    name = "grass2ice-i10", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10,
    tiles = TILES_SPACE_AGE, tile_fn = function(x) return x < 150 and "grass-1" or "smooth-ice" end
  })
  assert_safe_sim(grass2ice_i10, grass2ice_i10.name)
end)

test("arc tracking stays within corridor and update interval 10 matches interval 1 safety", function()
  local cases = {
    {name = "turn90-i10", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "sbend20-i10", points = make_sbend(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "uturn14-i10", points = make_uturn(14, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "turn90-tank-i10", points = make_turn90(200, 100), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3, interval = 10}
  }
  for _, spec in ipairs(cases) do
    local r = simulate(spec)
    assert_safe_sim(r, r.name)
    if STRICT then
      assert(r.max_arc_track <= r.tracking_reserve + 0.05,
        string.format("%s exceeded tracking reserve on arc: %.3f > %.3f", r.name, r.max_arc_track, r.tracking_reserve))
    end
  end
end)

test("goal arrival brakes cleanly without unnecessary reapproach or excessive early crawl", function()
  for _, spec in ipairs({
    {name = "straight300-nuc", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight600-nuc", points = make_straight(600), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight300-coal", points = make_straight(300), proto = CAR, fuel = FUELS.coal, margin = 3},
    {name = "straight300-tank", points = make_straight(300), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight300-i10", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "straight300-sa", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end}
  }) do
    local r = simulate(spec)
    assert_safe_sim(r, r.name)
    if STRICT then
      assert(r.reapproach == 0, spec.name .. " triggered unnecessary vehicle_reapproach: " .. r.reapproach)
      assert(r.crawl_ticks <= 25, spec.name .. " crawled early for " .. r.crawl_ticks .. " ticks")
      assert(r.ratio <= 1.25, string.format("%s was too slow vs physical LB: %.2fx", spec.name, r.ratio))
    end
  end
end)

for _, entry in ipairs(tests) do
  entry[2]()
  print("PASS " .. entry[1])
end
print(#tests .. " vehicle optimality tests passed")
