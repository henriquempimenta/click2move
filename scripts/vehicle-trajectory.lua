-- A reference trajectory inside the corridor of a pathfinder polyline.
-- Straight grid runs become one segment. Corners get tangent circular fillets
-- only when their clearance is known; half-leg trims cannot overlap. Where a
-- corner allows and the vehicle is not already at top speed, a racing line
-- across both sides of the corridor widens its turn, and multi-corner bridges
-- smooth lane shifts, S-bends, hairpins/U-turns, and obstacle detours. Every
-- curve is certified against the original unsimplified polyline corridor.
-- A bounded refit then shares space across neighboring bends, and a terminal
-- circle can stop at the goal without preserving the final waypoint heading.
local Trajectory = {}
-- Saved arc-length anchors belong to a particular reference construction.
-- Bump when construction changes, so old anchors are remapped via the raw path.
Trajectory.REVISION = 8

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
local TAU = 2 * math.pi
local PROJECT_NEIGHBORS = 2
-- Projections this close in offset are ties (overlapping legs).
local TIE_DISTANCE = 1e-4
local SIMPLIFY_NODES = 64
local SIMPLIFY_WORK = 2048
local MERGE_CORNERS = 8
local MERGE_EDGES = 64
local MERGE_WORK = 8192
-- Set for one build: whether 2-corner chamfer merges keep the strict shares,
-- and whether a wider share was used.
local strict_chamfers, widened_chamfer = false, false
-- Racing lines are built to this share of the clearance; the rest absorbs
-- the certificate's sampling interval.
local RACING_SHARE = .9
-- A racing line replaces a fillet only when it is clearly wider.
local RACING_GAIN = 1.05
local RACING_WORK = 2048
-- At most this many corners are smoothed by one curve across them.
local BRIDGE_CORNERS = 4
local BRIDGE_WORK = 16384
-- Share of the bridge budget the 4-corner obstacle detour may spend.
local DETOUR_WORK = 4096
local DETOUR_TIME_RATIO = 0.95
local POLISH_WORK = 8192
local TERMINAL_WORK = 1024
local TERMINAL_PIECES = 16

-- Deterministic weighted work, shared by all optional refinement stages.
-- Elapsed-time cutoffs could produce different curves on multiplayer peers.
-- Required linear construction still finishes when refinement runs out.
Trajectory.WORK_LIMIT = 32768
local function budget(limit, parent)
  local work = {limit = limit, remaining = limit, used = 0, parent = parent}
  work.build = parent and parent.build or work
  return work
end
local function active(work) return not work.exhausted and work.remaining > 0 end
local function spend(work, cost)
  if work.exhausted or work.remaining < cost then work.exhausted = true; return false end
  if work.parent and not spend(work.parent, cost) then work.exhausted = true; return false end
  work.remaining, work.used = work.remaining - cost, work.used + cost
  return true
end
local function construct(work, cost)
  if not spend(work, cost) then return false end
  local build = work.build or work
  build.attempts = (build.attempts or 0) + 1
  return true
end
local certify_pieces

local function copy(p) return {x = p.x, y = p.y} end
local function distance(a, b)
  return math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
end
local function clamp(value, low, high) return math.max(low, math.min(high, value)) end

local function segment_distance_sq(px, py, a, b)
  local dx, dy = b.x - a.x, b.y - a.y
  local length = dx * dx + dy * dy
  local t = length > 0 and clamp(((px - a.x) * dx + (py - a.y) * dy) / length, 0, 1) or 0
  return (px - a.x - t * dx) ^ 2 + (py - a.y - t * dy) ^ 2
end

local function segment_at(plan, s)
  local low, high = 1, #plan.segments
  while low < high do
    local middle = math.floor((low + high) / 2)
    if plan.segments[middle].end_s < s then low = middle + 1 else high = middle end
  end
  return low
end

local function segment_at_source(plan, source)
  local low, high = 1, #plan.segments
  while low < high do
    local middle = math.floor((low + high) / 2)
    if plan.segments[middle].path_end < source then low = middle + 1 else high = middle end
  end
  return low
end

local function fraction(value, low, high)
  return high > low and clamp((value - low) / (high - low), 0, 1) or 0
end

-- Original path distance corresponding to reference distance s. The source
-- distance traverses the trimmed original subpath linearly along its arc.
function Trajectory.source_distance(plan, s)
  if #plan.segments == 0 then return 0 end
  s = clamp(s, 0, plan.total_length)
  local segment = plan.segments[segment_at(plan, s)]
  local t = fraction(s, segment.start_s, segment.end_s)
  return segment.path_start + t * (segment.path_end - segment.path_start)
end

-- Reference distance corresponding to a cumulative original path distance.
function Trajectory.at_source(plan, source)
  if #plan.segments == 0 then return 0 end
  source = clamp(source, 0, plan.path_distances[#plan.path_distances] or 0)
  local segment = plan.segments[segment_at_source(plan, source)]
  local t = fraction(source, segment.path_start, segment.path_end)
  return segment.start_s + t * (segment.end_s - segment.start_s)
end

local function append(plan, segment, length)
  if length <= 0 then return end
  segment.start_s, segment.end_s = plan.total_length, plan.total_length + length
  segment.length = length
  plan.total_length = segment.end_s
  plan.segments[#plan.segments + 1] = segment
end

local function append_line(plan, a, b, source_start, source_end, first, last)
  local length = distance(a, b)
  if length <= 1e-9 then return end
  append(plan, {kind = "line", a = copy(a), b = copy(b),
    tangent = {x = (b.x - a.x) / length, y = (b.y - a.y) / length},
    path_start = source_start, path_end = source_end,
    source_start = first, source_end = last}, length)
end

local function collapse(path, distances)
  local points = {}
  local previous, source = nil, 0
  for index, waypoint in ipairs(path) do
    local p = waypoint.position
    if previous then source = source + distance(previous, p) end
    distances[index], previous = source, p
    local last = points[#points]
    if last and last.position.x == p.x and last.position.y == p.y then
      last.index, last.source = index, distances[index]
    else
      local current
      while #points >= 2 do
        local a, b = points[#points - 1].position, points[#points].position
        local ax, ay, bx, by = b.x - a.x, b.y - a.y, p.x - b.x, p.y - b.y
        if ax * by - ay * bx ~= 0 or ax * bx + ay * by <= 0 then break end
        current = points[#points]
        points[#points] = nil
      end
      if current then
        current.position.x, current.position.y = p.x, p.y
        current.index, current.source = index, distances[index]
      else current = {position = copy(p), index = index, source = distances[index]} end
      points[#points + 1] = current
    end
  end
  for index, p in ipairs(points) do p.original_index = index end
  return points
end

-- Bounded Douglas-Peucker replaces grid staircases by chords. First try the
-- whole path as one span so long diagonal staircases do not retain 64-node
-- chunk seams; when refinement budget is small or exhausted, fixed 64-node
-- chunks still compress in one linear pass without charging optional work.
local function simplify(points, clearance, protected, work)
  if #points < 3 or clearance <= 0 then return points end
  protected = protected or {}
  for index = 2, #points - 1 do
    local a, b, c = points[index - 1].position, points[index].position, points[index + 1].position
    local ax, ay, bx, by = b.x - a.x, b.y - a.y, c.x - b.x, c.y - b.y
    if ax * by - ay * bx == 0 and ax * bx + ay * by < 0 then
      protected[index - 1], protected[index], protected[index + 1] = true, true, true
    end
  end
  local result = {points[1]}
  for first = 1, #points - 1, SIMPLIFY_NODES do
    local stack = {{first, math.min(first + SIMPLIFY_NODES, #points), true}}
    while #stack > 0 do
      local range = table.remove(stack)
      local from, to = range[1], range[2]
      if not range[3] and not spend(work, to - from + 2) then
        for index = from + 1, to do result[#result + 1] = points[index] end
      else
        local a, b = points[from].position, points[to].position
        local maximum, split, forced = 0, nil, nil
        for index = from + 1, to - 1 do
          local point = points[index].position
          local error = segment_distance_sq(point.x, point.y, a, b)
          if error > maximum then maximum, split = error, index end
          if protected[index] then forced = index; break end
        end
        if not forced and a.x == b.x and a.y == b.y and to > from + 1 then
          forced = split or math.floor((from + to) / 2)
        end
        if forced or maximum > clearance * clearance then
          split = forced or split
          stack[#stack + 1], stack[#stack + 2] = {split, to}, {from, split}
        else
          local endpoint = points[to]
          result[#result + 1] = {position = endpoint.position, index = endpoint.index,
            source = endpoint.source, original_index = endpoint.original_index,
            incoming_error = math.sqrt(maximum)}
        end
      end
    end
  end
  -- Post-pass: top-down DP can split at an intermediate corner whose
  -- distance to the end-to-end chord is slightly larger than the true corner
  -- (e.g. grid-jog+90 with a 150-tile approach), and every chunk boundary is
  -- kept (seams along a long staircase). Collapse such an un-protected joint
  -- when the combined chord stays within clearance. Longer paths only revisit
  -- their chunk seams, so other joints keep the chunked simplification.
  local compact = #points <= SIMPLIFY_NODES
  if #result >= 3 and active(work) then
    local idx = 2
    while idx <= #result - 1 and active(work) do
      local prev_pt, cur_pt, next_pt = result[idx - 1], result[idx], result[idx + 1]
      local from_orig, to_orig = prev_pt.original_index, next_pt.original_index
      local seam = (cur_pt.original_index - points[1].original_index) % SIMPLIFY_NODES == 0
      if (compact or seam) and not protected[cur_pt.original_index] and to_orig > from_orig + 1
          and spend(work, to_orig - from_orig + 2) then
        local a, b = prev_pt.position, next_pt.position
        local maximum, forced = 0, false
        for orig_i = from_orig + 1, to_orig - 1 do
          if protected[orig_i] then forced = true; break end
          local p = points[orig_i].position
          local err = segment_distance_sq(p.x, p.y, a, b)
          if err > maximum then maximum = err end
        end
        -- A merge must not raise the error later corners lose from their
        -- clearance (racing subtracts it); along a staircase it does not grow.
        local kept = math.max(cur_pt.incoming_error or 0, next_pt.incoming_error or 0) + 1e-6
        local limit = math.min(clearance * clearance, kept * kept)
        if not forced and not (a.x == b.x and a.y == b.y) and maximum <= limit then
          next_pt.incoming_error = math.sqrt(maximum)
          table.remove(result, idx)
        else
          idx = idx + 1
        end
      else
        idx = idx + 1
      end
    end
  end
  return result
end

local function arc_coordinates(segment, t)
  if t == 0 then return segment.a.x, segment.a.y elseif t == 1 then return segment.b.x, segment.b.y end
  local angle = math.abs(segment.sweep) * t
  local sign = segment.sweep > 0 and 1 or -1
  local along = segment.radius * math.sin(angle)
  local across = segment.radius * 2 * math.sin(angle / 2) ^ 2 * sign
  local ux, uy = segment.tangent.x, segment.tangent.y
  return segment.a.x + ux * along - uy * across,
    segment.a.y + uy * along + ux * across
end

local function arc_position(segment, t)
  local x, y = arc_coordinates(segment, t)
  return {x = x, y = y}
end

local function fillet(before, vertex, after, clearance)
  local a, b, c = before.position, vertex.position, after.position
  local incoming, outgoing = distance(a, b), distance(b, c)
  local ux, uy = (b.x - a.x) / incoming, (b.y - a.y) / incoming
  local vx, vy = (c.x - b.x) / outgoing, (c.y - b.y) / outgoing
  local cross, dot = ux * vy - uy * vx, clamp(ux * vx + uy * vy, -1, 1)
  local sweep = atan2(cross, dot)
  local angle = math.abs(sweep)
  if angle == 0 or math.pi - angle < 0.00000001 then return nil end
  local tangent_half = math.tan(angle / 2)
  local radius_limit = clearance / (2 * math.sin(angle / 4) ^ 2)
  local trim = math.min(radius_limit * tangent_half, incoming / 2, outgoing / 2)
  local radius = trim / tangent_half
  if radius <= 0 or radius == math.huge then return nil end
  local sign = sweep > 0 and 1 or -1
  local start = {x = b.x - ux * trim, y = b.y - uy * trim}
  local finish = {x = b.x + vx * trim, y = b.y + vy * trim}
  local center = {x = start.x - uy * sign * radius, y = start.y + ux * sign * radius}
  return {kind = "arc", a = start, b = finish, center = center, radius = radius,
    start_angle = atan2(start.y - center.y, start.x - center.x), sweep = sweep,
    tangent = {x = ux, y = uy}, trim = trim,
    path_start = vertex.source - trim / incoming * (vertex.source - before.source),
    path_end = vertex.source + trim / outgoing * (after.source - vertex.source),
    source_start = before.index, source_end = after.index}
end

local function certify(arc, original, first, last, clearance, work)
  local safe, bound = certify_pieces({arc}, original, first, last, clearance, work)
  if safe then arc.certificate_error = bound end
  return safe
end

local function merged_fillet(points, corners, original, first, last, clearance, work)
  if not construct(work, 8) then return nil end
  local sweep, largest = 0, 0
  for index = first, last do
    local corner = corners[index]
    if corner == nil then
      if not construct(work, 4) then return nil end
      corner = fillet(points[index - 1], points[index], points[index + 1], clearance)
      corners[index] = corner or false
    end
    if not corner or sweep * corner.sweep < 0 then return nil end
    sweep, largest = sweep + corner.sweep, math.max(largest, corner.radius)
  end
  local angle = math.abs(sweep)
  if angle < .00001 or angle >= math.pi - .00001 then return nil end
  local before, entry, exit, after = points[first - 1], points[first], points[last], points[last + 1]
  local a, b, c, d = before.position, entry.position, exit.position, after.position
  local incoming, outgoing = distance(a, b), distance(c, d)
  local ux, uy, vx, vy = (b.x - a.x) / incoming, (b.y - a.y) / incoming,
    (d.x - c.x) / outgoing, (d.y - c.y) / outgoing
  local cross = ux * vy - uy * vx
  if math.abs(cross) < 1e-9 then return nil end
  local dx, dy = c.x - b.x, c.y - b.y
  local to_vertex = (dx * vy - dy * vx) / cross
  local from_vertex = (ux * dy - uy * dx) / cross
  if to_vertex < 0 or from_vertex < 0 then return nil end
  local tangent_half = math.tan(angle / 2)
  local radius_limit = clearance / (2 * math.sin(angle / 4) ^ 2)
  local max_trim = math.min(to_vertex + incoming / 2, from_vertex + outgoing / 2)
  local min_trim = math.max(to_vertex, from_vertex)
  if max_trim < min_trim then return nil end
  -- For 2-corner chamfers, also try wider shares when the chamfer shortcut
  -- pushes the exterior vertex inward. Keep 3+ corner merges strict so a
  -- 4-corner 180-deg hairpin never partially merges 3 corners at high margin.
  -- On a short jog the wide arc can swallow the joints its opposite-turning
  -- neighbours need for S-bend bridges, leaving them tight fillets instead.
  -- Trajectory.build then also tries the strict shares and keeps the faster.
  local wide = last == first + 1 and not strict_chamfers
  local shares = wide and {1, .95, 1.25, 1.5, 1.8, 2.2} or {1, .95}
  for _, share in ipairs(shares) do
    local trim = math.min(radius_limit * share * tangent_half, max_trim)
    local radius = trim / tangent_half
    if trim >= min_trim and radius > largest then
      if share > 1 then widened_chamfer = true end
      local sign = sweep > 0 and 1 or -1
      local entry_trim = trim == to_vertex + incoming / 2 and incoming / 2 or trim - to_vertex
      local exit_trim = trim == from_vertex + outgoing / 2 and outgoing / 2 or trim - from_vertex
      local start = {x = b.x - ux * entry_trim, y = b.y - uy * entry_trim}
      local finish = {x = c.x + vx * exit_trim, y = c.y + vy * exit_trim}
      local center = {x = start.x - uy * sign * radius, y = start.y + ux * sign * radius}
      local arc = {kind = "arc", a = start, b = finish, center = center, radius = radius,
        start_angle = atan2(start.y - center.y, start.x - center.x), sweep = sweep,
        tangent = {x = ux, y = uy}, merged_corners = last - first + 1, last_corner = last,
        path_start = entry.source - entry_trim / incoming * (entry.source - before.source),
        path_end = exit.source + exit_trim / outgoing * (after.source - exit.source),
        source_start = before.index, source_end = after.index}
      if certify(arc, original, before.original_index, after.original_index, clearance, work) then return arc end
    end
  end
end

local function merge_corners(points, corners, original, clearance, work)
  local function ensure_corner(idx)
    if idx < 2 or idx > #points - 1 then return nil end
    local c = corners[idx]
    if c == nil then
      if not construct(work, 4) then return nil end
      c = fillet(points[idx - 1], points[idx], points[idx + 1], clearance)
      corners[idx] = c or false
    end
    return c or nil
  end
  local first = 2
  while first < #points - 1 and active(work) do
    local best
    for last = math.min(first + MERGE_CORNERS - 1, #points - 1), first + 1, -1 do
      local merged = merged_fillet(points, corners, original, first, last, clearance, work)
      if merged then
        -- Do not swallow all but the final corner of a same-sign cluster if
        -- that final corner has a tight fillet and no same-sign partner after
        -- it (e.g. 4-corner 180-deg native-hairpin at margins 3, 4, 5).
        local next_idx = last + 1
        local next_c = ensure_corner(next_idx)
        local strands_singleton = false
        if next_c and next_c.sweep * merged.sweep > 0 and next_c.radius < merged.radius * 0.55 then
          local after_next = ensure_corner(next_idx + 1)
          if not (after_next and after_next.sweep * merged.sweep > 0) then
            strands_singleton = true
          end
        end
        if not strands_singleton then
          best = merged
          break
        end
      end
    end
    if best then corners[first], first = best, best.last_corner + 1 else first = first + 1 end
  end
end

local function arc_from(start, tangent, radius, sweep)
  local sign = sweep > 0 and 1 or -1
  local center = {x = start.x - tangent.y * sign * radius, y = start.y + tangent.x * sign * radius}
  local arc = {kind = "arc", a = copy(start), center = center, radius = radius,
    start_angle = atan2(start.y - center.y, start.x - center.x), sweep = sweep, tangent = copy(tangent)}
  local along, across = radius * math.sin(math.abs(sweep)), radius * 2 * math.sin(math.abs(sweep) / 2) ^ 2 * sign
  arc.b = {x = start.x + tangent.x * along - tangent.y * across, y = start.y + tangent.y * along + tangent.x * across}
  local cosine, sine = math.cos(sweep), math.sin(sweep)
  return arc, {x = tangent.x * cosine - tangent.y * sine, y = tangent.y * cosine + tangent.x * sine}
end

local function racing_fits(radius, half, clearance, tangent_half)
  local run = half - (radius - clearance) * tangent_half
  return run >= 0 and run * run >= 4 * radius * clearance - clearance * clearance
end

local function racing(before, vertex, after, clearance, certified_clearance, original, work, minimum, target_radius, certify_all)
  -- When the inside fillet already reaches the vehicle's top-speed critical
  -- radius, swinging outside only adds path length for zero speed gain.
  if target_radius and target_radius < math.huge and minimum >= target_radius * 0.995 then
    return nil
  end
  if not construct(work, 24) then return nil end
  if clearance <= 0 then return nil end
  local a, b, c = before.position, vertex.position, after.position
  local incoming, outgoing = distance(a, b), distance(b, c)
  local ux, uy = (b.x - a.x) / incoming, (b.y - a.y) / incoming
  local vx, vy = (c.x - b.x) / outgoing, (c.y - b.y) / outgoing
  local cross, dot = ux * vy - uy * vx, clamp(ux * vx + uy * vy, -1, 1)
  local turn = math.abs(atan2(cross, dot))
  if turn < 0.001 or math.pi - turn < 0.001 then return nil end
  local sign = cross > 0 and 1 or -1
  local room = clearance * RACING_SHARE
  if target_radius and target_radius < math.huge then
    local needed_room = target_radius * 1.03 * (2 * math.sin(turn / 4) ^ 2) * 0.5
    room = math.min(room, math.max(clearance * 0.5, needed_room))
  end
  local tangent_half = math.tan(turn / 2)
  local half_in, half_out = incoming / 2, outgoing / 2
  local function fits(radius)
    return racing_fits(radius, half_in, room, tangent_half) and racing_fits(radius, half_out, room, tangent_half)
  end
  local low, high = math.max(minimum * RACING_GAIN, room), 2 * room / (2 * math.sin(turn / 4) ^ 2)
  if low >= high or not fits(low) then return nil end
  if fits(high) then low = high else
    for _ = 1, 40 do
      if not spend(work, 1) then return nil end
      local middle = (low + high) / 2
      if fits(middle) then low = middle else high = middle end
    end
  end
  local radius = low
  local function swing(half)
    local run = half - (radius - room) * tangent_half
    local gentle = (run * run - 2 * radius * room + room * room) / (2 * room)
    return gentle, math.pi / 2 - atan2(radius - room + gentle, run)
  end
  local entry_radius, entry_angle = swing(half_in)
  local exit_radius, exit_angle = swing(half_out)
  local start = {x = b.x - ux * half_in, y = b.y - uy * half_in}
  local first, heading = arc_from(start, {x = ux, y = uy}, entry_radius, -sign * entry_angle)
  local main
  main, heading = arc_from(first.b, heading, radius, sign * (turn + entry_angle + exit_angle))
  local last = arc_from(main.b, heading, exit_radius, -sign * exit_angle)
  if certify_all then
    if not certify_pieces({first, main, last}, original, before.original_index, after.original_index,
        certified_clearance, work) then
      return nil
    end
  elseif not certify(main, original, before.original_index, after.original_index, certified_clearance, work) then
    return nil
  end
  local function source_in(back) return vertex.source - back / incoming * (vertex.source - before.source) end
  local function source_out(ahead) return vertex.source + ahead / outgoing * (after.source - vertex.source) end
  local entry = source_in(math.max(0, -((first.b.x - b.x) * ux + (first.b.y - b.y) * uy)))
  local exit = source_out(math.max(0, (main.b.x - b.x) * vx + (main.b.y - b.y) * vy))
  first.path_start, first.path_end = source_in(half_in), entry
  main.path_start, main.path_end = entry, exit
  last.path_start, last.path_end = exit, source_out(half_out)
  for _, piece in ipairs({first, main, last}) do piece.source_start, piece.source_end = before.index, after.index end
  return {kind = "racing", pieces = {first, main, last}, a = start, b = last.b, radius = radius,
    path_start = first.path_start, path_end = last.path_end}
end

local function line_piece(a, b)
  local length = distance(a, b)
  return {kind = "line", a = copy(a), b = copy(b), length = length,
    tangent = length > 0 and {x = (b.x - a.x) / length, y = (b.y - a.y) / length} or {x = 0, y = 0}}
end

local function piece_length(piece)
  return piece.kind == "line" and piece.length or piece.radius * math.abs(piece.sweep)
end

local function piece_coordinates(piece, t)
  if piece.kind == "arc" then return arc_coordinates(piece, t) end
  return piece.a.x + (piece.b.x - piece.a.x) * t, piece.a.y + (piece.b.y - piece.a.y) * t
end

local function piece_point(piece, t)
  local x, y = piece_coordinates(piece, t)
  return {x = x, y = y}
end

-- Proves every point of the pieces lies within the clearance of the original
-- legs first..last. Distance to a polyline is 1-Lipschitz, so an interval of
-- length h whose ends are d1 and d2 away stays within (d1 + d2 + h) / 2.
-- Intervals are halved where that bound is too loose, within a work budget.
certify_pieces = function(pieces, original, first, last, clearance, work)
  local edges = last - first
  if edges <= 0 or edges > MERGE_EDGES or clearance <= 0 then return false end
  local function sample(piece, t)
    if not spend(work, edges + 4) then return nil end
    local x, y = piece_coordinates(piece, t)
    local values, nearest = {}, math.huge
    for edge = first, last - 1 do
      local d = segment_distance_sq(x, y, original[edge].position, original[edge + 1].position)
      values[edge - first + 1], nearest = d, math.min(nearest, d)
    end
    values.nearest = math.sqrt(nearest)
    return values
  end
  local maximum = 0
  for _, piece in ipairs(pieces) do
    if not spend(work, 4) then return false end
    local length = piece_length(piece)
    local magnitude = math.max(math.abs(piece.a.x), math.abs(piece.a.y), math.abs(piece.b.x), math.abs(piece.b.y),
      piece.radius or 0)
    local roundoff = 64 * 2.220446049250313e-16 * (1 + magnitude)
    local allowance = clearance - roundoff
    local a, b = sample(piece, 0), sample(piece, 1)
    if not a or not b or a.nearest > allowance or b.nearest > allowance then return false end
    local stack, top = {0, 1, a, b}, 4
    while top > 0 do
      if not spend(work, edges + 2) then return false end
      local low, high, d0, d1 = stack[top - 3], stack[top - 2], stack[top - 1], stack[top]
      stack[top - 3], stack[top - 2], stack[top - 1], stack[top] = nil, nil, nil, nil
      top = top - 4
      local h = (high - low) * length
      local bound = (d0.nearest + d1.nearest + h) / 2
      local angle = piece.radius and math.abs(piece.sweep) * (high - low) or 0
      if bound > allowance and angle <= math.pi then
        local same_edge = math.huge
        for edge = 1, edges do same_edge = math.min(same_edge, math.max(d0[edge], d1[edge])) end
        local sagitta = piece.radius and piece.radius * 2 * math.sin(angle / 4) ^ 2 or 0
        bound = math.min(bound, math.sqrt(same_edge) + sagitta)
      end
      if bound <= allowance then maximum = math.max(maximum, bound + roundoff)
      else
        if h < clearance * .01 then return false end
        local middle = (low + high) / 2
        local d = sample(piece, middle)
        if not d or d.nearest > allowance then return false end
        stack[top + 1], stack[top + 2], stack[top + 3], stack[top + 4] = low, middle, d0, d
        stack[top + 5], stack[top + 6], stack[top + 7], stack[top + 8] = middle, high, d, d1
        top = top + 8
      end
    end
  end
  return true, maximum
end

local function arc_line_arc(p0, t0, p1, t1, radius, first_turn, second_turn, second_radius)
  second_radius = second_radius or radius
  local c0 = {x = p0.x - t0.y * first_turn * radius, y = p0.y + t0.x * first_turn * radius}
  local c1 = {x = p1.x - t1.y * second_turn * second_radius, y = p1.y + t1.x * second_turn * second_radius}
  local dx, dy = c1.x - c0.x, c1.y - c0.y
  local span = math.sqrt(dx * dx + dy * dy)
  local across = second_turn * second_radius - first_turn * radius
  if span <= math.abs(across) then return nil end
  local straight = math.sqrt(span * span - across * across)
  local heading = atan2(dy, dx) - atan2(across, straight)
  local w = {x = math.cos(heading), y = math.sin(heading)}
  local function sweep(from, to, turn)
    local angle = (turn * (atan2(to.y, to.x) - atan2(from.y, from.x))) % TAU
    if angle > math.pi - .000001 then return nil end
    return turn * angle
  end
  local first_sweep, second_sweep = sweep(t0, w, first_turn), sweep(w, t1, second_turn)
  if not (first_sweep and second_sweep) then return nil end
  local q0 = {x = c0.x + w.y * first_turn * radius, y = c0.y - w.x * first_turn * radius}
  local q1 = {x = c1.x + w.y * second_turn * second_radius, y = c1.y - w.x * second_turn * second_radius}
  local pieces = {}
  if math.abs(first_sweep) * radius > 1e-9 then pieces[#pieces + 1] = (arc_from(p0, t0, radius, first_sweep)) end
  if straight > 1e-9 then pieces[#pieces + 1] = line_piece(q0, q1) end
  if math.abs(second_sweep) * second_radius > 1e-9 then pieces[#pieces + 1] = (arc_from(q1, w, second_radius, second_sweep)) end
  for index = 2, #pieces do
    local previous, piece = pieces[index - 1], pieces[index]
    if distance(previous.b, piece.a) > 1e-6 then return nil end
    piece.a = copy(previous.b)
    if piece.kind == "line" then pieces[index] = line_piece(piece.a, piece.b) end
  end
  if #pieces == 0 or distance(pieces[#pieces].b, p1) > 1e-6 then return nil end
  return pieces
end

local function smallest_radius(corner)
  if not corner then return 0 end
  if not corner.pieces then return corner.radius end
  local smallest = math.huge
  for _, piece in ipairs(corner.pieces) do
    if piece.radius then smallest = math.min(smallest, piece.radius) end
  end
  return smallest
end

-- A lane shift or S-bend: two opposite corners joined by a short or medium leg.
local function lane_shift(p0, t0, p1, t1, entry, exit, fraction, share)
  local m = {x = exit.x - entry.x, y = exit.y - entry.y}
  local middle_length = math.sqrt(m.x * m.x + m.y * m.y)
  if middle_length <= 0 then return nil end
  m.x, m.y = m.x / middle_length, m.y / middle_length
  local delta = atan2(t0.x * m.y - t0.y * m.x, t0.x * m.x + t0.y * m.y)
  local angle = delta * fraction
  local w = {x = t0.x * math.cos(angle) - t0.y * math.sin(angle), y = t0.y * math.cos(angle) + t0.x * math.sin(angle)}
  local j = {x = (entry.x + exit.x) / 2, y = (entry.y + exit.y) / 2}
  local function meet(base, direction)
    local cross = direction.x * w.y - direction.y * w.x
    if math.abs(cross) < 1e-12 then return nil end
    return ((j.x - base.x) * w.y - (j.y - base.y) * w.x) / cross
  end
  local before_along, after_along = meet(p0, t0), meet(p1, t1)
  if not (before_along and after_along) or before_along <= 0 or after_along >= 0 then return nil end
  local v1 = {x = p0.x + t0.x * before_along, y = p0.y + t0.y * before_along}
  local v2 = {x = p1.x + t1.x * after_along, y = p1.y + t1.y * after_along}
  local to_j, from_j = (j.x - v1.x) * w.x + (j.y - v1.y) * w.y, (v2.x - j.x) * w.x + (v2.y - j.y) * w.y
  if to_j <= 0 or from_j <= 0 then return nil end
  local first_turn = atan2(t0.x * w.y - t0.y * w.x, t0.x * w.x + t0.y * w.y)
  local second_turn = atan2(w.x * t1.y - w.y * t1.x, w.x * t1.x + w.y * t1.y)
  if math.abs(first_turn) < 1e-6 or math.abs(second_turn) < 1e-6 then return nil end
  local first_trim = math.min(before_along, to_j) * share
  local second_trim = math.min(-after_along, from_j) * share
  local first_radius = first_trim / math.tan(math.abs(first_turn) / 2)
  local second_radius = second_trim / math.tan(math.abs(second_turn) / 2)
  local first_start = {x = v1.x - t0.x * first_trim, y = v1.y - t0.y * first_trim}
  local lead = line_piece(p0, first_start)
  lead.on_path = true
  local first_arc = arc_from(first_start, t0, first_radius, first_turn)
  local second_start = {x = v2.x - w.x * second_trim, y = v2.y - w.y * second_trim}
  local crossing = line_piece(first_arc.b, second_start)
  local second_arc = arc_from(second_start, w, second_radius, second_turn)
  local tail = line_piece(second_arc.b, p1)
  tail.on_path = true
  local pieces = {}
  for _, piece in ipairs({lead, first_arc, crossing, second_arc, tail}) do
    if piece_length(piece) > 1e-9 then pieces[#pieces + 1] = piece end
  end
  return pieces, math.min(first_radius, second_radius)
end
-- Outer-wall S-bend across two opposite 90-degree corners (first, first+1) with
-- parallel incoming and outgoing legs: swings to the outer corridor wall on the
-- incoming and outgoing legs and connects the two main circles directly across
-- the middle leg via arc_line_arc, eliminating the mid = 10..30 dead zone.
local function sbend_racing(before, entry, exit, after, clearance, original, work, minimum, target_radius)
  if target_radius and target_radius < math.huge and minimum >= target_radius * 0.985 then
    return nil
  end
  local a, b, c, d = before.position, entry.position, exit.position, after.position
  local incoming, middle, outgoing = distance(a, b), distance(b, c), distance(c, d)
  if incoming <= 0 or middle <= 0 or outgoing <= 0 then return nil end
  local u = {x = (b.x - a.x) / incoming, y = (b.y - a.y) / incoming}
  local m = {x = (c.x - b.x) / middle, y = (c.y - b.y) / middle}
  local v = {x = (d.x - c.x) / outgoing, y = (d.y - c.y) / outgoing}
  -- Only apply to parallel-leg S-bends (incoming || outgoing, perpendicular middle leg).
  if u.x * v.x + u.y * v.y < 0.98 or math.abs(u.x * m.x + u.y * m.y) > 0.1 then
    return nil
  end
  local cross1 = u.x * m.y - u.y * m.x
  local cross2 = m.x * v.y - m.y * v.x
  if cross1 * cross2 >= 0 then return nil end
  local first_turn = cross1 > 0 and 1 or -1
  local second_turn = cross2 > 0 and 1 or -1
  local half_in, half_out = incoming / 2, outgoing / 2
  local p0 = {x = b.x - u.x * half_in, y = b.y - u.y * half_in}
  local p1 = {x = c.x + v.x * half_out, y = c.y + v.y * half_out}
  local cap = (target_radius and target_radius < math.huge) and math.max(target_radius * 1.05, minimum * RACING_GAIN)
    or math.huge

  local best_pieces, best_radius
  for _, share in ipairs({.99, .97, .94, .90}) do
    local room = clearance * share
    local low_r = math.max(minimum * RACING_GAIN, room * 1.5)
    local high_r = math.min(cap, 2 * room / (2 * math.sin(math.pi / 8) ^ 2))
    if high_r > low_r then
      local function geom_fits(r)
        local back = room + 2 * math.sqrt(math.max(0, room * (r - room)))
        local min_run = math.sqrt(math.max(0, 4 * r * room - room * room))
        if half_in - back < min_run or half_out - back < min_run then return false end
        local dx = 2 * back
        local dy = middle - 2 * (r - room)
        return dx * dx + dy * dy > 4 * r * r + 1e-4
      end
      local peak_r
      if geom_fits(high_r) then
        peak_r = high_r
      elseif geom_fits(low_r) then
        local lo, hi = low_r, high_r
        for _ = 1, 16 do
          local mid_r = (lo + hi) * 0.5
          if geom_fits(mid_r) then lo = mid_r else hi = mid_r end
        end
        peak_r = lo
      end
      if peak_r and peak_r > math.max(minimum * RACING_GAIN, best_radius or 0) then
        for _, r_scale in ipairs({1.0, 0.985, 0.96}) do
          local radius = peak_r * r_scale
          if radius <= math.max(minimum * RACING_GAIN, best_radius or 0) then break end
          local back_main = room + 2 * math.sqrt(math.max(0, room * (radius - room)))
          local min_run = math.sqrt(math.max(0, 4 * radius * room - room * room))
          local run_in, run_out = half_in - back_main, half_out - back_main
          if run_in >= min_run and run_out >= min_run then
            if not construct(work, 16) then return best_pieces, best_radius end
            local gentle_in = (run_in * run_in - 2 * radius * room + room * room) / (2 * room)
            local angle_in = math.pi / 2 - atan2(radius - room + gentle_in, run_in)
            local gentle_out = (run_out * run_out - 2 * radius * room + room * room) / (2 * room)
            local angle_out = math.pi / 2 - atan2(radius - room + gentle_out, run_out)
            local first_arc, h0 = arc_from(p0, u, gentle_in, -first_turn * angle_in)
            local rev_last, rev_h1 = arc_from(p1, {x = -v.x, y = -v.y}, gentle_out, second_turn * angle_out)
            local q1 = rev_last.b
            local h1 = {x = -rev_h1.x, y = -rev_h1.y}
            local mid_pieces = arc_line_arc(first_arc.b, h0, q1, h1, radius, first_turn, second_turn)
            if mid_pieces then
              local last_arc = arc_from(q1, h1, gentle_out, -second_turn * angle_out)
              local pieces = {first_arc}
              for _, mp in ipairs(mid_pieces) do pieces[#pieces + 1] = mp end
              pieces[#pieces + 1] = last_arc
              local ok = true
              for index = 2, #pieces do
                local prev, cur = pieces[index - 1], pieces[index]
                if distance(prev.b, cur.a) > 1e-5 then ok = false; break end
                cur.a = copy(prev.b)
                if cur.kind == "line" then pieces[index] = line_piece(cur.a, cur.b) end
              end
              if ok and distance(pieces[#pieces].b, p1) <= 1e-5 then
                local min_piece_r = math.huge
                for _, pc in ipairs(pieces) do
                  if pc.radius and pc.radius < min_piece_r then min_piece_r = pc.radius end
                end
                if min_piece_r > math.max(minimum * RACING_GAIN, best_radius or 0)
                    and certify_pieces(pieces, original, before.original_index, after.original_index, clearance, work) then
                  best_pieces, best_radius = pieces, min_piece_r
                  break
                end
              end
            end
          end
        end
      end
    end
    if best_pieces then break end
  end
  return best_pieces, best_radius
end

-- Outer-wall 180-degree U-turn / hairpin across two same-sign corners (or two
-- adjacent merged chamfer groups). Uses the outer corridor walls of the
-- entry, middle, and exit legs to achieve R ≈ gap/2 + clearance * share,
-- splitting the main turn into two sub-arcs of sweep < pi for certification.
local function uturn_racing(before, entry, exit, after, clearance, original, work, minimum, target_radius)
  if target_radius and target_radius < math.huge and minimum >= target_radius * 0.985 then
    return nil
  end
  local a, b, c, d = before.position, entry.position, exit.position, after.position
  local incoming, gap, outgoing = distance(a, b), distance(b, c), distance(c, d)
  if incoming <= 0 or gap <= 0 or outgoing <= 0 then return nil end
  local u = {x = (b.x - a.x) / incoming, y = (b.y - a.y) / incoming}
  local m = {x = (c.x - b.x) / gap, y = (c.y - b.y) / gap}
  local v = {x = (d.x - c.x) / outgoing, y = (d.y - c.y) / outgoing}
  local cross1, dot1 = u.x * m.y - u.y * m.x, clamp(u.x * m.x + u.y * m.y, -1, 1)
  local cross2, dot2 = m.x * v.y - m.y * v.x, clamp(m.x * v.x + m.y * v.y, -1, 1)
  if cross1 * cross2 <= 0 then return nil end
  local sweep1, sweep2 = atan2(cross1, dot1), atan2(cross2, dot2)
  local total_turn = math.abs(sweep1 + sweep2)
  -- Trigger for U-turns / hairpins (~135 to ~195 degrees total turn).
  if total_turn < math.pi * 0.75 or total_turn > math.pi * 1.1 then return nil end
  local sign = cross1 > 0 and 1 or -1
  local half_in, half_out = incoming / 2, outgoing / 2
  local p0 = {x = b.x - u.x * half_in, y = b.y - u.y * half_in}
  local p1 = {x = c.x + v.x * half_out, y = c.y + v.y * half_out}

  -- For exact 180-deg parallel-leg hairpins (u dot v ≈ -1, u perp m):
  if math.abs(total_turn - math.pi) < 0.08 and math.abs(u.x * m.x + u.y * m.y) < 0.08 then
    for _, share in ipairs({.92, .85, .75, .62}) do
      local room = clearance * share
      local radius = gap * 0.5 + room
      if radius <= minimum * RACING_GAIN then break end
      local back_main = radius - room
      local min_run = math.sqrt(math.max(0, 4 * radius * room - room * room))
      local run_in = half_in - back_main
      local run_out = half_out - back_main
      if back_main >= 0 and run_in >= min_run and run_out >= min_run then
        if not construct(work, 20) then return nil end
        local gentle_in = (run_in * run_in - 2 * radius * room + room * room) / (2 * room)
        local angle_in = math.pi / 2 - atan2(radius - room + gentle_in, run_in)
        local gentle_out = (run_out * run_out - 2 * radius * room + room * room) / (2 * room)
        local angle_out = math.pi / 2 - atan2(radius - room + gentle_out, run_out)
        local first_arc, h0 = arc_from(p0, u, gentle_in, -sign * angle_in)
        local main_sweep = sign * (math.pi + angle_in + angle_out)
        local main1, h_mid = arc_from(first_arc.b, h0, radius, main_sweep * 0.5)
        local main2, h1 = arc_from(main1.b, h_mid, radius, main_sweep * 0.5)
        local last_arc = arc_from(main2.b, h1, gentle_out, -sign * angle_out)
        if distance(last_arc.b, p1) <= 1e-4 then
          last_arc.b = copy(p1)
          local pieces = {first_arc, main1, main2, last_arc}
          local min_r = math.min(radius, gentle_in, gentle_out)
          if min_r > minimum * RACING_GAIN
              and certify_pieces(pieces, original, before.original_index, after.original_index, clearance, work) then
            return pieces, min_r
          end
        end
      end
    end
  end
  return nil
end

local function bridge(points, corners, covered, first, last, clearance, original, work, target_radius)
  if not spend(work, 16) then return nil end
  local before, after = points[first - 1], points[last + 1]
  local entry, exit = points[first], points[last]
  local current = math.huge
  for index = first, last do
    if corners[index] or not covered[index] then current = math.min(current, smallest_radius(corners[index])) end
  end
  if target_radius and target_radius < math.huge and current >= target_radius * 0.985 then
    return nil
  end
  local incoming, outgoing = distance(before.position, entry.position), distance(exit.position, after.position)
  local t0 = {x = (entry.position.x - before.position.x) / incoming, y = (entry.position.y - before.position.y) / incoming}
  local t1 = {x = (after.position.x - exit.position.x) / outgoing, y = (after.position.y - exit.position.y) / outgoing}
  local p0 = {x = entry.position.x - t0.x * incoming / 2, y = entry.position.y - t0.y * incoming / 2}
  local p1 = {x = exit.position.x + t1.x * outgoing / 2, y = exit.position.y + t1.y * outgoing / 2}
  local function turn_at(index)
    local a, b, c = points[index - 1].position, points[index].position, points[index + 1].position
    return (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x) > 0 and 1 or -1
  end
  local first_turn, second_turn = turn_at(first), turn_at(last)
  local minimum = math.max(current * RACING_GAIN, clearance)
  local function certified(pieces)
    local check = {}
    for _, piece in ipairs(pieces) do if not piece.on_path then check[#check + 1] = piece end end
    return certify_pieces(check, original, before.original_index, after.original_index, clearance, work)
  end
  local best, best_radius
  if last == first + 1 and first_turn ~= second_turn then
    for _, fraction in ipairs({.1, .2, .3, .45, .6, .8}) do
      for _, share in ipairs({1, .5}) do
        if not construct(work, 16) then break end
        local pieces, radius = lane_shift(p0, t0, p1, t1, entry.position, exit.position, fraction, share)
        if pieces and radius > minimum and (not best_radius or radius > best_radius) and certified(pieces)
            and spend(work, #pieces * (last - first + 2) + 4) then
          best, best_radius = pieces, radius
          break
        end
      end
    end
    -- If inside lane_shift falls short of target_radius and the shared middle
    -- leg bottlenecks the individual single-corner racing lines (mid = 10..30),
    -- try the outer-wall S-bend solver.
    local full_single_r = 2 * clearance * RACING_SHARE / (2 * math.sin(math.pi / 8) ^ 2)
    if current < full_single_r * 0.99
        and (not best_radius or best_radius < math.min(target_radius or math.huge, full_single_r * 0.99)) then
      local sb_pieces, sb_radius = sbend_racing(before, entry, exit, after, clearance, original, work,
        math.max(current, best_radius or 0), target_radius)
      if sb_pieces and sb_radius and (not best_radius or sb_radius > best_radius)
          and spend(work, #sb_pieces * 4 + 4) then
        best, best_radius = sb_pieces, sb_radius
      end
    end
  elseif first_turn == second_turn then
    local ut_pieces, ut_radius = uturn_racing(before, entry, exit, after, clearance, original, work,
      current, target_radius)
    if ut_pieces and ut_radius and spend(work, #ut_pieces * (last - first + 2) + 4) then
      best, best_radius = ut_pieces, ut_radius
    end
  end
  local radius = distance(p0, p1) * 2
  while radius > math.max(minimum, best_radius or 0) and active(work) do
    if not construct(work, 8) then break end
    local pieces = arc_line_arc(p0, t0, p1, t1, radius, first_turn, second_turn)
    if pieces and certified(pieces) and spend(work, #pieces * (last - first + 2) + 4) then
      best, best_radius = pieces, radius; break
    end
    radius = radius * .7
  end
  if not best then return nil end
  local source = (before.source + entry.source) / 2
  local start = source
  for _, piece in ipairs(best) do
    local nearest, nearest_source = math.huge, source
    for index = first - 1, last do
      local a, b = points[index], points[index + 1]
      local length = distance(a.position, b.position)
      if length > 0 then
        local t = clamp(((piece.b.x - a.position.x) * (b.position.x - a.position.x)
          + (piece.b.y - a.position.y) * (b.position.y - a.position.y)) / (length * length), 0, 1)
        local d = segment_distance_sq(piece.b.x, piece.b.y, a.position, b.position)
        if d < nearest then nearest, nearest_source = d, a.source + t * (b.source - a.source) end
      end
    end
    piece.path_start, source = source, math.max(source, nearest_source)
    piece.path_end, piece.source_start, piece.source_end = source, before.index, after.index
  end
  best[#best].path_end = math.max(source, (exit.source + after.source) / 2)
  return {kind = "bridge", pieces = best, a = p0, b = best[#best].b, radius = best_radius, current = current,
    path_start = start, path_end = best[#best].path_end, first_corner = first, last_corner = last}
end

-- 4-corner obstacle detour bridge (+turn, -turn, -turn, +turn): pulls the
-- intermediate plateau midpoint inward by up to 0.85 * clearance and connects
-- p0 -> p_mid -> p1 via two symmetric certified lane_shift curves so the detour
-- cuts corner-to-corner with wide radius instead of returning to the centreline.
local function detour_bridge(points, corners, covered, first, clearance, original, work)
  local last = first + 3
  if last > #points - 1 then return nil end
  local before, c1, c2, c3, c4, after = points[first - 1], points[first], points[first + 1],
    points[first + 2], points[last], points[last + 1]
  local function turn_dir(p_a, p_b, p_c)
    local cross = (p_b.x - p_a.x) * (p_c.y - p_b.y) - (p_b.y - p_a.y) * (p_c.x - p_b.x)
    return cross > 1e-6 and 1 or (cross < -1e-6 and -1 or 0)
  end
  local t1 = turn_dir(before.position, c1.position, c2.position)
  local t2 = turn_dir(c1.position, c2.position, c3.position)
  local t3 = turn_dir(c2.position, c3.position, c4.position)
  local t4 = turn_dir(c3.position, c4.position, after.position)
  if t1 == 0 or t2 ~= -t1 or t3 ~= t2 or t4 ~= t1 then return nil end

  local incoming = distance(before.position, c1.position)
  local step_in = distance(c1.position, c2.position)
  local plateau = distance(c2.position, c3.position)
  local step_out = distance(c3.position, c4.position)
  local outgoing = distance(c4.position, after.position)
  if incoming <= 0 or step_in <= 0 or plateau < clearance * 4 or step_out <= 0 or outgoing <= 0 then
    return nil
  end
  -- Only pull flat top plateaus where the step height is modest (e.g. detour-10)
  -- and incoming/outgoing legs are long enough for wide S-bends.
  if step_in > plateau * 0.85 or step_out > plateau * 0.85 or incoming < plateau or outgoing < plateau then
    return nil
  end
  local u0 = {x = (c1.position.x - before.position.x) / incoming, y = (c1.position.y - before.position.y) / incoming}
  local u_plat = {x = (c3.position.x - c2.position.x) / plateau, y = (c3.position.y - c2.position.y) / plateau}
  local u1 = {x = (after.position.x - c4.position.x) / outgoing, y = (after.position.y - c4.position.y) / outgoing}
  if u0.x * u_plat.x + u0.y * u_plat.y < 0.98 or u1.x * u_plat.x + u1.y * u_plat.y < 0.98 then
    return nil
  end

  local current = math.huge
  for index = first, last do
    if corners[index] or not covered[index] then current = math.min(current, smallest_radius(corners[index])) end
  end
  local p0 = {x = c1.position.x - u0.x * incoming / 2, y = c1.position.y - u0.y * incoming / 2}
  local p1 = {x = c4.position.x + u1.x * outgoing / 2, y = c4.position.y + u1.y * outgoing / 2}
  -- Inward normal of the plateau (pointing toward the inside of turns t2, t3):
  local n_in = {x = -u_plat.y * t2, y = u_plat.x * t2}

  local best_pieces, best_radius
  for _, pull_share in ipairs({.48, .58, .72, .85}) do
    local pull = math.min(clearance * pull_share, step_in * 0.45, step_out * 0.45)
    local c2_s = {x = c2.position.x + n_in.x * pull, y = c2.position.y + n_in.y * pull}
    local c3_s = {x = c3.position.x + n_in.x * pull, y = c3.position.y + n_in.y * pull}
    local p_mid = {x = (c2_s.x + c3_s.x) * 0.5, y = (c2_s.y + c3_s.y) * 0.5}
    for _, frac in ipairs({.15, .22, .3, .45, .6, .75}) do
      for _, share in ipairs({1, .75, .5}) do
        if not construct(work, 16) then break end
        local left_pieces, left_r = lane_shift(p0, u0, p_mid, u_plat, c1.position, c2_s, frac, share)
        local right_pieces, right_r = lane_shift(p_mid, u_plat, p1, u1, c3_s, c4.position, frac, share)
        if left_pieces and right_pieces then
          local radius = math.min(left_r, right_r)
          if radius > math.max(current * RACING_GAIN, best_radius or 0, math.min(11.0, clearance * 4)) then
            local pieces = {}
            for _, pc in ipairs(left_pieces) do
              pc.on_path = nil
              pieces[#pieces + 1] = pc
            end
            for _, pc in ipairs(right_pieces) do
              pc.on_path = nil
              pieces[#pieces + 1] = pc
            end
            local ok = true
            for idx = 2, #pieces do
              local prev, cur = pieces[idx - 1], pieces[idx]
              if distance(prev.b, cur.a) > 1e-5 then ok = false; break end
              cur.a = copy(prev.b)
              if cur.kind == "line" then pieces[idx] = line_piece(cur.a, cur.b) end
            end
            if ok and certify_pieces(pieces, original, before.original_index, after.original_index, clearance, work)
                and spend(work, #pieces * 4 + 4) then
              best_pieces, best_radius = pieces, radius
              break
            end
          end
        end
      end
    end
  end
  if not best_pieces then return nil end
  local source = (before.source + c1.source) / 2
  local start_src = source
  for _, piece in ipairs(best_pieces) do
    local nearest, nearest_source = math.huge, source
    for idx = first - 1, last do
      local pa, pb = points[idx], points[idx + 1]
      local len = distance(pa.position, pb.position)
      if len > 0 then
        local t = clamp(((piece.b.x - pa.position.x) * (pb.position.x - pa.position.x)
          + (piece.b.y - pa.position.y) * (pb.position.y - pa.position.y)) / (len * len), 0, 1)
        local d = segment_distance_sq(piece.b.x, piece.b.y, pa.position, pb.position)
        if d < nearest then nearest, nearest_source = d, pa.source + t * (pb.source - pa.source) end
      end
    end
    piece.path_start, source = source, math.max(source, nearest_source)
    piece.path_end, piece.source_start, piece.source_end = source, before.index, after.index
  end
  best_pieces[#best_pieces].path_end = math.max(source, (c4.source + after.source) / 2)
  return {kind = "bridge", pieces = best_pieces, a = p0, b = best_pieces[#best_pieces].b, radius = best_radius,
    current = current, path_start = start_src, path_end = best_pieces[#best_pieces].path_end,
    first_corner = first, last_corner = last}
end

-- Scoring candidates can share corners with the route. Give each candidate
-- its own offsets; the underlying curve geometry is read-only here.
local function append_copy(plan, piece, length)
  local segment = {}
  for key, value in pairs(piece) do segment[key] = value end
  append(plan, segment, length)
end

-- Connect the simplified points and their corners.
local function assemble(plan, points, corners, first, last, append_piece)
  plan.segments, plan.total_length = {}, 0
  first, last = first or 1, last or #points
  append_piece = append_piece or append
  local start = points[first]
  local position, cursor_source, source_index, cursor = start.position, start.source, start.index, first + 1
  while cursor <= last do
    local corner, p = cursor < last and corners[cursor], points[cursor]
    append_line(plan, position, corner and corner.a or p.position,
      cursor_source, corner and corner.path_start or p.source, source_index, p.index)
    if corner then
      if corner.pieces then
        for _, piece in ipairs(corner.pieces) do append_piece(plan, piece, piece_length(piece)) end
      else
        append_piece(plan, corner, piece_length(corner))
      end
      cursor = (corner.last_corner or cursor) + 1
      position, cursor_source, source_index = corner.b, corner.path_end, points[cursor - 1].index
    else
      position, cursor_source, source_index, cursor = p.position, p.source, p.index, cursor + 1
    end
  end
end

local function detour_saves_time(detour, points, corners, shifts, work, score)
  local first, last = detour.first_corner, detour.last_corner
  local rival = {}
  for index = first, last, 2 do
    local shift = shifts[index]
    rival[index] = shift or corners[index]
    if not shift then rival[index + 1] = corners[index + 1] end
  end
  -- Include the approaches and all connecting straights between the same
  -- endpoints, so both alternatives get the same acceleration and stop.
  local bridged, separate = {}, {}
  assemble(bridged, points, {[first] = detour}, first - 1, last + 1, append_copy)
  assemble(separate, points, rival, first - 1, last + 1, append_copy)
  local cost = (#bridged.segments + #separate.segments + 4) * 12
  return spend(work, cost) and score(bridged.segments) <= DETOUR_TIME_RATIO * score(separate.segments)
end

local function bridge_corners(points, corners, covered, clearance, original, work, target_radius, score)
  local count = #points
  local levels, power = 0, 1
  while power < count do power, levels = power * 2, levels + 1 end
  local sort_cost = math.ceil(count * levels / 8)
  if not spend(work, math.ceil(count / 8) + sort_cost + 16) then return end
  local order, member, radius = {}, {}, {}
  for index = 2, #points - 1 do
    if corners[index] or not covered[index] then
      order[#order + 1] = index
      radius[index] = smallest_radius(corners[index])
    end
    local group = corners[index] and corners[index].last_corner
    for inside = index, group or index - 1 do member[inside] = index end
  end
  table.sort(order, function(a, b) return radius[a] < radius[b] or (radius[a] == radius[b] and a < b) end)
  local used = {}
  local function whole(first, last)
    if last > #points - 1 or (member[first] and member[first] ~= first)
        or (member[last + 1] and member[last + 1] ~= last + 1) then
      return false
    end
    for inside = first, last do if used[inside] then return false end end
    return true
  end
  local function apply(chosen)
    for inside = chosen.first_corner, chosen.last_corner do used[inside], corners[inside] = true, nil end
    corners[chosen.first_corner] = chosen
  end
  -- Bound detour construction so other bridge candidates still get their share.
  local detours = {}
  if score then
    local detour_work = budget(DETOUR_WORK, work)
    for first = 2, #points - 4 do
      if not active(detour_work) then break end
      if not member[first] and not member[first + 1] and not member[first + 2] and not member[first + 3]
          and whole(first, first + 3) then
        detours[#detours + 1] = detour_bridge(points, corners, covered, first, clearance, original, detour_work)
      end
    end
  end
  local function turn_at(index)
    local a, b, c = points[index - 1].position, points[index].position, points[index + 1].position
    return (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
  end
  local candidates = {}
  local function candidate(first, last)
    local key = first * (#points + 1) + last
    if candidates[key] == nil then
      candidates[key] = bridge(points, corners, covered, first, last, clearance, original, work, target_radius) or false
    end
    return candidates[key]
  end
  local shifts = {}
  for _, index in ipairs(order) do
    if not active(work) then break end
    for _, first in ipairs({index - 1, index}) do
      local last = first + 1
      if first >= 2 and not member[first] and not member[last] and whole(first, last)
          and turn_at(first) * turn_at(last) < 0 and shifts[first] == nil then
        shifts[first] = candidate(first, last)
      end
    end
  end
  for _, det in ipairs(detours) do
    local first = det.first_corner
    if whole(first, first + 3) then
      for _, pair in ipairs({first, first + 2}) do
        if shifts[pair] == nil then shifts[pair] = candidate(pair, pair + 1) end
      end
      if detour_saves_time(det, points, corners, shifts, work, score) then
        apply(det)
        shifts[first], shifts[first + 2] = false, false
      end
    end
  end
  local found = {}
  for _, cand in pairs(shifts) do if cand then found[#found + 1] = cand end end
  table.sort(found, function(a, b)
    local ga, gb = a.radius / math.max(a.current, 1e-9), b.radius / math.max(b.current, 1e-9)
    return ga > gb or (ga == gb and a.first_corner < b.first_corner)
  end)
  for _, cand in ipairs(found) do
    if whole(cand.first_corner, cand.last_corner) then apply(cand) end
  end
  for _, index in ipairs(order) do
    if not active(work) then break end
    if not used[index] then
      local best
      for length = 2, BRIDGE_CORNERS do
        if not active(work) then break end
        for first = math.max(2, index - length + 1), index do
          if not active(work) then break end
          local last = first + length - 1
          local cand = whole(first, last) and candidate(first, last)
          if cand and (not best or cand.radius > best.radius) then best = cand end
        end
      end
      if best then apply(best) end
    end
  end
end

local function bend_score(pieces)
  local length, energy, radius = 0, 0, math.huge
  for _, piece in ipairs(pieces) do
    local l = piece_length(piece)
    length = length + l
    if piece.radius then
      radius = math.min(radius, piece.radius)
      energy = energy + l / (piece.radius * piece.radius)
    end
  end
  return length, energy, radius
end

local function polish_bends(plan, original, clearance, work)
  local tried = {}
  local function end_tangent(piece)
    if not piece.radius then return piece.tangent end
    local c, s = math.cos(piece.sweep), math.sin(piece.sweep)
    return {x = piece.tangent.x * c - piece.tangent.y * s, y = piece.tangent.y * c + piece.tangent.x * s}
  end
  local function source_edge(source)
    local low, high = 1, #original - 1
    while low < high do
      local middle = math.floor((low + high) / 2)
      if original[middle + 1].source < source then low = middle + 1 else high = middle end
    end
    return low
  end
  for _ = 1, 8 do
    if not spend(work, math.ceil(#plan.segments / 4) + 8) then break end
    local segments, bottleneck, tightest = plan.segments, nil, math.huge
    for index, piece in ipairs(segments) do
      if piece.radius and not tried[piece] and piece.radius < tightest then bottleneck, tightest = index, piece.radius end
    end
    if not bottleneck or not active(work) then break end
    tried[segments[bottleneck]] = true
    local best, seen = nil, {}
    for _, width in ipairs({3, 5, 9}) do
      for _, shift in ipairs({math.floor(width / 2), width - 1, 0}) do
        local first = math.max(1, math.min(bottleneck - shift, #segments - width + 1))
        local last = math.min(#segments, first + width - 1)
        local key = first * (#segments + 1) + last
        if not seen[key] and first <= bottleneck and last >= bottleneck and active(work) then
          if not spend(work, 32 + width * 2) then break end
          seen[key] = true
          local a, b = segments[first], segments[last]
          local exit_tangent = end_tangent(b)
          local source_start, source_end = a.path_start, b.path_end
          local original_first, original_last = source_edge(source_start), source_edge(source_end) + 1
          local energy, continuous = 0, true
          if first > 1 then
            local incoming = end_tangent(segments[first - 1])
            continuous = incoming.x * a.tangent.x + incoming.y * a.tangent.y > 1 - 1e-8
          end
          if last < #segments then
            local outgoing, incoming = segments[last + 1].tangent, exit_tangent
            continuous = continuous and incoming.x * outgoing.x + incoming.y * outgoing.y > 1 - 1e-8
          end
          for index = first, last do
            local piece = segments[index]
            if piece.radius then energy = energy + piece.length / (piece.radius * piece.radius) end
            if index > first then
              local incoming, outgoing = end_tangent(segments[index - 1]), piece.tangent
              if incoming.x * outgoing.x + incoming.y * outgoing.y < 1 - 1e-8 then continuous = false; break end
            end
          end
          if continuous and source_end > source_start and original_last - original_first <= MERGE_EDGES then
            local length = b.end_s - a.start_s
            local window_found = false
            for _, gain in ipairs({8, 4, 2, 1.5, 1.2}) do
              local radius = tightest * gain
              if not best or radius * 16 >= best.radius then
                for _, radii in ipairs({{1, 1}, {16, 1}, {1, 16}}) do
                  for _, turns in ipairs({{1, 1}, {-1, -1}, {1, -1}, {-1, 1}}) do
                    if not construct(work, 8) then break end
                    local pieces = arc_line_arc(a.a, a.tangent, b.b, exit_tangent, radius * radii[1], turns[1], turns[2], radius * radii[2])
                    if pieces then
                      local candidate_length, candidate_energy, candidate_radius = bend_score(pieces)
                      if candidate_length <= length * 1.05 and candidate_energy < energy * .99
                          and (not best or candidate_radius > best.radius
                            or (candidate_radius == best.radius and candidate_energy < best.energy))
                          and distance(pieces[1].a, a.a) <= 1e-7 then
                        local check = budget(math.min(work.remaining, 768), work)
                        local safe = certify_pieces(pieces, original, original_first, original_last, clearance, check)
                        if safe then safe = spend(work, math.ceil(#segments / 4) + #pieces * (original_last - original_first + 4)) end
                        if safe then
                          best = {pieces = pieces, radius = candidate_radius, energy = candidate_energy, first = first, last = last,
                            original_first = original_first, original_last = original_last}
                          window_found = true
                          break
                        end
                      end
                    end
                  end
                end
              end
              if window_found and best.radius >= tightest * gain then break end
            end
          end
        end
      end
    end
    if best then
      local source_start, source_end = segments[best.first].path_start, segments[best.last].path_end
      local source, raw_source, traveled, total_length = source_start, source_start, 0, 0
      for _, piece in ipairs(best.pieces) do total_length = total_length + piece_length(piece) end
      for index, piece in ipairs(best.pieces) do
        local nearest, mapped = math.huge, source
        for edge = best.original_first, best.original_last - 1 do
          local a, b = original[edge], original[edge + 1]
          local dx, dy = b.position.x - a.position.x, b.position.y - a.position.y
          local frac = clamp(((piece.b.x - a.position.x) * dx + (piece.b.y - a.position.y) * dy) / (dx * dx + dy * dy), 0, 1)
          local d = segment_distance_sq(piece.b.x, piece.b.y, a.position, b.position)
          if d < nearest then nearest, mapped = d, a.source + frac * (b.source - a.source) end
        end
        raw_source = clamp(mapped, raw_source, source_end)
        traveled = traveled + piece_length(piece)
        local finish = index == #best.pieces and source_end or source_start
          + (raw_source - source_start) * .999 + (source_end - source_start) * traveled / total_length * .001
        piece.path_start, piece.path_end = source, finish
        piece.source_start, piece.source_end = original[best.original_first].index, original[best.original_last].index
        piece.polished, tried[piece], source = true, true, finish
      end
      plan.segments, plan.total_length = {}, 0
      for index = 1, best.first - 1 do append(plan, segments[index], piece_length(segments[index])) end
      for _, piece in ipairs(best.pieces) do append(plan, piece, piece_length(piece)) end
      for index = best.last + 1, #segments do append(plan, segments[index], piece_length(segments[index])) end
    end
  end
  plan.polish_work = work.used
end

local function terminal_curve(plan, original, clearance, work)
  local segments, count = plan.segments, #plan.segments
  if count == 0 then return end
  if not spend(work, 32) then return end
  local goal, best = plan.point
  local tightest, bottleneck, continuous = math.huge, nil, true
  local first_piece = math.max(1, count - TERMINAL_PIECES + 1)
  local seen_arc = false
  for index = count, first_piece, -1 do
    local piece = segments[index]
    if piece.radius then seen_arc = true end
    if seen_arc and piece.kind == "line" and piece.length > math.max(4, clearance * 2) then
      first_piece = index
      break
    end
  end
  for index = first_piece, count do
    local piece = segments[index]
    if piece.radius and piece.radius <= tightest then tightest, bottleneck = piece.radius, index end
  end
  if not bottleneck then return end
  local function tangent(piece, t)
    if piece.kind == "line" then return copy(piece.tangent) end
    local angle = piece.sweep * t
    return {x = piece.tangent.x * math.cos(angle) - piece.tangent.y * math.sin(angle),
      y = piece.tangent.y * math.cos(angle) + piece.tangent.x * math.sin(angle)}
  end
  for index = count, first_piece, -1 do
    if not active(work) then break end
    local piece = segments[index]
    if index < count then
      local a, b = tangent(piece, 1), tangent(segments[index + 1], 0)
      continuous = continuous and a.x * b.x + a.y * b.y > 1 - 1e-8
    end
    if not continuous then break end
    for _, frac in ipairs({0, .25, .5, .75, .8125, .828125, .84375, .875, .9375, .96875}) do
      if not construct(work, 8) then break end
      local start, heading = piece_point(piece, frac), tangent(piece, frac)
      local dx, dy = goal.x - start.x, goal.y - start.y
      local along, across = dx * heading.x + dy * heading.y, heading.x * dy - heading.y * dx
      if (index < bottleneck or (index == bottleneck and frac == 0))
          and along > 1e-8 and math.abs(across) > 1e-8 then
        local radius = (along * along + across * across) / (2 * math.abs(across))
        local sweep = 2 * atan2(math.abs(across), along) * (across > 0 and 1 or -1)
        local length = radius * math.abs(sweep)
        local tail = plan.total_length - piece.start_s - frac * piece.length
        local start_source = piece.path_start + frac * (piece.path_end - piece.path_start)
        local aligned = true
        if frac == 0 and index > 1 then
          local previous = tangent(segments[index - 1], 1)
          aligned = previous.x * heading.x + previous.y * heading.y > 1 - 1e-8
        end
        if aligned and radius > tightest * RACING_GAIN and (not best or radius > best.arc.radius)
            and length <= tail * 1.05 then
          local first, last = 1, #original - 1
          while first < last do
            local middle = math.floor((first + last) / 2)
            if original[middle + 1].source < start_source then first = middle + 1 else last = middle end
          end
          if not construct(work, 16) then break end
          local arc = arc_from(start, heading, radius, sweep)
          if distance(arc.b, goal) <= 1e-7
              and certify_pieces({arc}, original, first, #original, clearance, work)
              and spend(work, math.ceil(count / 4) + 8) then
            arc.b, arc.terminal = copy(goal), true
            arc.path_start, arc.path_end = start_source, plan.path_distances[#plan.path_distances]
            arc.source_start, arc.source_end = piece.source_start, #plan.path_distances
            best = {arc = arc, index = index, fraction = frac}
          end
        end
      end
    end
  end
  plan.terminal_work = work.used
  if not best then return end
  local replacement = {}
  for index = 1, best.index - 1 do replacement[#replacement + 1] = segments[index] end
  local piece = segments[best.index]
  if best.fraction > 0 then
    local prefix
    if piece.kind == "line" then
      prefix = line_piece(piece.a, best.arc.a)
    else
      prefix = arc_from(piece.a, piece.tangent, piece.radius, piece.sweep * best.fraction)
      prefix.b = copy(best.arc.a)
    end
    prefix.path_start, prefix.path_end = piece.path_start, best.arc.path_start
    prefix.source_start, prefix.source_end = piece.source_start, piece.source_end
    replacement[#replacement + 1] = prefix
  end
  replacement[#replacement + 1] = best.arc
  plan.segments, plan.total_length = {}, 0
  for _, segment in ipairs(replacement) do append(plan, segment, piece_length(segment)) end
end

local build_plan

-- A wide 2-corner chamfer merge can cost more than it gains on a short jog.
-- When one was used and a travel-time ranking is available, build once more
-- with strict chamfers and keep the faster plan. Both builds are
-- deterministic, so every peer makes the same choice.
---@param path PathfinderWaypoint[]
---@param clearance? number usable clearance; nil/zero keeps the original polyline
---@param work_limit? integer deterministic work budget
---@param opts? table|fun(segments: table[]): number
---@return table plan
function Trajectory.build(path, clearance, work_limit, opts)
  strict_chamfers, widened_chamfer = false, false
  local plan = build_plan(path, clearance, work_limit, opts)
  local score = type(opts) == "function" and opts or type(opts) == "table" and opts.score
  if widened_chamfer and score and #plan.segments <= 128 then
    strict_chamfers = true
    local strict = build_plan(path, clearance, work_limit, opts)
    strict_chamfers = false
    if #strict.segments <= 128 and score(strict.segments) < score(plan.segments) then
      strict.strict_chamfers = true
      return strict
    end
  end
  return plan
end

build_plan = function(path, clearance, work_limit, opts)
  local score, target_radius
  if type(opts) == "function" then
    score = opts
  elseif type(opts) == "table" then
    score = opts.score
    target_radius = opts.target_radius
    if not target_radius and opts.model then
      local m = opts.model
      local v_top = opts.v_max or m.v_max or math.huge
      if v_top < math.huge and m.rotation and m.rotation > 0 then
        local rs = m.radius_safety or 0.9
        target_radius = (m.tank and v_top or math.sqrt(v_top)) / (TAU * m.rotation * rs)
      end
    end
  end

  local shared = budget(math.max(0, math.min(Trajectory.WORK_LIMIT, work_limit or Trajectory.WORK_LIMIT)))
  local distances = {}
  local plan = {segments = {}, total_length = 0, path_distances = distances,
    waypoint_segments = {}, waypoint_s = {}}
  if #path == 0 then return plan end
  plan.point = copy(path[#path].position)
  local original = collapse(path, distances)
  local points = original
  local corners = {}
  local unbridged
  if clearance and clearance > 0 then
    local work, racing_work = budget(MERGE_WORK, shared), budget(RACING_WORK, shared)
    local original_corners = {}
    merge_corners(original, original_corners, original, clearance, work)
    local protected, merged, original_cursor = {}, {}, 2
    while original_cursor < #original do
      local corner = original_corners[original_cursor]
      if corner and corner.merged_corners then
        merged[#merged + 1] = {first = original_cursor, last = corner.last_corner, arc = corner}
        for keep = original_cursor - 1, corner.last_corner + 1 do protected[keep] = true end
        original_cursor = corner.last_corner + 1
      else original_cursor = original_cursor + 1 end
    end
    local simplify_work = budget(SIMPLIFY_WORK, shared)
    points = simplify(points, clearance, protected, simplify_work)
    plan.simplify_work = simplify_work.used
    local simplified, covered = {}, {}
    for position, p in ipairs(points) do simplified[p.original_index] = position end
    for _, group in ipairs(merged) do
      local first, last = simplified[group.first], simplified[group.last]
      group.arc.last_corner = last
      corners[first] = group.arc
      for skip = first, last do covered[skip] = true end
      local before, entry, exit, after = points[first - 1], points[first], points[last], points[last + 1]
      local u = {x = entry.position.x - before.position.x, y = entry.position.y - before.position.y}
      local v = {x = after.position.x - exit.position.x, y = after.position.y - exit.position.y}
      local cross = u.x * v.y - u.y * v.x
      if cross ~= 0 then
        local along = ((exit.position.x - entry.position.x) * v.y - (exit.position.y - entry.position.y) * v.x) / cross
        local vertex = {position = {x = entry.position.x + u.x * along, y = entry.position.y + u.y * along}}
        local incoming = distance(before.position, vertex.position)
        vertex.source = clamp(before.source + incoming, entry.source, exit.source)
        if along > 0 and incoming / 2 >= incoming - distance(before.position, entry.position)
            and distance(vertex.position, after.position) / 2
              >= distance(vertex.position, after.position) - distance(exit.position, after.position) then
          local race = racing(before, vertex, after, clearance, clearance, original, racing_work,
            group.arc.radius, target_radius)
          if race then
            race.last_corner, race.pieces[2].merged_corners = last, group.arc.merged_corners
            corners[first] = race
          end
        end
      end
    end
    local bridge_work = budget(BRIDGE_WORK, shared)
    -- If simplification collapsed a staircase or grid jog into a 2-corner
    -- same-sign chamfer on `points`, try merging that chamfer into one turn.
    local post_idx = 2
    while post_idx < #points - 1 and active(work) do
      if not covered[post_idx] and not covered[post_idx + 1]
          and ((points[post_idx].incoming_error or 0) > 0 or (points[post_idx + 1].incoming_error or 0) > 0) then
        local c1 = fillet(points[post_idx - 1], points[post_idx], points[post_idx + 1], clearance)
        local c2 = fillet(points[post_idx], points[post_idx + 1], points[post_idx + 2], clearance)
        if c1 and c2 and c1.sweep * c2.sweep > 0 and math.abs(c1.sweep) > 0.05 and math.abs(c2.sweep) > 0.05 then
          local temp_corners = {[post_idx] = c1, [post_idx + 1] = c2}
          local post_arc = merged_fillet(points, temp_corners, original, post_idx, post_idx + 1, clearance, work)
          if post_arc then
            post_arc.merged_corners = nil
            corners[post_idx] = post_arc
            covered[post_idx], covered[post_idx + 1] = true, true
            local before, entry, exit, after = points[post_idx - 1], points[post_idx], points[post_idx + 1], points[post_idx + 2]
            local u = {x = entry.position.x - before.position.x, y = entry.position.y - before.position.y}
            local v = {x = after.position.x - exit.position.x, y = after.position.y - exit.position.y}
            local cross = u.x * v.y - u.y * v.x
            if cross ~= 0 then
              local along = ((exit.position.x - entry.position.x) * v.y - (exit.position.y - entry.position.y) * v.x) / cross
              local vertex = {position = {x = entry.position.x + u.x * along, y = entry.position.y + u.y * along}}
              local incoming = distance(before.position, vertex.position)
              vertex.source = clamp(before.source + incoming, entry.source, exit.source)
              if along > 0 and incoming / 2 >= incoming - distance(before.position, entry.position)
                  and distance(vertex.position, after.position) / 2
                    >= distance(vertex.position, after.position) - distance(exit.position, after.position) then
                local race = racing(before, vertex, after, clearance, clearance, original, racing_work,
                  post_arc.radius, target_radius, true)
                if race then
                  race.last_corner = post_idx + 1
                  corners[post_idx] = race
                end
              end
            end
            post_idx = post_idx + 2
          else
            post_idx = post_idx + 1
          end
        else
          post_idx = post_idx + 1
        end
      else
        post_idx = post_idx + 1
      end
    end
    for index = 2, #points - 1 do
      if not covered[index] then
        local error = math.max(points[index].incoming_error or 0, points[index + 1].incoming_error or 0)
        local before, vertex, after = points[index - 1], points[index], points[index + 1]
        local corner = fillet(before, vertex, after, clearance - error)
        if error > 0 and construct(work, 4) then
          local candidate = fillet(before, vertex, after, clearance)
          if candidate and (not corner or candidate.radius > corner.radius)
              and certify(candidate, original, before.original_index, after.original_index, clearance, work) then
            corner = candidate
          end
        end
        local race = racing(before, vertex, after, clearance - error, clearance, original, racing_work,
          corner and corner.radius or 0, target_radius)
        if error > 0 then
          local full_race = racing(before, vertex, after, clearance, clearance, original, racing_work,
            math.max(corner and corner.radius or 0, race and race.radius or 0), target_radius, true)
          if full_race then race = full_race end
        end
        corners[index] = race or corner
      end
    end
    if score then
      unbridged = {}
      for index, corner in pairs(corners) do unbridged[index] = corner end
    end
    bridge_corners(points, corners, covered, clearance, original, bridge_work, target_radius, score)
    if unbridged then
      local changed = false
      for index = 2, #points - 1 do
        if corners[index] ~= unbridged[index] then changed = true; break end
      end
      if not changed then unbridged = nil end
    end
    plan.merge_work = work.used
    plan.racing_work = racing_work.used
    plan.bridge_work = bridge_work.used
  end
  assemble(plan, points, corners)
  -- Bridges are chosen by radius. Where a travel-time model is available,
  -- keep them only if they are faster than the corners they replaced: a
  -- longer outer-wall line can lose more than its wider turns gain.
  if unbridged and #plan.segments <= 128 then
    local alternative = {}
    assemble(alternative, points, unbridged, nil, nil, append_copy)
    local cost = (#plan.segments + #alternative.segments + 4) * 12
    if #alternative.segments <= 128 and spend(shared, cost) then
      plan.bridge_scoring_work = cost
      if score(alternative.segments) < score(plan.segments) then
        plan.segments, plan.total_length, plan.bridges_rejected = alternative.segments, alternative.total_length, true
      end
    end
  end
  if clearance and clearance > 0 then
    local bank, bank_cost
    local scoring_work = (#plan.segments + 2) * 12 + 4
    if score and #plan.segments <= 128 and spend(shared, scoring_work) then
      bank, bank_cost = plan.segments, score(plan.segments)
      plan.scoring_work = scoring_work
    end
    local function retain_best()
      if bank and plan.segments ~= bank then
        local cost = #plan.segments <= #bank + 2 and score(plan.segments) or math.huge
        if cost <= bank_cost then
          bank, bank_cost = plan.segments, cost
        else
          plan.segments, plan.total_length, plan.refit_rejected = {}, 0, true
          for _, piece in ipairs(bank) do append(plan, piece, piece_length(piece)) end
        end
      end
    end
    local polish = budget(math.min(POLISH_WORK, math.max(0, shared.remaining - 512)), shared)
    polish_bends(plan, original, clearance, polish)
    retain_best()
    local terminal = budget(TERMINAL_WORK, shared)
    terminal_curve(plan, original, clearance, terminal)
    retain_best()
    plan.polish_work, plan.terminal_work = polish.used, terminal.used
  end
  local segment_index, count = 1, #plan.segments
  for index, source in ipairs(distances) do
    while segment_index < count and plan.segments[segment_index].path_end < source do segment_index = segment_index + 1 end
    local segment = plan.segments[segment_index]
    plan.waypoint_segments[index] = segment and segment_index or 0
    if count == 1 and segment.path_start == 0 and segment.path_end == segment.length then
      plan.waypoint_s[index] = source
    else
      plan.waypoint_s[index] = segment and segment.start_s
        + fraction(source, segment.path_start, segment.path_end) * segment.length or 0
    end
  end
  plan.build_work, plan.work_limit = shared.used, shared.limit
  plan.construction_attempts = shared.attempts or 0
  return plan
end

local function sample_segment_scalar(segment, s)
  local t = fraction(s, segment.start_s, segment.end_s)
  local ux, uy = segment.tangent.x, segment.tangent.y
  if segment.kind == "line" then
    return segment.a.x + (segment.b.x - segment.a.x) * t,
      segment.a.y + (segment.b.y - segment.a.y) * t, ux, uy, 0
  end
  local angle = math.abs(segment.sweep) * t
  local sign = segment.sweep > 0 and 1 or -1
  local cosine, sine = math.cos(angle), math.sin(angle)
  local px, py = arc_coordinates(segment, t)
  return px, py, ux * cosine - uy * sine * sign,
    uy * cosine + ux * sine * sign, sign / segment.radius
end

local function sample_segment(segment, s)
  local px, py, tx, ty, curvature = sample_segment_scalar(segment, s)
  return {x = px, y = py}, {x = tx, y = ty}, curvature
end

-- Zero-allocation scalar sampling: px, py, tx, ty, curvature, segment_index.
function Trajectory.sample_scalar(plan, s)
  if #plan.segments == 0 then
    if not plan.point then return nil end
    return plan.point.x, plan.point.y, 0, 0, 0, 0
  end
  s = clamp(s, 0, plan.total_length)
  local index = segment_at(plan, s)
  local px, py, tx, ty, curvature = sample_segment_scalar(plan.segments[index], s)
  return px, py, tx, ty, curvature, index
end

-- Position, unit tangent, signed curvature and segment index at arc length s.
function Trajectory.sample(plan, s)
  if #plan.segments == 0 then return plan.point and copy(plan.point), {x = 0, y = 0}, 0, 0 end
  s = clamp(s, 0, plan.total_length)
  local index = segment_at(plan, s)
  local position, tangent, curvature = sample_segment(plan.segments[index], s)
  return position, tangent, curvature, index
end

-- Position only on an already known piece, for diagnostics.
function Trajectory.segment_position(segment, t)
  return piece_point(segment, clamp(t, 0, 1))
end

local function project_segment(segment, position, minimum_s)
  local t, radial
  local minimum = fraction(minimum_s or segment.start_s, segment.start_s, segment.end_s)
  if segment.kind == "line" then
    local dx, dy = segment.b.x - segment.a.x, segment.b.y - segment.a.y
    t = clamp(((position.x - segment.a.x) * dx + (position.y - segment.a.y) * dy)
      / (segment.length * segment.length), 0, 1)
  else
    local dx, dy = position.x - segment.a.x, position.y - segment.a.y
    local ux, uy = segment.tangent.x, segment.tangent.y
    local sign = segment.sweep > 0 and 1 or -1
    local along, across = dx * ux + dy * uy, (-dx * uy + dy * ux) * sign
    local angle = atan2(along, segment.radius - across) % TAU
    local sweep = math.abs(segment.sweep)
    if angle >= minimum * sweep and angle <= sweep then
      t = angle / sweep
      local along_ratio, across_ratio = along / segment.radius, across / segment.radius
      radial = math.abs((along_ratio * along + (across_ratio - 2) * across)
        / (math.sqrt(along_ratio * along_ratio + (1 - across_ratio) ^ 2) + 1))
    else
      local x, y = arc_coordinates(segment, minimum)
      local first_distance = math.sqrt((position.x - x) ^ 2 + (position.y - y) ^ 2)
      t = first_distance <= distance(position, segment.b) and minimum or 1
    end
  end
  local s = math.max(minimum_s or 0, segment.start_s + t * segment.length)
  s = clamp(s, segment.start_s, segment.end_s)
  t = fraction(s, segment.start_s, segment.end_s)
  if radial and t > 0 and t < 1 then return s, radial end
  local x, y = piece_coordinates(segment, t)
  return s, math.sqrt((position.x - x) ^ 2 + (position.y - y) ^ 2)
end

-- Local projection, never an all-path scan. Optional `max_s` bounds forward
-- jumps onto later segments (index > anchor) so intersecting or close parallel
-- branches cannot steal projection across a loop.
function Trajectory.project(plan, position, path_index, minimum_s, reference_s, max_s)
  if #plan.segments == 0 then return 0, plan.point and distance(position, plan.point) or math.huge, 0 end
  local waypoint = clamp(path_index or 1, 1, #plan.path_distances)
  local anchor = reference_s and segment_at(plan, clamp(reference_s, 0, plan.total_length))
    or plan.waypoint_segments[waypoint]
  local floor = clamp(minimum_s or 0, 0, plan.total_length)
  if minimum_s then anchor = math.max(anchor, segment_at(plan, floor)) end
  local ceiling = max_s and clamp(max_s, floor, plan.total_length) or nil
  local first, last = math.max(1, anchor - PROJECT_NEIGHBORS), math.min(#plan.segments, anchor + PROJECT_NEIGHBORS)
  local best_s, best_distance, best_index
  for index = first, last do
    local segment = plan.segments[index]
    if segment.end_s >= floor and (not ceiling or index <= anchor or segment.start_s <= ceiling) then
      local s, offset = project_segment(segment, position, floor)
      if ceiling and index > anchor and s > ceiling then
        local x, y = sample_segment_scalar(segment, ceiling)
        s, offset = ceiling, math.sqrt((position.x - x) ^ 2 + (position.y - y) ^ 2)
      end
      local better = not best_distance or offset < best_distance - TIE_DISTANCE
      if not better and offset <= best_distance + TIE_DISTANCE then
        -- Overlapping legs (an exact reversal) are equally near. Keep the
        -- progress already made: prefer a point not behind reference_s, then
        -- the earliest. A vehicle reversing from the cusp thus follows the
        -- outgoing leg instead of sliding back along the one it arrived on.
        local behind, best_behind = reference_s and s < reference_s - TIE_DISTANCE,
          reference_s and best_s < reference_s - TIE_DISTANCE
        if behind ~= best_behind then better = best_behind
        else better = s < best_s or (s == best_s and offset < best_distance) end
      end
      if better then
        best_s, best_distance, best_index = s, offset, index
      end
    end
  end
  return best_s, best_distance, best_index
end

local function projection_frame(plan, position, s, offset, index)
  if not index or index == 0 then
    return 0, offset, 0, 0, 0, 0, 0
  end
  local px, py, tx, ty, curvature = sample_segment_scalar(plan.segments[index], s)
  local signed_offset = tx * (position.y - py) - ty * (position.x - px)
  return s, offset, signed_offset, tx, ty, curvature, index
end

-- Zero-allocation 7-scalar local projection frame:
-- s, offset, signed_offset, tx, ty, curvature, segment_index
function Trajectory.project_frame(plan, position, path_index, minimum_s, reference_s, max_s)
  return projection_frame(plan, position, Trajectory.project(plan, position, path_index, minimum_s, reference_s, max_s))
end

-- After a rebuild, the same patch of raw path can contain a different number
-- of pieces. Search a distance window and compare the tangents of nearby hits.
function Trajectory.resume_frame(plan, position, anchor, first_s, last_s, max_offset, hx, hy)
  if first_s > last_s then return nil end
  if #plan.segments == 0 then
    local offset = plan.point and distance(position, plan.point)
    if offset and offset <= max_offset then return 0, offset, 0, 0, 0, 0, 0 end
    return nil
  end
  local best_s, best_offset, best_index
  for index = segment_at(plan, first_s), segment_at(plan, last_s) do
    local segment = plan.segments[index]
    local s, offset = project_segment(segment, position, first_s)
    if s > last_s then
      -- The unconstrained hit is outside the window. On an arc either
      -- endpoint of the clipped interval can be closest to the vehicle.
      local low = math.max(first_s, segment.start_s)
      local lx, ly = sample_segment_scalar(segment, low)
      local rx, ry = sample_segment_scalar(segment, last_s)
      local dl = (position.x - lx) ^ 2 + (position.y - ly) ^ 2
      local dr = (position.x - rx) ^ 2 + (position.y - ry) ^ 2
      if dl < dr then s, offset = low, math.sqrt(dl)
      else s, offset = last_s, math.sqrt(dr) end
    end
    if offset <= max_offset then
      local _, _, tx, ty = sample_segment_scalar(segment, s)
      if not hx or hx * tx + hy * ty >= 0.5 then
        if not best_offset or offset < best_offset - TIE_DISTANCE
            or (offset <= best_offset + TIE_DISTANCE and math.abs(s - anchor) < math.abs(best_s - anchor)) then
          best_s, best_offset, best_index = s, offset, index
        end
      end
    end
  end
  if best_index then return projection_frame(plan, position, best_s, best_offset, best_index) end
end

return Trajectory
