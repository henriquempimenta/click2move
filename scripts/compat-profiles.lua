--[[
  Click2Move - Mod Compatibility Profiles (Remote Interface)
  Declarative vehicle and tile compatibility profiles registered by external
  mods via `remote.call("click2move", ...)`. All inputs are strictly validated
  and deep-copied into plain data stored in `storage`; invalid profiles are
  rejected so Click2Move falls back to its conservative default model.
]]

local CompatProfiles = {}

local MAX_FRICTION_MULTIPLIER = 100
local MAX_SPEED_LIMIT = 64
local MAX_DECELERATION = 16
local MAX_ROTATION_SPEED = 1
local MAX_DRIFT_POSITION = 1
local MAX_DRIFT_SPEED = 0.1
local MAX_DRIFT_TICKS = 600

-- Bound to storage.c2m_compat_profiles on init/load.
local store
local change_handler
local has_tile_limits_cache
local min_tile_speed_limit_cache

function CompatProfiles.set_change_handler(handler)
  change_handler = handler
end

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function is_plain_table(v)
  return type(v) == "table" and getmetatable(v) == nil
end

local function current_factorio_line()
  local ok, mods = pcall(function() return script and script.active_mods end)
  local base = ok and type(mods) == "table" and mods.base
  if type(base) == "string" then
    local major, minor = base:match("^(%d+)%.(%d+)")
    if major and minor then return major .. "." .. minor end
  end
  return nil
end

local function parse_factorio_lines(value)
  if value == nil then return true, nil end
  local lines = {}
  if type(value) == "string" then
    if not value:match("^%d+%.%d+$") then return false, "invalid-factorio-line" end
    lines[1] = value
  elseif is_plain_table(value) then
    local count = 0
    for k, item in pairs(value) do
      if type(k) ~= "number" or k < 1 or k ~= math.floor(k) or type(item) ~= "string"
          or not item:match("^%d+%.%d+$") then
        return false, "invalid-factorio-line"
      end
      count = count + 1
      lines[count] = item
    end
    if count == 0 then return false, "invalid-factorio-line" end
    table.sort(lines)
  else
    return false, "invalid-factorio-line"
  end
  return true, lines
end

local function line_matches(lines, active_line)
  if not lines then return true end
  if not active_line then return true end
  for _, line in ipairs(lines) do
    if line == active_line then return true end
  end
  return false
end

local function recompute_flags()
  has_tile_limits_cache = false
  min_tile_speed_limit_cache = nil
  if store and store.tiles then
    for _, profile in pairs(store.tiles) do
      if profile.speed_limit ~= nil then
        has_tile_limits_cache = true
        if not min_tile_speed_limit_cache or profile.speed_limit < min_tile_speed_limit_cache then
          min_tile_speed_limit_cache = profile.speed_limit
        end
      end
    end
  end
end

local function notify_changed()
  recompute_flags()
  if change_handler then change_handler() end
end

local function ensure_store()
  if not store then
    if storage then
      storage.c2m_compat_profiles = storage.c2m_compat_profiles or {vehicles = {}, tiles = {}}
      storage.c2m_compat_profiles.vehicles = storage.c2m_compat_profiles.vehicles or {}
      storage.c2m_compat_profiles.tiles = storage.c2m_compat_profiles.tiles or {}
      store = storage.c2m_compat_profiles
    else
      store = {vehicles = {}, tiles = {}}
    end
  end
  return store
end

function CompatProfiles.init()
  storage.c2m_compat_profiles = storage.c2m_compat_profiles or {vehicles = {}, tiles = {}}
  storage.c2m_compat_profiles.vehicles = storage.c2m_compat_profiles.vehicles or {}
  storage.c2m_compat_profiles.tiles = storage.c2m_compat_profiles.tiles or {}
  store = storage.c2m_compat_profiles
  recompute_flags()
end

-- on_load may read storage, must never mutate it.
function CompatProfiles.load()
  store = storage and storage.c2m_compat_profiles or nil
  recompute_flags()
end

local function copy_vehicle_profile(p)
  if not p then return nil end
  local out = {
    prototype = p.prototype,
    safe_deceleration = p.safe_deceleration,
    rotation_speed = p.rotation_speed,
    tank_driving = p.tank_driving,
    speed_limit = p.speed_limit,
    scripted_movement = p.scripted_movement,
    drift_speed_tolerance = p.drift_speed_tolerance,
    drift_position_tolerance = p.drift_position_tolerance,
    drift_stationary_ticks = p.drift_stationary_ticks
  }
  if p.factorio_lines then
    out.factorio_lines = {}
    for i, line in ipairs(p.factorio_lines) do out.factorio_lines[i] = line end
  end
  return out
end

local function copy_tile_profile(p)
  if not p then return nil end
  local out = {
    tile = p.tile,
    friction_multiplier = p.friction_multiplier,
    speed_limit = p.speed_limit
  }
  if p.factorio_lines then
    out.factorio_lines = {}
    for i, line in ipairs(p.factorio_lines) do out.factorio_lines[i] = line end
  end
  return out
end

-- Validate and register a declarative vehicle profile.
-- Accepted fields (plain data only, no functions/userdata):
--   prototype (or name): string (required)
--   factorio_line (or factorio_lines): "2.0" | "2.1" | {"2.0", "2.1"} (optional)
--   safe_deceleration: number > 0 (tiles/tick^2, optional)
--   rotation_speed: number > 0 (turns/tick, optional)
--   tank_driving: boolean (optional)
--   drift_tolerance: number >= 0 (position tiles) OR
--                    {speed = number >= 0, position = number > 0, stationary_ticks = integer >= 1} (optional)
--   speed_limit: number > 0 (tiles/tick, optional)
--   scripted_movement: boolean (optional)
---@param spec table
---@return boolean ok, string? reason
function CompatProfiles.register_vehicle_profile(spec)
  if not is_plain_table(spec) then return false, "invalid-profile" end
  for _, v in pairs(spec) do
    local t = type(v)
    if t == "function" or t == "userdata" or t == "thread" then
      return false, "non-declarative-value"
    end
  end
  local name = spec.prototype
  if name == nil then name = spec.name end
  if type(name) ~= "string" or name == "" then return false, "invalid-prototype" end

  local raw_line = spec.factorio_line
  if raw_line == nil then raw_line = spec.factorio_lines end
  local line_ok, lines = parse_factorio_lines(raw_line)
  if not line_ok then return false, lines end
  if not line_matches(lines, current_factorio_line()) then
    return false, "unsupported-factorio-line"
  end

  local safe_decel = spec.safe_deceleration
  if safe_decel ~= nil then
    if not is_finite_number(safe_decel) or safe_decel <= 0 or safe_decel > MAX_DECELERATION then
      return false, "invalid-safe-deceleration"
    end
  end

  local rot_speed = spec.rotation_speed
  if rot_speed ~= nil then
    if not is_finite_number(rot_speed) or rot_speed <= 0 or rot_speed > MAX_ROTATION_SPEED then
      return false, "invalid-rotation-speed"
    end
  end

  local tank_driving = spec.tank_driving
  if tank_driving ~= nil and type(tank_driving) ~= "boolean" then
    return false, "invalid-tank-driving"
  end

  local speed_limit = spec.speed_limit
  if speed_limit ~= nil then
    if not is_finite_number(speed_limit) or speed_limit <= 0 or speed_limit > MAX_SPEED_LIMIT then
      return false, "invalid-speed-limit"
    end
  end

  local scripted = spec.scripted_movement
  if scripted ~= nil and type(scripted) ~= "boolean" then
    return false, "invalid-scripted-movement"
  end

  local drift_speed, drift_pos, drift_ticks
  local drift = spec.drift_tolerance
  if drift ~= nil then
    if is_finite_number(drift) then
      if drift < 0 or drift > MAX_DRIFT_POSITION then return false, "invalid-drift-tolerance" end
      if drift == 0 then
        drift_speed, drift_pos, drift_ticks = 0, 0.0001, 10
      else
        drift_speed, drift_pos, drift_ticks = 0.001, drift, 120
      end
    elseif is_plain_table(drift) then
      for _, v in pairs(drift) do
        if type(v) ~= "number" or not is_finite_number(v) then
          return false, "invalid-drift-tolerance"
        end
      end
      local s = drift.speed ~= nil and drift.speed or 0.001
      local p = drift.position
      local t = drift.stationary_ticks ~= nil and drift.stationary_ticks or 120
      if not is_finite_number(s) or s < 0 or s > MAX_DRIFT_SPEED
          or not is_finite_number(p) or p <= 0 or p > MAX_DRIFT_POSITION
          or not is_finite_number(t) or t < 1 or t > MAX_DRIFT_TICKS or t ~= math.floor(t) then
        return false, "invalid-drift-tolerance"
      end
      drift_speed, drift_pos, drift_ticks = s, p, t
    else
      return false, "invalid-drift-tolerance"
    end
  elseif scripted then
    drift_speed, drift_pos, drift_ticks = 0.001, 1 / 64, 120
  end

  if safe_decel == nil and rot_speed == nil and speed_limit == nil
      and scripted == nil and drift == nil and tank_driving == nil then
    return false, "empty-profile"
  end

  local s = ensure_store()
  s.vehicles[name] = {
    prototype = name,
    factorio_lines = lines,
    safe_deceleration = safe_decel,
    rotation_speed = rot_speed,
    tank_driving = tank_driving,
    speed_limit = speed_limit,
    scripted_movement = scripted,
    drift_speed_tolerance = drift_speed,
    drift_position_tolerance = drift_pos,
    drift_stationary_ticks = drift_ticks
  }
  notify_changed()
  return true
end

-- Validate and register a declarative tile profile.
-- Accepted fields (plain data only):
--   tile (or name): string (required)
--   factorio_line (or factorio_lines): "2.0" | "2.1" | {"2.0", "2.1"} (optional)
--   friction_modifier (or friction_multiplier / grip_multiplier): number >= 0 (optional)
--   speed_limit: number > 0 (tiles/tick, optional)
---@param spec table
---@return boolean ok, string? reason
function CompatProfiles.register_tile_profile(spec)
  if not is_plain_table(spec) then return false, "invalid-profile" end
  for _, v in pairs(spec) do
    local t = type(v)
    if t == "function" or t == "userdata" or t == "thread" then
      return false, "non-declarative-value"
    end
  end
  local name = spec.tile
  if name == nil then name = spec.name end
  if type(name) ~= "string" or name == "" then return false, "invalid-tile" end

  local raw_line = spec.factorio_line
  if raw_line == nil then raw_line = spec.factorio_lines end
  local line_ok, lines = parse_factorio_lines(raw_line)
  if not line_ok then return false, lines end
  if not line_matches(lines, current_factorio_line()) then
    return false, "unsupported-factorio-line"
  end

  local friction = spec.friction_modifier
  if friction == nil then friction = spec.friction_multiplier end
  if friction == nil then friction = spec.grip_multiplier end
  if friction ~= nil then
    if not is_finite_number(friction) or friction < 0 or friction > MAX_FRICTION_MULTIPLIER then
      return false, "invalid-friction-multiplier"
    end
  end

  local speed_limit = spec.speed_limit
  if speed_limit ~= nil then
    if not is_finite_number(speed_limit) or speed_limit <= 0 or speed_limit > MAX_SPEED_LIMIT then
      return false, "invalid-speed-limit"
    end
  end

  if friction == nil and speed_limit == nil then
    return false, "empty-profile"
  end

  local s = ensure_store()
  s.tiles[name] = {
    tile = name,
    factorio_lines = lines,
    friction_multiplier = friction,
    speed_limit = speed_limit
  }
  notify_changed()
  return true
end

function CompatProfiles.unregister_vehicle_profile(name)
  if type(name) ~= "string" or not store or not store.vehicles then return false end
  if store.vehicles[name] == nil then return false end
  store.vehicles[name] = nil
  notify_changed()
  return true
end

function CompatProfiles.unregister_tile_profile(name)
  if type(name) ~= "string" or not store or not store.tiles then return false end
  if store.tiles[name] == nil then return false end
  store.tiles[name] = nil
  notify_changed()
  return true
end

-- Prune profiles incompatible with the active Factorio line or removed
-- prototypes (when prototype tables are loaded) and rebuild derived caches.
function CompatProfiles.invalidate_profiles()
  local s = ensure_store()
  local active_line = current_factorio_line()
  local entity_protos = prototypes and prototypes.entity
  local tile_protos = prototypes and prototypes.tile
  local had_any = next(s.vehicles) ~= nil or next(s.tiles) ~= nil
  for name, profile in pairs(s.vehicles) do
    if not line_matches(profile.factorio_lines, active_line)
        or (entity_protos and entity_protos[name] == nil) then
      s.vehicles[name] = nil
    end
  end
  for name, profile in pairs(s.tiles) do
    if not line_matches(profile.factorio_lines, active_line)
        or (tile_protos and tile_protos[name] == nil) then
      s.tiles[name] = nil
    end
  end
  recompute_flags()
  if change_handler then change_handler(had_any) end
end

-- Internal zero-copy read accessors for hot-path runtime modules.
function CompatProfiles.get_vehicle_profile_raw(name)
  if not name or not store or not store.vehicles then return nil end
  return store.vehicles[name]
end

function CompatProfiles.get_tile_profile_raw(name)
  if not name or not store or not store.tiles then return nil end
  return store.tiles[name]
end

function CompatProfiles.get_tile_profiles_raw()
  return store and store.tiles or nil
end

function CompatProfiles.has_tile_speed_limits()
  return has_tile_limits_cache == true
end

function CompatProfiles.min_tile_speed_limit()
  return min_tile_speed_limit_cache
end

-- Defensive public copies returned over the remote interface.
function CompatProfiles.get_vehicle_profile(name)
  if type(name) ~= "string" then return nil end
  return copy_vehicle_profile(CompatProfiles.get_vehicle_profile_raw(name))
end

function CompatProfiles.get_tile_profile(name)
  if type(name) ~= "string" then return nil end
  return copy_tile_profile(CompatProfiles.get_tile_profile_raw(name))
end

function CompatProfiles.register_remote_interface()
  if not remote or not remote.add_interface then return end
  if remote.interfaces and remote.interfaces["click2move"] then return end
  remote.add_interface("click2move", {
    register_vehicle_profile = CompatProfiles.register_vehicle_profile,
    register_tile_profile = CompatProfiles.register_tile_profile,
    unregister_vehicle_profile = CompatProfiles.unregister_vehicle_profile,
    unregister_tile_profile = CompatProfiles.unregister_tile_profile,
    get_vehicle_profile = CompatProfiles.get_vehicle_profile,
    get_tile_profile = CompatProfiles.get_tile_profile,
    invalidate_profiles = CompatProfiles.invalidate_profiles
  })
end

return CompatProfiles
