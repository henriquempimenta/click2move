--[[
  Click2Move - Navigation
  Direction calculation, waypoint advancement, and movement state setting.
]]

local Util = require("scripts/util")

local Navigation = {}

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
local TAU = 2 * math.pi

-- 8-way direction selection (returns defines.direction). Each axis is
-- corrected while its error exceeds the dead zone, whichever error is larger:
-- moving along only the larger axis can cross the target's line every tick
-- while the other error never shrinks. Nil once both are inside it.
---@param from MapPosition
---@param to MapPosition
---@return defines.direction | nil
function Navigation.get_character_direction(from, to)
  local distance_threshold = 0.15
  local dx = to.x - from.x
  local dy = to.y - from.y
  local east = dx > distance_threshold and 1 or dx < -distance_threshold and -1 or 0
  local south = dy > distance_threshold and 1 or dy < -distance_threshold and -1 or 0
  if east == 0 and south == 0 then return nil end
  if south == 0 then return east > 0 and defines.direction.east or defines.direction.west end
  if east == 0 then return south > 0 and defines.direction.south or defines.direction.north end
  if south > 0 then return east > 0 and defines.direction.southeast or defines.direction.southwest end
  return east > 0 and defines.direction.northeast or defines.direction.northwest
end

-- Vehicle riding state towards a target
---@param vehicle LuaEntity
---@param target_pos MapPosition
---@param speed_limit? number brake above this speed, forwards or in reverse, and coast just below it
---@param precise_steering? boolean
---@param coast_speed? number lower edge of the coasting band (defaults to 0.95 * speed_limit)
---@param tracking? table optional zero-alloc trajectory tracking frame for Stanley/feedforward steering
---@return RidingState
function Navigation.get_vehicle_riding_state(vehicle, target_pos, speed_limit, precise_steering, coast_speed, tracking)
  local speed = vehicle.speed or 0
  local coast = coast_speed ~= nil and coast_speed or (speed_limit and speed_limit * 0.95)

  -- Curvature-feedforward Stanley PWM tracking for forward travel along a
  -- smooth trajectory. Falls back to target steering when reversing, stationary,
  -- facing > 90 degrees off tangent, or when no smooth reference is available.
  if tracking and tracking.smooth and tracking.omega_rad and tracking.omega_rad > 0 and speed > 0.02 then
    local tx, ty = tracking.tx, tracking.ty
    if tx and ty and (tx * tx + ty * ty) > 0.5 then
      local heading_rad = vehicle.orientation * TAU
      local hx, hy = math.sin(heading_rad), -math.cos(heading_rad)
      local dot = hx * tx + hy * ty
      -- At a reversal cusp the projected tangent can still point along the
      -- leg just driven while the target lies back along the next one. Then
      -- steer for the target, which brakes and reverses.
      local to_x, to_y = target_pos.x - vehicle.position.x, target_pos.y - vehicle.position.y
      local to_length = math.sqrt(to_x * to_x + to_y * to_y)
      if dot > 0 and (to_length < 1e-6 or to_x * tx + to_y * ty >= 0.5 * to_length) then
        local cross = hx * ty - hy * tx
        local e_theta = atan2(cross, dot)
        local omega = tracking.omega_rad
        local lookahead_d = math.max(1.5, speed * 5.0, 0.45 * speed / math.max(omega, 0.005))
        local kappa_ff = tracking.curvature_ff or 0
        local delta = e_theta + atan2(-(tracking.signed_offset or 0), lookahead_d) + kappa_ff * speed
        local half_step = math.max(0.002, 0.5 * omega)

        ---@type defines.riding.direction
        local direction = defines.riding.direction.straight
        if delta > half_step then
          direction = defines.riding.direction.right
        elseif delta < -half_step then
          direction = defines.riding.direction.left
        end

        ---@type defines.riding.acceleration
        local acceleration
        if speed_limit and speed > speed_limit then
          acceleration = defines.riding.acceleration.braking
        elseif speed_limit and speed > coast then
          acceleration = defines.riding.acceleration.nothing
        else
          acceleration = defines.riding.acceleration.accelerating
        end
        return {direction = direction, acceleration = acceleration}
      end
    end
  end

  -- Factorio orientation: 0 is North, clockwise. Math functions: 0 is East, counter-clockwise.
  -- We need to adjust the angle. A 90-degree (pi/2) clockwise rotation is needed.
  -- Or, equivalently, subtract pi/2 from the standard angle.
  local radians = vehicle.orientation * TAU - (math.pi * 0.5)
  local vx = target_pos.x - vehicle.position.x
  local vy = target_pos.y - vehicle.position.y
  local cos_r, sin_r = math.cos(radians), math.sin(radians)

  local forward = vx * cos_r + vy * sin_r
  local right = -vx * sin_r + vy * cos_r

  local steer_threshold = 0.2
  if precise_steering then
    steer_threshold = math.max(0.01, math.sqrt(vx * vx + vy * vy) * 0.005)
  end
  local accel_threshold = 0.2

  ---@type defines.riding.direction
  local direction = defines.riding.direction.straight
  if right < -steer_threshold then
    direction = defines.riding.direction.left
  elseif right > steer_threshold then
    direction = defines.riding.direction.right
  end

  -- Within the speed limit, a target beside the vehicle is turned towards by
  -- creeping forward: braking to a standstill would hold the vehicle there
  -- for good. Without a speed limit the old rule applies.
  local gear
  if forward > accel_threshold or (speed_limit and forward >= -accel_threshold
      and direction ~= defines.riding.direction.straight) then
    gear = "forward"
  elseif forward < -accel_threshold then
    gear = "reverse"
  end

  -- A nearby pursuit target crosses the side of the car during a turn. Do
  -- not alternate forward and reverse there: opposite yaw cancels the turn.
  -- Keep the current travel direction until the target is over 120 degrees
  -- behind it. Actual speed supplies the hysteresis across save/load too.
  if speed_limit and math.abs(speed) > 0.005 and direction ~= defines.riding.direction.straight then
    local alignment = forward * (speed > 0 and 1 or -1)
    local distance = math.sqrt(vx * vx + vy * vy)
    if alignment >= -distance * 0.5 then gear = speed > 0 and "forward" or "reverse" end
  end

  ---@type defines.riding.acceleration
  local acceleration = defines.riding.acceleration.braking
  if gear then
    local travel = gear == "forward" and speed or -speed
    if speed_limit and travel > speed_limit then
      acceleration = defines.riding.acceleration.braking
    elseif speed_limit and travel > coast then
      acceleration = defines.riding.acceleration.nothing
    else
      acceleration = gear == "forward" and defines.riding.acceleration.accelerating
        or defines.riding.acceleration.reversing
    end
  end

  return {direction = direction, acceleration = acceleration}
end

-- Keep extra advancement on the straight corridor that the pathfinder already
-- validated. A velocity estimate cannot prove that a corner has been reached.
Navigation.MAX_WAYPOINT_ADVANCES = 16
local MAX_SAMPLE_TICKS = 60
local MAX_SAMPLE_SPEED = 4
local CORRIDOR_TOLERANCE = 1 / 64
local COLLINEAR_TOLERANCE = 0.000001
-- Positional tolerance only: characters stop within 0.15 tiles per axis of a
-- node (get_character_direction). It never stands in for path clearance.
local REACH = 0.25
-- Small physical reach for vehicles inside ambiguous regions: strictly covers
-- get_vehicle_riding_state's 0.2x0.2 dead zone (diagonal ~0.283) while staying
-- under 0.5 tiles so a parallel track 0.5 tiles away cannot trigger it.
local VEHICLE_SMALL_REACH = 0.35
-- Segment-distance evaluations allowed for shortcut checks in one update. The
-- defaults need a few hundred; tiny margins would need millions.
local SHORTCUT_WORK = 2048
-- Path nodes inspected for corners within one update's travel.
local LOOKAHEAD_NODES = 64
-- Minimum sequence index distance between a waypoint and a non-adjacent segment
-- before spatial proximity counts as topological ambiguity.
local AMBIGUITY_INDEX_GAP = 3
-- Fixed canonical spatial cell size (tiles). Independent of query radius and
-- call history so host and joining/reloaded clients build identical grids.
local AMBIGUITY_CELL_SIZE = 4
-- Maximum Chebyshev ring radius searched in the canonical 4-tile grid (32 tiles).
local AMBIGUITY_MAX_RING = 8
-- Upper bound on non-adjacent candidate segments inspected per waypoint query.
-- If exhausted before finishing, the waypoint is conservatively treated as ambiguous.
local AMBIGUITY_CELL_BUDGET = 64
-- Maximum spatial cells a single segment is rasterized into; longer synthetic
-- segments are kept in a small overflow list instead of flooding the grid.
local AMBIGUITY_MAX_SEG_CELLS = 64
-- Maximum nodes indexed into the full canonical spatial grid on prepare_path.
-- Covers long real Factorio routes (> 4096 nodes) with O(N) single-pass indexing
-- and lazy per-waypoint evaluation.
local AMBIGUITY_MAX_FULL_NODES = 32768

-- Per-VM weak cache mapping a path table to its canonical 4-tile spatial grid
-- and lazy per-(ring, waypoint) query results. Pure function of `path`.
local ambiguity_cache = setmetatable({}, {__mode = "k"})

function Navigation.reset_waypoint_motion(data)
  data.waypoint_motion = nil
  data.waypoint_scan_pending = nil
end

local function valid_motion(history, entity, path, waypoint, position, tick, surface_index)
  if not history or history.path ~= path or history.entity ~= entity
      or history.surface_index ~= surface_index or history.waypoint ~= waypoint then return false end
  local elapsed = tick - history.tick
  if elapsed <= 0 or elapsed > MAX_SAMPLE_TICKS then return false end
  local distance_sq = Util.distance_sq(position, history.position)
  local allowance = MAX_SAMPLE_SPEED * elapsed + CORRIDOR_TOLERANCE
  if entity.type == "character" then
    -- This engine value already includes exoskeletons and terrain modifiers.
    local speed = math.max(history.running_speed or 0, entity.character_running_speed or 0)
    allowance = speed * elapsed * 1.05 + CORRIDOR_TOLERANCE
  end
  return distance_sq <= allowance * allowance
end

local function segment_closest(px, py, from, to)
  local dx, dy = to.x - from.x, to.y - from.y
  local length_sq = dx * dx + dy * dy
  local t = 0
  if length_sq > 0 then
    t = math.max(0, math.min(1, ((px - from.x) * dx + (py - from.y) * dy) / length_sq))
  end
  local ex, ey = px - (from.x + t * dx), py - (from.y + t * dy)
  return ex * ex + ey * ey, t
end

local function segment_distance_sq(px, py, from, to)
  local dist_sq = segment_closest(px, py, from, to)
  return dist_sq
end

local function orient2d(a, b, c)
  return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
end

local function on_segment_box(a, b, p)
  return p.x >= math.min(a.x, b.x) - 1e-9 and p.x <= math.max(a.x, b.x) + 1e-9
    and p.y >= math.min(a.y, b.y) - 1e-9 and p.y <= math.max(a.y, b.y) + 1e-9
end

local function segments_intersect(a, b, c, d)
  local o1, o2 = orient2d(a, b, c), orient2d(a, b, d)
  local o3, o4 = orient2d(c, d, a), orient2d(c, d, b)
  if ((o1 > 0 and o2 < 0) or (o1 < 0 and o2 > 0))
      and ((o3 > 0 and o4 < 0) or (o3 < 0 and o4 > 0)) then
    return true
  end
  if math.abs(o1) <= 1e-9 and on_segment_box(a, b, c) then return true end
  if math.abs(o2) <= 1e-9 and on_segment_box(a, b, d) then return true end
  if math.abs(o3) <= 1e-9 and on_segment_box(c, d, a) then return true end
  if math.abs(o4) <= 1e-9 and on_segment_box(c, d, b) then return true end
  return false
end

local function grid_insert(grid, cx, cy, seg)
  local col = grid[cx]
  if not col then col = {}; grid[cx] = col end
  local cell = col[cy]
  if not cell then cell = {}; col[cy] = cell end
  cell[#cell + 1] = seg
end

-- Rasterize segment a -> b into every spatial cell it enters using 2D DDA.
-- Very long synthetic segments go to `long_segments` instead of flooding cells.
local function index_segment(grid, long_segments, seg, a, b, cell_size)
  local ax, ay = a.x / cell_size, a.y / cell_size
  local bx, by = b.x / cell_size, b.y / cell_size
  local cx, cy = math.floor(ax), math.floor(ay)
  local ex, ey = math.floor(bx), math.floor(by)
  if cx == ex and cy == ey then
    grid_insert(grid, cx, cy, seg)
    return
  end
  local steps = math.abs(ex - cx) + math.abs(ey - cy)
  if steps > AMBIGUITY_MAX_SEG_CELLS then
    long_segments[#long_segments + 1] = seg
    return
  end
  grid_insert(grid, cx, cy, seg)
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
      -- Crossing an exact cell corner: step both axes and include one corner neighbor.
      grid_insert(grid, cx + step_x, cy, seg)
      grid_insert(grid, cx, cy + step_y, seg)
      cx = cx + step_x
      cy = cy + step_y
      t_max_x = t_max_x + t_delta_x
      t_max_y = t_max_y + t_delta_y
    end
    grid_insert(grid, cx, cy, seg)
    if cx == ex and cy == ey then break end
  end
end

-- True when non-adjacent segment `s` (joining positions[s] -> positions[s+1])
-- creates genuine topological ambiguity at waypoint `i`: either the path folded
-- back / crossed itself (arc-length >> Euclidean distance), or an opposing
-- parallel track turns sharply back within the proximity radius. Densely
-- sampled straight runs and normal <= 120 deg turns stay non-ambiguous.
local function segment_conflicts(positions, cum, seg_len, i, s, radius_sq)
  local a, b = positions[s], positions[s + 1]
  local p = positions[i]
  if not a or not b or not p then return nil end
  local index_gap = s > i and (s - i) or (i - (s + 1))
  local dist_sq, t = segment_closest(p.x, p.y, a, b)
  if dist_sq > radius_sq then return nil end
  if index_gap < AMBIGUITY_INDEX_GAP then
    -- Handle sparse crossings where the incoming leg (i-1 -> i) directly
    -- intersects a non-adjacent segment >= 3 segment indices away.
    local prev = positions[i - 1]
    if prev and math.abs(s - (i - 1)) >= AMBIGUITY_INDEX_GAP and segments_intersect(prev, p, a, b) then
      return dist_sq
    end
    return nil
  end
  local s_arc = cum[s] + t * seg_len[s]
  local arc = math.abs(s_arc - cum[i])
  if arc <= 1e-6 then return nil end
  local dist = math.sqrt(dist_sq)
  if arc > 2.2 * dist then return dist_sq end
  if arc > 1.5 * dist and seg_len[s] > 1e-6 then
    local sx, sy = (b.x - a.x) / seg_len[s], (b.y - a.y) / seg_len[s]
    local prev = positions[i - 1]
    if prev and seg_len[i - 1] and seg_len[i - 1] > 1e-6 then
      local ix, iy = (p.x - prev.x) / seg_len[i - 1], (p.y - prev.y) / seg_len[i - 1]
      if ix * sx + iy * sy < -0.75 then return dist_sq end
    end
    local next_p = positions[i + 1]
    if next_p and seg_len[i] and seg_len[i] > 1e-6 then
      local ox, oy = (next_p.x - p.x) / seg_len[i], (next_p.y - p.y) / seg_len[i]
      if ox * sx + oy * sy < -0.75 then return dist_sq end
    end
  end
  return nil
end

local function eval_waypoint_conflicts(positions, cum, seg_len, grid, long_segments, seen, stamp, i, cell_size, ring, radius_sq)
  local p = positions[i]
  if not p then return nil, nil end
  local cx, cy = math.floor(p.x / cell_size), math.floor(p.y / cell_size)
  local best_sq, best_seg
  local checked = 0
  local exhausted = false
  local function visit(seg)
    if seen[seg] == stamp then return end
    seen[seg] = stamp
    -- Filter adjacent segments BEFORE debiting the candidate budget so dense
    -- nodes on our own leg never crowd out a crossing or parallel track.
    local index_gap = seg > i and (seg - i) or (i - (seg + 1))
    if index_gap < AMBIGUITY_INDEX_GAP and not (i > 1 and math.abs(seg - (i - 1)) >= AMBIGUITY_INDEX_GAP) then
      return
    end
    if checked >= AMBIGUITY_CELL_BUDGET then
      exhausted = true
      return
    end
    checked = checked + 1
    local d_sq = segment_conflicts(positions, cum, seg_len, i, seg, radius_sq)
    if d_sq and (not best_sq or d_sq < best_sq) then best_sq, best_seg = d_sq, seg end
  end
  local function visit_cell(gx, gy)
    local col = grid[gx]
    local cell = col and col[gy]
    if not cell then return end
    for k = 1, #cell do
      if exhausted or best_sq == 0 then return end
      visit(cell[k])
    end
  end
  -- Visit concentric Chebyshev rings center-out (ring 0 first, then ring 1, ...)
  -- so nearby crossings/parallel tracks are always inspected before distant cells.
  visit_cell(cx, cy)
  for r = 1, ring do
    if exhausted or best_sq == 0 then break end
    for ox = -r, r do
      visit_cell(cx + ox, cy - r)
      if exhausted or best_sq == 0 then break end
      visit_cell(cx + ox, cy + r)
      if exhausted or best_sq == 0 then break end
    end
    for oy = -r + 1, r - 1 do
      if exhausted or best_sq == 0 then break end
      visit_cell(cx - r, cy + oy)
      if exhausted or best_sq == 0 then break end
      visit_cell(cx + r, cy + oy)
    end
  end
  for k = 1, #long_segments do
    if exhausted or best_sq == 0 then break end
    visit(long_segments[k])
  end
  if exhausted and not best_sq then
    -- Conservative fallback when the candidate budget prevented completing the query.
    return 0, nil
  end
  return best_sq, best_seg
end

local function radius_to_ring(threshold_sq)
  local r = math.sqrt(threshold_sq)
  return math.max(1, math.min(AMBIGUITY_MAX_RING, math.ceil(r / AMBIGUITY_CELL_SIZE)))
end

-- Build the canonical history-independent 4-tile spatial grid for a path.
-- Waypoint conflict queries are evaluated lazily per exact ring and cached so
-- host and joining/reloaded peers always compute identical answers.
---@param path PathfinderWaypoint[]
---@return table?
function Navigation.prepare_path(path)
  if not path then return nil end
  local count = #path
  local cached = ambiguity_cache[path]
  if cached and cached.count == count then
    return cached
  end
  if count < AMBIGUITY_INDEX_GAP + 2 then
    cached = {count = count, empty = true}
    ambiguity_cache[path] = cached
    return cached
  end
  if count > AMBIGUITY_MAX_FULL_NODES then
    cached = {count = count, large = true}
    ambiguity_cache[path] = cached
    return cached
  end
  local positions, cum, seg_len = {}, {0}, {}
  local grid, long_segments = {}, {}
  for i = 1, count do
    local node = path[i]
    positions[i] = node and node.position or nil
  end
  for s = 1, count - 1 do
    local a, b = positions[s], positions[s + 1]
    if a and b then
      local len = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
      seg_len[s] = len
      cum[s + 1] = cum[s] + len
      index_segment(grid, long_segments, s, a, b, AMBIGUITY_CELL_SIZE)
    else
      seg_len[s] = 0
      cum[s + 1] = cum[s]
    end
  end
  cached = {
    count = count,
    positions = positions, cum = cum, seg_len = seg_len,
    grid = grid, long_segments = long_segments,
    seen = {}, stamp = 0,
    query_cache = {}, seg_cache = {}
  }
  ambiguity_cache[path] = cached
  return cached
end

-- Bounded local spatial check (at most LOOKAHEAD_NODES = 64 nodes ahead and
-- behind) for unprepared or huge (> 32768) paths, preserving O(1) read budgets.
local function local_ambiguity_window(path, center, ring)
  local count = #path
  local first = math.max(1, center - LOOKAHEAD_NODES)
  local last = math.min(count, center + LOOKAHEAD_NODES)
  local positions, cum, seg_len = {}, {}, {}
  local grid, long_segments = {}, {}
  for i = first, last do
    local node = path[i]
    positions[i] = node and node.position or nil
  end
  cum[first] = 0
  for s = first, last - 1 do
    local a, b = positions[s], positions[s + 1]
    if a and b then
      local len = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
      seg_len[s] = len
      cum[s + 1] = cum[s] + len
      index_segment(grid, long_segments, s, a, b, AMBIGUITY_CELL_SIZE)
    else
      seg_len[s] = 0
      cum[s + 1] = cum[s]
    end
  end
  local ring_radius = ring * AMBIGUITY_CELL_SIZE
  return {first = first, last = last, positions = positions, cum = cum, seg_len = seg_len,
    grid = grid, long_segments = long_segments, ring = ring,
    radius_sq = ring_radius * ring_radius, seen = {}, stamp = 0, results = {}, segs = {}}
end

local function query_prepared(prepared, index, ring, threshold_sq)
  if prepared.empty then return nil, nil end
  local rcache = prepared.query_cache[ring]
  local scache = prepared.seg_cache[ring]
  if not rcache then
    rcache, scache = {}, {}
    prepared.query_cache[ring] = rcache
    prepared.seg_cache[ring] = scache
  end
  local cached = rcache[index]
  if cached == nil then
    prepared.stamp = prepared.stamp + 1
    local ring_radius = ring * AMBIGUITY_CELL_SIZE
    local d_sq, seg = eval_waypoint_conflicts(prepared.positions, prepared.cum, prepared.seg_len,
      prepared.grid, prepared.long_segments, prepared.seen, prepared.stamp, index,
      AMBIGUITY_CELL_SIZE, ring, ring_radius * ring_radius)
    cached = d_sq or false
    rcache[index] = cached
    scache[index] = seg
  end
  if cached and cached <= threshold_sq then return cached, scache[index] end
  return nil, nil
end

-- Lookup conflict distance and conflicting segment without allocating
-- local_state on prepared paths.
local function lookup_conflict(prepared, local_state, path, index, threshold_sq)
  local ring = radius_to_ring(threshold_sq)
  if prepared and not prepared.large then
    return query_prepared(prepared, index, ring, threshold_sq)
  end
  local w = local_state and local_state.window
  if not w or w.ring ~= ring or index < w.first or index > w.last then
    w = local_ambiguity_window(path, index, ring)
    if local_state then local_state.window = w end
  end
  local cached = w.results[index]
  if cached == nil then
    w.stamp = w.stamp + 1
    local d_sq, seg = eval_waypoint_conflicts(w.positions, w.cum, w.seg_len, w.grid, w.long_segments,
      w.seen, w.stamp, index, AMBIGUITY_CELL_SIZE, ring, w.radius_sq)
    cached = d_sq or false
    w.results[index] = cached
    w.segs[index] = seg
  end
  if cached and cached <= threshold_sq then return cached, w.segs[index] end
  return nil, nil
end

-- Pre-warm the per-VM canonical spatial grid for persisted paths on load
-- (mutates only the per-VM weak cache, never storage).
function Navigation.prepare_persisted_paths(all_data)
  if not all_data then return end
  for _, data in pairs(all_data) do
    if data and data.goals then
      local limit = math.min(#data.goals, 3)
      for i = 1, limit do
        local goal = data.goals[i]
        if goal and goal.path and getmetatable(goal.path) == nil then
          Navigation.prepare_path(goal.path)
        end
      end
    end
  end
end

local function get_prepared(path)
  if not path then return nil end
  local count = #path
  local prepared = ambiguity_cache[path]
  if prepared and prepared.count == count then return prepared end
  -- Lazily build the canonical 4-tile grid for plain Factorio path tables so
  -- host, reloaded saves, and joining clients always compute identical results.
  if getmetatable(path) == nil then
    return Navigation.prepare_path(path)
  end
  return nil
end

---@param path PathfinderWaypoint[]
---@param index integer
---@param threshold_sq number
---@return boolean, number?
function Navigation.is_ambiguous_waypoint(path, index, threshold_sq)
  if not path or not threshold_sq or threshold_sq <= 0 then return false end
  local prepared = get_prepared(path)
  local d_sq = lookup_conflict(prepared, nil, path, index, threshold_sq)
  return d_sq ~= nil, d_sq
end

-- True when any waypoint in the local active window around `index` is
-- topologically ambiguous within `radius`, keeping non-ambiguous parts of a
-- route completely permissive.
---@param path PathfinderWaypoint[]
---@param index integer
---@param radius number
---@return boolean
function Navigation.path_has_ambiguity(path, index, radius)
  if not path or not index or not radius or radius <= 0 then return false end
  local count = #path
  if count < AMBIGUITY_INDEX_GAP + 2 then return false end
  local prepared = get_prepared(path)
  if prepared and prepared.empty then return false end
  local threshold_sq = radius * radius
  local lo = math.max(1, index - 2)
  local hi = math.min(count, index + Navigation.MAX_WAYPOINT_ADVANCES)
  local local_state = (not prepared or prepared.large) and {} or nil
  for i = lo, hi do
    if lookup_conflict(prepared, local_state, path, i, threshold_sq) then
      return true
    end
  end
  return false
end

-- A shortcut to path[target] is safe while it stays within the path margin of
-- the route it replaces: the pathfinder cleared that corridor. Distance to the
-- path changes by at most the distance moved, so samples within 3/4 of the
-- margin, half a margin apart, also prove the line between them. A check whose
-- worst case exceeds the remaining work budget is refused before sampling: the
-- actor then follows the explicit waypoints, and the margin is never enlarged.
local function shortcut_clear(path, from, target, position, margin, budget)
  local goal = path[target].position
  local dx, dy = goal.x - position.x, goal.y - position.y
  local samples = math.ceil(math.sqrt(dx * dx + dy * dy) / (margin / 2))
  local work = (samples + 1) * (target - from)
  if not (work <= budget.work) then return false end
  budget.work = budget.work - work
  local limit_sq = (margin * 3 / 4) ^ 2
  for sample = 0, samples do
    local t = samples > 0 and sample / samples or 0
    local px, py = position.x + dx * t, position.y + dy * t
    local clear = false
    for index = from, target - 1 do
      if segment_distance_sq(px, py, path[index].position, path[index + 1].position) <= limit_sq then
        clear = true; break
      end
    end
    if not clear then return false end
  end
  return true
end

-- An actor past a node along its incoming segment, e.g. a car whose turning
-- circle overshot it, must not steer back to it.
local function passed_waypoint(path, index, position)
  local incoming = path[index - 1] and path[index - 1].position
  if not incoming then return true end
  local waypoint = path[index].position
  return (position.x - waypoint.x) * (waypoint.x - incoming.x)
    + (position.y - waypoint.y) * (waypoint.y - incoming.y) >= 0
end

-- In a topologically ambiguous region (crossing or close parallel branch),
-- require observed displacement that actually crossed the incoming segment's
-- end plane in the forward direction and stayed on this track's side of the
-- nearest conflicting segment.
local function crossed_incoming_plane(path, index, prev_pos, position, reach, clearance, conflict_sq, conflict_seg, threshold_sq)
  local incoming = path[index - 1] and path[index - 1].position
  if not incoming then return false end
  local waypoint = path[index].position
  local dx, dy = waypoint.x - incoming.x, waypoint.y - incoming.y
  local seg_len_sq = dx * dx + dy * dy
  if seg_len_sq <= 0 then return false end
  local d0 = (prev_pos.x - waypoint.x) * dx + (prev_pos.y - waypoint.y) * dy
  local d1 = (position.x - waypoint.x) * dx + (position.y - waypoint.y) * dy
  if d0 > 0 or d1 < 0 or d1 <= d0 then return false end
  local mx, my = position.x - prev_pos.x, position.y - prev_pos.y
  local move_len_sq = mx * mx + my * my
  if move_len_sq <= 0 then return false end
  -- Motion must advance mostly along the incoming segment (within 60 deg),
  -- rejecting perpendicular motion on an intersecting branch.
  local align = mx * dx + my * dy
  if align <= 0 or align * align < 0.25 * move_len_sq * seg_len_sq then return false end
  local t = -d0 / (d1 - d0)
  local cx, cy = prev_pos.x + mx * t, prev_pos.y + my * t
  local lat_sq = (cx - waypoint.x) ^ 2 + (cy - waypoint.y) ^ 2
  local limit = math.max(reach, (clearance or 0) * 0.75)
  if conflict_sq and conflict_sq > 0 then
    limit = math.min(limit, math.max(REACH, math.sqrt(conflict_sq) * 0.45))
  end
  if lat_sq <= limit * limit then return true end
  if conflict_seg and lat_sq < threshold_sq then
    local ca = path[conflict_seg] and path[conflict_seg].position
    local cb = path[conflict_seg + 1] and path[conflict_seg + 1].position
    if ca and cb then
      -- Turning overshoot that swings away from the conflicting segment stays
      -- strictly closer to this waypoint than to the conflicting branch.
      return segment_distance_sq(cx, cy, ca, cb) > lat_sq
    end
  end
  return false
end

-- Proximity alone is not proof of progress: a stationary actor would consume
-- one nearby corner per update and steer through the obstacle the path goes
-- round. Nodes inside the radius are consumed once the actor has reached or
-- passed them, or while the line to the next node stays in the clearance the
-- pathfinder checked for this path. Topologically ambiguous waypoints (whose
-- proximity radius reaches a conflicting non-adjacent segment >= 3 indices
-- away) disable `passed_waypoint` and require small physical proximity,
-- observed crossing of the incoming segment's plane, a certified corridor
-- shortcut, or monotonic smooth-trajectory progress. Possible travel is not
-- progress, so where an update could overshoot a corner or ambiguous region
-- the actor steers every tick instead (Navigation.near_unproven_waypoint). A
-- node also counts as reached when the movement observed over the last tick, a
-- single straight physics step, came within the tolerance: a fast character can
-- step across a node's tolerance every tick without either end landing in it.
-- This has its own advance budget, so a drained backlog cannot leave the actor
-- steering towards a node beside it.
local function advance_nearby(path, index, position, step_from, observed_from, threshold_sq, clearance, budget, reach,
    prepared, local_state, max_advances)
  local from, advanced = math.max(1, index - 1), 0
  local limit = max_advances or Navigation.MAX_WAYPOINT_ADVANCES
  local reach_sq = reach * reach
  local base_small_reach = reach > REACH and math.min(reach, VEHICLE_SMALL_REACH) or REACH
  local base_small_reach_sq = base_small_reach * base_small_reach
  while advanced < limit and index < #path
      and path[index].position and path[index + 1].position do
    local waypoint = path[index].position
    local distance_sq = Util.distance_sq(position, waypoint)
    if distance_sq >= threshold_sq then break end
    local ok = distance_sq <= base_small_reach_sq
      or (step_from and segment_distance_sq(waypoint.x, waypoint.y, step_from, position) <= base_small_reach_sq)
      or index == 1
    if not ok then
      local conflict_sq, conflict_seg = lookup_conflict(prepared, local_state, path, index, threshold_sq)
      if conflict_sq then
        -- Keep physical body reach strictly below the distance to the nearest
        -- conflicting segment so a parallel branch cannot consume this node,
        -- while still letting a vehicle clear waypoints inside its turning circle.
        local ambig_reach = base_small_reach
        if reach > base_small_reach and conflict_sq > 0 then
          ambig_reach = math.min(reach, math.max(base_small_reach, math.sqrt(conflict_sq) * 0.9))
        end
        local ambig_reach_sq = ambig_reach * ambig_reach
        ok = distance_sq <= ambig_reach_sq
          or (step_from and segment_distance_sq(waypoint.x, waypoint.y, step_from, position) <= ambig_reach_sq)
          or (observed_from and crossed_incoming_plane(path, index, observed_from, position, reach, clearance,
            conflict_sq, conflict_seg, threshold_sq))
          or (clearance and clearance > 0 and shortcut_clear(path, from, index + 1, position, clearance, budget))
      else
        ok = distance_sq <= reach_sq
          or passed_waypoint(path, index, position)
          or (step_from and segment_distance_sq(waypoint.x, waypoint.y, step_from, position) <= reach_sq)
          or (clearance and clearance > 0 and shortcut_clear(path, from, index + 1, position, clearance, budget))
      end
    end
    if not ok then break end
    index = index + 1
    advanced = advanced + 1
  end
  return index, advanced
end

-- Returns the incoming segment when path[index] continues it straight ahead.
local function straight_node(path, index)
  if index <= 1 or index >= #path then return nil end
  local incoming, waypoint, outgoing = path[index - 1], path[index], path[index + 1]
  if not incoming or not waypoint or not outgoing
      or not incoming.position or not waypoint.position or not outgoing.position then return nil end
  local before, target, after = incoming.position, waypoint.position, outgoing.position
  local ax, ay = target.x - before.x, target.y - before.y
  local bx, by = after.x - target.x, after.y - target.y
  local length_a_sq, length_b_sq = ax * ax + ay * ay, bx * bx + by * by
  if length_a_sq == 0 or length_b_sq == 0 or ax * bx + ay * by <= 0 then return nil end
  local cross = ax * by - ay * bx
  -- An absolute endpoint tolerance avoids accepting a distant corner merely
  -- because its very long segments have a small angle between them.
  if cross * cross > COLLINEAR_TOLERANCE ^ 2 * length_a_sq then return nil end
  return ax, ay, length_a_sq
end

local function straight_corridor(path, index, previous, position)
  local ax, ay, length_a_sq = straight_node(path, index)
  if not ax then return nil end
  local target = path[index].position

  local px, py = previous.x - target.x, previous.y - target.y
  local cx, cy = position.x - target.x, position.y - target.y
  local previous_cross, current_cross = ax * py - ay * px, ax * cy - ay * cx
  local corridor_sq = CORRIDOR_TOLERANCE ^ 2 * length_a_sq
  if previous_cross * previous_cross > corridor_sq or current_cross * current_cross > corridor_sq then return nil end
  return ax, ay, px, py, cx, cy
end

local function crossed_straight_waypoint(path, index, previous, position)
  local ax, ay, px, py, cx, cy = straight_corridor(path, index, previous, position)
  if not ax then return false end
  return ax * px + ay * py <= 0 and ax * cx + ay * cy >= 0
    and ax * (position.x - previous.x) + ay * (position.y - previous.y) > 0
end

-- Consume observed, already-passed straight nodes, keeping corners and the last
-- path node explicit. Work is bounded; a retained sweep lets later scans finish
-- a dense run without steering back towards nodes that were physically passed.
---@param data PlayerMoveData
---@param entity LuaEntity
---@param path PathfinderWaypoint[]
---@param threshold_sq number
---@param tick uint32
---@param clearance? number margin the pathfinder kept clear around this path; nil when unknown
---@param reach? number distance at which a waypoint counts as reached; a vehicle's own size
---@return integer advanced, boolean pending_scan
function Navigation.advance_waypoints(data, entity, path, threshold_sq, tick, clearance, reach)
  if not path or #path == 0 then Navigation.reset_waypoint_motion(data); return 0, false end
  local position = entity.position
  local surface_index = entity.surface and entity.surface.index
  local index = math.max(1, math.min(data.current_waypoint or 1, #path))
  local history = data.waypoint_motion
  local observed = valid_motion(history, entity, path, index, position, tick, surface_index)
  local previous = observed and (history.sweep_start or history.position)
  local endpoint = observed and (history.sweep_end or position)
  if observed and history.sweep_end then
    local ax, ay = straight_corridor(path, index, history.position, position)
    if ax and ax * (history.position.x - endpoint.x) + ay * (history.position.y - endpoint.y) <= 0
        and ax * (position.x - endpoint.x) + ay * (position.y - endpoint.y) >= 0 then
      -- Overlapping evidence can extend the same sweep after a small reversal.
      -- Requiring the samples to equal its endpoint would lose later travel
      -- while a very dense backlog was still being consumed.
      endpoint = position
    end
  end
  local advanced, nearby = 0, 0
  local max_advances = Navigation.MAX_WAYPOINT_ADVANCES

  local step_from = observed and tick - history.tick == 1 and history.position or nil
  local observed_from = observed and history.position or nil
  local prepared = get_prepared(path)
  local local_state = (not prepared or prepared.large) and {} or nil
  local budget = {work = SHORTCUT_WORK}
  if not (observed and data.waypoint_scan_pending) then
    index, nearby = advance_nearby(path, index, position, step_from, observed_from, threshold_sq, clearance, budget,
      math.max(reach or 0, REACH), prepared, local_state, max_advances)
  end
  local sweep_limit = max_advances - nearby
  if observed then
    while advanced < sweep_limit
        and crossed_straight_waypoint(path, index, previous, endpoint) do
      index = index + 1
      advanced = advanced + 1
    end
    -- A saved sweep stays valid while the vehicle drifts during bounded scans.
    -- New motion is a separate piece of evidence when it cannot extend that
    -- same straight corridor; it must independently cross the next waypoint.
    if advanced < sweep_limit and history.sweep_end then
      previous, endpoint = history.position, position
      while advanced < sweep_limit
          and crossed_straight_waypoint(path, index, previous, endpoint) do
        index = index + 1
        advanced = advanced + 1
      end
    end
  end
  local total_so_far = advanced + nearby
  local pending = observed and total_so_far == max_advances
    and crossed_straight_waypoint(path, index, previous, endpoint) or false
  if observed and total_so_far == max_advances and not pending
      and history.sweep_end and crossed_straight_waypoint(path, index, history.position, position) then
    -- The old sweep may end exactly at the work limit. Do not lose a newer
    -- observed segment merely because there was no budget to inspect it yet.
    previous, endpoint = history.position, position
    pending = true
  end
  if observed and data.waypoint_scan_pending and not pending and total_so_far < max_advances then
    -- The backlog drained in this update. Continue to the nodes beside the
    -- actor, or it would steer towards one of them until the next update.
    local extra
    index, extra = advance_nearby(path, index, position, step_from, observed_from, threshold_sq, clearance, budget,
      math.max(reach or 0, REACH), prepared, local_state, max_advances - total_so_far)
    nearby = nearby + extra
  end
  data.current_waypoint = index
  data.waypoint_scan_pending = pending or nil
  data.waypoint_motion = {
    path = path, entity = entity, surface_index = surface_index,
    position = {x = position.x, y = position.y}, tick = tick, waypoint = index,
    running_speed = entity.type == "character" and entity.character_running_speed or nil,
    sweep_start = pending and {x = previous.x, y = previous.y} or nil,
    sweep_end = pending and {x = endpoint.x, y = endpoint.y} or nil
  }
  return advanced + nearby, pending
end

-- True while the actor could reach or overshoot a waypoint before the next
-- update, and observed motion along a straight corridor cannot prove it was
-- passed: the current waypoint while the actor is off its corridor, or any
-- corner, topologically ambiguous waypoint, or the destination within one
-- update's travel along the path. The actor then steers every tick. On an open
-- straight run it keeps the configured update interval.
---@param path PathfinderWaypoint[]
---@param index integer
---@param position MapPosition
---@param step number distance the actor can travel in one update
---@param threshold_sq? number proximity threshold squared for ambiguity lookup
---@return boolean
function Navigation.near_unproven_waypoint(path, index, position, step, threshold_sq)
  if index >= #path or not path[index] or not path[index].position then return false end
  local horizon = step + REACH
  local travelled = math.sqrt(Util.distance_sq(position, path[index].position))
  if travelled > horizon then return false end
  local prepared = threshold_sq and get_prepared(path) or nil
  local local_state = threshold_sq and (not prepared or prepared.large) and {} or nil
  if threshold_sq and lookup_conflict(prepared, local_state, path, index, threshold_sq) then return true end
  if not straight_corridor(path, index, position, position) then return true end
  local last = math.min(#path, index + LOOKAHEAD_NODES)
  for node = index + 1, last do
    if not path[node].position then return true end
    travelled = travelled + math.sqrt(Util.distance_sq(path[node - 1].position, path[node].position))
    if travelled > horizon then return false end
    if node == #path or not straight_node(path, node)
        or (threshold_sq and lookup_conflict(prepared, local_state, path, node, threshold_sq)) then return true end
  end
  -- Nodes beyond the scan may still be reachable: assume one is a corner.
  return last < #path
end

-- Set character walking state
---@param character LuaEntity
---@param waypoint_pos MapPosition
function Navigation.set_character_walking(character, waypoint_pos)
  local direction = Navigation.get_character_direction(character.position, waypoint_pos)
  if direction then
    character.walking_state = { walking = true, direction = direction }
  else
    character.walking_state = { walking = false, direction = defines.direction.north }
  end
end

-- Set vehicle riding state
---@param vehicle LuaEntity
---@param target_pos MapPosition
---@param speed_limit? number
---@param braking_overshoots? boolean one tick of braking would end below the limit
---@param precise_steering? boolean
---@param coast_speed? number
---@param tracking? table
function Navigation.set_vehicle_riding(vehicle, target_pos, speed_limit, braking_overshoots, precise_steering, coast_speed, tracking)
  local riding = Navigation.get_vehicle_riding_state(vehicle, target_pos, speed_limit, precise_steering, coast_speed, tracking)
  -- Braking power grows as speed falls, and the brake pedal reverses once the
  -- vehicle stops, so the last braking step towards a crawl overshoots into
  -- reverse. Finish that step at the limit and coast.
  local speed = vehicle.speed or 0
  if braking_overshoots and riding.acceleration == defines.riding.acceleration.braking then
    vehicle.speed = speed > 0 and speed_limit or -speed_limit
    riding.acceleration = defines.riding.acceleration.nothing
  end
  vehicle.riding_state = riding
end

return Navigation
