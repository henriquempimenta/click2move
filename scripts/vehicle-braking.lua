local Util = require("scripts/util")
local CompatProfiles = require("scripts/compat-profiles")

local VehicleBraking = {}

---@class VehicleStopState
---@field position MapPosition fixed anchor for the current stationary window
---@field tick uint32
---@field stationary_ticks uint32
---@field speed? number
---@field started_tick? uint32 used to bound repath recovery

local hovercrafts = {
  ["hovercraft"] = true,
  ["missile-hovercraft"] = true,
  ["electric-hovercraft"] = true,
  ["laser-hovercraft"] = true
}

-- Hovercrafts and scripted/drifting modded vehicles keep a drift velocity of
-- their own outside vehicle.speed, so native braking cannot predict their stop.
---@param vehicle LuaEntity
---@return boolean
function VehicleBraking.drifts(vehicle)
  local profile = CompatProfiles.get_vehicle_profile_raw(vehicle.name)
  if profile then
    if profile.scripted_movement ~= nil then return profile.scripted_movement end
    if profile.drift_position_tolerance ~= nil then return profile.drift_position_tolerance > 0.0001 end
  end
  return hovercrafts[vehicle.name] == true
end

-- Returns the speed/position tolerances and observation time for a stopped
-- vehicle. Registered compatibility profiles take precedence over built-ins.
-- Hovercrafts' New mode has sub-tile jitter even with no control input.
---@param vehicle LuaEntity
---@return number speed_tolerance, number position_tolerance, integer stationary_ticks
function VehicleBraking.stop_tolerances(vehicle)
  local profile = CompatProfiles.get_vehicle_profile_raw(vehicle.name)
  if profile and profile.drift_position_tolerance ~= nil then
    return profile.drift_speed_tolerance or 0, profile.drift_position_tolerance, profile.drift_stationary_ticks or 10
  end
  local drift_setting = hovercrafts[vehicle.name] and settings.startup["hovercraft-drifting"]
  if drift_setting and drift_setting.value == "new" then
    -- Quantized virtual friction can move a few position quanta during the
    -- observation window, especially on laser models. Tolerate fewer than four quanta;
    -- the fixed anchor still rejects sustained drift over the whole window.
    return 0.001, 1 / 64, 120
  end
  return 0, 0.0001, 10
end

---@param vehicle LuaEntity
---@param previous_speed? number
---@return number speed_tolerance, number position_tolerance, integer stationary_ticks
function VehicleBraking.apply(vehicle, previous_speed)
  local speed_tolerance, position_tolerance, stationary_ticks = VehicleBraking.stop_tolerances(vehicle)
  local acceleration = defines.riding.acceleration.braking
  local crossed_zero = previous_speed and vehicle.speed * previous_speed < 0
  if speed_tolerance > 0 and (math.abs(vehicle.speed) <= speed_tolerance or crossed_zero) then
    -- Hovercrafts 2.1.4 applies reverse thrust while braking, including at rest.
    -- A braking impulse can cross zero without ever reporting zero (especially
    -- on electric models). End that impulse and let drift friction settle.
    -- Setting speed to zero also lets Hovercrafts clear its remembered drift.
    acceleration = defines.riding.acceleration.nothing
    vehicle.speed = 0
  end
  vehicle.riding_state = {direction = defines.riding.direction.straight, acceleration = acceleration}
  return speed_tolerance, position_tolerance, stationary_ticks
end

---@param vehicle LuaEntity
---@return VehicleStopState
function VehicleBraking.begin_settle(vehicle)
  local position = vehicle.position
  return {position = {x = position.x, y = position.y}, tick = game.tick, stationary_ticks = 0}
end

-- Apply straight braking and wait for both native speed and scripted motion.
-- The caller keeps the observation in storage across updates and save/load.
---@param vehicle LuaEntity
---@param state VehicleStopState
---@return boolean settled
function VehicleBraking.settle(vehicle, state)
  local speed = vehicle.speed
  local speed_tolerance, position_tolerance, stationary_ticks = VehicleBraking.apply(vehicle, state.speed)
  state.speed = speed

  local position = vehicle.position
  if math.abs(vehicle.speed) <= speed_tolerance
      and Util.distance_sq(position, state.position) < position_tolerance ^ 2 then
    state.stationary_ticks = state.stationary_ticks + (game.tick - state.tick)
  else
    state.stationary_ticks = 0
    -- Keep a fixed anchor during the observation window so that slow,
    -- continuous drift cannot look stationary just because each step is small.
    state.position = {x = position.x, y = position.y}
  end
  state.tick = game.tick
  return state.stationary_ticks >= stationary_ticks
end

return VehicleBraking
