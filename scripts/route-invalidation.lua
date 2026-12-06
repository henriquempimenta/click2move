--[[
  Click2Move - World-Change Route Invalidation
  Indexes active path segments by 32x32 map chunk so entity and impassable-tile
  changes trigger immediate braking + repathing when inside braking distance,
  or a 30-tick per-chunk coalesced asynchronous background repath when farther
  ahead. Pending obstacles are monitored every tick so a fast car approaching
  them during coalescing or background pathfinding escalates to braking in time.
  Passable tile friction/speed-limit changes invalidate VehicleSpeed caches
  directly without issuing useless pathfinder repaths.
]]

local Util = require("scripts/util")
local Config = require("scripts/config")
local CompatProfiles = require("scripts/compat-profiles")
local PlayerData = require("scripts/player-data")
local VehicleBraking = require("scripts/vehicle-braking")
local VehicleSpeed = require("scripts/vehicle-speed")

local RouteInvalidation = {}

local CHUNK_SIZE = 32
RouteInvalidation.COALESCE_TICKS = 30
-- Fallback braking lookahead (in ticks) when a vehicle has no physics model
-- (e.g. scripted Hovercrafts). Matches Movement's braking lookahead.
local FALLBACK_BRAKING_LOOKAHEAD = 30
-- Extra tile safety cushion added onto physical stopping distance for urgent braking.
local URGENT_SAFETY_TILES = 4
-- Extra lateral padding around swept vehicle body for urgent collision checks.
local URGENT_BODY_CUSHION = 0.5
-- Maximum chunks traversed by one synthetic segment during indexing.
local MAX_SEGMENT_CHUNKS = 4096
-- Maximum active approaching-threat boxes retained per player.
local MAX_THREATS_PER_PLAYER = 16

-- Per-VM derived chunk index:
--   chunk_index[surface_index][cx][cy][entry] = { seg_index, ... }
--   player_entries[player_index] = { entry, ... }
-- Rebuilt deterministically from storage on init/load/route edits.
local chunk_index = {}
local player_entries = {}
local indexed_route_count = 0

-- Persisted in storage:
--   storage.c2m_world_changes[surface_index][cx][cy] = {
--     surface_index, cx, cy, min_x, min_y, max_x, max_y,
--     flush_tick, has_blocking, has_impassable
--   }
--   storage.c2m_route_threats[player_index] = {
--     {surface_index, min_x, min_y, max_x, max_y, generation, recorded_tick}
--   }
local pending_chunks
local next_flush_tick
local route_threats

-- Injected callbacks to avoid circular requires with pathfinding/movement.
local request_background_repath
local begin_urgent_repath
local on_subscription_changed

function RouteInvalidation.set_handlers(handlers)
  request_background_repath = handlers.request_background_repath
  begin_urgent_repath = handlers.begin_urgent_repath
  on_subscription_changed = handlers.on_subscription_changed
end

local function notify_subscriptions()
  if on_subscription_changed then on_subscription_changed() end
end

local function recompute_next_flush_tick()
  next_flush_tick = nil
  if pending_chunks then
    for _, cols in pairs(pending_chunks) do
      for _, rows in pairs(cols) do
        for _, bucket in pairs(rows) do
          if not next_flush_tick or bucket.flush_tick < next_flush_tick then
            next_flush_tick = bucket.flush_tick
          end
        end
      end
    end
  end
  if storage then storage.c2m_world_changes_next_tick = next_flush_tick end
end

local function has_active_threats()
  if not route_threats then return false end
  return next(route_threats) ~= nil
end

local function clear_index()
  chunk_index = {}
  player_entries = {}
  indexed_route_count = 0
end

local function unindex_player_raw(player_index)
  local entries = player_entries[player_index]
  if not entries then return false end
  for _, entry in ipairs(entries) do
    local surf = chunk_index[entry.surface_index]
    if surf then
      for _, coord in ipairs(entry.chunks) do
        local col = surf[coord.cx]
        local cell = col and col[coord.cy]
        if cell then
          cell[entry] = nil
          if not next(cell) then
            col[coord.cy] = nil
            if not next(col) then
              surf[coord.cx] = nil
              if not next(surf) then chunk_index[entry.surface_index] = nil end
            end
          end
        end
      end
    end
    indexed_route_count = indexed_route_count - 1
  end
  player_entries[player_index] = nil
  return true
end

local function entity_half_extent(entity)
  local proto = entity and entity.valid and entity.prototype
  local box = proto and proto.collision_box
  if box and box.left_top and box.right_bottom then
    local x = math.max(-box.left_top.x, box.right_bottom.x)
    local y = math.max(-box.left_top.y, box.right_bottom.y)
    return math.max(x, y)
  end
  return entity and entity.type == "character" and 0.2 or 1.0
end

local function copy_collision_layers(entity)
  local proto = entity and entity.valid and entity.prototype
  local layers = proto and proto.collision_mask and proto.collision_mask.layers
  if not layers or not next(layers) then return nil end
  local out = {}
  for layer, active in pairs(layers) do
    if active then out[layer] = true end
  end
  return out
end

local function add_segment_to_chunk(surf, touched, entry, cx, cy, s)
  local col = surf[cx]
  if not col then col = {}; surf[cx] = col end
  local tcol = touched[cx]
  if not tcol then tcol = {}; touched[cx] = tcol end
  local cell = col[cy]
  if not cell then cell = {}; col[cy] = cell end
  local segs = cell[entry]
  if not segs then
    segs = {}
    cell[entry] = segs
    if not tcol[cy] then
      tcol[cy] = true
      entry.chunks[#entry.chunks + 1] = {cx = cx, cy = cy}
    end
  end
  segs[#segs + 1] = s
end

-- Index segment a -> b (inflated by `inflate`) into every chunk it overlaps.
-- Uses AABB loop for ordinary segments and 2D chunk-DDA for huge diagonal ones
-- so long synthetic segments are never silently dropped.
local function index_segment_chunks(surf, touched, entry, s, a, b, inflate)
  local min_cx = math.floor((math.min(a.x, b.x) - inflate) / CHUNK_SIZE)
  local max_cx = math.floor((math.max(a.x, b.x) + inflate) / CHUNK_SIZE)
  local min_cy = math.floor((math.min(a.y, b.y) - inflate) / CHUNK_SIZE)
  local max_cy = math.floor((math.max(a.y, b.y) + inflate) / CHUNK_SIZE)
  local area = (max_cx - min_cx + 1) * (max_cy - min_cy + 1)
  if area <= 64 then
    for cx = min_cx, max_cx do
      for cy = min_cy, max_cy do
        add_segment_to_chunk(surf, touched, entry, cx, cy, s)
      end
    end
    return
  end
  -- 2D DDA along the segment centerline, expanding each visited chunk by pad.
  local pad = math.ceil(inflate / CHUNK_SIZE)
  local ax, ay = a.x / CHUNK_SIZE, a.y / CHUNK_SIZE
  local bx, by = b.x / CHUNK_SIZE, b.y / CHUNK_SIZE
  local cx, cy = math.floor(ax), math.floor(ay)
  local ex, ey = math.floor(bx), math.floor(by)
  local steps = math.min(MAX_SEGMENT_CHUNKS, math.abs(ex - cx) + math.abs(ey - cy))
  local function stamp(gx, gy)
    for ox = -pad, pad do
      for oy = -pad, pad do
        add_segment_to_chunk(surf, touched, entry, gx + ox, gy + oy, s)
      end
    end
  end
  stamp(cx, cy)
  local dx, dy = bx - ax, by - ay
  local step_x = dx > 0 and 1 or (dx < 0 and -1 or 0)
  local step_y = dy > 0 and 1 or (dy < 0 and -1 or 0)
  local t_delta_x = step_x ~= 0 and math.abs(1 / dx) or math.huge
  local t_delta_y = step_y ~= 0 and math.abs(1 / dy) or math.huge
  local t_max_x = step_x > 0 and ((cx + 1 - ax) * t_delta_x) or (step_x < 0 and ((ax - cx) * t_delta_x) or math.huge)
  local t_max_y = step_y > 0 and ((cy + 1 - ay) * t_delta_y) or (step_y < 0 and ((ay - cy) * t_delta_y) or math.huge)
  for _ = 1, steps do
    if t_max_x < t_max_y then
      cx = cx + step_x
      t_max_x = t_max_x + t_delta_x
    elseif t_max_y < t_max_x then
      cy = cy + step_y
      t_max_y = t_max_y + t_delta_y
    else
      cx = cx + step_x
      cy = cy + step_y
      t_max_x = t_max_x + t_delta_x
      t_max_y = t_max_y + t_delta_y
    end
    stamp(cx, cy)
    if cx == ex and cy == ey then break end
  end
end

local function index_player_raw(player_index, data)
  unindex_player_raw(player_index)
  if not data or data.is_straight_line_move or data.preview then return end
  local entity = data.move_entity
  if not entity or not entity.valid or entity.type == "spider-vehicle" then return end
  local surface_index = data.route_surface_index or (entity.surface and entity.surface.index)
  if not surface_index then return end
  local goals = data.goals
  if not goals or #goals == 0 then return end
  local half = entity_half_extent(entity)
  local entity_mask = copy_collision_layers(entity)
  local limit = math.min(#goals, 3)
  local entries
  for goal_index = 1, limit do
    local goal = goals[goal_index]
    local path = goal and goal.path
    if path and #path >= 2 then
      local inflate = half + (goal.path_clearance or 0)
      local cum_dist = {0}
      for s = 1, #path - 1 do
        local a, b = path[s] and path[s].position, path[s + 1] and path[s + 1].position
        if a and b then
          cum_dist[s + 1] = cum_dist[s] + math.sqrt(Util.distance_sq(a, b))
        else
          cum_dist[s + 1] = cum_dist[s]
        end
      end
      local entry = {
        player_index = player_index,
        data = data,
        goal = goal,
        goal_index = goal_index,
        path = path,
        cum_dist = cum_dist,
        surface_index = surface_index,
        half = half,
        inflate = inflate,
        entity_mask = entity_mask,
        chunks = {}
      }
      local surf = chunk_index[surface_index]
      if not surf then surf = {}; chunk_index[surface_index] = surf end
      local touched = {}
      for s = 1, #path - 1 do
        local a, b = path[s] and path[s].position, path[s + 1] and path[s + 1].position
        if a and b then
          index_segment_chunks(surf, touched, entry, s, a, b, inflate)
        end
      end
      if #entry.chunks > 0 then
        entries = entries or {}
        entries[#entries + 1] = entry
        indexed_route_count = indexed_route_count + 1
      end
    end
  end
  if entries then player_entries[player_index] = entries end
end

-- Purely storage-driven check for world-event subscription parity across
-- host and on_load clients (never inspects entity.valid, which could differ
-- if an entity was destroyed between movement updates).
function RouteInvalidation.has_persisted_routes()
  for _, data in pairs(PlayerData.get_all()) do
    if not data.preview and not data.is_straight_line_move and data.goals then
      local limit = math.min(#data.goals, 3)
      for i = 1, limit do
        local g = data.goals[i]
        if g and g.path and #g.path >= 2 then return true end
      end
    end
  end
  return false
end

function RouteInvalidation.rebuild_index(silent)
  clear_index()
  for player_index, data in pairs(PlayerData.get_all()) do
    index_player_raw(player_index, data)
  end
  if not silent then notify_subscriptions() end
end

function RouteInvalidation.clear_player_threats(player_index)
  if route_threats and route_threats[player_index] then
    route_threats[player_index] = nil
    notify_subscriptions()
  end
end

function RouteInvalidation.index_player(player_index, data)
  index_player_raw(player_index, data)
  -- Drop threats bound to an old path generation once replaced.
  if route_threats and route_threats[player_index] then
    local goal = data and data.goals and data.goals[1]
    if not goal or not goal.path then
      route_threats[player_index] = nil
    else
      local gen = goal.path_generation or 0
      local path_tick = goal.path_tick or 0
      local list = route_threats[player_index]
      local kept = {}
      for _, t in ipairs(list) do
        if t.generation == gen then
          kept[#kept + 1] = t
        elseif t.recorded_tick and t.recorded_tick >= path_tick then
          -- Threat arrived after the replacement path was requested; carry it
          -- onto the new generation so check_approaching_threats checks it
          -- against the new path.
          t.generation = gen
          kept[#kept + 1] = t
        end
      end
      route_threats[player_index] = #kept > 0 and kept or nil
    end
  end
  notify_subscriptions()
end

function RouteInvalidation.unindex_player(player_index)
  unindex_player_raw(player_index)
  if route_threats then route_threats[player_index] = nil end
  notify_subscriptions()
end

function RouteInvalidation.has_active_routes()
  return indexed_route_count > 0
end

function RouteInvalidation.has_pending_flush()
  return next_flush_tick ~= nil or has_active_threats()
end

function RouteInvalidation.init()
  storage.c2m_world_changes = storage.c2m_world_changes or {}
  storage.c2m_route_threats = storage.c2m_route_threats or {}
  pending_chunks = storage.c2m_world_changes
  route_threats = storage.c2m_route_threats
  recompute_next_flush_tick()
  RouteInvalidation.rebuild_index(true)
end

-- on_load may read storage, must never mutate it.
function RouteInvalidation.load()
  pending_chunks = storage.c2m_world_changes
  next_flush_tick = storage.c2m_world_changes_next_tick
  route_threats = storage.c2m_route_threats
  RouteInvalidation.rebuild_index(true)
end

local function ensure_pending_storage()
  if not pending_chunks then
    storage.c2m_world_changes = storage.c2m_world_changes or {}
    pending_chunks = storage.c2m_world_changes
  end
  if not route_threats then
    storage.c2m_route_threats = storage.c2m_route_threats or {}
    route_threats = storage.c2m_route_threats
  end
end

-- Exact Liang-Barsky intersection of segment a -> b with AABB inflated by `inflate`.
-- Returns true, t_enter, t_exit when intersecting, or false otherwise.
local function segment_intersects_box(a, b, min_x, min_y, max_x, max_y, inflate)
  local lx, ly = min_x - inflate, min_y - inflate
  local rx, ry = max_x + inflate, max_y + inflate
  local dx, dy = b.x - a.x, b.y - a.y
  local t0, t1 = 0, 1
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
  if not clip(-dx, a.x - lx) then return false end
  if not clip(dx, rx - a.x) then return false end
  if not clip(-dy, a.y - ly) then return false end
  if not clip(dy, ry - a.y) then return false end
  return true, t0, t1
end

-- Locate the actor's live progress along `path` starting from `wp - 1`.
-- Tracks live motion between coarse `nth_tick` updates (e.g. interval = 60)
-- without jumping onto a distant return leg of a hairpin.
local function project_actor_along_path(path, cum, wp, actor_pos)
  local start_seg = math.max(1, math.min(wp - 1, #path - 1))
  local max_seg = math.min(#path - 1, start_seg + 160)
  local base_cum = cum[start_seg] or 0
  local best_seg, best_t, best_d_sq = start_seg, 0, math.huge
  for s = start_seg, max_seg do
    if s > start_seg and (cum[s] - base_cum) > 96 then break end
    local a, b = path[s] and path[s].position, path[s + 1] and path[s + 1].position
    if a and b then
      local dx, dy = b.x - a.x, b.y - a.y
      local len_sq = dx * dx + dy * dy
      local t = len_sq > 0
        and math.max(0, math.min(1, ((actor_pos.x - a.x) * dx + (actor_pos.y - a.y) * dy) / len_sq)) or 0
      local ex = actor_pos.x - (a.x + dx * t)
      local ey = actor_pos.y - (a.y + dy * t)
      local d_sq = ex * ex + ey * ey
      if d_sq < best_d_sq then
        best_d_sq, best_seg, best_t = d_sq, s, t
      elseif d_sq > best_d_sq + 4 + 4 * math.sqrt(best_d_sq) then
        break
      end
    end
  end
  local actor_cum = cum[best_seg] + best_t * (cum[best_seg + 1] - cum[best_seg])
  return best_seg, best_t, actor_cum
end

-- Distance along `path` (using precomputed cumulative distances) from the
-- actor's live position to the earliest intersecting segment still ahead.
local function hit_distance_ahead(entry, segs, min_x, min_y, max_x, max_y, inflate_override)
  local data, path, cum = entry.data, entry.path, entry.cum_dist
  local inflate = inflate_override or entry.inflate
  local goal_index = entry.goal_index
  local min_seg = 1
  local actor_pos, actor_seg, actor_t, actor_cum
  if goal_index == 1 then
    local wp = math.max(1, math.min(data.current_waypoint or 1, #path))
    actor_pos = data.move_entity and data.move_entity.valid and data.move_entity.position
    if actor_pos then
      actor_seg, actor_t, actor_cum = project_actor_along_path(path, cum, wp, actor_pos)
      min_seg = actor_seg
    else
      min_seg = math.max(1, wp - 1)
    end
  end

  local best_seg, best_t
  for k = 1, #segs do
    local s = segs[k]
    if s >= min_seg and s < #path then
      local a, b = path[s].position, path[s + 1].position
      if a and b then
        local hit, t0, t1 = segment_intersects_box(a, b, min_x, min_y, max_x, max_y, inflate)
        if hit then
          local behind = false
          if goal_index == 1 and s == actor_seg and actor_pos then
            if t1 < actor_t then
              if actor_pos.x < min_x - inflate or actor_pos.x > max_x + inflate
                  or actor_pos.y < min_y - inflate or actor_pos.y > max_y + inflate then
                behind = true
              end
            else
              t0 = math.max(t0, actor_t)
            end
          end
          if not behind and (not best_seg or s < best_seg or (s == best_seg and t0 < best_t)) then
            best_seg, best_t = s, t0
          end
        end
      end
    end
  end
  if not best_seg then return nil end
  if goal_index > 1 or not actor_pos then return math.huge end

  local hit_cum = cum[best_seg] + best_t * (cum[best_seg + 1] - cum[best_seg])
  return math.max(0, hit_cum - actor_cum)
end

-- Check whether a box touches the vehicle's urgent collision envelope: either
-- within `half + cushion` of the raw path OR within `half + cushion` of its
-- active smoothed curve (so obstacles placed inside unused clearance beside a
-- straight road coalesce without slamming brakes, while obstacles placed on a
-- smoothed curve still trigger immediate braking).
local function urgent_hit_distance(entry, segs, min_x, min_y, max_x, max_y)
  local tight = entry.half + URGENT_BODY_CUSHION
  local raw_dist = hit_distance_ahead(entry, segs, min_x, min_y, max_x, max_y, tight)
  local curve_dist = VehicleSpeed.trajectory_box_distance(entry.path, entry.data, min_x, min_y, max_x, max_y, tight)
  if raw_dist and curve_dist then return math.min(raw_dist, curve_dist) end
  return raw_dist or curve_dist
end

local function urgent_braking_horizon(player_index, entity, inflate)
  local speed = math.abs(entity.speed or 0)
  local config = Config.get(player_index)
  local interval = config.update_interval or 1
  local d_stop
  if not VehicleBraking.drifts(entity) then
    d_stop = VehicleSpeed.stopping_distance(entity, speed)
  end
  if not d_stop then
    d_stop = speed * FALLBACK_BRAKING_LOOKAHEAD + (config.vehicle_proximity_threshold or 6)
  end
  return d_stop + speed * (interval + 2) + inflate + URGENT_SAFETY_TILES
end

-- Check whether a changed entity's collision mask overlaps the route entity's
-- cached collision layers. Missing masks (minimal mocks) conservatively collide.
local function masks_may_collide(changed_entity, entry)
  local pa = changed_entity and changed_entity.prototype
  local ma = pa and pa.collision_mask and pa.collision_mask.layers
  local mb = entry.entity_mask
  if not ma or not mb or not next(ma) then return true end
  for layer, active in pairs(ma) do
    if active and mb[layer] then return true end
  end
  return false
end

local function tile_prototype_for(name)
  if not name or not prototypes or not prototypes.tile then return nil end
  return prototypes.tile[name]
end

local function tile_collides_with(tile_proto, entry)
  if not tile_proto or not entry.entity_mask then return false end
  local tm = tile_proto.collision_mask and tile_proto.collision_mask.layers
  if not tm then return false end
  for layer, active in pairs(tm) do
    if active and entry.entity_mask[layer] then return true end
  end
  return false
end

-- Effective conservative tile friction modifier matching VehicleSpeed's rules.
local function effective_tile_friction(tile_name, tile_proto)
  local modifier = tile_proto and tile_proto.vehicle_friction_modifier
  local profile = tile_name and CompatProfiles.get_tile_profile_raw(tile_name)
  if profile and profile.friction_multiplier ~= nil then
    if type(modifier) == "number" then
      modifier = math.min(modifier, profile.friction_multiplier)
    else
      modifier = profile.friction_multiplier
    end
  end
  return type(modifier) == "number" and modifier or nil, profile and profile.speed_limit or nil
end

local function route_entry_valid(entry)
  local data = PlayerData.get_all()[entry.player_index]
  if data ~= entry.data or data.preview or data.is_straight_line_move then return false end
  local entity = data.move_entity
  if not entity or not entity.valid or entity.type == "spider-vehicle" then return false end
  local goal = data.goals and data.goals[entry.goal_index]
  return goal == entry.goal and goal.path == entry.path
end

local function record_route_threat(entry, min_x, min_y, max_x, max_y, tick)
  ensure_pending_storage()
  local had_pending = RouteInvalidation.has_pending_flush()
  local list = route_threats[entry.player_index]
  if not list then list = {}; route_threats[entry.player_index] = list end
  local gen = entry.goal.path_generation or 0
  -- Coalesce overlapping/adjacent threat boxes for the same route generation.
  for i = 1, #list do
    local t = list[i]
    if t.surface_index == entry.surface_index and t.generation == gen
        and min_x <= t.max_x + 4 and max_x >= t.min_x - 4
        and min_y <= t.max_y + 4 and max_y >= t.min_y - 4 then
      if min_x < t.min_x then t.min_x = min_x end
      if min_y < t.min_y then t.min_y = min_y end
      if max_x > t.max_x then t.max_x = max_x end
      if max_y > t.max_y then t.max_y = max_y end
      if tick and (not t.recorded_tick or tick > t.recorded_tick) then t.recorded_tick = tick end
      return
    end
  end
  if #list >= MAX_THREATS_PER_PLAYER then table.remove(list, 1) end
  list[#list + 1] = {
    surface_index = entry.surface_index,
    min_x = min_x, min_y = min_y, max_x = max_x, max_y = max_y,
    generation = gen,
    recorded_tick = tick or 0
  }
  if not had_pending then notify_subscriptions() end
end

local function queue_chunk_change(surface_index, cx, cy, min_x, min_y, max_x, max_y, tick, has_blocking, has_impassable)
  ensure_pending_storage()
  local had_pending = RouteInvalidation.has_pending_flush()
  local surf = pending_chunks[surface_index]
  if not surf then surf = {}; pending_chunks[surface_index] = surf end
  local col = surf[cx]
  if not col then col = {}; surf[cx] = col end
  local bucket = col[cy]
  if not bucket then
    local flush_tick = tick + RouteInvalidation.COALESCE_TICKS
    col[cy] = {
      surface_index = surface_index, cx = cx, cy = cy,
      min_x = min_x, min_y = min_y, max_x = max_x, max_y = max_y,
      flush_tick = flush_tick,
      has_blocking = has_blocking == true,
      has_impassable = has_impassable == true
    }
    if not next_flush_tick or flush_tick < next_flush_tick then
      next_flush_tick = flush_tick
      storage.c2m_world_changes_next_tick = next_flush_tick
    end
    if not had_pending then notify_subscriptions() end
  else
    if min_x < bucket.min_x then bucket.min_x = min_x end
    if min_y < bucket.min_y then bucket.min_y = min_y end
    if max_x > bucket.max_x then bucket.max_x = max_x end
    if max_y > bucket.max_y then bucket.max_y = max_y end
    if has_blocking then bucket.has_blocking = true end
    if has_impassable then bucket.has_impassable = true end
  end
end

-- Handle an entity change area on `surface_index`.
-- `blocking` is true for built/revived/rotated entities and false for removals.
local function handle_area_change(surface_index, min_x, min_y, max_x, max_y, blocking, changed_entity)
  local surf = chunk_index[surface_index]
  if not surf then return end
  local min_cx = math.floor(min_x / CHUNK_SIZE)
  local max_cx = math.floor(max_x / CHUNK_SIZE)
  local min_cy = math.floor(min_y / CHUNK_SIZE)
  local max_cy = math.floor(max_y / CHUNK_SIZE)
  local tick = game and game.tick or 0
  local urgent_players

  for cx = min_cx, max_cx do
    local col = surf[cx]
    if col then
      for cy = min_cy, max_cy do
        local cell = col[cy]
        if cell then
          local needs_coalesce = false
          for entry, segs in pairs(cell) do
            if route_entry_valid(entry) then
              local data = entry.data
              local entity = data.move_entity
              if changed_entity ~= entity
                  and (not changed_entity or masks_may_collide(changed_entity, entry)) then
                local hit_dist = hit_distance_ahead(entry, segs, min_x, min_y, max_x, max_y)
                if hit_dist then
                  local is_urgent = false
                  if blocking and entry.goal_index == 1 and entity.type == "car"
                      and data.stuck_state ~= "repathing" and not data.vehicle_arrival then
                    local udist = urgent_hit_distance(entry, segs, min_x, min_y, max_x, max_y)
                    if udist then
                      local horizon = urgent_braking_horizon(entry.player_index, entity, entry.half + URGENT_BODY_CUSHION)
                      if udist <= horizon then
                        is_urgent = true
                      else
                        -- Track pending obstacle so we escalate immediately if
                        -- the car approaches braking distance during the 30-tick
                        -- coalesce window or while background repath is in flight.
                        record_route_threat(entry, min_x, min_y, max_x, max_y, tick)
                      end
                    end
                  end
                  if is_urgent then
                    urgent_players = urgent_players or {}
                    urgent_players[entry.player_index] = data
                  elseif not (entry.goal_index == 1 and data.stuck_state == "repathing") then
                    needs_coalesce = true
                  end
                end
              end
            end
          end
          if needs_coalesce then
            queue_chunk_change(surface_index, cx, cy, min_x, min_y, max_x, max_y, tick, blocking, false)
          end
        end
      end
    end
  end

  if urgent_players and begin_urgent_repath then
    local ordered = {}
    for player_index in pairs(urgent_players) do ordered[#ordered + 1] = player_index end
    table.sort(ordered)
    for _, player_index in ipairs(ordered) do
      local data = urgent_players[player_index]
      if data and data.move_entity and data.move_entity.valid then
        begin_urgent_repath(player_index, data, data.move_entity)
      end
    end
  end
end

local function entity_box(entity, rotated)
  local box = entity.bounding_box
  local pos = entity.position
  if box and box.left_top and box.right_bottom then
    local min_x, min_y = box.left_top.x, box.left_top.y
    local max_x, max_y = box.right_bottom.x, box.right_bottom.y
    if rotated and pos then
      local r = math.max(pos.x - min_x, max_x - pos.x, pos.y - min_y, max_y - pos.y)
      return pos.x - r, pos.y - r, pos.x + r, pos.y + r
    end
    return min_x, min_y, max_x, max_y
  end
  if pos then return pos.x - 0.5, pos.y - 0.5, pos.x + 0.5, pos.y + 0.5 end
  return nil
end

local IGNORED_ENTITY_TYPES = {
  ["entity-ghost"] = true, ["tile-ghost"] = true, ["character"] = true,
  ["item-entity"] = true, ["corpse"] = true, ["unit"] = true,
  ["spider-unit"] = true, ["segmented-unit"] = true, ["segment"] = true,
  ["projectile"] = true, ["stream"] = true, ["fire"] = true,
  ["smoke"] = true, ["smoke-with-trigger"] = true, ["particle"] = true,
  ["sticker"] = true
}

local function ignore_entity(entity)
  if not entity or not entity.valid then return true end
  return IGNORED_ENTITY_TYPES[entity.type] == true
end

function RouteInvalidation.on_entity_changed(event, blocking, rotated)
  if indexed_route_count == 0 then return end
  local entity = event and event.entity
  if ignore_entity(entity) then return end
  local surface = entity.surface
  if not surface or not surface.index or not chunk_index[surface.index] then return end
  local min_x, min_y, max_x, max_y = entity_box(entity, rotated)
  if not min_x then return end
  handle_area_change(surface.index, min_x, min_y, max_x, max_y, blocking, entity)
end

-- Inspect each tile change individually against routes in its chunk:
--   - Impassable tiles (colliding with the actor's mask) behave like blocking
--     obstacles: urgent brake + repath inside braking distance, else 30-tick
--     coalesced background repath + approaching-threat tracking.
--   - Passable tiles NEVER trigger useless pathfinder repaths (pathfinder
--     ignores tile friction); they invalidate VehicleSpeed caches immediately,
--     and severe grip drops or tile speed limits inside braking distance wake
--     per-tick speed control and brake immediately if current speed exceeds
--     the new safe limit.
function RouteInvalidation.on_tiles_changed(event)
  if indexed_route_count == 0 or not event then return end
  local surface_index = event.surface_index
  if not surface_index then return end
  local surf = chunk_index[surface_index]
  if not surf then return end
  local tiles = event.tiles
  if not tiles or #tiles == 0 then return end

  local event_tile_proto = event.tile
  local event_tile_name = event_tile_proto and event_tile_proto.name
  local tick = game and game.tick or 0
  local live_surface = game and game.surfaces and game.surfaces[surface_index]
  local urgent_players
  local speed_alert_players

  for i = 1, #tiles do
    local item = tiles[i]
    local pos = item and item.position
    if pos then
      local tx, ty = math.floor(pos.x), math.floor(pos.y)
      local cx, cy = math.floor(tx / CHUNK_SIZE), math.floor(ty / CHUNK_SIZE)
      local col = surf[cx]
      local cell = col and col[cy]
      if cell then
        local tile_name = event_tile_name or item.name
        local tile_proto = event_tile_proto or (tile_name and tile_prototype_for(tile_name))
        if not tile_proto and live_surface and live_surface.valid ~= false and live_surface.get_tile then
          local current = live_surface.get_tile(tx, ty)
          if current and current.valid ~= false then
            tile_name = tile_name or current.name
            tile_proto = current.prototype or (tile_name and tile_prototype_for(tile_name))
          end
        end
        local new_eff, new_speed_limit = effective_tile_friction(tile_name, tile_proto)
        local old_tile = item.old_tile
        local old_eff
        if old_tile then
          old_eff = effective_tile_friction(old_tile.name, old_tile)
        end
        local severe_grip_drop = new_eff ~= nil and new_eff < 0.5
          and (old_eff == nil or new_eff < old_eff - 1e-6)

        local impassable_hit = false
        for entry, segs in pairs(cell) do
          if route_entry_valid(entry) then
            local hit_dist = hit_distance_ahead(entry, segs, tx, ty, tx + 1, ty + 1)
            if hit_dist then
              local data = entry.data
              local entity = data.move_entity
              if entry.goal.path then
                VehicleSpeed.invalidate_path(entry.goal.path)
                entry.goal.vehicle_reference = nil
              end
              local impassable = tile_proto and tile_collides_with(tile_proto, entry)
              if impassable then
                local is_urgent = false
                if entry.goal_index == 1 and entity.type == "car"
                    and data.stuck_state ~= "repathing" and not data.vehicle_arrival then
                  local udist = urgent_hit_distance(entry, segs, tx, ty, tx + 1, ty + 1)
                  if udist then
                    local horizon = urgent_braking_horizon(entry.player_index, entity, entry.half + URGENT_BODY_CUSHION)
                    if udist <= horizon then
                      is_urgent = true
                    else
                      record_route_threat(entry, tx, ty, tx + 1, ty + 1, tick)
                    end
                  end
                end
                if is_urgent then
                  urgent_players = urgent_players or {}
                  urgent_players[entry.player_index] = data
                elseif not (entry.goal_index == 1 and data.stuck_state == "repathing") then
                  impassable_hit = true
                end
              elseif entry.goal_index == 1 and entity.type == "car"
                  and data.stuck_state ~= "repathing" and not data.vehicle_arrival then
                -- Passable tile with severe grip drop (e.g. concrete -> ice or
                -- low-friction compat profile) or a tile speed limit: wake
                -- continuous speed control and brake immediately if needed,
                -- without requesting a pathfinder repath.
                local speed = math.abs(entity.speed or 0)
                local limit_threat = new_speed_limit ~= nil and speed > new_speed_limit
                if (severe_grip_drop or limit_threat) and speed > 0.05 then
                  local horizon = urgent_braking_horizon(entry.player_index, entity, entry.inflate)
                  if hit_dist <= horizon then
                    speed_alert_players = speed_alert_players or {}
                    speed_alert_players[entry.player_index] = data
                  end
                end
              end
            end
          end
        end
        if impassable_hit then
          queue_chunk_change(surface_index, cx, cy, tx, ty, tx + 1, ty + 1, tick, false, true)
        end
      end
    end
  end

  if speed_alert_players then
    local ordered = {}
    for player_index in pairs(speed_alert_players) do ordered[#ordered + 1] = player_index end
    table.sort(ordered)
    for _, player_index in ipairs(ordered) do
      local data = speed_alert_players[player_index]
      if not (urgent_players and urgent_players[player_index]) and data and data.move_entity and data.move_entity.valid then
        data.corner_approach = true
        VehicleBraking.apply(data.move_entity)
        PlayerData.notify_changed()
      end
    end
  end

  if urgent_players and begin_urgent_repath then
    local ordered = {}
    for player_index in pairs(urgent_players) do ordered[#ordered + 1] = player_index end
    table.sort(ordered)
    for _, player_index in ipairs(ordered) do
      local data = urgent_players[player_index]
      if data and data.move_entity and data.move_entity.valid then
        begin_urgent_repath(player_index, data, data.move_entity)
      end
    end
  end
end

-- Monitor pending obstacles approaching an active car's braking horizon even
-- during the 30-tick coalesce window or while a background repath is in flight.
local function check_approaching_threats()
  if not route_threats or not next(route_threats) then return end
  local urgent_players
  local removed_any = false
  local p_list = {}
  for player_index in pairs(route_threats) do p_list[#p_list + 1] = player_index end
  table.sort(p_list)

  for _, player_index in ipairs(p_list) do
    local list = route_threats[player_index]
    local entries = player_entries[player_index]
    local entry = entries and entries[1]
    if not entry or entry.goal_index ~= 1 or not route_entry_valid(entry)
        or entry.data.stuck_state == "repathing" or entry.data.vehicle_arrival then
      route_threats[player_index] = nil
      removed_any = true
    else
      local data = entry.data
      local entity = data.move_entity
      local gen = entry.goal.path_generation or 0
      local surf = chunk_index[entry.surface_index]
      local horizon = urgent_braking_horizon(player_index, entity, entry.half + URGENT_BODY_CUSHION)
      local kept = {}
      local escalated = false
      for _, t in ipairs(list) do
        if t.generation == gen and t.surface_index == entry.surface_index then
          local min_cx = math.floor(t.min_x / CHUNK_SIZE)
          local max_cx = math.floor(t.max_x / CHUNK_SIZE)
          local min_cy = math.floor(t.min_y / CHUNK_SIZE)
          local max_cy = math.floor(t.max_y / CHUNK_SIZE)
          local best_dist
          if surf then
            for cx = min_cx, max_cx do
              local col = surf[cx]
              if col then
                for cy = min_cy, max_cy do
                  local segs = col[cy] and col[cy][entry]
                  if segs then
                    local d = urgent_hit_distance(entry, segs, t.min_x, t.min_y, t.max_x, t.max_y)
                    if d and (not best_dist or d < best_dist) then best_dist = d end
                  end
                end
              end
            end
          end
          if best_dist then
            if best_dist <= horizon then
              escalated = true
              break
            else
              kept[#kept + 1] = t
            end
          end
        end
      end
      if escalated then
        route_threats[player_index] = nil
        removed_any = true
        urgent_players = urgent_players or {}
        urgent_players[player_index] = data
      elseif #kept == 0 then
        route_threats[player_index] = nil
        removed_any = true
      elseif #kept ~= #list then
        route_threats[player_index] = kept
      end
    end
  end

  if removed_any then notify_subscriptions() end

  if urgent_players and begin_urgent_repath then
    local ordered = {}
    for player_index in pairs(urgent_players) do ordered[#ordered + 1] = player_index end
    table.sort(ordered)
    for _, player_index in ipairs(ordered) do
      local data = urgent_players[player_index]
      if data and data.move_entity and data.move_entity.valid then
        begin_urgent_repath(player_index, data, data.move_entity)
      end
    end
  end
end

-- Monitor approaching threats every tick and flush coalesced chunk dirty boxes
-- whose 30-tick window has elapsed.
function RouteInvalidation.on_tick(tick)
  check_approaching_threats()
  if not next_flush_tick or tick < next_flush_tick or not pending_chunks then return end
  local due = {}
  for surface_index, cols in pairs(pending_chunks) do
    for cx, rows in pairs(cols) do
      for cy, bucket in pairs(rows) do
        if bucket.flush_tick <= tick then
          due[#due + 1] = bucket
          rows[cy] = nil
        end
      end
      if not next(rows) then cols[cx] = nil end
    end
    if not next(cols) then pending_chunks[surface_index] = nil end
  end
  recompute_next_flush_tick()
  if not next_flush_tick then notify_subscriptions() end
  if #due == 0 then return end

  -- Deterministic ordering across peers before dispatching pathfinder requests.
  table.sort(due, function(a, b)
    if a.surface_index ~= b.surface_index then return a.surface_index < b.surface_index end
    if a.cx ~= b.cx then return a.cx < b.cx end
    return a.cy < b.cy
  end)

  -- Deduplicate repath targets across chunks flushed in the same tick.
  local bg_targets = {}
  local urgent_players = {}
  for _, bucket in ipairs(due) do
    local surf = chunk_index[bucket.surface_index]
    local col = surf and surf[bucket.cx]
    local cell = col and col[bucket.cy]
    if cell then
      for entry, segs in pairs(cell) do
        if route_entry_valid(entry) then
          local data = entry.data
          local entity = data.move_entity
          local hit_dist = hit_distance_ahead(entry, segs, bucket.min_x, bucket.min_y, bucket.max_x, bucket.max_y)
          if hit_dist then
            local is_urgent = false
            if entry.goal_index == 1 and entity.type == "car"
                and (bucket.has_blocking or bucket.has_impassable)
                and data.stuck_state ~= "repathing" and not data.vehicle_arrival then
              local udist = urgent_hit_distance(entry, segs, bucket.min_x, bucket.min_y, bucket.max_x, bucket.max_y)
              if udist and udist <= urgent_braking_horizon(entry.player_index, entity, entry.half + URGENT_BODY_CUSHION) then
                is_urgent = true
              end
            end
            if is_urgent then
              urgent_players[entry.player_index] = data
            elseif not (entry.goal_index == 1 and data.stuck_state == "repathing") then
              local pmap = bg_targets[entry.player_index]
              if not pmap then pmap = {}; bg_targets[entry.player_index] = pmap end
              pmap[entry.goal_index] = true
            end
          end
        end
      end
    end
  end

  local urgent_list = {}
  for player_index in pairs(urgent_players) do urgent_list[#urgent_list + 1] = player_index end
  table.sort(urgent_list)
  for _, player_index in ipairs(urgent_list) do
    local data = urgent_players[player_index]
    if begin_urgent_repath and data and data.move_entity and data.move_entity.valid then
      begin_urgent_repath(player_index, data, data.move_entity)
    end
    if bg_targets[player_index] then bg_targets[player_index][1] = nil end
  end

  if request_background_repath then
    local player_list = {}
    for player_index in pairs(bg_targets) do player_list[#player_list + 1] = player_index end
    table.sort(player_list)
    for _, player_index in ipairs(player_list) do
      local goals = {}
      for goal_index in pairs(bg_targets[player_index]) do goals[#goals + 1] = goal_index end
      table.sort(goals)
      for _, goal_index in ipairs(goals) do
        request_background_repath(player_index, goal_index)
      end
    end
  end
end

return RouteInvalidation
