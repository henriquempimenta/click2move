--[[
  Click2Move - Vehicle speed
  Slows vehicles in time for corners and the destination. Fast cars need
  hundreds of tiles to brake and turn in circles more than ten tiles wide.

  Measured on native cars and tanks of every quality and vanilla fuel:
  - braking removes braking_force / weight / 3600 * T^2 from half the square
    of the speed per tick, where T is the burning fuel's top speed multiplier
    with its quality bonus (1 with an empty burner); exoskeletons and vehicle
    quality do not change it. Factorio 2.0 ignores the fuel here (T = 1);
    tests/engine/physics.lua measures both;
  - acceleration adds consumption * engine_effectivity / weight / 3600 * A *
    (1 + B) * T^2 to half the square of the speed per tick before friction;
  - friction deceleration is friction_force * (1 + (tile modifier - 1) *
    terrain_friction_modifier) * speed;
  - cars turn rotation_speed * sqrt(speed) turns per tick, so their turning
    radius is sqrt(speed) / (2 pi rotation_speed), whatever the fuel;
  - tank_driving vehicles turn at a constant rate at every speed and pedal:
    rotation_speed * (0.75 + 0.25 * A * (1 + B)) turns per tick, where A is
    the burning fuel's acceleration multiplier with its quality bonus (1 with
    an empty burner) and B the equipment grid's movement bonus, which drops
    to 0 while exoskeletons are unpowered or the bonus is switched off.
]]

local Util = require("scripts/util")
local CompatProfiles = require("scripts/compat-profiles")
local Navigation = require("scripts/navigation")
local Trajectory = require("scripts/vehicle-trajectory")

local VehicleSpeed = {}

local TAU = 2 * math.pi
-- A little under the native 1/3600 energy step. In particular, frictionless
-- cars cannot rely on friction hiding an optimistic braking-force estimate.
local BRAKING_SCALE = 1 / 3700
-- Twenty seconds of full throttle: far longer than braking from top speed.
local FUEL_RESERVE_TICKS = 1200
-- Leave steering authority to correct tracking error while following an arc.
local RADIUS_SAFETY = 0.9
-- Speed planning needs some corridor even when a path has no recorded margin.
-- This only sets corner speeds; it never approves a shortcut.
local MIN_PLANNING_CLEARANCE = 0.5
-- Vehicles can always crawl round a corner.
local MIN_CORNER_SPEED = 0.03
-- Distance kept in hand for the reaction before braking takes effect.
local REACTION_TILES = 1
-- Local terrain scan: sample spacing (under a tile, so no crossed tile is
-- skipped) and the most samples read in one update.
local SCAN_STEP = 0.5
local SCAN_SAMPLES = 160
-- Pieces up to this long only join their neighbours numerically.
local JOIN_LENGTH = 0.000002
-- Guard against near-zero friction causing catastrophic cancellation or 0-div.
local FRICTION_EPS = 1e-12

-- Factorio 2.1 scales braking by the fuel's top speed multiplier squared;
-- 2.0 does not. An unknown engine gets the weaker 2.0 brakes, which can only
-- lengthen the predicted stopping distance.
local fuel_brakes
local function braking_scales_with_fuel()
  if fuel_brakes == nil then
    -- LuaBootstrap is userdata in the engine and a table in the tests.
    local ok, mods = pcall(function() return script.active_mods end)
    local base = ok and type(mods) == "table" and mods.base
    local major, minor
    if type(base) == "string" then major, minor = base:match("^(%d+)%.(%d+)") end
    major, minor = tonumber(major), tonumber(minor)
    fuel_brakes = major ~= nil and (major > 2 or (major == 2 and minor >= 1))
  end
  return fuel_brakes
end

local min_tile_friction
local function tile_friction()
  if not min_tile_friction then
    -- The most slippery tile anywhere, so friction is never overestimated.
    min_tile_friction = 1
    if prototypes and prototypes.tile then
      for _, tile in pairs(prototypes.tile) do
        local modifier = tile.vehicle_friction_modifier
        if modifier and modifier < min_tile_friction then min_tile_friction = modifier end
      end
    end
    local custom_tiles = CompatProfiles.get_tile_profiles_raw()
    if custom_tiles then
      for _, profile in pairs(custom_tiles) do
        local modifier = profile.friction_multiplier
        if modifier and modifier < min_tile_friction then min_tile_friction = modifier end
      end
    end
  end
  return min_tile_friction
end

-- Prototypes are immutable during one script VM's lifetime. Cache only their
-- constants; fuel, equipment power and entity modifiers are always live reads.
local prototype_cache = setmetatable({}, {__mode = "k"})
local function prototype_data(prototype)
  if not prototype then return nil end
  -- Native LuaObject wrappers can be recreated between reads. Their immutable
  -- prototype name is the stable identity; table mocks may have no name.
  local key = prototype.name or prototype
  local cached = prototype_cache[key]
  if cached then return cached end
  local braking, weight, rotation = prototype.braking_force, prototype.weight, prototype.rotation_speed
  local box, padding, body = prototype.collision_box, 0, 0
  if box and box.left_top and box.right_bottom then
    local x = math.max(-box.left_top.x, box.right_bottom.x)
    local y = math.max(-box.left_top.y, box.right_bottom.y)
    padding, body = math.sqrt(x * x + y * y) - math.min(x, y), math.max(x, y)
  end
  local source = prototype.burner_prototype
  local terrain = prototype.terrain_friction_modifier or 1
  local consumption = prototype.consumption or 0
  local burner_eff = source and source.effectivity or 1
  local engine_eff = prototype.effectivity or burner_eff
  local friction = prototype.friction_force or 0
  local valid = braking and weight and rotation and weight > 0 and braking > 0 and rotation > 0
    and friction >= 0 and terrain >= 0 and 1 + (tile_friction() - 1) * terrain >= 0
  cached = {
    valid = valid,
    brake = braking and weight and weight > 0 and braking / weight * BRAKING_SCALE or 0,
    accel = valid and consumption > 0 and engine_eff > 0 and (consumption * engine_eff / (3600 * weight)) or 0,
    rotation = rotation, tank = prototype.tank_driving == true,
    friction = friction,
    terrain_modifier = terrain,
    terrain_friction = valid and 1 + (tile_friction() - 1) * terrain or 0,
    consumption = consumption, effectivity = burner_eff,
    padding = padding, body = body
  }
  prototype_cache[key] = cached
  return cached
end

local function terrain_multiplier(constants, tile_mod)
  if tile_mod < 0 then tile_mod = 0 end
  return math.max(0, 1 + (tile_mod - 1) * constants.terrain_modifier)
end

-- Cache tile modifiers by name: tile.prototype builds a new wrapper per read.
local tile_modifiers = {}

local function item_multipliers(item, quality)
  local level = quality and quality.level or 0
  return (item.fuel_acceleration_multiplier or 1)
      + (item.fuel_acceleration_multiplier_quality_bonus or 0) * level,
    (item.fuel_top_speed_multiplier or 1)
      + (item.fuel_top_speed_multiplier_quality_bonus or 0) * level
end

-- The weakest multipliers of the burning fuel and the waiting inventory.
-- Braking burns no fuel. Without another item waiting, the current one counts
-- only while it holds at least FUEL_RESERVE_TICKS of full throttle.
local function fuel_multipliers(vehicle, constants)
  local burner = vehicle.burner
  local burning = burner and burner.currently_burning
  if not (burning and burning.name) then return 1, 1 end
  local get_inventory = vehicle.get_fuel_inventory
  local inventory = get_inventory and get_inventory()
  local acceleration, top_speed = item_multipliers(burning.name, burning.quality)
  local waiting = false
  for slot = 1, inventory and #inventory or 0 do
    local stack = inventory[slot]
    if stack.valid_for_read then
      local a, t = item_multipliers(stack.prototype, stack.quality)
      acceleration, top_speed, waiting = math.min(acceleration, a), math.min(top_speed, t), true
    end
  end
  if not waiting then
    local usage, effectivity = constants.consumption, constants.effectivity
    if usage <= 0 or effectivity <= 0
        or (burner.remaining_burning_fuel or 0) < usage / effectivity * FUEL_RESERVE_TICKS then
      return 1, 1
    end
  end
  return acceleration, top_speed
end

local function max_speed_for(accel, friction)
  if accel <= 0 or friction <= FRICTION_EPS or friction >= 1 then return math.huge end
  return (1 - friction) * math.sqrt(2 * accel / (friction * (2 - friction)))
end

local function critical_radius(rotation, tank, v_max)
  if not v_max or v_max == math.huge or v_max <= 0 then return math.huge end
  local denom = TAU * rotation * RADIUS_SAFETY
  if denom <= 0 then return math.huge end
  if tank then return v_max / denom end
  return math.sqrt(v_max) / denom
end

---@return {brake: number, decel: number?, accel: number, friction: number, friction_base: number, v_max: number, speed_limit: number?, r_crit: number, rotation: number, tank: boolean, shape: table}?
local function vehicle_model(vehicle)
  local constants = prototype_data(vehicle.prototype)
  local compat = CompatProfiles.get_vehicle_profile_raw(vehicle.name)
  if compat and compat.scripted_movement and not compat.safe_deceleration then
    -- Scripted vehicles without a declared safe deceleration cannot rely on
    -- native braking force; leave them unmodelled (speed_limit still applies).
    return nil
  end
  local decel = compat and compat.safe_deceleration or nil
  local has_native = constants and constants.valid
  if not has_native and not decel then return nil end
  if not constants then return nil end

  local acceleration, top_speed = fuel_multipliers(vehicle, constants)
  local grid = vehicle.grid
  local bonus = grid and grid.movement_bonus or 0
  local tank = constants.tank
  if compat and compat.tank_driving ~= nil then tank = compat.tank_driving end
  local rotation = (compat and compat.rotation_speed) or constants.rotation
  if not (rotation and rotation > 0) then return nil end
  if tank and not (compat and compat.rotation_speed) then
    rotation = rotation * math.max(0.75, 0.75 + 0.25 * acceleration * (1 + bonus))
  end
  -- The engine accepts a negative friction modifier, which then pushes the
  -- vehicle forwards while it brakes. No stopping distance is safe; leave it
  -- unmodelled, like a prototype without brakes.
  local modifier = vehicle.friction_modifier or 1
  if not (modifier >= 0) then return nil end
  local terrain_f = constants.terrain_friction
  if not has_native then
    local tf = 1 + (tile_friction() - 1) * constants.terrain_modifier
    if tf < 0 then return nil end
    terrain_f = tf
  end
  local friction_base = math.max(0, constants.friction) * modifier
  local friction = friction_base * terrain_f
  local accel = has_native and (constants.accel * acceleration * (1 + bonus) * top_speed * top_speed) or 0
  local v_max = max_speed_for(accel, friction)
  local speed_limit = compat and compat.speed_limit or nil
  if speed_limit and speed_limit < v_max then v_max = speed_limit end
  local brake = has_native and (constants.brake * (braking_scales_with_fuel() and top_speed * top_speed or 1)) or 0
  return {
    brake = brake,
    decel = decel,
    accel = accel,
    friction = friction,
    friction_base = friction_base,
    v_max = v_max,
    speed_limit = speed_limit,
    r_crit = critical_radius(rotation, tank, v_max),
    rotation = rotation, tank = tank, shape = constants
  }
end

-- A snapshot for ONE synchronous movement-handler invocation. Never retain it
-- across calls or ticks: another mod can change the live state in the same tick.
function VehicleSpeed.create_context(vehicle)
  return {vehicle = vehicle, model = vehicle_model(vehicle)}
end

local function model_for(vehicle, context)
  if context and context.vehicle == vehicle then return context.model end
  return vehicle_model(vehicle)
end

function VehicleSpeed.body_radius(vehicle)
  local constants = prototype_data(vehicle.prototype)
  return constants and constants.body or 0
end

-- Distance to brake from speed to rest.
-- Native energy braking: integral of v^2 / (P + f v^2).
-- Constant safe deceleration (compat profile): integral of v / (a + f v).
local function stopping_distance_raw(p, f, speed, decel)
  if speed <= 0 then return 0 end
  if decel then
    if f <= FRICTION_EPS then return speed * speed / (2 * decel) end
    local u = f * speed / decel
    if u < 0.01 then
      return speed * speed / decel * (0.5 - u * (1 / 3 - u * (0.25 - u * (0.2 - u / 6))))
    end
    return speed / f - (decel / (f * f)) * math.log(1 + u)
  end
  if f <= FRICTION_EPS then return speed * speed * speed / (3 * p) end
  local z_squared = speed * speed * f / p
  if z_squared < .01 then
    -- z - atan(z) loses its significant digits near zero. This alternating
    -- series ends on a positive term, bounding the integral from above.
    return speed * speed * speed / p * (1 / 3 - z_squared * (1 / 5 - z_squared * (1 / 7
      - z_squared * (1 / 9 - z_squared / 11))))
  end
  return speed / f - math.sqrt(p / (f * f * f)) * math.atan(speed * math.sqrt(f / p))
end

local function stopping_distance(model, speed)
  return stopping_distance_raw(model.brake, model.friction, speed, model.decel)
end

function VehicleSpeed.stopping_distance(vehicle, speed, context)
  local model = model_for(vehicle, context)
  if not model then return nil end
  local f = (context and context.vehicle == vehicle and context.horizon_friction) or model.friction
  return stopping_distance_raw(model.brake, f, math.abs(speed or vehicle.speed or 0), model.decel)
end

-- The highest speed that can still brake to `target` within `distance`.
local function speed_before_raw(p, f, target, distance, decel)
  if distance <= 0 then return target end
  if decel and f <= FRICTION_EPS then
    return math.sqrt(target * target + 2 * decel * distance)
  end
  local needed = stopping_distance_raw(p, f, target, decel) + distance
  local low, high = target, math.max(target, 1)
  while stopping_distance_raw(p, f, high, decel) < needed and high < 64 do high = high * 2 end
  for _ = 1, 32 do
    local middle = (low + high) * 0.5
    if stopping_distance_raw(p, f, middle, decel) < needed then low = middle else high = middle end
  end
  return low
end

local function speed_before(model, target, distance)
  return speed_before_raw(model.brake, model.friction, target, distance, model.decel)
end

local function turning_speed(model, radius)
  local turn = TAU * model.rotation * RADIUS_SAFETY * radius
  local v = math.max(MIN_CORNER_SPEED, model.tank and turn or turn * turn)
  if model.speed_limit and model.speed_limit < v then v = model.speed_limit end
  return v
end

-- Stable ln(1 + x) for small x >= 0.
local function log1p_pos(x)
  if x < 0.01 then
    return x * (1 - x * (0.5 - x * (1 / 3 - x * 0.25)))
  end
  return math.log(1 + x)
end

-- Time to brake from v_start down to v_end.
local function brake_time_raw(p, f, v_start, v_end, decel)
  if v_start <= v_end then return 0 end
  if decel then
    if f <= FRICTION_EPS then return (v_start - v_end) / decel end
    return log1p_pos(f * (v_start - v_end) / (decel + f * v_end)) / f
  end
  if f <= FRICTION_EPS then
    return (v_start * v_start - v_end * v_end) / (2 * p)
  end
  local denom = p + f * v_end * v_end
  local delta = f * (v_start * v_start - v_end * v_end) / denom
  return log1p_pos(delta) / (2 * f)
end

-- Distance to accelerate from rest to speed v < sqrt(a / f) under dv/dt = a/v - f*v.
local function accel_distance_from_0(a, f, speed)
  if speed <= 0 then return 0 end
  if a <= 0 then return math.huge end
  if f <= FRICTION_EPS then
    return speed * speed * speed / (3 * a)
  end
  local q_sq = f * speed * speed / a
  if q_sq >= 1 - 1e-12 then return math.huge end
  if q_sq < 0.01 then
    return speed * speed * speed / a * (1 / 3 + q_sq * (1 / 5 + q_sq * (1 / 7
      + q_sq * (1 / 9 + q_sq / 11))))
  end
  local q = math.sqrt(q_sq)
  local v_inf = math.sqrt(a / f)
  return (v_inf / f) * (0.5 * math.log((1 + q) / (1 - q)) - q)
end

local function accel_distance_raw(a, f, v0, v1)
  if v1 <= v0 then return 0 end
  return math.max(0, accel_distance_from_0(a, f, v1) - accel_distance_from_0(a, f, v0))
end

-- Time to accelerate from v0 to v1 < sqrt(a / f).
local function accel_time_raw(a, f, v0, v1)
  if v1 <= v0 then return 0 end
  if a <= 0 then return math.huge end
  if f <= FRICTION_EPS then
    return (v1 * v1 - v0 * v0) / (2 * a)
  end
  local rem1 = a - f * v1 * v1
  if rem1 <= 1e-18 then return math.huge end
  local delta = f * (v1 * v1 - v0 * v0) / rem1
  return log1p_pos(delta) / (2 * f)
end

-- Speed reached after accelerating from v0 over `distance`, capped at `cap`.
local function accel_after_raw(a, f, v0, distance, cap)
  if v0 >= cap or distance <= 0 or a <= 0 then return math.min(v0, cap) end
  if f <= FRICTION_EPS then
    return math.min(cap, (v0 * v0 * v0 + 3 * a * distance) ^ (1 / 3))
  end
  local d0 = accel_distance_from_0(a, f, v0)
  local target_d = d0 + distance
  if cap < math.huge and accel_distance_from_0(a, f, cap) <= target_d then
    return cap
  end
  local low = v0
  local high = cap
  if high == math.huge then
    local v_inf = math.sqrt(a / f) * (1 - 1e-9)
    high = math.min(v_inf, math.max(v0, 1))
    while high < v_inf and accel_distance_from_0(a, f, high) < target_d do
      high = math.min(v_inf, high * 2)
    end
  end
  for _ = 1, 20 do
    local mid = (low + high) * 0.5
    if accel_distance_from_0(a, f, mid) < target_d then low = mid else high = mid end
  end
  return low
end

-- Two-pass longitudinal travel-time integrator: forward acceleration+friction
-- capped at v_max and corner ceilings, then backward braking+friction to a stop.
-- Deterministic and O(segments); used only at trajectory construction time.
local function travel_time(model, segments)
  local count = #segments
  if count == 0 then return 0 end
  local p = model.brake
  local decel = model.decel
  local f = model.friction or 0
  local a = model.accel or 0
  local v_max = model.v_max or math.huge
  -- Ensure v_max stays strictly below continuous equilibrium sqrt(a / f).
  if a > 0 and f > FRICTION_EPS then
    local v_inf_safe = math.sqrt(a / f) * (1 - 1e-7)
    if v_max > v_inf_safe then v_max = v_inf_safe end
  end

  local lengths, caps, cusps = {}, {}, {}
  local turn_time = 0
  local turn_rate = TAU * model.rotation * (model.tank and 1 or math.sqrt(MIN_CORNER_SPEED))
  -- Heading leaving the last piece long enough to have one: numerical
  -- joining lines (rounding leaves some ~1e-8 long) carry arbitrary headings.
  local exit_x, exit_y, exit_index
  for index = 1, count do
    local piece = segments[index]
    lengths[index] = piece.length or (piece.radius and piece.radius * math.abs(piece.sweep)) or 0
    local cap = piece.radius and turning_speed(model, piece.radius) or math.huge
    if cap > v_max then cap = v_max end
    caps[index] = cap
    if piece.tangent and lengths[index] > JOIN_LENGTH then
      if exit_index then
        local angle = math.acos(math.max(-1, math.min(1, exit_x * piece.tangent.x + exit_y * piece.tangent.y)))
        if angle > .01 then
          cusps[exit_index] = true
          turn_time = turn_time + angle / turn_rate
        end
      end
      exit_x, exit_y, exit_index = piece.tangent.x, piece.tangent.y, index
      if piece.radius then
        local c, s = math.cos(piece.sweep), math.sin(piece.sweep)
        exit_x, exit_y = exit_x * c - exit_y * s, exit_y * c + exit_x * s
      end
    end
  end

  -- Forward pass: maximum reachable speed at each segment start.
  local v_fwd = {}
  if a > 0 then
    v_fwd[1] = 0
    for index = 1, count do
      local v0 = math.min(v_fwd[index], caps[index])
      local v1 = accel_after_raw(a, f, v0, lengths[index], caps[index])
      if cusps[index] then v1 = math.min(v1, MIN_CORNER_SPEED) end
      v_fwd[index + 1] = v1
    end
  else
    for index = 1, count do v_fwd[index] = caps[index] end
  end

  -- Backward pass: brake envelope and exact per-segment travel time.
  local total, exit = turn_time, 0
  for index = count, 1, -1 do
    local length = lengths[index]
    local cap = caps[index]
    local v_out = math.min(exit, cap)
    local v_in_max = math.min(v_fwd[index], cap)
    local v_in
    if length <= 0 then
      v_in = math.min(v_in_max, v_out)
    elseif a <= 0 then
      -- Fallback for prototypes without acceleration data: backward braking only.
      local v_brake = speed_before_raw(p, f, v_out, length, decel)
      v_in = math.min(cap, v_brake)
      local d_brake = stopping_distance_raw(p, f, v_in, decel) - stopping_distance_raw(p, f, v_out, decel)
      total = total + brake_time_raw(p, f, v_in, v_out, decel)
        + math.max(0, length - d_brake) / math.max(v_in, MIN_CORNER_SPEED)
    else
      local v_brake = speed_before_raw(p, f, v_out, length, decel)
      v_in = math.min(v_in_max, v_brake)
      local d_a_cap = cap < math.huge and accel_distance_raw(a, f, v_in, cap) or math.huge
      local d_b_cap = cap < math.huge
        and math.max(0, stopping_distance_raw(p, f, cap, decel) - stopping_distance_raw(p, f, v_out, decel)) or math.huge
      if cap < math.huge and d_a_cap + d_b_cap <= length then
        local d_cruise = length - d_a_cap - d_b_cap
        total = total + accel_time_raw(a, f, v_in, cap)
          + d_cruise / math.max(cap, MIN_CORNER_SPEED)
          + brake_time_raw(p, f, cap, v_out, decel)
      else
        -- Triangular accelerate-then-brake profile peaking at v_peak <= cap.
        local low = math.max(v_in, v_out)
        local high = cap
        if high == math.huge then
          high = math.max(low, 1)
          while high < 64 do
            local da = accel_distance_raw(a, f, v_in, high)
            local db = math.max(0, stopping_distance_raw(p, f, high, decel) - stopping_distance_raw(p, f, v_out, decel))
            if da + db >= length then break end
            high = high * 2
          end
        end
        for _ = 1, 16 do
          local mid = (low + high) * 0.5
          local da = accel_distance_raw(a, f, v_in, mid)
          local db = math.max(0, stopping_distance_raw(p, f, mid, decel) - stopping_distance_raw(p, f, v_out, decel))
          if da + db < length then low = mid else high = mid end
        end
        local v_peak = (low + high) * 0.5
        total = total + accel_time_raw(a, f, v_in, v_peak) + brake_time_raw(p, f, v_peak, v_out, decel)
      end
    end
    exit = v_in
    if index > 1 and cusps[index - 1] then
      exit = math.min(exit, MIN_CORNER_SPEED)
    end
  end
  return total
end

-- The fastest speed that turns a heading error of `angle` within `clearance`
-- of the line ahead. The turn can only start now: a circle of radius R drifts
-- R * (1 - cos angle) sideways before the heading is corrected.
local function heading_speed(model, angle, clearance)
  if angle < 0.001 then return math.huge end
  return turning_speed(model, clearance / (1 - math.cos(angle)))
end

local function heading_change(ax, ay, bx, by)
  local la, lb = math.sqrt(ax * ax + ay * ay), math.sqrt(bx * bx + by * by)
  if la < 0.0001 or lb < 0.0001 then return 0 end
  return math.acos(math.max(-1, math.min(1, (ax * bx + ay * by) / (la * lb))))
end

-- Scalar equivalent of sampling a known piece: no position/tangent tables or
-- segment search. Preserve the sampler's fraction and rotation arithmetic.
local function tangent_at(segment, s)
  local tangent = segment.tangent
  if segment.kind == "line" then return tangent.x, tangent.y end
  local span = segment.end_s - segment.start_s
  local t = span > 0 and math.max(0, math.min(1, (s - segment.start_s) / span)) or 0
  local angle = math.abs(segment.sweep) * t
  local sign = segment.sweep > 0 and 1 or -1
  local cosine, sine = math.cos(angle), math.sin(angle)
  return tangent.x * cosine - tangent.y * sine * sign,
    tangent.y * cosine + tangent.x * sine * sign
end

local sample_scalar, project_frame = Trajectory.sample_scalar, Trajectory.project_frame

-- A tile's conservative vehicle_friction_modifier (taking any registered tile
-- compatibility profile into account), plus its optional recommended speed
-- limit. Reading tile.prototype builds a wrapper, so the modifier is cached by
-- tile name and invalidated whenever profiles change.
local function sample_tile_info(surface, x, y, fallback)
  local tile = surface.get_tile(math.floor(x), math.floor(y))
  if not tile or tile.valid == false then return fallback, nil end
  local name = tile.name
  local profile = name and CompatProfiles.get_tile_profile_raw(name)
  local modifier = name and tile_modifiers[name]
  if modifier == nil then
    local proto = tile.prototype
    modifier = proto and proto.vehicle_friction_modifier
    if profile and profile.friction_multiplier ~= nil then
      if type(modifier) == "number" then
        modifier = math.min(modifier, profile.friction_multiplier)
      else
        modifier = profile.friction_multiplier
      end
    end
    if type(modifier) ~= "number" then modifier = fallback end
    if name then tile_modifiers[name] = modifier end
  end
  return modifier, profile and profile.speed_limit or nil
end

local function sample_tile_modifier(surface, x, y, fallback)
  local modifier = sample_tile_info(surface, x, y, fallback)
  return modifier
end

-- Sample the path for geometry selection before committing the reference.
-- Only the minimum sampled tile modifier affects the build.
local function route_model_for(vehicle, path, model)
  local surface = vehicle.surface
  local constants = model.shape
  local global_min = tile_friction()
  local tile_mod = global_min
  if surface and surface.valid ~= false and surface.get_tile and #path > 0 then
    local count = #path
    local samples = math.min(count, 64)
    local route_min = math.huge
    for i = 1, samples do
      local idx = samples == 1 and 1 or math.floor(1 + (i - 1) * (count - 1) / (samples - 1) + 0.5)
      local pos = path[idx] and path[idx].position
      if pos then
        local m = sample_tile_modifier(surface, pos.x, pos.y, global_min)
        if m < route_min then route_min = m end
      end
    end
    if route_min < math.huge then tile_mod = route_min end
  end
  local friction = model.friction_base * terrain_multiplier(constants, tile_mod)
  local v_max = max_speed_for(model.accel, friction)
  if model.speed_limit and model.speed_limit < v_max then v_max = model.speed_limit end
  local r_crit = critical_radius(model.rotation, model.tank, v_max)
  return {
    v_max = v_max,
    r_crit = r_crit,
    brake = model.brake,
    decel = model.decel,
    accel = model.accel,
    friction = friction,
    rotation = model.rotation,
    tank = model.tank,
    speed_limit = model.speed_limit,
    radius_safety = RADIUS_SAFETY,
    min_corner_speed = MIN_CORNER_SPEED
  }
end

-- Minimum tile friction modifier under the vehicle and along the reference
-- from s towards s_end, plus optional conservative braking cap for any
-- speed-limited compatibility tile ahead. Samples at most SCAN_STEP apart
-- visit every tile the centre line crosses, and the two side tiles of a
-- diagonal step cover a crossing near a tile corner. Stops early at the global
-- minimum (unless tile speed limits are active), and after SCAN_SAMPLES
-- samples: it returns how far it covered, and the caller treats everything
-- beyond with the global minimum. No allocations or tick caches.
local function horizon_tile_modifier(surface, geometry, position, s, s_end, fallback, model, step)
  local check_limits = model ~= nil and CompatProfiles.has_tile_speed_limits()
  local last_x, last_y = math.floor(position.x), math.floor(position.y)
  local min_mod, tile_limit = sample_tile_info(surface, last_x, last_y, fallback)
  local speed_cap = tile_limit
  if (not check_limits and min_mod <= fallback) or s_end <= s then return min_mod, s_end, speed_cap end
  local requested_end = s_end
  local samples = math.ceil((s_end - s) / SCAN_STEP)
  local truncated = false
  if samples > SCAN_SAMPLES then
    samples = SCAN_SAMPLES
    s_end = s + SCAN_SAMPLES * SCAN_STEP
    truncated = s_end < requested_end and s_end < geometry.total_length
  end
  local stride = (s_end - s) / samples
  local react = (step or 0) + REACTION_TILES
  local function apply_tile_cap(limit_here, dist_ahead)
    if not limit_here then return end
    local allowed = dist_ahead <= react and limit_here
      or speed_before(model, limit_here, dist_ahead - react)
    if not speed_cap or allowed < speed_cap then speed_cap = allowed end
  end
  for i = 0, samples do
    local dist_ahead = i * stride
    local px, py = sample_scalar(geometry, s + dist_ahead)
    local tx, ty = math.floor(px), math.floor(py)
    if tx ~= last_x or ty ~= last_y then
      local m, lim = sample_tile_info(surface, tx, ty, fallback)
      if check_limits then apply_tile_cap(lim, dist_ahead) end
      if tx ~= last_x and ty ~= last_y then
        local m1, l1 = sample_tile_info(surface, tx, last_y, fallback)
        local m2, l2 = sample_tile_info(surface, last_x, ty, fallback)
        m = math.min(m, m1, m2)
        if check_limits then
          apply_tile_cap(l1, dist_ahead)
          apply_tile_cap(l2, dist_ahead)
        end
      end
      if m < min_mod then
        min_mod = m
        if not check_limits and min_mod <= fallback then return min_mod, s_end, speed_cap end
      end
      last_x, last_y = tx, ty
    end
  end
  if check_limits and truncated then
    -- Conservatively hand off to the strictest registered tile speed_limit
    -- beyond the 80-tile scan cap so fast cars can always brake in time for
    -- a speed-limited zone just past the horizon.
    apply_tile_cap(CompatProfiles.min_tile_speed_limit(), s_end - s)
  end
  return min_mod, s_end, speed_cap
end

-- Backward braking pass over [s + step + REACTION_TILES, s_end] using the
-- conservative local terrain friction `f_horizon`, handing off cleanly to
-- global-min `plan.limits` beyond `s_end`.
local function horizon_speed_limit(plan, segment_index, s, step, f_horizon, s_end)
  local geometry = plan.geometry
  local segments = geometry.segments
  local count = #segments
  local brake = plan.model.brake
  local decel = plan.model.decel
  local s_brake = s + step + REACTION_TILES
  if count == 0 or segment_index == 0 then
    return 0
  end
  if s_brake >= geometry.total_length then
    local seg = segments[segment_index]
    local cap = seg.radius and turning_speed(plan.model, seg.radius) or math.huge
    return math.min(cap, 0)
  end
  -- Find segment containing s_brake.
  local start_seg_idx = segment_index
  while start_seg_idx < count and segments[start_seg_idx].end_s < s_brake do
    start_seg_idx = start_seg_idx + 1
  end
  -- Find segment containing s_end and conservative boundary speed at s_end.
  local end_seg_idx, v_curr
  if s_end >= geometry.total_length then
    end_seg_idx = count
    s_end = geometry.total_length
    v_curr = 0
  else
    local low, high = start_seg_idx, count
    while low < high do
      local mid = math.floor((low + high) / 2)
      if segments[mid].end_s < s_end then low = mid + 1 else high = mid end
    end
    end_seg_idx = low
    local end_seg = segments[end_seg_idx]
    v_curr = speed_before(plan.model, plan.limits[end_seg_idx + 1], end_seg.end_s - s_end)
    if end_seg.radius then
      v_curr = math.min(v_curr, turning_speed(plan.model, end_seg.radius))
    end
  end
  -- Backward pass from end_seg_idx down to start_seg_idx.
  local hi_s = s_end
  for idx = end_seg_idx, start_seg_idx, -1 do
    local piece = segments[idx]
    local lo_s = idx == start_seg_idx and math.max(piece.start_s, s_brake) or piece.start_s
    local cap = piece.radius and turning_speed(plan.model, piece.radius) or (plan.model.speed_limit or math.huge)
    if hi_s > lo_s then
      if cap <= v_curr or (cap < math.huge
          and stopping_distance_raw(brake, f_horizon, cap, decel) + 1e-9
            < stopping_distance_raw(brake, f_horizon, v_curr, decel) + (hi_s - lo_s)) then
        v_curr = cap
      else
        v_curr = math.min(cap, speed_before_raw(brake, f_horizon, v_curr, hi_s - lo_s, decel))
      end
    else
      v_curr = math.min(v_curr, cap)
    end
    if idx > start_seg_idx then
      if plan.cusps and plan.cusps[idx - 1] then
        v_curr = math.min(v_curr, MIN_CORNER_SPEED)
      end
      hi_s = piece.start_s
    end
  end
  -- Also respect turning ceilings and cusps on any segments traversed during reaction.
  for idx = segment_index, start_seg_idx - 1 do
    local piece = segments[idx]
    if piece.radius then
      v_curr = math.min(v_curr, turning_speed(plan.model, piece.radius))
    end
    if plan.cusps and plan.cusps[idx] then
      v_curr = math.min(v_curr, MIN_CORNER_SPEED)
    end
  end
  local cur_seg = segments[segment_index]
  if cur_seg.radius then
    v_curr = math.min(v_curr, turning_speed(plan.model, cur_seg.radius))
  end
  if plan.model.speed_limit and plan.model.speed_limit < v_curr then
    v_curr = plan.model.speed_limit
  end
  return v_curr
end

-- Physics-based 1-tick acceleration coast band: coast only when one more tick
-- of throttle would cross `speed_limit`, eliminating long coasting sags and
-- throttle/brake chatter.
local function coast_speed_for(model, speed_limit, friction)
  if not speed_limit then return nil end
  local a = model.accel
  if not a or a <= 0 then return speed_limit * 0.95 end
  local f = friction or model.friction or 0
  local v = math.max(0, speed_limit)
  local v_next = (1 - f) * math.sqrt(v * v + 2 * a)
  local gain = v_next - v
  if gain <= 0 then return speed_limit end
  local band = math.min(speed_limit * 0.05, gain * 1.1)
  return math.max(0, speed_limit - band)
end

-- The reference can spend part of the corridor on a rounded corner. What is
-- left for correcting the vehicle depends on its distance from the original
-- path, not its distance from that reference. Locate the corresponding source
-- leg by distance, then inspect a fixed local window. Missing a nearer leg is
-- conservative: it can only reduce the room, never invent clearance.
local function path_offset(path, distances, source, position)
  if #path < 2 then return 0 end
  local low, high = 1, #path - 1
  while low < high do
    local middle = math.floor((low + high) / 2)
    if distances[middle + 1] < source then low = middle + 1 else high = middle end
  end
  local best = math.huge
  for index = math.max(1, low - 2), math.min(#path - 1, low + 2) do
    local a, b = path[index].position, path[index + 1].position
    local dx, dy = b.x - a.x, b.y - a.y
    local length_sq = dx * dx + dy * dy
    local t = length_sq > 0 and math.max(0, math.min(1,
      ((position.x - a.x) * dx + (position.y - a.y) * dy) / length_sq)) or 0
    local ex, ey = position.x - a.x - t * dx, position.y - a.y - t * dy
    best = math.min(best, ex * ex + ey * ey)
  end
  return math.sqrt(best)
end

-- Fastest speed at each node from which the vehicle can still slow for every
-- later corner and stop at the destination. Rebuilt after loading.
local profiles = setmetatable({}, {__mode = "k"})
local function same_route(a, b)
  if a == b then return true end
  if #a ~= #b or #a > 1024 then return false end
  for index, waypoint in ipairs(a) do
    local p, q = waypoint.position, b[index].position
    if p.x ~= q.x or p.y ~= q.y then return false end
  end
  return true
end

-- The scalar inputs a model-dependent build used. Saved with a committed
-- reference, they let a reloaded or joining peer rebuild exactly the same
-- curve without serializing a long segment list.
local ROUTE_MODEL_FIELDS = {"v_max", "r_crit", "brake", "decel", "accel", "friction", "rotation", "tank",
  "speed_limit", "radius_safety", "min_corner_speed"}
local function same_route_model(a, b)
  if a == b then return true end
  if not (a and b) then return false end
  for _, key in ipairs(ROUTE_MODEL_FIELDS) do
    if a[key] ~= b[key] then return false end
  end
  return true
end

local function build_options(route_model)
  return {
    target_radius = route_model.r_crit,
    v_max = route_model.v_max,
    model = route_model,
    score = function(pieces) return travel_time(route_model, pieces) end
  }
end

-- Geometry rebuilt from a reference's saved inputs, once per script VM. Only
-- a cache: every peer derives the same curve from the same saved values.
local reference_geometries = setmetatable({}, {__mode = "k"})
local function reference_geometry(reference, path)
  if reference.geometry then return reference.geometry end
  local geometry = reference_geometries[reference]
  if not geometry then
    geometry = Trajectory.build(path, reference.clearance, nil,
      reference.route_model and build_options(reference.route_model) or nil)
    reference_geometries[reference] = geometry
  end
  return geometry
end

local function profile(path, vehicle, clearance, context, owner)
  if owner and owner.path ~= path then owner = nil end
  local reference = owner and owner.vehicle_reference
  local cached = profiles[path]
  local same_shape = cached and cached.vehicle == vehicle.name and cached.clearance == clearance
    and cached.reference == reference and cached.owned == (owner ~= nil)
  local model = model_for(vehicle, context)
  if not model then return nil end
  same_shape = same_shape and cached.model.shape == model.shape
  local build_model, reusable
  if same_shape then
    -- A preview can populate the cache before control commits the reference.
    -- Check the same sampled inputs a joining peer would use for a cold build.
    if cached.build_model then build_model = route_model_for(vehicle, path, model) end
    reusable = same_route_model(cached.build_model, build_model)
  end
  if reusable and cached.model.friction == model.friction and cached.model.friction_base == model.friction_base
      and cached.model.rotation == model.rotation and cached.model.brake == model.brake
      and cached.model.decel == model.decel and cached.model.speed_limit == model.speed_limit
      and cached.model.accel == model.accel then
    return cached
  end
  local available, tracking, geometry, geometry_clearance, route_model, source
  -- A committed reference is saved with its goal, so GC, reloads and joining
  -- peers cannot choose another curve. Live fuel/power still replans speeds.
  local committed = reference and reference.revision == Trajectory.REVISION
    and reference.vehicle == vehicle.name and reference.padding == model.shape.padding
    and reference.request_clearance == clearance and same_route(reference.path, path)
    and (reference.geometry ~= nil or reference.route_model ~= nil)
  if reusable then
    available, tracking, geometry = cached.available, cached.tracking_reserve, cached.geometry
    geometry_clearance, route_model, source = cached.geometry_clearance, cached.route_model, cached.source
  else
    -- A rotated rectangle can extend farther sideways than the box supplied to
    -- the pathfinder. Reserve that difference, then some space for tracking.
    available = math.max(0, (clearance or 0) - model.shape.padding)
    tracking = math.min(0.4, available * 0.25)
    geometry_clearance = available - tracking
    if committed and reference.clearance <= geometry_clearance then
      geometry, geometry_clearance = reference_geometry(reference, path), reference.clearance
      route_model, source = reference.route_model, reference
    else
      -- Model-dependent selection needs a serializable owner. Unowned/large
      -- helper routes keep purely geometric construction, independent of caches.
      if owner and #path <= 1024 then
        build_model = build_model or route_model_for(vehicle, path, model)
        route_model = build_model
      end
      geometry = Trajectory.build(path, geometry_clearance, nil, route_model and build_options(route_model) or nil)
    end
    -- Changing a margin on this same raw path cannot invalidate a reference
    -- already certified with less allowance. Keep it if the new route ranks
    -- worse; no second build or wider safety assumptions are needed.
    if source ~= reference and reference and reference.geometry and reference.revision == Trajectory.REVISION
        and reference.vehicle == vehicle.name and reference.padding == model.shape.padding
        and reference.clearance <= geometry_clearance and #geometry.segments <= 128
        and same_route(reference.path, path) then
      build_model = build_model or route_model_for(vehicle, path, model)
      if travel_time(build_model, reference.geometry.segments) <= travel_time(build_model, geometry.segments) then
        geometry, geometry_clearance = reference.geometry, reference.clearance
        route_model, source = reference.route_model, reference
      end
    end
  end
  local segments, count = geometry.segments, #geometry.segments
  local limits = {}
  local cusps, reversals
  limits[count + 1] = 0
  for index = count, 1, -1 do
    local segment = segments[index]
    local cap = segment.radius and turning_speed(model, segment.radius) or (model.speed_limit or math.huge)
    if index < count then
      -- Zero/unknown clearance and exact reversals retain explicit corners.
      local next_segment = segments[index + 1]
      local ix, iy, ox, oy
      if segment.length > 0.000002 and next_segment.length > 0.000002 then
        ix, iy = tangent_at(segment, segment.end_s - 0.000001)
        ox, oy = tangent_at(next_segment, segment.end_s + 0.000001)
      else
        -- Tiny numerical joining lines can have arbitrary headings. The old
        -- epsilon samples cross them; retain that behavior for these rare joins.
        local _, incoming = Trajectory.sample(geometry, segment.end_s - 0.000001)
        local _, outgoing = Trajectory.sample(geometry, segment.end_s + 0.000001)
        ix, iy, ox, oy = incoming.x, incoming.y, outgoing.x, outgoing.y
      end
      local change = heading_change(ix, iy, ox, oy)
      if change > 0.01 then
        limits[index + 1] = math.min(limits[index + 1], MIN_CORNER_SPEED)
        cusps = cusps or {}
        cusps[index] = true
        if change > math.pi * 0.5 then
          reversals = reversals or {}
          reversals[index] = true
        end
      end
    end
    local exit = limits[index + 1]
    -- Most pieces in a long chain already share the turning ceiling. Avoid
    -- 32 binary-search iterations when that ceiling is binding, or when the
    -- conservative stopping-distance model proves it reachable directly.
    if cap <= exit or (cap < math.huge
        and stopping_distance(model, cap) + 1e-9 < stopping_distance(model, exit) + segment.length) then
      limits[index] = cap
    else
      limits[index] = math.min(cap, speed_before(model, exit, segment.length))
    end
  end
  cached = {vehicle = vehicle.name, clearance = clearance,
    reference = reference, owned = owner ~= nil, route_model = route_model, build_model = build_model, source = source,
    geometry_clearance = geometry_clearance,
    model = model, limits = limits, cusps = cusps, reversals = reversals, available = available, tracking_reserve = tracking,
    geometry = geometry, smooth = available > 0,
    corridor = available > 0 and available or MIN_PLANNING_CLEARANCE,
    tracking = available > 0 and tracking or MIN_PLANNING_CLEARANCE}
  profiles[path] = cached
  return cached
end

local function commit_reference(owner, path, plan)
  if plan.committed or not owner or owner.path ~= path then return end
  local old = owner.vehicle_reference
  local storable = #plan.geometry.segments <= 128
  if #path > 1024 or not (storable or plan.route_model) then
    -- Purely geometric construction: every peer builds the same curve.
    owner.vehicle_reference = nil
  elseif not (old and plan.source == old and old.request_clearance == plan.clearance) then
    local saved
    if plan.route_model then
      saved = {}
      for _, key in ipairs(ROUTE_MODEL_FIELDS) do saved[key] = plan.route_model[key] end
    end
    local reference = {path = path, geometry = storable and plan.geometry or nil, route_model = saved,
      clearance = plan.geometry_clearance, request_clearance = plan.clearance,
      padding = plan.model.shape.padding, vehicle = plan.vehicle, revision = Trajectory.REVISION}
    reference_geometries[reference] = plan.geometry
    owner.vehicle_reference = reference
    plan.source, plan.route_model = reference, saved
  end
  plan.reference = owner.vehicle_reference
  plan.build_model = nil
  plan.committed = true
end

local function resume_frame(plan, vehicle, path, index, minimum_s, history, old, travel)
  local geometry = plan.geometry
  local distances = geometry.path_distances
  local source = history.source
  if not source and old and old.geometry and old.revision == history.revision
      and old.path and same_route(old.path, path) and history.s
      and history.s >= 0 and history.s <= old.geometry.total_length then
    source = Trajectory.source_distance(old.geometry, history.s)
  end
  if not (source and source >= 0 and source <= distances[#distances]) then
    -- Older long routes may have no saved curve. Locate the car along the
    -- current raw leg, keeping the search close to that part of the route.
    local previous = math.max(1, math.min(index, #path) - 1)
    local next_index = math.min(#path, previous + 1)
    local a, b = path[previous].position, path[next_index].position
    local dx, dy = b.x - a.x, b.y - a.y
    local position = vehicle.position
    local length_sq = dx * dx + dy * dy
    local t = length_sq > 0 and math.max(0, math.min(1,
      ((position.x - a.x) * dx + (position.y - a.y) * dy) / length_sq)) or 0
    source = distances[previous] + t * (distances[next_index] - distances[previous])
    travel = 0
  end
  -- Allow for both curves' lateral allowance and travel since the last update.
  local slack = 2 * plan.corridor + REACTION_TILES
  local first_s = math.max(minimum_s or 0, Trajectory.at_source(geometry, source - slack))
  local last_s = Trajectory.at_source(geometry, source + slack + travel)
  local hx, hy
  local speed = vehicle.speed or 0
  if math.abs(speed) > MIN_CORNER_SPEED then
    local radians = vehicle.orientation * TAU
    local direction = speed < 0 and -1 or 1
    hx, hy = math.sin(radians) * direction, -math.cos(radians) * direction
  end
  return Trajectory.resume_frame(geometry, vehicle.position, Trajectory.at_source(geometry, source),
    first_s, last_s, plan.corridor, hx, hy)
end

-- Highest speed for the vehicle now, forwards or in reverse, or nil when its
-- prototype does not describe braking and turning.
---@param vehicle LuaEntity
---@param path PathfinderWaypoint[]
---@param index integer current waypoint
---@param clearance? number
---@param step number distance travelled before the next update
---@param interval_step? number distance travelled over a full update interval, when `step` is
--- shorter because the vehicle is controlled every tick; context.interval_limit then gives
--- the limit for leaving per-tick control
---@param previous_waypoint? integer waypoint before the latest proximity scan, for legacy saves
---@return number?, MapPosition?, boolean?, integer?, boolean? repath
function VehicleSpeed.control(vehicle, path, index, clearance, step, state, context, interval_step, previous_waypoint, max_reached)
  if not path or #path == 0 then return nil end
  local owner = state and state.goals and state.goals[1]
  local plan = profile(path, vehicle, clearance, context, owner)
  if not plan then
    -- Unmodelled or scripted vehicles can still enforce a registered vehicle
    -- or tile recommended speed limit conservatively.
    local compat = CompatProfiles.get_vehicle_profile_raw(vehicle.name)
    local cap = compat and compat.speed_limit or nil
    if CompatProfiles.has_tile_speed_limits() and vehicle.surface
        and vehicle.surface.valid ~= false and vehicle.surface.get_tile then
      local pos = vehicle.position
      local tile = pos and vehicle.surface.get_tile(math.floor(pos.x), math.floor(pos.y))
      local tprof = tile and tile.valid ~= false and tile.name and CompatProfiles.get_tile_profile_raw(tile.name)
      if tprof and tprof.speed_limit and (not cap or tprof.speed_limit < cap) then
        cap = tprof.speed_limit
      end
    end
    if cap then
      if context and context.vehicle == vehicle then
        context.coast_speed = cap * 0.95
        context.interval_limit = cap
      end
      return cap, nil, false, index
    end
    return nil
  end
  index = math.max(1, math.min(index, #path))
  local position, geometry = vehicle.position, plan.geometry
  local history = state and state.vehicle_trajectory
  local same_motion = history and history.path == path and history.entity == vehicle
  local rebuild = same_motion and history.revision ~= Trajectory.REVISION
  local reference_s = same_motion and not rebuild and history.s or nil
  -- When profile or tile invalidation rebuilt a curve of different geometry
  -- under the same Trajectory.REVISION, remap arc-length progress via the
  -- immutable raw-path distance `history.source` instead of reusing stale `s`.
  if reference_s and history.source and ((history.total_length
      and math.abs(history.total_length - geometry.total_length) > 1e-4)
      or (history.segment_count and history.segment_count ~= #geometry.segments)) then
    reference_s = Trajectory.at_source(geometry, history.source)
  end
  -- Explicit waypoint steering has already accepted every node before index.
  -- The vehicle body may reach a corner before its centre does; do not keep
  -- braking for that old corner after steering has moved to the next leg.
  local minimum_s = not plan.smooth and geometry.waypoint_s[math.max(1, index - 1)] or nil
  if minimum_s and index > 1 then minimum_s = math.min(geometry.total_length, minimum_s + 0.000001) end
  local s, offset, signed_offset, tx, ty, curvature_now, segment_index
  if rebuild then
    s, offset, signed_offset, tx, ty, curvature_now, segment_index =
      resume_frame(plan, vehicle, path, previous_waypoint or index, minimum_s, history, owner and owner.vehicle_reference, step)
    if not s then return 0, nil, nil, nil, true end
  else
    local ambiguous = Navigation.path_has_ambiguity(path, index, plan.corridor + 6)
    local max_s
    if ambiguous then
      if reference_s then
        local moved = step or 0
        if history and history.x and history.y then
          local dx, dy = position.x - history.x, position.y - history.y
          moved = math.sqrt(dx * dx + dy * dy)
        end
        max_s = reference_s + math.max(moved * 2.5 + 0.5, (step or 0) + 0.5)
        -- At an exact reversal cusp, control intentionally begins reversing
        -- before the vehicle physically reaches the tip; allow the mirrored
        -- transition onto the immediately following reversed leg.
        if plan.reversals then
          local low, high = 1, #geometry.segments
          while low < high do
            local mid = math.floor((low + high) / 2)
            if geometry.segments[mid].end_s < reference_s then low = mid + 1 else high = mid end
          end
          if plan.reversals[low] then
            local tip_s = geometry.segments[low].end_s
            local rev_window = math.max(1.5, math.abs(vehicle.speed or 0) * 6 + 0.5)
            if tip_s - reference_s <= rev_window then
              max_s = math.max(max_s, 2 * tip_s - reference_s + moved + 0.5)
            end
          end
        end
      else
        max_s = geometry.waypoint_s[math.min(#path, index + 1)] + plan.corridor
      end
    end
    s, offset, signed_offset, tx, ty, curvature_now, segment_index =
      project_frame(geometry, position, index, minimum_s, reference_s, max_s)
    if not reference_s and plan.smooth then
      -- A first proximity scan can already be several raw nodes ahead. Compare
      -- the start too, instead of mistaking the current line for off-route ground.
      local start_max_s = ambiguous and (geometry.waypoint_s[math.min(#path, 2)] + plan.corridor) or nil
      local start_s, start_offset, start_signed, start_tx, start_ty, start_curv, start_index =
        project_frame(geometry, position, 1, nil, nil, start_max_s)
      if start_offset < offset then
        s, offset, signed_offset, tx, ty, curvature_now, segment_index =
          start_s, start_offset, start_signed, start_tx, start_ty, start_curv, start_index
      end
    end
  end
  local source = Trajectory.source_distance(geometry, s)
  local room = plan.corridor - path_offset(path, geometry.path_distances, source, position)
  if rebuild and room < 0 then return 0, nil, nil, nil, true end
  commit_reference(owner, path, plan)
  if state then
    local progress = history or {}
    progress.path, progress.entity, progress.s, progress.revision = path, vehicle, s, Trajectory.REVISION
    progress.source = source
    progress.x, progress.y = position.x, position.y
    progress.total_length = geometry.total_length
    progress.segment_count = #geometry.segments
    state.vehicle_trajectory = progress
  end
  local reached, advances = index, 0
  local reach_cap = max_reached ~= nil and max_reached or 16
  if plan.smooth and offset <= plan.tracking then
    while reached < #path and advances < reach_cap and geometry.waypoint_s[reached] <= s do
      reached, advances = reached + 1, advances + 1
    end
  end
  local segment = geometry.segments[segment_index]
  local distance = segment and segment.end_s - s or math.sqrt(Util.distance_sq(position, path[index].position))
  local cap = segment and plan.limits[segment_index + 1] or 0
  local signed_speed = vehicle.speed or 0
  local abs_speed = math.abs(signed_speed)
  -- Near an explicit corner, commit to controlling every tick. The braking
  -- reaction then needs one tick of travel, rather than the configured update
  -- interval, without changing the corner's speed or inventing clearance.
  local precise_corner = not plan.smooth and segment and cap <= MIN_CORNER_SPEED
    and distance <= math.max(2, step + REACTION_TILES + 1)
  if precise_corner then step = math.min(step, abs_speed) end

  -- The profile assumes the most slippery tile anywhere. Real tiles can only
  -- grip better, so a local pass may raise the limit. It matters only while
  -- the vehicle is near that conservative limit: below its coasting band the
  -- pedal is the same either way, and no tile is read.
  local model = plan.model
  local f_horizon = model.friction
  local limit = speed_before(model, cap, distance - step - REACTION_TILES)
  local turn_cap = segment and segment.radius and turning_speed(model, segment.radius) or (model.speed_limit or math.huge)
  if turn_cap < limit then limit = turn_cap end
  local surface = vehicle.surface
  local has_tile_limits = CompatProfiles.has_tile_speed_limits()
  local tile_speed_cap
  -- Friction cannot raise the current arc's turning ceiling either.
  if segment and surface and surface.valid ~= false and surface.get_tile
      and (has_tile_limits or (model.friction_base > FRICTION_EPS and limit < turn_cap
        and abs_speed >= coast_speed_for(model, limit, f_horizon))) then
    local global_min = tile_friction()
    -- Covering the current stopping distance suffices: the pass hands over
    -- to the conservative profile where it ends. When tile speed limits are
    -- registered, scan at least far enough to cover braking from the planned
    -- limit so distant slow zones are respected even while accelerating.
    local scan_speed = abs_speed * 1.1 + 0.05
    if has_tile_limits then
      local cruise = math.min(limit, model.v_max or limit)
      if cruise < math.huge and cruise > scan_speed then scan_speed = cruise end
    end
    local horizon = stopping_distance_raw(model.brake, model.friction, scan_speed, model.decel)
      + step + REACTION_TILES + 2
    local min_mod, s_end, t_cap = horizon_tile_modifier(surface, geometry, position, s,
      math.min(geometry.total_length, s + horizon), global_min, model, step)
    tile_speed_cap = t_cap
    if model.friction_base > FRICTION_EPS and limit < turn_cap then
      local f_local = model.friction_base * terrain_multiplier(model.shape, min_mod)
      if f_local > model.friction + FRICTION_EPS then
        f_horizon = f_local
        limit = math.max(limit, horizon_speed_limit(plan, segment_index, s, step, f_horizon, s_end))
      end
    end
    if tile_speed_cap and tile_speed_cap < limit then limit = tile_speed_cap end
  end
  if model.speed_limit and model.speed_limit < limit then limit = model.speed_limit end

  local lookahead = math.max(0.8, abs_speed * 6, offset * 2)
  if segment and segment.radius and offset <= plan.tracking then
    lookahead = math.min(lookahead, math.max(0.8, segment.radius * 0.6))
  end
  local target_s = s + lookahead
  if plan.cusps and plan.smooth then
    -- Past an exact reversal the next leg runs back over this one: s +
    -- lookahead lies beside the vehicle and gives no direction. Aim as far
    -- beyond the cusp as the cusp is ahead, plus the lookahead, so the
    -- target sits behind the vehicle and it brakes and reverses.
    local index = math.max(1, segment_index)
    while index < #geometry.segments and geometry.segments[index].end_s < target_s do
      if plan.cusps[index] and plan.reversals and plan.reversals[index] then
        target_s = 2 * geometry.segments[index].end_s - s + lookahead
        break
      end
      index = index + 1
    end
  end
  local target_x, target_y, _, _, curvature = sample_scalar(geometry, target_s)
  local target_pos
  if plan.smooth then
    if context and context.vehicle == vehicle then
      target_pos = context.target_pos or {}
      target_pos.x, target_pos.y = target_x, target_y
      context.target_pos = target_pos
    else
      target_pos = {x = target_x, y = target_y}
    end
  else
    target_pos = path[index].position
    target_x, target_y = target_pos.x, target_pos.y
  end

  -- Populate zero-alloc tracking & coasting state on the per-tick context.
  if context and context.vehicle == vehicle then
    local curvature_ahead = curvature_now
    if plan.smooth and segment_index > 0 and abs_speed > 0 then
      local _, _, _, _, ca = sample_scalar(geometry, s + abs_speed)
      curvature_ahead = ca
    end
    context.smooth = plan.smooth
    context.s = s
    context.remaining_s = geometry.total_length - s
    context.offset = offset
    context.signed_offset = signed_offset
    context.tx = tx
    context.ty = ty
    context.curvature = curvature_now
    context.curvature_ff = 0.5 * (curvature_now + curvature_ahead)
    context.omega_rad = TAU * model.rotation * (model.tank and 1 or math.sqrt(abs_speed))
    context.horizon_friction = f_horizon
    context.corridor = plan.corridor
  end

  if room <= 0 then
    if context and context.vehicle == vehicle then
      context.interval_limit = MIN_CORNER_SPEED
      context.coast_speed = coast_speed_for(model, MIN_CORNER_SPEED, f_horizon)
      if state then context.braking_floor = MIN_CORNER_SPEED end
    end
    return MIN_CORNER_SPEED, plan.smooth and target_pos or nil, true, reached
  end

  local seg_turn = (segment and segment.radius) and turning_speed(model, segment.radius) or math.huge
  local heading_cap = math.huge
  local check_heading = plan.smooth and (geometry.total_length - s > 0.5) or (distance > 0.5)
  if check_heading then
    -- A heading error towards the curve/waypoint must be turned out within
    -- the room left in the corridor.
    local radians = vehicle.orientation * TAU
    local hx, hy = math.sin(radians), -math.cos(radians)
    local target_angle = heading_change(hx, hy, target_x - position.x, target_y - position.y)
    -- While rolling, plan for the actual travel direction. Gear hysteresis
    -- can deliberately keep driving forwards towards a target over 90° to
    -- the side; assuming the nearer rear heading would allow too much speed.
    local reversing = signed_speed < -0.005 or (abs_speed <= 0.005 and target_angle > math.pi * 0.5)
    local angle
    if reversing then
      angle = math.pi - target_angle
    elseif plan.smooth and segment_index > 0 and (tx * tx + ty * ty) > 0.5 then
      -- On smooth curves, measure heading error relative to the curve tangent
      -- so an aligned vehicle on a circular arc is never slowed by chord angle.
      local tangent_angle = heading_change(hx, hy, tx, ty)
      if offset <= plan.tracking then
        angle = tangent_angle
      else
        -- Off-track capture: if pointing away from the curve, constrain by the
        -- full tangent angle; if pointing back towards it, use the gentler of
        -- tangent and capture chord so rejoining is not artificially throttled.
        local heading_cross = tx * hy - ty * hx
        if signed_offset * heading_cross > 0 then
          angle = tangent_angle
        else
          angle = math.min(tangent_angle, target_angle)
        end
      end
    else
      angle = target_angle
    end
    heading_cap = heading_speed(model, angle, room)
    limit = math.min(limit, heading_cap)
  end

  if context and context.vehicle == vehicle then
    context.coast_speed = coast_speed_for(model, limit, f_horizon)
    local interval_limit = limit
    if interval_step and interval_step > step then
      -- The conservative profile over a whole interval: safe to stop
      -- controlling every tick only below it.
      interval_limit = math.min(limit, heading_cap, seg_turn,
        speed_before(model, cap, distance - interval_step - REACTION_TILES))
    end
    context.interval_limit = interval_limit
    if state then
      -- While riding a falling braking ramp towards a corner or stop, 1 tick of
      -- native braking should press the real brake pedal rather than clamping
      -- speed and setting `nothing` every tick; only cut the final step short
      -- when 1 tick of braking would drop below the ramp's target floor.
      local ramp_target = seg_turn
      if limit < seg_turn - 1e-6 then
        local next_seg = segment_index and geometry.segments[segment_index + 1]
        if next_seg and not (plan.cusps and plan.cusps[segment_index]) and next_seg.radius then
          ramp_target = math.max(MIN_CORNER_SPEED, turning_speed(model, next_seg.radius))
        else
          ramp_target = MIN_CORNER_SPEED
        end
      end
      context.braking_floor = math.min(limit, heading_cap, ramp_target)
    end
  end

  return limit, plan.smooth and target_pos or nil,
    offset > plan.tracking or curvature ~= 0 or curvature_now ~= 0 or (segment and segment.radius ~= nil)
      or precise_corner, reached
end

-- Path legs checked behind the destination when braking in a straight line.
local STOP_CHECK_LEGS = 128

-- True when braking along the current heading for `distance` keeps the
-- vehicle within the corridor of the path's final legs (or no farther out
-- than it already is). Needs a context filled in by VehicleSpeed.control.
function VehicleSpeed.straight_stop_fits(vehicle, path, distance, context)
  local corridor = context and context.vehicle == vehicle and context.corridor
  if not corridor or distance <= 0 or #path < 2 then return true end
  local position = vehicle.position
  local radians = vehicle.orientation * TAU
  local sign = (vehicle.speed or 0) >= 0 and 1 or -1
  local dx, dy = math.sin(radians) * sign, -math.cos(radians) * sign
  local reach = distance + corridor + 1
  local function offset(px, py)
    local best, length = math.huge, 0
    for index = #path, math.max(2, #path - STOP_CHECK_LEGS + 1), -1 do
      local a, b = path[index - 1].position, path[index].position
      local ex, ey = b.x - a.x, b.y - a.y
      local length_sq = ex * ex + ey * ey
      local t = length_sq > 0 and math.max(0, math.min(1, ((px - a.x) * ex + (py - a.y) * ey) / length_sq)) or 0
      local ox, oy = px - a.x - t * ex, py - a.y - t * ey
      best = math.min(best, ox * ox + oy * oy)
      length = length + math.sqrt(length_sq)
      if length > 3 * reach then break end
    end
    return math.sqrt(best)
  end
  local allowed = math.max(corridor, offset(position.x, position.y))
  for _, share in ipairs({0.25, 0.5, 0.75, 1}) do
    if offset(position.x + dx * distance * share, position.y + dy * distance * share) > allowed then return false end
  end
  return true
end

function VehicleSpeed.limit(vehicle, path, index, clearance, step, context)
  return (VehicleSpeed.control(vehicle, path, index, clearance, step, nil, context))
end

-- The exact reference used for steering and its curvature speed limits.
function VehicleSpeed.trajectory(vehicle, path, clearance, context, owner, preview)
  local plan = profile(path, vehicle, clearance, context, owner)
  if plan and preview then commit_reference(owner, path, plan) end
  return plan and plan.geometry, plan and plan.available, plan and plan.tracking_reserve
end

-- True when one update of braking would take the vehicle below the limit.
---@param vehicle LuaEntity
---@param speed_limit? number
---@param interval integer ticks between updates
---@return boolean
function VehicleSpeed.braking_overshoots(vehicle, speed_limit, interval, context)
  local model = speed_limit and model_for(vehicle, context)
  if not model then return false end
  local speed = math.abs(vehicle.speed or 0)
  if speed <= speed_limit then return false end
  local friction = (context and context.vehicle == vehicle and context.horizon_friction) or model.friction
  local step = (model.decel or (model.brake / speed)) + friction * speed
  local target_limit = (interval == 1 and context and context.vehicle == vehicle and context.braking_floor) or speed_limit
  return speed - step * interval < target_limit
end

-- Ticks for one and a half turning circles at the speed limit: how long a
-- vehicle slowed for a tight turn may go without getting closer to its target.
---@param vehicle LuaEntity
---@param speed_limit? number
---@return number?
function VehicleSpeed.maneuver_ticks(vehicle, speed_limit, context)
  local model = speed_limit and model_for(vehicle, context)
  if not model then return nil end
  -- Tanks turn at the same rate at any speed.
  local turn = model.tank and model.rotation or model.rotation * math.sqrt(math.max(speed_limit, MIN_CORNER_SPEED))
  return 1.5 / turn
end

-- True while the vehicle is turning and one update's worth of turning could
-- carry it past the heading towards the target: it then steers every tick.
---@param vehicle LuaEntity
---@param target MapPosition
---@param interval integer ticks between updates
---@return boolean
function VehicleSpeed.steering_overshoots(vehicle, target, interval, context)
  if interval <= 1 then return false end
  local model = model_for(vehicle, context)
  if not model then return false end
  local speed = math.abs(vehicle.speed or 0)
  -- An upper bound: a tank's rate is exact, a car's grows with speed.
  local turn = model.tank and model.rotation * 1.1 or model.rotation * math.sqrt(speed)
  local position = vehicle.position
  local radians = vehicle.orientation * TAU
  local error = heading_change(math.sin(radians), -math.cos(radians), target.x - position.x, target.y - position.y)
  -- Reversing towards a target behind steers by the rear.
  if error > math.pi * 0.5 then error = math.pi - error end
  return error / TAU <= turn * (interval + 1)
end

-- Clear cached trajectory/speed plan for a single path (e.g. after tile changes).
function VehicleSpeed.invalidate_path(path)
  if path then profiles[path] = nil end
end

-- Check whether an axis-aligned box intersects the cached smoothed trajectory
-- ahead of the vehicle's current progress within `inflate` tiles. Returns the
-- earliest arc distance ahead, or nil if no cached smooth curve intersects it.
function VehicleSpeed.trajectory_box_distance(path, data, min_x, min_y, max_x, max_y, inflate)
  local cached = path and profiles[path]
  if not cached or not cached.smooth or not cached.geometry then return nil end
  local geometry = cached.geometry
  local segments = geometry.segments
  if not segments or #segments == 0 then return nil end
  local s_now = data and data.vehicle_trajectory and data.vehicle_trajectory.path == path
    and data.vehicle_trajectory.s or 0
  local lx, ly = min_x - inflate, min_y - inflate
  local rx, ry = max_x + inflate, max_y + inflate
  for idx = 1, #segments do
    local seg = segments[idx]
    if seg.end_s >= s_now then
      local s_lo = math.max(s_now, seg.start_s)
      local span = seg.end_s - s_lo
      local steps = seg.radius and math.max(2, math.min(16, math.ceil(span / 2))) or 2
      local prev_x, prev_y = sample_scalar(geometry, s_lo)
      for k = 1, steps do
        local sk = s_lo + span * k / steps
        local cur_x, cur_y = sample_scalar(geometry, sk)
        -- Liang-Barsky clip of sub-segment (prev -> cur) against inflated box.
        local dx, dy = cur_x - prev_x, cur_y - prev_y
        local t0, t1 = 0, 1
        local hit = true
        local function clip(p, q)
          if p == 0 then return q >= 0 end
          local r = q / p
          if p < 0 then
            if r > t1 then return false end
            if r > t0 then t0 = r end
          else
            if r < t0 then return false end
            if r < t1 then t1 = r end
          end
          return true
        end
        if not (clip(-dx, prev_x - lx) and clip(dx, rx - prev_x)
            and clip(-dy, prev_y - ly) and clip(dy, ry - prev_y)) then
          hit = false
        end
        if hit then
          local s_hit = s_lo + span * ((k - 1) + t0) / steps
          return math.max(0, s_hit - s_now)
        end
        prev_x, prev_y = cur_x, cur_y
      end
    end
  end
  return nil
end

-- Clear all prototype, tile, and trajectory caches (e.g. after remote profile
-- updates or configuration changes).
function VehicleSpeed.invalidate_caches()
  min_tile_friction = nil
  prototype_cache = setmetatable({}, {__mode = "k"})
  tile_modifiers = {}
  profiles = setmetatable({}, {__mode = "k"})
  reference_geometries = setmetatable({}, {__mode = "k"})
end

return VehicleSpeed
