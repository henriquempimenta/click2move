-- Tick-by-tick Factorio 2.0/2.1 vehicle physics simulator driving the
-- production control.lua through the fake engine, plus scenario generators and
-- geometric/physical lower bounds. Shared by tests/vehicle-optimality.lua and
-- ad-hoc benchmarks. Load from the mod directory:
--   local Sim = dofile("tests/support/vehicle-sim.lua")
local Fake = dofile("tests/support/fake-factorio.lua")
local Trajectory = dofile("scripts/vehicle-trajectory.lua")

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
local TAU = 2 * math.pi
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
  -- The engine stores the box in 1/256 tiles: 0.7 reads back as 0.69921875.
  collision_box = {left_top = point(-0.69921875, -1), right_bottom = point(0.69921875, 1)},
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

-- Factorio 2.0 brakes without the fuel's top speed multiplier; 2.1 scales by
-- its square (measured natively by tests/engine/physics.lua).
local function physics_params(proto, fuel_spec, tile_mod, grid_bonus, engine)
  local a_mult, t_mult = fuel_multipliers(fuel_spec)
  local bonus = grid_bonus or 0
  local eff = proto.effectivity or (proto.burner_prototype and proto.burner_prototype.effectivity) or 1
  local accel = (proto.consumption or 0) * eff / (3600 * proto.weight) * a_mult * (1 + bonus) * t_mult * t_mult
  local brake = proto.braking_force / (3600 * proto.weight) * (engine == "2.0" and 1 or t_mult * t_mult)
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
local function step_vehicle(entity, proto, fuel_spec, tile_fn, tiles_tbl, defines, engine)
  local pos = entity.position
  local tile_name = tile_fn(pos.x, pos.y)
  local tile_mod = tiles_tbl[tile_name].vehicle_friction_modifier
  local bonus = entity.grid and entity.grid.movement_bonus or 0
  local p = physics_params(proto, fuel_spec, tile_mod, bonus, engine)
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
  -- G1: each piece starts where the previous one ends, heading the same way.
  -- Sub-1e-4 numerical joining lines carry no reliable heading; compare across them.
  local prev
  for _, cur in ipairs(plan.segments) do
    if prev then
      local dx, dy = prev.b.x - cur.a.x, prev.b.y - cur.a.y
      if dx * dx + dy * dy > 1e-10 then g1_ok = false end
    end
    if cur.length >= 1e-4 then
      if prev and prev.length >= 1e-4 then
        local _, out_t = Trajectory.sample(plan, prev.end_s - 1e-7)
        local _, in_t = Trajectory.sample(plan, cur.start_s + 1e-7)
        if out_t.x * in_t.x + out_t.y * in_t.y < 1 - 1e-6 then g1_ok = false end
      end
      prev = cur
    elseif prev then
      prev = {b = cur.b, length = prev.length, end_s = prev.end_s}
    end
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

  local engine = spec.engine or "2.1"
  local state = {storage = {}, tick = 0, next_path = 0, requests = {},
    active_mods = {base = engine == "2.0" and "2.0.77" or "2.1.24"}}
  state.tile_reads = 0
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
      state.tile_reads = state.tile_reads + 1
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
    riding_state = {acceleration = 0, direction = 0},
    friction_modifier = spec.friction_modifier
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

    step_vehicle(state.entity, proto, fuel_spec, tile_fn, tiles_tbl, defines, engine)
    if spec.observe then runtime = spec.observe(tick, state.entity, active, state) or runtime end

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
    tile_reads = state.tile_reads,
    state = state,
    runtime = runtime,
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


return {
  point = point,
  copy_points = copy_points,
  to_path = to_path,
  densify = densify,
  polyline_length = polyline_length,
  segment_distance_sq = segment_distance_sq,
  polyline_distance = polyline_distance,
  CAR = CAR,
  TANK = TANK,
  prototype_padding = prototype_padding,
  FUELS = FUELS,
  TILES_VANILLA = TILES_VANILLA,
  TILES_SPACE_AGE = TILES_SPACE_AGE,
  fuel_multipliers = fuel_multipliers,
  effective_friction = effective_friction,
  physics_params = physics_params,
  turning_cap = turning_cap,
  step_vehicle = step_vehicle,
  curve_lower_bound = curve_lower_bound,
  install_fuel = install_fuel,
  plan_metrics = plan_metrics,
  simulate = simulate,
  load_native_hairpin = load_native_hairpin,
  make_turn90 = make_turn90,
  make_turn45 = make_turn45,
  make_sbend = make_sbend,
  make_uturn = make_uturn,
  make_grid_jog_90 = make_grid_jog_90,
  make_chamfer90 = make_chamfer90,
  make_detour10 = make_detour10,
  make_slalom15 = make_slalom15,
  make_staircase = make_staircase,
  make_straight = make_straight,
  build_via_speed = build_via_speed,
  measure_outside_swing = measure_outside_swing,
  measure_max_y = measure_max_y,
  fmt_r = fmt_r,
  Fake = Fake,
  Trajectory = Trajectory
}
