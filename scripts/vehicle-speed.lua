--[[
  Click2Move - Vehicle speed
  Slows vehicles in time for corners and the destination. Fast cars need
  hundreds of tiles to brake and turn in circles more than ten tiles wide.

  Measured on native cars and tanks of every quality and vanilla fuel:
  - braking removes braking_force / weight / 3600 * T^2 from half the square
    of the speed per tick, where T is the burning fuel's top speed multiplier
    with its quality bonus (1 with an empty burner); exoskeletons and vehicle
    quality do not change it;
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
-- Guard against near-zero friction causing catastrophic cancellation or 0-div.
local FRICTION_EPS = 1e-12

-- Backward-compatible metatable so opts works both as a table (Trajectory rev >= 6)
-- and as a legacy score(segments) callable (Trajectory rev 5).
local OPTS_MT = {
  __call = function(self, pieces)
    return self.score(pieces)
  end
}

local min_tile_friction
local function tile_friction()
  if not min_tile_friction then
    -- The most slippery tile anywhere, so friction is never overestimated.
    min_tile_friction = 1
    for _, tile in pairs(prototypes.tile) do
      local modifier = tile.vehicle_friction_modifier
      if modifier and modifier < min_tile_friction then min_tile_friction = math.max(0, modifier) end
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
  local valid = braking and weight and rotation and weight > 0 and braking > 0 and rotation > 0
  cached = {
    valid = valid,
    brake = braking and weight and weight > 0 and braking / weight * BRAKING_SCALE or 0,
    accel = valid and consumption > 0 and engine_eff > 0 and (consumption * engine_eff / (3600 * weight)) or 0,
    rotation = rotation, tank = prototype.tank_driving == true,
    friction = prototype.friction_force or 0,
    terrain_modifier = terrain,
    terrain_friction = valid and math.max(0, 1 + (tile_friction() - 1) * terrain) or 0,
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

---@return {brake: number, accel: number, friction: number, friction_base: number, v_max: number, r_crit: number, rotation: number, tank: boolean, shape: table}?
local function vehicle_model(vehicle)
  local constants = prototype_data(vehicle.prototype)
  if not (constants and constants.valid) then return nil end
  local acceleration, top_speed = fuel_multipliers(vehicle, constants)
  local grid = vehicle.grid
  local bonus = grid and grid.movement_bonus or 0
  local rotation = constants.rotation
  if constants.tank then
    rotation = rotation * math.max(0.75, 0.75 + 0.25 * acceleration * (1 + bonus))
  end
  local friction_base = math.max(0, constants.friction * math.max(0, vehicle.friction_modifier or 1))
  local friction = friction_base * constants.terrain_friction
  local accel = constants.accel * acceleration * (1 + bonus) * top_speed * top_speed
  local v_max = max_speed_for(accel, friction)
  return {
    brake = constants.brake * top_speed * top_speed,
    accel = accel,
    friction = friction,
    friction_base = friction_base,
    v_max = v_max,
    r_crit = critical_radius(rotation, constants.tank, v_max),
    rotation = rotation, tank = constants.tank, shape = constants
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

-- Distance to brake from speed to rest: the integral of v^2 / (P + f v^2).
local function stopping_distance_raw(p, f, speed)
  if speed <= 0 then return 0 end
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
  return stopping_distance_raw(model.brake, model.friction, speed)
end

function VehicleSpeed.stopping_distance(vehicle, speed, context)
  local model = model_for(vehicle, context)
  if not model then return nil end
  local f = (context and context.vehicle == vehicle and context.horizon_friction) or model.friction
  return stopping_distance_raw(model.brake, f, math.abs(speed or vehicle.speed or 0))
end

-- The highest speed that can still brake to `target` within `distance`.
local function speed_before_raw(p, f, target, distance)
  if distance <= 0 then return target end
  local needed = stopping_distance_raw(p, f, target) + distance
  local low, high = target, math.max(target, 1)
  while stopping_distance_raw(p, f, high) < needed and high < 64 do high = high * 2 end
  for _ = 1, 32 do
    local middle = (low + high) * 0.5
    if stopping_distance_raw(p, f, middle) < needed then low = middle else high = middle end
  end
  return low
end

local function speed_before(model, target, distance)
  return speed_before_raw(model.brake, model.friction, target, distance)
end

local function turning_speed(model, radius)
  local turn = TAU * model.rotation * RADIUS_SAFETY * radius
  return math.max(MIN_CORNER_SPEED, model.tank and turn or turn * turn)
end

-- Stable ln(1 + x) for small x >= 0.
local function log1p_pos(x)
  if x < 0.01 then
    return x * (1 - x * (0.5 - x * (1 / 3 - x * 0.25)))
  end
  return math.log(1 + x)
end

-- Time to brake from v_start down to v_end under d(v^2)/dt = -2*(p + f*v^2).
local function brake_time_raw(p, f, v_start, v_end)
  if v_start <= v_end then return 0 end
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
  for index = 1, count do
    local piece = segments[index]
    lengths[index] = piece.length or (piece.radius and piece.radius * math.abs(piece.sweep)) or 0
    local cap = piece.radius and turning_speed(model, piece.radius) or math.huge
    if cap > v_max then cap = v_max end
    caps[index] = cap
    local following = segments[index + 1]
    if following and piece.tangent and following.tangent then
      local x, y = piece.tangent.x, piece.tangent.y
      if piece.radius then
        local c, s = math.cos(piece.sweep), math.sin(piece.sweep)
        x, y = x * c - y * s, y * c + x * s
      end
      local angle = math.acos(math.max(-1, math.min(1, x * following.tangent.x + y * following.tangent.y)))
      if angle > .01 then
        cusps[index] = true
        turn_time = turn_time + angle / turn_rate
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
      local v_brake = speed_before_raw(p, f, v_out, length)
      v_in = math.min(cap, v_brake)
      local d_brake = stopping_distance_raw(p, f, v_in) - stopping_distance_raw(p, f, v_out)
      total = total + brake_time_raw(p, f, v_in, v_out)
        + math.max(0, length - d_brake) / math.max(v_in, MIN_CORNER_SPEED)
    else
      local v_brake = speed_before_raw(p, f, v_out, length)
      v_in = math.min(v_in_max, v_brake)
      local d_a_cap = cap < math.huge and accel_distance_raw(a, f, v_in, cap) or math.huge
      local d_b_cap = cap < math.huge
        and math.max(0, stopping_distance_raw(p, f, cap) - stopping_distance_raw(p, f, v_out)) or math.huge
      if cap < math.huge and d_a_cap + d_b_cap <= length then
        local d_cruise = length - d_a_cap - d_b_cap
        total = total + accel_time_raw(a, f, v_in, cap)
          + d_cruise / math.max(cap, MIN_CORNER_SPEED)
          + brake_time_raw(p, f, cap, v_out)
      else
        -- Triangular accelerate-then-brake profile peaking at v_peak <= cap.
        local low = math.max(v_in, v_out)
        local high = cap
        if high == math.huge then
          high = math.max(low, 1)
          while high < 64 do
            local da = accel_distance_raw(a, f, v_in, high)
            local db = math.max(0, stopping_distance_raw(p, f, high) - stopping_distance_raw(p, f, v_out))
            if da + db >= length then break end
            high = high * 2
          end
        end
        for _ = 1, 16 do
          local mid = (low + high) * 0.5
          local da = accel_distance_raw(a, f, v_in, mid)
          local db = math.max(0, stopping_distance_raw(p, f, mid) - stopping_distance_raw(p, f, v_out))
          if da + db < length then low = mid else high = mid end
        end
        local v_peak = (low + high) * 0.5
        total = total + accel_time_raw(a, f, v_in, v_peak) + brake_time_raw(p, f, v_peak, v_out)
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

-- Zero-alloc scalar sampling fallback when Trajectory.sample_scalar is absent.
local function sample_scalar(plan, s)
  if Trajectory.sample_scalar then
    return Trajectory.sample_scalar(plan, s)
  end
  local segments = plan.segments
  local count = #segments
  if count == 0 then
    local p = plan.point
    if p then return p.x, p.y, 0, 0, 0, 0 end
    return 0, 0, 0, 0, 0, 0
  end
  if s < 0 then s = 0 elseif s > plan.total_length then s = plan.total_length end
  local low, high = 1, count
  while low < high do
    local middle = math.floor((low + high) / 2)
    if segments[middle].end_s < s then low = middle + 1 else high = middle end
  end
  local seg = segments[low]
  local span = seg.end_s - seg.start_s
  local t = span > 0 and math.max(0, math.min(1, (s - seg.start_s) / span)) or 0
  local ux, uy = seg.tangent.x, seg.tangent.y
  if seg.kind == "line" then
    return seg.a.x + (seg.b.x - seg.a.x) * t, seg.a.y + (seg.b.y - seg.a.y) * t, ux, uy, 0, low
  end
  local angle = math.abs(seg.sweep) * t
  local sign = seg.sweep > 0 and 1 or -1
  local along = seg.radius * math.sin(angle)
  local half_sin = math.sin(angle * 0.5)
  local across = seg.radius * 2 * half_sin * half_sin * sign
  local px = seg.a.x + ux * along - uy * across
  local py = seg.a.y + uy * along + ux * across
  local cosine, sine = math.cos(angle), math.sin(angle)
  return px, py, ux * cosine - uy * sine * sign, uy * cosine + ux * sine * sign, sign / seg.radius, low
end

-- Zero-alloc 7-scalar projection frame fallback when Trajectory.project_frame is absent.
-- Returns: s, offset, signed_offset, tx, ty, curvature, segment_index
local function project_frame(plan, position, path_index, minimum_s, reference_s)
  if Trajectory.project_frame then
    return Trajectory.project_frame(plan, position, path_index, minimum_s, reference_s)
  end
  local s, offset, segment_index = Trajectory.project(plan, position, path_index, minimum_s, reference_s)
  if segment_index == 0 or #plan.segments == 0 then
    return 0, offset, 0, 0, 0, 0, 0
  end
  local seg = plan.segments[segment_index]
  local span = seg.end_s - seg.start_s
  local t = span > 0 and math.max(0, math.min(1, (s - seg.start_s) / span)) or 0
  local ux, uy = seg.tangent.x, seg.tangent.y
  local px, py, tx, ty, curvature
  if seg.kind == "line" then
    px, py = seg.a.x + (seg.b.x - seg.a.x) * t, seg.a.y + (seg.b.y - seg.a.y) * t
    tx, ty, curvature = ux, uy, 0
  else
    local angle = math.abs(seg.sweep) * t
    local sign = seg.sweep > 0 and 1 or -1
    local along = seg.radius * math.sin(angle)
    local half_sin = math.sin(angle * 0.5)
    local across = seg.radius * 2 * half_sin * half_sin * sign
    px = seg.a.x + ux * along - uy * across
    py = seg.a.y + uy * along + ux * across
    local cosine, sine = math.cos(angle), math.sin(angle)
    tx, ty = ux * cosine - uy * sine * sign, uy * cosine + ux * sine * sign
    curvature = sign / seg.radius
  end
  local signed_offset = tx * (position.y - py) - ty * (position.x - px)
  return s, offset, signed_offset, tx, ty, curvature, segment_index
end

-- Safe tile vehicle_friction_modifier lookup. Falls back to `fallback` (global
-- minimum) if surface/tile/modifier is unavailable, invalid, or unloaded.
local function sample_tile_modifier(surface, x, y, fallback)
  local tile = surface.get_tile(math.floor(x), math.floor(y))
  if not tile or tile.valid == false then return fallback end
  local proto = tile.prototype
  local modifier = proto and proto.vehicle_friction_modifier
  if modifier == nil then modifier = tile.vehicle_friction_modifier end
  if type(modifier) ~= "number" then return fallback end
  if modifier < 0 then return 0 end
  return modifier
end

-- Route-stable vehicle model for trajectory geometry construction. Sampled once
-- from `path` so crossing tile boundaries mid-route never rebuilds geometry.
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
  local r_crit = critical_radius(model.rotation, model.tank, v_max)
  return {
    v_max = v_max,
    r_crit = r_crit,
    brake = model.brake,
    accel = model.accel,
    friction = friction,
    rotation = model.rotation,
    tank = model.tank,
    radius_safety = RADIUS_SAFETY,
    min_corner_speed = MIN_CORNER_SPEED
  }
end

-- Conservative minimum tile friction modifier over [s, s + horizon], plus
-- the vehicle's current tile. Zero allocations, no cross-tick cache.
local function horizon_tile_modifier(surface, geometry, position, s, s_end, fallback)
  local tx0, ty0 = math.floor(position.x), math.floor(position.y)
  local min_mod = sample_tile_modifier(surface, tx0, ty0, fallback)
  if min_mod <= 0 then return 0 end
  local last_tx, last_ty = tx0, ty0
  local function check(x, y)
    local tx, ty = math.floor(x), math.floor(y)
    if tx ~= last_tx or ty ~= last_ty then
      last_tx, last_ty = tx, ty
      local m = sample_tile_modifier(surface, tx, ty, fallback)
      if m < min_mod then min_mod = m end
    end
  end
  local px, py = sample_scalar(geometry, s)
  check(px, py)
  if min_mod <= 0 or s_end <= s then return min_mod end
  -- Dense 1-tile stride for the first 32 tiles, adaptive <= 64 samples beyond.
  local dense_end = math.min(s_end, s + 32)
  local cursor = s + 1
  while cursor < dense_end do
    px, py = sample_scalar(geometry, cursor)
    check(px, py)
    if min_mod <= 0 then return 0 end
    cursor = cursor + 1
  end
  px, py = sample_scalar(geometry, dense_end)
  check(px, py)
  if min_mod <= 0 then return 0 end
  if s_end > dense_end then
    local span = s_end - dense_end
    local steps = math.min(64, math.max(1, math.ceil(span)))
    local stride = span / steps
    for i = 1, steps do
      px, py = sample_scalar(geometry, dense_end + i * stride)
      check(px, py)
      if min_mod <= 0 then return 0 end
    end
  end
  return min_mod
end

-- Backward braking pass over [s + step + REACTION_TILES, s_end] using the
-- conservative local terrain friction `f_horizon`, handing off cleanly to
-- global-min `plan.limits` beyond `s_end`.
local function horizon_speed_limit(plan, segment_index, s, step, f_horizon, s_end)
  local geometry = plan.geometry
  local segments = geometry.segments
  local count = #segments
  local brake = plan.model.brake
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
    local cap = piece.radius and turning_speed(plan.model, piece.radius) or math.huge
    if hi_s > lo_s then
      if cap <= v_curr or (cap < math.huge
          and stopping_distance_raw(brake, f_horizon, cap) + 1e-9
            < stopping_distance_raw(brake, f_horizon, v_curr) + (hi_s - lo_s)) then
        v_curr = cap
      else
        v_curr = math.min(cap, speed_before_raw(brake, f_horizon, v_curr, hi_s - lo_s))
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

local function profile(path, vehicle, clearance, context, owner)
  if owner and owner.path ~= path then owner = nil end
  local reference = owner and owner.vehicle_reference
  local cached = profiles[path]
  local same_shape = cached and cached.vehicle == vehicle.name and cached.clearance == clearance
    and cached.reference == reference and cached.owned == (owner ~= nil)
  -- Fuel and exoskeleton power change braking and a tank's turning rate,
  -- not the route.
  local model = model_for(vehicle, context)
  if not model then return nil end
  same_shape = same_shape and cached.model.shape == model.shape
  if same_shape and cached.model.friction == model.friction and cached.model.rotation == model.rotation
      and cached.model.brake == model.brake and cached.model.accel == model.accel then
    return cached
  end
  local available, tracking, geometry, geometry_clearance
  -- A committed reference is saved with its goal, so GC, reloads and joining
  -- peers cannot choose another curve. Live fuel/power still replans speeds.
  local committed = reference and reference.revision == Trajectory.REVISION
    and reference.vehicle == vehicle.name and reference.padding == model.shape.padding
    and reference.request_clearance == clearance and same_route(reference.path, path)
  if same_shape and (not owner or committed
      or (cached.model.brake == model.brake and cached.model.rotation == model.rotation
        and cached.model.accel == model.accel)) then
    available, tracking, geometry = cached.available, cached.tracking_reserve, cached.geometry
    geometry_clearance = cached.geometry_clearance
  else
    -- A rotated rectangle can extend farther sideways than the box supplied to
    -- the pathfinder. Reserve that difference, then some space for tracking.
    available = math.max(0, (clearance or 0) - model.shape.padding)
    tracking = math.min(0.4, available * 0.25)
    geometry_clearance = available - tracking
    local route_model
    if committed and reference.clearance <= geometry_clearance then
      geometry, geometry_clearance = reference.geometry, reference.clearance
    else
      -- Model-dependent selection needs a serializable owner. Unowned/large
      -- helper routes keep purely geometric construction, independent of caches.
      local opts
      if owner and #path <= 1024 then
        route_model = route_model_for(vehicle, path, model)
        opts = setmetatable({
          target_radius = route_model.r_crit,
          v_max = route_model.v_max,
          model = route_model,
          score = function(pieces) return travel_time(route_model, pieces) end
        }, OPTS_MT)
      end
      geometry = Trajectory.build(path, geometry_clearance, nil, opts)
    end
    -- Changing a margin on this same raw path cannot invalidate a reference
    -- already certified with less allowance. Keep it if the new route ranks
    -- worse; no second build or wider safety assumptions are needed.
    if reference and reference.revision == Trajectory.REVISION and reference.vehicle == vehicle.name
        and reference.padding == model.shape.padding and reference.clearance <= geometry_clearance
        and #geometry.segments <= 128 and same_route(reference.path, path) then
      local rank_model = route_model or route_model_for(vehicle, path, model)
      if travel_time(rank_model, reference.geometry.segments) <= travel_time(rank_model, geometry.segments) then
        geometry, geometry_clearance = reference.geometry, reference.clearance
      end
    end
  end
  local segments, count = geometry.segments, #geometry.segments
  local limits = {}
  local cusps
  limits[count + 1] = 0
  for index = count, 1, -1 do
    local segment = segments[index]
    local cap = segment.radius and turning_speed(model, segment.radius) or math.huge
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
      if heading_change(ix, iy, ox, oy) > 0.01 then
        limits[index + 1] = math.min(limits[index + 1], MIN_CORNER_SPEED)
        cusps = cusps or {}
        cusps[index] = true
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
    reference = reference, owned = owner ~= nil,
    geometry_clearance = geometry_clearance,
    model = model, limits = limits, cusps = cusps, available = available, tracking_reserve = tracking,
    geometry = geometry, smooth = available > 0,
    corridor = available > 0 and available or MIN_PLANNING_CLEARANCE,
    tracking = available > 0 and tracking or MIN_PLANNING_CLEARANCE}
  profiles[path] = cached
  return cached
end

local function commit_reference(owner, path, plan)
  if plan.committed or not owner or owner.path ~= path then return end
  local old = owner.vehicle_reference
  if #path <= 1024 and #plan.geometry.segments <= 128 then
    if not old or old.path ~= path or old.geometry ~= plan.geometry or old.request_clearance ~= plan.clearance
        or old.revision ~= Trajectory.REVISION or old.padding ~= plan.model.shape.padding or old.vehicle ~= plan.vehicle then
      owner.vehicle_reference = {path = path, geometry = plan.geometry, clearance = plan.geometry_clearance,
        request_clearance = plan.clearance, padding = plan.model.shape.padding,
        vehicle = plan.vehicle, revision = Trajectory.REVISION}
    end
  else owner.vehicle_reference = nil end
  plan.reference = owner.vehicle_reference
  plan.committed = true
end

-- Highest speed for the vehicle now, forwards or in reverse, or nil when its
-- prototype does not describe braking and turning.
---@param vehicle LuaEntity
---@param path PathfinderWaypoint[]
---@param index integer current waypoint
---@param clearance? number
---@param step number distance travelled before the next update
---@return number?
function VehicleSpeed.control(vehicle, path, index, clearance, step, state, context)
  if not path or #path == 0 then return nil end
  local owner = state and state.goals and state.goals[1]
  local plan = profile(path, vehicle, clearance, context, owner)
  if not plan then return nil end
  commit_reference(owner, path, plan)
  index = math.max(1, math.min(index, #path))
  local position, geometry = vehicle.position, plan.geometry
  local history = state and state.vehicle_trajectory
  local reference_s = history and history.revision == Trajectory.REVISION
    and history.path == path and history.entity == vehicle and history.s or nil
  -- Explicit waypoint steering has already accepted every node before index.
  -- The vehicle body may reach a corner before its centre does; do not keep
  -- braking for that old corner after steering has moved to the next leg.
  local minimum_s = not plan.smooth and geometry.waypoint_s[math.max(1, index - 1)] or nil
  if minimum_s and index > 1 then minimum_s = math.min(geometry.total_length, minimum_s + 0.000001) end
  local s, offset, signed_offset, tx, ty, curvature_now, segment_index =
    project_frame(geometry, position, index, minimum_s, reference_s)
  if not reference_s and plan.smooth then
    -- A first proximity scan can already be several raw nodes ahead. Compare
    -- the start too, instead of mistaking the current line for off-route ground.
    local start_s, start_offset, start_signed, start_tx, start_ty, start_curv, start_index =
      project_frame(geometry, position, 1)
    if start_offset < offset then
      s, offset, signed_offset, tx, ty, curvature_now, segment_index =
        start_s, start_offset, start_signed, start_tx, start_ty, start_curv, start_index
    end
  end
  if state then
    local progress = history or {}
    progress.path, progress.entity, progress.s, progress.revision = path, vehicle, s, Trajectory.REVISION
    state.vehicle_trajectory = progress
  end
  local reached, advances = index, 0
  if plan.smooth and offset <= plan.tracking then
    while reached < #path and advances < 16 and geometry.waypoint_s[reached] <= s do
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

  -- Horizon-bounded local terrain friction pass. Uses conservative minimum
  -- friction across [s, s + horizon]; falls back cleanly to global-min profile
  -- when surface.get_tile is unavailable or friction matches global min.
  local model = plan.model
  local f_horizon = model.friction
  local limit
  local surface = vehicle.surface
  if segment and model.friction_base > FRICTION_EPS
      and surface and surface.valid ~= false and surface.get_tile then
    local global_min = tile_friction()
    local mod_here = sample_tile_modifier(surface, position.x, position.y, global_min)
    local f_here = model.friction_base * terrain_multiplier(model.shape, mod_here)
    local local_v_max = max_speed_for(model.accel, f_here)
    local v_probe = math.max(abs_speed, local_v_max < math.huge and math.min(local_v_max, 2.0) or 1.5)
    local d_stop_probe = math.max(
      stopping_distance_raw(model.brake, f_here, v_probe),
      stopping_distance_raw(model.brake, model.friction, abs_speed)
    )
    local horizon = d_stop_probe + step + REACTION_TILES + 2
    local s_end = math.min(geometry.total_length, s + horizon)
    local min_mod = horizon_tile_modifier(surface, geometry, position, s, s_end, global_min)
    f_horizon = model.friction_base * terrain_multiplier(model.shape, min_mod)
    -- If local tiles are slipperier than global_min (e.g. modded/injected ice),
    -- extend the scan once to cover the longer stopping distance.
    if f_horizon < model.friction - FRICTION_EPS and s_end < geometry.total_length then
      local extended_stop = stopping_distance_raw(model.brake, f_horizon, v_probe)
      local s_ext = math.min(geometry.total_length, s + extended_stop + step + REACTION_TILES + 2)
      if s_ext > s_end then
        local ext_mod = horizon_tile_modifier(surface, geometry, position, s_end, s_ext, global_min)
        if ext_mod < min_mod then
          min_mod = ext_mod
          f_horizon = model.friction_base * terrain_multiplier(model.shape, min_mod)
        end
        s_end = s_ext
      end
    end
    if math.abs(f_horizon - model.friction) > FRICTION_EPS then
      limit = horizon_speed_limit(plan, segment_index, s, step, f_horizon, s_end)
    end
  end
  if not limit then
    limit = speed_before(model, cap, distance - step - REACTION_TILES)
    if segment and segment.radius then limit = math.min(limit, turning_speed(model, segment.radius)) end
  end

  local lookahead = math.max(0.8, abs_speed * 6, offset * 2)
  if segment and segment.radius and offset <= plan.tracking then
    lookahead = math.min(lookahead, math.max(0.8, segment.radius * 0.6))
  end
  local target_x, target_y, _, _, curvature = sample_scalar(geometry, s + lookahead)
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

  local room = plan.corridor - path_offset(path, geometry.path_distances,
    Trajectory.source_distance(geometry, s), position)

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
  end

  if room <= 0 then
    if context and context.vehicle == vehicle then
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
  local step = model.brake / speed + friction * speed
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

return VehicleSpeed
