--[[
  Click2Move - Pathfinding
  Path request creation, dispatching, and response handling.
]]

local Util = require("scripts/util")
local Config = require("scripts/config")
local PlayerData = require("scripts/player-data")
local Navigation = require("scripts/navigation")
local Rendering = require("scripts/rendering")
local GUI = require("scripts/gui")

local Pathfinding = {}

-- Build path request parameters
---@param player LuaPlayer
---@param start_pos MapPosition
---@param goal MapPosition
---@param no_cache? boolean Bypass Factorio's pathfinder cache (used after world changes)
---@return LuaSurface.request_path_param | nil, number? clearance the margin adds around the path
function Pathfinding.create_path_request_params(player, start_pos, goal, no_cache)
  local data = PlayerData.get_all()[player.index]
  local entity_to_move = data and data.move_entity or player.vehicle or player.character
  if not entity_to_move then return nil end

  local config = Config.get(player.index)
  local is_vehicle_path = entity_to_move.type ~= "character"
  local bounding_box = entity_to_move.prototype and entity_to_move.prototype.collision_box or {{-0.2,-0.2},{0.2,0.2}}
  ---@type number
  local margin = 0
  if is_vehicle_path then
    margin = config.vehicle_path_margin
  else
    margin = config.character_margin
  end

  if bounding_box.left_top and bounding_box.right_bottom then
    bounding_box = {
      left_top = { x = bounding_box.left_top.x - margin, y = bounding_box.left_top.y - margin },
      right_bottom = { x = bounding_box.right_bottom.x + margin, y = bounding_box.right_bottom.y + margin }
    }
  else
    bounding_box = {
      left_top = { x = -margin, y = -margin },
      right_bottom = { x = margin, y = margin }
    }
  end

  local collision_mask = (entity_to_move.prototype and entity_to_move.prototype.collision_mask) and entity_to_move.prototype.collision_mask or {}
  return {
    bounding_box = bounding_box,
    collision_mask = collision_mask,
    start = start_pos,
    goal = goal,
    pathfind_flags = {
      allow_destroy_friendly_entities = false,
      cache = is_vehicle_path and not no_cache,
      prefer_straight_paths = is_vehicle_path and config.vehicle_prefer_straight_paths,
    },
    -- Neutral is friendly to every force, so the pathfinder treats natural
    -- obstacles and other forces' buildings as obstacles to go around.
    force = "neutral",
    entity_to_ignore = entity_to_move
  }, margin
end

local function needs_destruction(path)
  for _, waypoint in ipairs(path) do
    if waypoint.needs_destroy_to_reach then return true end
  end
  return false
end

-- Only a small prefix is prefetched. Completion and queue edits refill it.
Pathfinding.PREFETCH_GOALS = 3
local requests, retries, next_retry_tick
local route_change_handler

function Pathfinding.set_route_change_handler(handler)
  route_change_handler = handler
end

local function notify_route_changed(player_index, data)
  if route_change_handler then route_change_handler(player_index, data) end
end

function Pathfinding.init()
  storage.c2m_path_requests = storage.c2m_path_requests or {}
  storage.c2m_path_retries = storage.c2m_path_retries or {}
  Pathfinding.load()
end

function Pathfinding.load()
  requests = storage.c2m_path_requests
  retries = storage.c2m_path_retries
  next_retry_tick = storage.c2m_next_retry_tick
end

local function ensure_state()
  if not requests or not retries then Pathfinding.init() end
end

local function notify_changed()
  if PlayerData.notify_changed then PlayerData.notify_changed() end
end

local function recalculate_retry_deadline()
  next_retry_tick = nil
  for _, retry in pairs(retries) do
    if not next_retry_tick or retry.tick < next_retry_tick then next_retry_tick = retry.tick end
  end
  storage.c2m_next_retry_tick = next_retry_tick
end

local BG_REPATH_COOLDOWN = 30
local MAX_BG_RETRIES = 2

local function schedule_retry(player_index, data, tick)
  local retry = retries[player_index]
  if not retry or retry.data ~= data or tick < retry.tick then
    retries[player_index] = {data = data, tick = tick}
  end
  if not next_retry_tick or tick < next_retry_tick then
    next_retry_tick = tick
    storage.c2m_next_retry_tick = tick
  end
end

function Pathfinding.cancel_player(player_index, data)
  ensure_state()
  for _, goal in ipairs(data and data.goals or {}) do
    if goal.path_id then requests[goal.path_id] = nil end
    if goal.bg_path_id then requests[goal.bg_path_id] = nil end
    goal.path_id = nil
    goal.bg_path_id = nil
    goal.bg_dirty = nil
    goal.bg_retry_at = nil
    goal.bg_retry_count = nil
    goal.bg_last_tick = nil
    goal.retry_at = nil
  end
  retries[player_index] = nil
  recalculate_retry_deadline()
  notify_route_changed(player_index, nil)
end

function Pathfinding.cancel_background_repath(goal)
  ensure_state()
  if goal then
    if goal.bg_path_id then
      requests[goal.bg_path_id] = nil
      goal.bg_path_id = nil
    end
    goal.bg_dirty = nil
    goal.bg_retry_at = nil
  end
end

function Pathfinding.invalidate_goal(player_index, goal_index)
  ensure_state()
  local data = PlayerData.get_all()[player_index]
  local goal = data and data.goals[goal_index or 1]
  if not goal then return end
  if (goal_index or 1) == 1 then PlayerData.stop_input(data.move_entity, data) end
  if goal.path_id then requests[goal.path_id] = nil end
  if goal.bg_path_id then requests[goal.bg_path_id] = nil end
  goal.path_generation = (goal.path_generation or 0) + 1
  goal.path, goal.path_id, goal.bg_path_id, goal.retry_at, goal.path_clearance = nil, nil, nil, nil, nil
  goal.bg_dirty, goal.bg_retry_at, goal.bg_retry_count, goal.bg_last_tick = nil, nil, nil, nil
  goal.vehicle_reference = nil
  data.paths_dirty = true
  Rendering.clear_goal(goal)
  -- A revoked leg must not leave a stale retry wake-up behind. Other prefetched
  -- legs can still have independent deadlines, so retain their earliest one.
  if retries[player_index] then
    local earliest
    for index = 1, math.min(#data.goals, Pathfinding.PREFETCH_GOALS) do
      local g = data.goals[index]
      local deadline = g.retry_at
      if g.bg_retry_at and (not deadline or g.bg_retry_at < deadline) then deadline = g.bg_retry_at end
      if deadline and (not earliest or deadline < earliest) then earliest = deadline end
    end
    retries[player_index] = earliest and {data = data, tick = earliest} or nil
    recalculate_retry_deadline()
  end
  notify_route_changed(player_index, data)
end

-- Failed legs change the successor's starting position. Completed legs do not.
function Pathfinding.remove_goal(player_index, goal_index, completed)
  ensure_state()
  local data = PlayerData.get_all()[player_index]
  local goal = data and data.goals[goal_index]
  if not goal then return false end
  if goal.path_id then requests[goal.path_id] = nil end
  if goal.bg_path_id then requests[goal.bg_path_id] = nil end
  Rendering.clear_goal(goal)
  table.remove(data.goals, goal_index)
  if goal_index == 1 then
    if not completed then PlayerData.stop_input(data.move_entity, data) end
    PlayerData.reset_movement_state(data, true)
  end
  if not completed then Pathfinding.invalidate_goal(player_index, goal_index) end
  data.paths_dirty = true
  if #data.goals > 0 then
    Pathfinding.request_paths_for_player(player_index)
    notify_route_changed(player_index, data)
  else
    PlayerData.remove(player_index)
  end
  Rendering.render_paths_for_player(player_index, PlayerData.get_all())
  GUI.update(player_index)
  notify_changed()
  return true
end

---@param player_index uint32
---@param force? boolean Queue edits force a bounded prefetch check.
---@return boolean
function Pathfinding.request_paths_for_player(player_index, force)
  ensure_state()
  local player = game.players[player_index]
  local data = PlayerData.get_all()[player_index]
  if not player or not player.valid or not player.connected or not data then return false end
  if not force and data.paths_dirty == false then return false end
  local entity = data.move_entity or player.vehicle or player.character
  if not entity or not entity.valid then return false end
  if not PlayerData.can_control_entity(player, entity) or not PlayerData.check_route_surface(data, entity) then
    PlayerData.cleanup_movement(entity, data)
    PlayerData.remove(player_index)
    GUI.update(player_index)
    return false
  end
  local refresh_rendering = force or data.paths_dirty ~= false
  data.paths_dirty = false
  if data.is_straight_line_move then
    if refresh_rendering then Rendering.render_paths_for_player(player_index, PlayerData.get_all()) end
    notify_changed()
    return false
  end
  local changed = false
  for index = 1, math.min(#data.goals, Pathfinding.PREFETCH_GOALS) do
    local goal = data.goals[index]
    if goal.retry_at and game.tick >= goal.retry_at then goal.retry_at = nil end
    if goal.retry_at then schedule_retry(player_index, data, goal.retry_at) end
    -- Dispatch due background retries if the route still exists.
    if goal.bg_retry_at and game.tick >= goal.bg_retry_at then
      goal.bg_retry_at = nil
      if goal.path and not goal.bg_path_id then
        Pathfinding.request_background_repath(player_index, index, true)
      end
    elseif goal.bg_retry_at then
      schedule_retry(player_index, data, goal.bg_retry_at)
    end
    -- Configuration migration can invalidate the old path while braking.
    -- Do not replace it until recovery has observed a settled starting pose.
    if not goal.path and not goal.path_id and not goal.retry_at
        and not (index == 1 and data.stuck_state == "repathing") then
      if entity.type == "spider-vehicle" then
        goal.path = {{position = goal.position}}
        changed = true
      else
        local start = index == 1 and entity.position or data.goals[index - 1].position
        local params, clearance = Pathfinding.create_path_request_params(player, start, goal.position, goal.no_cache)
        if not params then return Pathfinding.remove_goal(player_index, index, false) end
        local id = entity.surface.request_path(params)
        if id then
          goal.path_id = id
          -- Keep goal.no_cache until a definitive path result arrives so
          -- try_again_later retries continue bypassing stale engine caches.
          requests[id] = {player_index = player_index, data = data, goal = goal, clearance = clearance,
            generation = goal.path_generation or 0, entity = entity, surface_index = entity.surface.index,
            tick = game.tick}
        else
          goal.retry_at = game.tick + PlayerData.PATH_RETRY_DELAY_TICKS
          schedule_retry(player_index, data, goal.retry_at)
        end
        changed = true
        if Config.is_debug(player_index, "path") then
          player.print("Click2Move: Requested queued path for " .. Util.format_pos(goal.position))
        end
      end
    end
  end
  if force or changed then Rendering.render_paths_for_player(player_index, PlayerData.get_all()) end
  notify_changed()
  return changed
end

-- Request an asynchronous replacement path for a goal whose existing route was
-- intersected by a distant world change. The current path stays active until
-- the new result returns, matches generation & destination, and provides a
-- reachable entry point inside the new corridor. If a background request is
-- already in flight, mark `bg_dirty` instead of cancelling/starving it.
---@param player_index uint32
---@param goal_index integer
---@param ignore_cooldown? boolean
---@return boolean
function Pathfinding.request_background_repath(player_index, goal_index, ignore_cooldown)
  ensure_state()
  local player = game.players[player_index]
  local data = PlayerData.get_all()[player_index]
  if not player or not player.valid or not player.connected or not data then return false end
  if data.is_straight_line_move or data.preview then return false end
  local entity = data.move_entity
  if not entity or not entity.valid or entity.type == "spider-vehicle" then return false end
  if not PlayerData.can_control_entity(player, entity) or not PlayerData.check_route_surface(data, entity) then
    return false
  end
  local goal = data.goals and data.goals[goal_index]
  if not goal or not goal.path then return false end
  if goal_index == 1 and (data.stuck_state == "repathing" or data.vehicle_arrival) then return false end
  if goal.bg_path_id then
    -- Keep the in-flight request running to prevent pathfinder starvation;
    -- schedule a single follow-up once it returns.
    goal.bg_dirty = true
    return false
  end
  if not ignore_cooldown and goal.bg_last_tick and game.tick - goal.bg_last_tick < BG_REPATH_COOLDOWN then
    goal.bg_retry_at = goal.bg_last_tick + BG_REPATH_COOLDOWN
    schedule_retry(player_index, data, goal.bg_retry_at)
    return false
  end
  local start = goal_index == 1 and entity.position or (data.goals[goal_index - 1] and data.goals[goal_index - 1].position)
  if not start then return false end
  local params, clearance = Pathfinding.create_path_request_params(player, start, goal.position, true)
  if not params then return false end
  local id = entity.surface.request_path(params)
  if not id then
    goal.bg_retry_count = (goal.bg_retry_count or 0) + 1
    if goal.bg_retry_count <= MAX_BG_RETRIES then
      goal.bg_retry_at = game.tick + PlayerData.PATH_RETRY_DELAY_TICKS
      schedule_retry(player_index, data, goal.bg_retry_at)
    end
    return false
  end
  goal.bg_path_id = id
  goal.bg_dirty = nil
  goal.bg_retry_at = nil
  goal.bg_last_tick = game.tick
  requests[id] = {
    player_index = player_index, data = data, goal = goal, clearance = clearance,
    generation = goal.path_generation or 0,
    goal_x = goal.position.x, goal_y = goal.position.y,
    entity = entity, surface_index = entity.surface.index,
    tick = game.tick,
    background = true
  }
  if Config.is_debug(player_index, "path") then
    player.print("Click2Move: Requested background repath for " .. Util.format_pos(goal.position))
  end
  return true
end

function Pathfinding.on_tick(tick)
  ensure_state()
  if not next_retry_tick or tick < next_retry_tick then return end
  local due = {}
  for player_index, retry in pairs(retries) do
    if retry.tick <= tick then
      retries[player_index] = nil
      if PlayerData.get_all()[player_index] == retry.data then due[#due + 1] = player_index end
    end
  end
  recalculate_retry_deadline()
  table.sort(due)
  for _, player_index in ipairs(due) do
    Pathfinding.request_paths_for_player(player_index, true)
    GUI.update(player_index)
  end
end

-- Validate that the actor's live pose can cleanly enter a freshly returned
-- background path without backtracking or jumping onto an unrelated branch.
-- Projects onto the path prefix reachable within the elapsed latency window,
-- requiring corridor containment and forward heading alignment for moving cars.
-- Returns target waypoint index, or nil when the swap must be rejected.
local function validate_background_entry(path, entity, clearance, requested_tick)
  local position = entity.position
  if not position or #path == 0 then return nil end
  local body = 0.25
  local box = entity.prototype and entity.prototype.collision_box
  if box and box.left_top and box.right_bottom then
    body = math.max(-box.left_top.x, box.right_bottom.x, -box.left_top.y, box.right_bottom.y)
  end
  local max_offset = math.max(0.5, (clearance or 0) + body)
  local max_offset_sq = max_offset * max_offset

  if #path == 1 then
    if path[1].position and Util.distance_sq(position, path[1].position) <= max_offset_sq then
      return 1
    end
    return nil
  end

  local speed = entity.type == "car" and (entity.speed or 0) or (entity.character_running_speed or 0.3)
  local abs_speed = math.abs(speed)
  local elapsed = math.max(1, (game and game.tick or 0) - (requested_tick or 0))
  -- Bound search by physically reachable arc length from the request start
  -- (not a fixed 32-node index cap), preventing jumps onto distant parallel legs.
  local max_arc = math.max(12, abs_speed * elapsed * 1.5 + max_offset * 2 + 4)

  local check_heading = entity.type == "car" and abs_speed > 0.05 and entity.orientation ~= nil
  local hx, hy
  if check_heading then
    local rad = entity.orientation * 2 * math.pi
    local sign = speed >= 0 and 1 or -1
    hx, hy = math.sin(rad) * sign, -math.cos(rad) * sign
  end

  local best_seg, best_sq
  local arc = 0
  for s = 1, #path - 1 do
    local a, b = path[s] and path[s].position, path[s + 1] and path[s + 1].position
    if a and b then
      local dx, dy = b.x - a.x, b.y - a.y
      local len_sq = dx * dx + dy * dy
      local len = math.sqrt(len_sq)
      local t = len_sq > 0
        and math.max(0, math.min(1, ((position.x - a.x) * dx + (position.y - a.y) * dy) / len_sq)) or 0
      local px, py = a.x + dx * t, a.y + dy * t
      local d_sq = (position.x - px) ^ 2 + (position.y - py) ^ 2
      if d_sq <= max_offset_sq then
        local heading_ok = true
        if check_heading and len > 1e-6 then
          -- Reject segments running opposite to current car travel direction
          -- (within 90 degrees).
          heading_ok = (hx * dx + hy * dy) >= -1e-6 * len
        end
        if heading_ok and (not best_sq or d_sq < best_sq) then
          best_sq, best_seg = d_sq, s
        end
      end
      arc = arc + len
      if arc > max_arc then break end
    end
  end
  if not best_seg then return nil end
  return math.min(#path, best_seg + 1)
end

function Pathfinding.on_path_request_finished(event)
  ensure_state()
  local request = requests[event.id]
  if not request then return end
  requests[event.id] = nil
  local player_index = request.player_index
  local data = PlayerData.get_all()[player_index]
  local goal = request.goal
  local is_bg = request.background == true
  if data ~= request.data
      or (is_bg and goal.bg_path_id ~= event.id)
      or (not is_bg and goal.path_id ~= event.id)
      or (goal.path_generation or 0) ~= request.generation
      or data.move_entity ~= request.entity then return end
  if is_bg and (goal.position.x ~= request.goal_x or goal.position.y ~= request.goal_y) then
    goal.bg_path_id = nil
    goal.bg_dirty = nil
    return
  end
  local goal_index
  for index = 1, math.min(#data.goals, Pathfinding.PREFETCH_GOALS) do
    if data.goals[index] == goal then goal_index = index; break end
  end
  if not goal_index then return end
  if is_bg then goal.bg_path_id = nil else goal.path_id = nil end
  local player = game.players[player_index]
  if not player or not player.valid or not player.connected or not request.entity.valid
      or not PlayerData.can_control_entity(player, request.entity)
      or not PlayerData.check_route_surface(data, request.entity)
      or (request.surface_index and request.surface_index ~= request.entity.surface.index) then
    PlayerData.cleanup_movement(data.move_entity, data)
    PlayerData.remove(player_index)
    if player and player.valid then GUI.update(player_index) end
    return
  end
  if is_bg and goal_index == 1 and (data.stuck_state == "repathing" or data.vehicle_arrival) then
    goal.bg_dirty = nil
    return
  end
  local path = event.path
  if path and #path > 0 and needs_destruction(path) then
    -- This also rejects pending results from older saves that used the
    -- player's force: following them would drive into the obstacle.
    path = nil
  end
  if path and #path > 0 then
    if is_bg and goal_index == 1 then
      local entry_wp = validate_background_entry(path, request.entity, request.clearance, request.tick)
      if not entry_wp then
        -- Actor already moved past or away from the stale request's entry
        -- corridor. Keep the active route and retry once from live position.
        goal.bg_retry_count = (goal.bg_retry_count or 0) + 1
        if goal.bg_retry_count <= MAX_BG_RETRIES then
          Pathfinding.request_background_repath(player_index, goal_index, true)
        end
        return
      end
      goal.path_generation = (goal.path_generation or 0) + 1
      goal.path_tick = request.tick or (game and game.tick or 0)
      goal.path = path
      goal.path_clearance = request.clearance
      goal.vehicle_reference = nil
      goal.no_cache = nil
      goal.retry_count = 0
      goal.retry_at = nil
      goal.bg_retry_count = 0
      goal.bg_retry_at = nil
      Navigation.prepare_path(path)
      data.current_waypoint = entry_wp
      Navigation.reset_waypoint_motion(data)
      data.vehicle_trajectory = nil
      data.closest_dist_to_goal = math.huge
      data.no_progress_ticks = 0
    else
      goal.path_tick = request.tick or (game and game.tick or 0)
      goal.path = path
      goal.path_clearance = request.clearance
      goal.vehicle_reference = nil
      goal.no_cache = nil
      goal.retry_count = 0
      goal.retry_at = nil
      goal.bg_retry_count = 0
      goal.bg_retry_at = nil
      Navigation.prepare_path(path)
      if goal_index == 1 then PlayerData.reset_movement_state(data, true) end
    end
    Rendering.render_goal(player_index, data, goal, goal_index)
    notify_route_changed(player_index, data)
    if is_bg and goal.bg_dirty then
      goal.bg_dirty = nil
      Pathfinding.request_background_repath(player_index, goal_index, true)
    end
    if Config.is_debug(player_index, "path") then
      player.print("Click2Move: Path found with " .. #path .. " waypoints")
    end
  elseif event.try_again_later then
    if is_bg then
      goal.bg_retry_count = (goal.bg_retry_count or 0) + 1
      if goal.bg_retry_count <= MAX_BG_RETRIES then
        goal.bg_retry_at = game.tick + PlayerData.PATH_RETRY_DELAY_TICKS
        schedule_retry(player_index, data, goal.bg_retry_at)
      end
    else
      goal.retry_count = (goal.retry_count or 0) + 1
      if goal.retry_count <= PlayerData.MAX_PATH_RETRIES then
        goal.retry_at = game.tick + PlayerData.PATH_RETRY_DELAY_TICKS
        schedule_retry(player_index, data, goal.retry_at)
      else
        Pathfinding.remove_goal(player_index, goal_index, false)
      end
    end
  else
    if is_bg then
      -- Never destroy an active route when an asynchronous background repath
      -- fails from an outdated pose; keep driving (threats/stuck recovery
      -- still protect the actor) and allow one follow-up if dirty.
      if goal.bg_dirty and (goal.bg_retry_count or 0) < MAX_BG_RETRIES then
        goal.bg_dirty = nil
        goal.bg_retry_count = (goal.bg_retry_count or 0) + 1
        Pathfinding.request_background_repath(player_index, goal_index, true)
      else
        goal.bg_dirty = nil
      end
    else
      player.print({"click2move.no-path-found", Util.format_pos(goal.position)})
      Pathfinding.remove_goal(player_index, goal_index, false)
    end
  end
  GUI.update(player_index)
  notify_changed()
end

return Pathfinding
