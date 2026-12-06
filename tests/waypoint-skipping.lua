-- Run from the mod directory: lua tests/waypoint-skipping.lua
-- Positions below model observed engine motion. The actual production control,
-- movement, navigation, path callback, cancellation and braking handlers run.
local Fake = dofile("tests/support/fake-factorio.lua")
local Sim = dofile("tests/support/vehicle-sim.lua")
local function equal(actual, expected, reason)
  assert(actual == expected, (reason or "values differ") .. ": " .. tostring(actual) .. " ~= " .. tostring(expected))
end
local function point(x, y) return {x = x, y = y or 0} end
local function path(points)
  local result = {}
  for _, position in ipairs(points) do result[#result + 1] = {position = position} end
  return result
end
local function engine(kind, interval, speed)
  local state = {storage = {}, tick = 0, next_path = 0, requests = {}, kind = kind or "character", interval = interval or 1}
  state.surface = {index = 1, valid = true}
  state.surface.request_path = function(params)
    state.next_path = state.next_path + 1; state.requests[state.next_path] = params
    return state.next_path
  end
  local prototype = {collision_box = {left_top = point(-.2, -.2), right_bottom = point(.2, .2)}, collision_mask = {layers = {player = true}}}
  state.character = {valid = true, name = "character", type = "character", position = point(0), surface = state.surface,
    character_running_speed = speed or .5, prototype = prototype, walking_state = {walking = false, direction = 0}}
  state.character.get_inventory = Fake.armor_inventory(state)
  state.entity = state.character
  if state.kind ~= "character" then
    state.entity = {valid = true, name = state.kind == "hovercraft" and "hovercraft" or "car", type = "car",
      position = point(0), surface = state.surface, speed = speed or .2, orientation = .25, prototype = prototype,
      riding_state = {acceleration = 0, direction = 0}}
    state.driver = state.character
    state.entity.get_driver = function() return state.driver end
  end
  state.player = Fake.player(state, {character = state.character, surface = state.surface})
  if state.kind ~= "character" then state.player.vehicle, state.player.physical_vehicle = state.entity, state.entity end
  state.global_settings = {["c2m-update-interval"] = {value = state.interval}}
  state.player_settings = Fake.player_settings({
    ["c2m-character-margin"] = 0, ["c2m-character-proximity-threshold"] = .5,
    ["c2m-vehicle-proximity-threshold"] = 2, ["c2m-stuck-threshold"] = 120, ["c2m-vehicle-path-margin"] = 0
  })
  return state
end
local function vm(state)
  local runtime = Fake.vm(state)
  runtime.command = runtime.command_at
  runtime.result = function(id, points) runtime.events[2]({id = id, path = path(points)}) end
  runtime.tick = function(amount, position)
    if position then state.entity.position = point(position.x, position.y) end
    runtime.advance(amount or state.interval)
  end
  runtime.route = function(points)
    runtime.command(points[#points])
    local data = runtime.pd.get_all()[1]
    runtime.result(data.goals[1].path_id, points)
    return data
  end
  return runtime
end
local function fixture(kind, interval, speed)
  local state = engine(kind, interval, speed); local runtime = vm(state); runtime.init()
  return state, runtime
end
local function straight(sign)
  sign = sign or 1
  return {point(0), point(10 * sign), point(20 * sign), point(30 * sign), point(200 * sign)}
end
local function record_completions(runtime)
  local completions = {}
  local remove = runtime.pathfinding.remove_goal
  runtime.pathfinding.remove_goal = function(player_index, goal_index, completed)
    completions[#completions + 1] = completed
    return remove(player_index, goal_index, completed)
  end
  return completions
end
local function replace_driver(state)
  state.driver = {valid = true, type = "character", name = "character"}
  local input = {acceleration = 3, direction = 2}
  state.entity.riding_state = input
  state.entity.speed = .25
  return input
end
local tests = {}
local function test(name, body) tests[#tests + 1] = {name, body} end

for _, kind in ipairs({"character", "car", "hovercraft"}) do
  test(kind .. " consumes multiple observed straight intermediates and steers ahead immediately", function()
    local state, runtime = fixture(kind, 60, kind == "character" and .5 or .2)
    local data = runtime.route(straight())
    runtime.tick(60, point(0)); equal(data.current_waypoint, 2)
    runtime.tick(60, point(24))
    equal(data.current_waypoint, 4, "crossed nodes must not cause backtracking")
    equal(data.stuck_state, "none")
    if kind == "character" then equal(state.entity.walking_state.direction, 4)
    else equal(state.entity.riding_state.acceleration, 1) end
  end)
end

test("powered-speed characters steer and consume observed45-degree nodes in every quadrant", function()
  for _, diagonal in ipairs({{x = 1, y = 1, direction = 6}, {x = 1, y = -1, direction = 2},
      {x = -1, y = 1, direction = 10}, {x = -1, y = -1, direction = 14}}) do
    local state, runtime = fixture("character", 60, .6)
    local points = {}
    for _, distance in ipairs({0, 10, 20, 30, 200}) do points[#points + 1] = point(distance * diagonal.x, distance * diagonal.y) end
    local data = runtime.route(points)
    runtime.tick(60, point(0))
    equal(state.entity.walking_state.direction, diagonal.direction, "initial direction must follow the path corridor")
    runtime.tick(60, point(24 * diagonal.x, 24 * diagonal.y))
    equal(data.current_waypoint, 4)
    equal(state.entity.walking_state.direction, diagonal.direction, "consuming nodes must preserve diagonal direction")
  end
end)

test("fractional world coordinates preserve diagonal direction across subtraction roundoff", function()
  local from = point(40, -48)
  -- Generate a real fractional native path node. Rounding its coordinates to
  -- printed decimal text can hide the imbalance caused by subtraction.
  local offset = 80 * 55 / 227
  for _, target in ipairs({point(40 + offset, -48 + offset),
      point(40 + 80 / 227, -48 + 80 / 227 + .0000000001)}) do
    local state, runtime = fixture("character", 60, .6)
    local dx, dy = target.x - from.x, target.y - from.y
    assert(dy > dx and dy - dx < .0000001, "fixture must exercise a nearly equal direction tie after world-coordinate subtraction")
    equal(runtime.navigation.get_character_direction(from, target), 6,
      "roundoff must not turn a diagonal corridor into southward movement")
    state.entity.position = from
    local data = runtime.route({from, target, point(240, 152)})
    runtime.tick(60, from)
    equal(data.current_waypoint, 2)
    equal(state.entity.walking_state.direction, 6, "production movement must follow the fractional diagonal node")
  end
end)

test("character running bonuses permit observed movement without inventing forward travel", function()
  local state, runtime = fixture("character", 10, 2.5)
  local data = runtime.route(straight())
  runtime.tick(10, point(0)); runtime.tick(10, point(24))
  equal(data.current_waypoint, 4)
  local still = data.current_waypoint
  state.entity.character_running_speed = 20
  runtime.tick(10, point(24))
  assert(data.current_waypoint <= still + 1, "speed changes must not invent an additional observed sweep")
end)

test("fast character bonuses permit more than64 tiles of real movement at interval60", function()
  local state, runtime = fixture("character", 60, 1.2)
  local data = runtime.route(straight())
  runtime.tick(60, point(0)); runtime.tick(60, point(67.5))
  equal(data.current_waypoint, 5, "a fixed displacement cap must not reject legitimate boosted motion")
  equal(state.entity.walking_state.direction, 4)
  assert(runtime.pd.get_all()[1], "selecting a distant final node must preserve the route")
end)

test("character speed loss at the next sample cannot invalidate travel observed before the loss", function()
  for _, reload in ipairs({false, true}) do
    local state, runtime = fixture("character", 10, 2.5)
    local data = runtime.route(straight())
    runtime.tick(10, point(0))
    -- An exoskeleton power or terrain change can reduce the current engine speed
    -- after the actor already travelled most of the interval at the old speed.
    state.entity.character_running_speed = .5
    if reload then
      runtime = vm(state); runtime.env.game = nil; runtime.load()
      runtime.env.game = Fake.game(state)
    end
    runtime.tick(10, point(24))
    equal(data.current_waypoint, 4, "old valid speed must bound the preceding observed interval")
    equal(state.entity.walking_state.direction, 4)
  end
end)

test("scripted lateral hovercraft drift advances despite zero native speed and a perpendicular heading", function()
  local state, runtime = fixture("hovercraft", 60, 0)
  state.entity.orientation = 0
  local data = runtime.route(straight())
  runtime.tick(60, point(0)); runtime.tick(60, point(24))
  equal(data.current_waypoint, 4)
  equal(data.stuck_state, "none")
end)

test("reverse vehicle travel uses observed displacement rather than forward heading", function()
  local state, runtime = fixture("car", 60, -.2)
  local data = runtime.route(straight(-1))
  runtime.tick(60, point(0)); runtime.tick(60, point(-24))
  equal(data.current_waypoint, 4)
  equal(state.entity.riding_state.acceleration, 3)
end)

test("forward speed cannot predictively consume an unpassed intermediate", function()
  local state, runtime = fixture("car", 20, .25)
  local data = runtime.route(straight())
  runtime.tick(20, point(0)); runtime.tick(20, point(5))
  equal(data.current_waypoint, 2)
  equal(state.entity.riding_state.acceleration, 1)
end)

for _, corner in ipairs({{name = "sharp", next = point(20, 10)}, {name = "gentle", next = point(30, 3)},
    {name = "small-angle", next = point(30, .05)}}) do
  test(corner.name .. " route corner remains active after crossing the straight incoming leg", function()
    for _, kind in ipairs({"character", "car", "hovercraft"}) do
      local state, runtime = fixture(kind, 60, kind == "character" and .5 or 0)
      -- Obstacles occupy the shortcut from (24,0) to the outgoing waypoint;
      -- retaining (20,0) keeps the controller on the original corner route.
      if corner.name ~= "small-angle" then
        state.surface.obstacles = corner.name == "sharp" and {{left_top = point(22.9, 2.4), right_bottom = point(23.1, 2.6)}}
          or {{left_top = point(25.9, .8), right_bottom = point(26.1, 1.2)}}
        local obstacle = state.surface.obstacles[1]
        local center = point((obstacle.left_top.x + obstacle.right_bottom.x) / 2,
          (obstacle.left_top.y + obstacle.right_bottom.y) / 2)
        local dx, dy = corner.next.x - 24, corner.next.y
        local cross = math.abs((center.x - 24) * dy - center.y * dx)
        assert(cross < .1, "fixture obstacle must obstruct the unsafe outgoing shortcut")
        local original_dx, original_dy = corner.next.x - 20, corner.next.y
        local original_cross = math.abs((center.x - 20) * original_dy - center.y * original_dx)
        assert(original_cross / math.sqrt(original_dx ^ 2 + original_dy ^ 2) > .3,
          "fixture obstacle must leave the original outgoing corridor clear")
      end
      local data = runtime.route({point(0), point(10), point(20), corner.next, point(200, corner.next.y)})
      runtime.tick(60, point(0)); runtime.tick(60, point(24))
      equal(data.current_waypoint, 3, kind .. " must retain the corner")
    end
  end)
end

test("sharp and gentle corners after a diagonal incoming corridor stay explicit", function()
  for _, outgoing in ipairs({point(30, 10), point(30, 29)}) do
    for _, kind in ipairs({"character", "car", "hovercraft"}) do
      local state, runtime = fixture(kind, 60, kind == "character" and .6 or 0)
      local data = runtime.route({point(0), point(10, 10), point(20, 20), outgoing, point(200, outgoing.y)})
      runtime.tick(60, point(0)); runtime.tick(60, point(24, 24))
      equal(data.current_waypoint, 3, "a diagonal approach cannot validate the next corner")
    end
  end
end)

test("sideways corridor deviation and a path U-turn reject swept advancement", function()
  local state, runtime = fixture("hovercraft", 60, 0)
  local data = runtime.route(straight())
  runtime.tick(60, point(0)); runtime.tick(60, point(24, 2))
  equal(data.current_waypoint, 2, "off-corridor displacement is not proof of passing the route")
  data = runtime.route({point(0), point(10), point(20), point(10), point(-200)})
  runtime.tick(60, point(0)); runtime.tick(60, point(24))
  equal(data.current_waypoint, 3, "same line in the opposite direction is a corner")
end)

test("vehicle arrival radius cannot widen the corridor used as movement evidence", function()
  local state, runtime = fixture("hovercraft", 60, 0)
  local data = runtime.route(straight())
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  data.current_waypoint = 2
  runtime.tick(60, point(5, 5)); equal(data.current_waypoint, 2)
  runtime.tick(60, point(15, 5)); equal(data.current_waypoint, 2,
    "offset5 must remain outside the straight corridor even with radius6")
end)

test("a fast car already along the incoming line consumes multiple nearby straight nodes", function()
  local state, runtime = fixture("car", 1, 1.2)
  local route = path({point(0), point(10), point(11), point(12), point(100)})
  local data = {current_waypoint = 2}
  state.entity.position = point(14, .1)
  equal(runtime.navigation.advance_waypoints(data, state.entity, route, 5.6 ^ 2, 1, 0, 1), 3)
  equal(data.current_waypoint, 5)
end)

test("a fast car beside the outgoing leg rounds a zero-margin corner without doubling back", function()
  -- Budgets are the pre-corridor baselines (87 ticks/6.2 tiles on 2.1,
  -- 402 ticks/15.6 tiles on 2.0's weaker brakes) plus a small allowance.
  for _, case in ipairs({{"2.1", 120, 7}, {"2.0", 440, 17}}) do
    local result = Sim.simulate({points = {point(0), point(4), point(4, 30)}, margin = 0,
      initial_speed = .7, orientation = .375, max_ticks = case[2], engine = case[1]})
    assert(result.arrived, case[1] .. " car did not arrive within " .. case[2] .. " ticks")
    assert(result.max_corridor <= case[3], case[1] .. " car strayed " .. result.max_corridor .. " tiles from the route")
    equal(result.stuck, 0)
  end
end)

test("a fast car rounds obtuse and densely sampled zero-margin turns without doubling back", function()
  -- Guards against narrowing waypoint progress below a car's turning overshoot.
  -- Budgets are the current baselines plus a small allowance.
  local dense = {}
  for i = 0, 30 do dense[#dense + 1] = point(i) end
  for i = 1, 30 do dense[#dense + 1] = point(30 + 15 * i / 30, 25.981 * i / 30) end
  for _, case in ipairs({
      {"obtuse 2.1", {point(0), point(4), point(-11, 25.981)}, .375, "2.1", 220},
      {"obtuse 2.0", {point(0), point(4), point(-11, 25.981)}, .375, "2.0", 410},
      {"dense 2.1", dense, .25, "2.1", 300},
      {"dense 2.0", dense, .25, "2.0", 190}}) do
    local result = Sim.simulate({points = case[2], margin = 0, initial_speed = .7, orientation = case[3],
      max_ticks = case[5], engine = case[4]})
    assert(result.arrived, case[1] .. " car did not arrive within " .. case[5] .. " ticks")
    equal(result.stuck, 0)
  end
end)

test("an actor before a hairpin tip is not advanced by the returning leg", function()
  -- The outgoing leg passes within the corridor of the incoming centreline
  -- 3.5 tiles before the tip; the actor has not gone round it yet.
  local state, runtime = fixture("car", 1, 0)
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  local data = runtime.route({point(-30), point(10), point(-30, 8), point(-50, 8)})
  data.current_waypoint = 2
  for _ = 1, 4 do
    runtime.tick(1, point(6.5))
    equal(data.current_waypoint, 2, "stationary car skipped the hairpin tip")
  end
  for x = 6.5, 9, .5 do
    runtime.tick(1, point(x))
    equal(data.current_waypoint, 2, "car moving along the incoming leg skipped the tip at x=" .. x)
  end

  local cstate, cruntime = fixture("character", 1, 1.125)
  cstate.entity.position = point(1)
  local cdata = cruntime.route({point(-5), point(2), point(-4, 1.25), point(-7, 1.25)})
  cdata.current_waypoint = 2
  cruntime.tick(1, point(1))
  equal(cdata.current_waypoint, 2, "character skipped the hairpin tip")
end)

test("a boosted character advances when its first step lands beside the outgoing leg", function()
  local speed = 1.125
  local state, runtime = fixture("character", 1, speed)
  local start = point(4.375, -.15625)
  state.entity.position = start
  local data = runtime.route({point(4), point(5), point(5, 5)})
  runtime.tick(1, start)
  equal(data.current_waypoint, 2)
  equal(state.entity.walking_state.direction, runtime.env.defines.direction.southeast)
  local step = speed / math.sqrt(2)
  runtime.tick(1, point(start.x + step, start.y + step))
  equal(data.current_waypoint, 3, "the diagonal step must advance the corner")
  equal(state.entity.walking_state.direction, runtime.env.defines.direction.southwest)
end)

test("a stationary vehicle cannot consume nearby unreached corners by proximity alone", function()
  for _, kind in ipairs({"car", "hovercraft"}) do
    -- Production defaults: radius6 and an update every tick. The route goes
    -- around a wall at x=2; every corner is within six tiles of the start.
    local state, runtime = fixture(kind, 1, 0)
    state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
    state.player_settings["c2m-vehicle-path-margin"].value = 2
    runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
    local data = runtime.route({point(0), point(0, 4), point(4, 4), point(4, 0), point(40)})
    for _ = 1, 10 do runtime.tick(1, point(0)) end
    equal(data.current_waypoint, 2, kind .. " skipped a corner it never reached")
    equal(state.entity.riding_state.direction, 2, kind .. " must steer towards the first corner")
    -- Near the corner the shortcut to the next node stays inside the path's
    -- clearance, so the vehicle still turns early.
    runtime.tick(1, point(0, 3.2))
    equal(data.current_waypoint, 3, kind .. " must still turn early at a reached corner")
  end
end)

test("a stationary character cannot consume a tight unreached corner by proximity alone", function()
  local state, runtime = fixture("character", 1, .15)
  state.player_settings["c2m-character-proximity-threshold"].value = 1.5
  state.player_settings["c2m-character-margin"].value = .45
  runtime.events[6]({setting = "c2m-character-proximity-threshold", player_index = 1})
  local data = runtime.route({point(0), point(0, 1), point(1, 1), point(1, 0), point(40)})
  for _ = 1, 10 do runtime.tick(1, point(0)) end
  equal(data.current_waypoint, 2, "character skipped a corner it never reached")
  equal(state.entity.walking_state.direction, 8, "character must walk towards the first corner")
  runtime.tick(1, point(0, .7))
  equal(data.current_waypoint, 3, "character must still advance at a reached corner")
end)

test("possible travel at long intervals is not progress past an unreached corner", function()
  -- Factorio's detour round a single wall at (0.5, -59.5), with margin 0.
  local route = {point(0, -59.5), point(-.5, -59.5), point(.5, -60.5), point(1.5, -59.5), point(2, -59.5)}
  for _, interval in ipairs({1, 10, 60}) do
    for _, speed in ipairs({.15, .6}) do
      local state, runtime = fixture("character", interval, speed)
      state.player_settings["c2m-character-proximity-threshold"].value = 1.5
      runtime.events[6]({setting = "c2m-character-proximity-threshold", player_index = 1})
      state.entity.position = route[1]
      local data = runtime.route(route)
      for _ = 1, 5 do runtime.tick(interval, route[1]) end
      local name = "interval " .. interval .. " speed " .. speed
      equal(data.current_waypoint, 2, name .. " consumed a corner it never reached")
      equal(state.entity.walking_state.direction, 12, name .. " must walk towards the first corner")
      if interval > 1 then
        assert(data.corner_approach and runtime.events[1], name .. " must steer every tick near the corner")
      end
      runtime.tick(1, point(-.4, -59.45))
      equal(data.current_waypoint, 3, name .. " must advance once the corner is reached")
    end
  end
end)

local function margin_setting(kind) return kind == "character" and "c2m-character-margin" or "c2m-vehicle-path-margin" end
local function set_margin(state, runtime, kind, value)
  state.player_settings[margin_setting(kind)].value = value
  runtime.events[6]({setting = margin_setting(kind), player_index = 1})
end

test("a fast character stepping across a waypoint's tolerance every tick reaches it", function()
  -- Five powered exoskeletons and +50%: 0.5625 tiles per tick. The remaining
  -- x distance is inside the steering dead zone, so the character only moves
  -- north and south, and neither position lands within the tolerance.
  local a, b = point(2.359375, 111.734375), point(2.359375, 111.171875)
  local route = {point(1.5, 111.5), point(2.5, 111.5), point(2.5, 109.5), point(2.5, 100)}
  local state, runtime = fixture("character", 1, .5625)
  state.entity.position = a
  local data = runtime.route(route)
  runtime.tick(1, a); equal(data.current_waypoint, 2)
  equal(state.entity.walking_state.direction, 0, "the dead zone leaves only northward steering")
  runtime.tick(1, b)
  equal(data.current_waypoint, 3, "the observed step passed 0.14 tiles from the waypoint")
  equal(state.entity.walking_state.direction, 0, "the character must continue to the next waypoint")
end)

test("character steering corrects every axis outside the dead zone in all quadrants", function()
  local _, runtime = fixture("character", 1, .15)
  local direction = runtime.navigation.get_character_direction
  local d = {n = 0, ne = 2, e = 4, se = 6, s = 8, sw = 10, w = 12, nw = 14}
  for _, case in ipairs({
      {0, 0, nil}, {.15, .15, nil}, {-.15, .15, nil}, {.15, -.15, nil}, {-.15, -.15, nil},
      {.1500001, 0, d.e}, {-.1500001, .15, d.w}, {0, .1500001, d.s}, {.15, -.1500001, d.n},
      {.1500001, .1500001, d.se}, {-.1500001, .1500001, d.sw}, {.1500001, -.1500001, d.ne}, {-.1500001, -.1500001, d.nw},
      -- The vertical error dominates, but the horizontal error still needs correcting.
      {.504, .559, d.se}, {-.504, .559, d.sw}, {.504, -.559, d.ne}, {-.504, -.559, d.nw},
      {.16, 10, d.se}, {.14, 10, d.s}, {10, .16, d.se}, {10, .14, d.e}}) do
    -- From the origin, so the boundary offsets are exact.
    equal(direction(point(0, 0), point(case[1], case[2])), case[3],
      "direction for dx " .. case[1] .. " dy " .. case[2])
  end
end)

test("a very fast character crossing a waypoint's line converges in every quadrant", function()
  -- Five powered exoskeletons and a scripted +200%: 1.125 tiles per tick. The
  -- vertical error stays slightly larger than the horizontal 0.504 tiles.
  local waypoint, start = point(4.5, -181.5), point(3.99609375, -182.05859375)
  local unit = {[0] = {0, -1}, [2] = {1, -1}, [4] = {1, 0}, [6] = {1, 1}, [8] = {0, 1}, [10] = {-1, 1}, [12] = {-1, 0}, [14] = {-1, -1}}
  for _, sx in ipairs({1, -1}) do
    for _, sy in ipairs({1, -1}) do
      local function mirror(p) return point(waypoint.x + sx * (p.x - waypoint.x), waypoint.y + sy * (p.y - waypoint.y)) end
      local route = {mirror(point(3, -181.5)), waypoint, mirror(point(4.5, -184)), mirror(point(4.5, -200))}
      local state, runtime = fixture("character", 1, 1.125)
      local position = mirror(start)
      state.entity.position = position
      local data = runtime.route(route)
      local quadrant = "quadrant " .. sx .. "," .. sy
      for tick = 1, 6 do
        runtime.tick(1, position)
        assert(data.stuck_state == "none", quadrant .. " entered recovery")
        if data.current_waypoint >= 3 then break end
        assert(tick < 6, quadrant .. " never reached the waypoint")
        local walking = state.entity.walking_state
        local v = unit[walking.direction]
        local scale = walking.walking and 1.125 / math.sqrt(v[1] * v[1] + v[2] * v[2]) or 0
        position = point(position.x + v[1] * scale, position.y + v[2] * scale)
      end
    end
  end
end)

test("only a single observed tick of movement counts as passing through a waypoint", function()
  local a, b = point(2.359375, 111.734375), point(2.359375, 111.171875)
  local route = {point(1.5, 111.5), point(2.5, 111.5), point(2.5, 109.5), point(2.5, 100)}
  for _, case in ipairs({{"standing still", 1, a}, {"a sample five ticks apart", 5, b}}) do
    local state, runtime = fixture("character", 1, .5625)
    state.entity.position = a
    local data = runtime.route(route)
    runtime.tick(1, a)
    runtime.tick(case[2], case[3])
    equal(data.current_waypoint, 2, case[1] .. " is not observed passage")
  end
end)

test("a corner or the destination within one update's travel steers every tick from a straight waypoint", function()
  -- 0.5625 tiles per tick: 5.6 tiles per update at interval 10.
  local corner = {point(0), point(0, -1), point(0, -2), point(0, -3), point(2, -5), point(10, -5)}
  local straight_run = {point(0), point(0, -1), point(0, -2), point(0, -3), point(0, -4), point(0, -40)}
  local short_run = {point(0), point(0, -1), point(0, -2), point(0, -3)}
  for _, case in ipairs({{"corner", corner, true}, {"destination", short_run, true}, {"straight run", straight_run, nil}}) do
    local state, runtime = fixture("character", 10, .5625)
    local data = runtime.route(case[2])
    runtime.tick(10, point(0))
    equal(data.current_waypoint, 2)
    equal(data.corner_approach, case[3], case[1] .. " ahead of a straight waypoint")
  end
end)

-- Instructions spent in one call, aborting runaway work.
local function instructions(limit, body)
  local count = 0
  debug.sethook(function()
    count = count + 1000
    if count > limit then debug.sethook(); error("instruction budget exceeded: " .. count, 2) end
  end, "", 1000)
  local ok, err = pcall(body)
  debug.sethook()
  assert(ok, err)
  return count
end

test("shortcut checks stay within a bounded work budget for every margin", function()
  -- Ordinary pathfinder output: one-tile spacing round a corner.
  local route = {}
  for x = 0, 6 do route[#route + 1] = point(x) end
  for y = 1, 6 do route[#route + 1] = point(6, y) end
  route[#route + 1] = point(6, 40)
  for _, kind in ipairs({"character", "car"}) do
    for _, margin in ipairs({0, .000001, .001, kind == "character" and .45 or 2, 5}) do
      local state, runtime = fixture(kind, 1, 0)
      state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
      state.player_settings["c2m-character-proximity-threshold"].value = 1.5
      set_margin(state, runtime, kind, margin)
      local data = runtime.route(route)
      local spent = instructions(400000, function() runtime.tick(1, point(0)) end)
      assert(data.current_waypoint >= 2, kind .. " margin " .. margin .. " did not start the route")
      if margin >= 2 then
        assert(data.current_waypoint > 2, "default car clearance must still allow shortcuts within budget")
      end
      assert(spent <= 400000, kind .. " margin " .. margin .. " spent " .. spent .. " instructions")
    end
  end
end)

-- Stationary at the start, every node is a safe shortcut with two tiles of
-- clearance, and none is with zero.
local CLEARANCE_ROUTE = {point(0), point(0, .5), point(.5, .5), point(.5, 0), point(10)}

test("a margin increase cannot widen the clearance of an existing or pending path", function()
  for _, kind in ipairs({"character", "car"}) do
    for _, pending in ipairs({false, true}) do
      local state, runtime = fixture(kind, 1, 0)
      state.player_settings["c2m-character-proximity-threshold"].value = 1.5
      runtime.events[6]({setting = "c2m-character-proximity-threshold", player_index = 1})
      runtime.command(CLEARANCE_ROUTE[#CLEARANCE_ROUTE])
      local data = runtime.pd.get_all()[1]
      if pending then set_margin(state, runtime, kind, 2) end
      runtime.result(data.goals[1].path_id, CLEARANCE_ROUTE)
      if not pending then set_margin(state, runtime, kind, 2) end
      for _ = 1, 3 do runtime.tick(1, point(0)) end
      local name = kind .. (pending and " with a pending request" or " with an existing path")
      equal(data.goals[1].path_clearance, 0, name .. " lost the clearance it was requested with")
      equal(data.current_waypoint, 2, name .. " used clearance the pathfinder never checked")
      equal(state.next_path, 1, name .. " requested a replacement path")
    end
  end
end)

test("queued paths keep their own clearance across save/load", function()
  local state, runtime = fixture("car", 1, 0)
  runtime.command(point(10))
  set_margin(state, runtime, "car", 2)
  runtime.command(point(20), true)
  local data = runtime.pd.get_all()[1]
  runtime.result(data.goals[1].path_id, CLEARANCE_ROUTE)
  runtime.result(data.goals[2].path_id, {point(10), point(20)})
  equal(data.goals[1].path_clearance, 0); equal(data.goals[2].path_clearance, 2)
  local reloaded = vm(state); reloaded.env.game = nil; reloaded.load()
  reloaded.env.game = Fake.game(state)
  local saved = reloaded.pd.get_all()[1]
  equal(saved.goals[1].path_clearance, 0); equal(saved.goals[2].path_clearance, 2)
  for _ = 1, 3 do reloaded.tick(1, point(0)) end
  equal(saved.current_waypoint, 2, "a reloaded path used clearance it never had")
end)

test("migration replaces saved paths whose clearance is unknown", function()
  for _, kind in ipairs({"character", "car"}) do
    local state, runtime = fixture(kind, 1, 0)
    runtime.command(point(10))
    runtime.command(point(20), true)
    local data = runtime.pd.get_all()[1]
    runtime.result(data.goals[1].path_id, CLEARANCE_ROUTE)
    runtime.result(data.goals[2].path_id, {point(10), point(20)})
    -- 0.1.15 saves did not record clearance.
    data.goals[1].path_clearance, data.goals[2].path_clearance = nil, nil
    local requested = state.next_path
    runtime.migrate()
    equal(state.next_path, requested + 2, kind .. ": both saved paths must be requested again")
    assert(not data.goals[1].path and not data.goals[2].path, kind .. " kept a path of unknown clearance")
    runtime.result(data.goals[1].path_id, CLEARANCE_ROUTE)
    equal(data.goals[1].path_clearance, 0)
  end
end)

test("very long segments do not turn a real corner into an apparently negligible angle", function()
  local state, runtime = fixture("car", 60, 0)
  local data = runtime.route({point(0), point(1000000), point(2000000, .5), point(3000000, .5)})
  data.current_waypoint = 2
  state.entity.position = point(999999)
  runtime.navigation.advance_waypoints(data, state.entity, data.goals[1].path, .000001, 60)
  state.entity.position = point(1000001)
  runtime.navigation.advance_waypoints(data, state.entity, data.goals[1].path, .000001, 120)
  equal(data.current_waypoint, 2, "relative angle tolerance must not permit a half-tile deviation")
end)

test("character final arrival uses the requested goal and cannot be swept away", function()
  local state, runtime = fixture("character", 60, 1)
  local data = runtime.route({point(0), point(10), point(20), point(30)})
  runtime.tick(60, point(0)); runtime.tick(60, point(34))
  equal(data.current_waypoint, 4)
  assert(runtime.pd.get_all()[1], "crossing the final point cannot finish outside the goal radius")
  equal(state.entity.walking_state.direction, 12)
  runtime.tick(60, point(30))
  equal(runtime.pd.get_all()[1], nil)
end)

test("the requested destination remains authoritative when the final path node differs", function()
  for _, kind in ipairs({"character", "car", "hovercraft"}) do
    local state, runtime = fixture(kind, 60, kind == "character" and .5 or 0)
    runtime.command(point(40))
    local data = runtime.pd.get_all()[1]
    runtime.result(data.goals[1].path_id, {point(0), point(10), point(20), point(30)})
    runtime.tick(60, point(0)); runtime.tick(60, point(30))
    equal(data.current_waypoint, 4)
    assert(runtime.pd.get_all()[1], kind .. " must not finish at the path endpoint")
    if kind == "character" then equal(state.entity.walking_state.direction, 4)
    else equal(state.entity.riding_state.acceleration, 1) end
  end
end)

test("far single-node character routes retain regular updates until the final arrival horizon", function()
  local state, runtime = fixture("character", 60, .5)
  local data = runtime.route({point(100)})
  for _, x in ipairs({0, 30, 60}) do
    runtime.tick(60, point(x))
    equal(data.current_waypoint, 1)
    equal(state.entity.walking_state.direction, 4)
    assert(not data.character_arrival and not runtime.events[1],
      "a far final node must not turn the whole route into every-tick work")
  end
  runtime.tick(60, point(75))
  assert(data.character_arrival and runtime.events[1], "approach must switch before the next full interval can cross the goal")
  local x = 75
  for _ = 1, 52 do
    if not runtime.pd.get_all()[1] then break end
    x = x + .5; runtime.tick(1, point(x))
  end
  assert(not runtime.pd.get_all()[1], "continuous final approach failed to complete")
  assert(math.abs(x - 100) <= 1.25, "final approach completed outside the actual destination radius")
  assert(not runtime.events[1], "completed final approach must release continuous updates")
  equal(state.entity.walking_state.walking, false)
end)

test("powered mech flight completes queued final approaches at interval60 across a fresh load", function()
  local state, runtime = fixture("character", 60, 1.125)
  state.flying = true
  runtime.command(point(80)); runtime.command(point(160), true)
  local data = runtime.pd.get_all()[1]
  local queued = data.goals[2]
  runtime.tick(60, point(0))
  assert(not data.character_arrival and not runtime.events[1])
  runtime.tick(60, point(67.5))
  assert(data.character_arrival and runtime.events[1], "flight must check arrival before the next long update overshoots")
  runtime = vm(state); runtime.env.game = nil; runtime.load()
  runtime.env.game = Fake.game(state)
  assert(runtime.events[1], "load must restore the flight arrival subscription")
  local completions = record_completions(runtime)
  local x = 67.5
  for _ = 1, 15 do
    if #data.goals == 1 then break end
    x = x + 1.125; runtime.tick(1, point(x))
  end
  equal(#data.goals, 1)
  equal(data.goals[1], queued)
  equal(completions[1], true, "the first flight goal must complete instead of being abandoned")
  assert(math.abs(x - 80) <= 2.1875)
  assert(data.is_straight_line_move and not data.character_arrival)
  equal(data.waypoint_motion, nil)
  equal(state.next_path, 0)
  runtime.tick(state.interval - state.tick % state.interval, point(x))
  runtime.tick(60, point(x + 67.5)); x = x + 67.5
  assert(data.character_arrival and runtime.events[1])
  for _ = 1, 15 do
    if not runtime.pd.get_all()[1] then break end
    x = x + 1.125; runtime.tick(1, point(x))
  end
  equal(runtime.pd.get_all()[1], nil)
  equal(completions[2], true)
  assert(math.abs(x - 160) <= 2.1875)
  equal(state.entity.walking_state.walking, false)
  assert(not runtime.events[1])
end)

test("minimum flight proximity cannot cause a high-speed half-step arrival oscillation", function()
  local state, runtime = fixture("character", 60, 1.125)
  state.flying = true
  runtime.command(point(80.4375))
  local completions = record_completions(runtime)
  runtime.tick(60, point(0)); runtime.tick(60, point(67.5))
  local x = 67.5
  for _ = 1, 15 do
    if not runtime.pd.get_all()[1] then break end
    x = x + 1.125; runtime.tick(1, point(x))
  end
  equal(runtime.pd.get_all()[1], nil, "a final point between discrete walking samples must still finish")
  equal(completions[1], true)
  assert(math.abs(x - 80.4375) <= 2.1875)
  assert(math.abs(x - 80.4375) >= .5625, "fixture must remain outside the original fixed .5 radius")
  equal(state.entity.walking_state.walking, false)
end)

test("slow flight makes cumulative progress under continuous final checks without false stuck recovery", function()
  local state, runtime = fixture("character", 60, .01)
  state.flying = true
  state.player_settings["c2m-stuck-threshold"].value = 5
  runtime.events[6]({setting = "c2m-stuck-threshold", player_index = 1})
  runtime.command(point(.8))
  local completions = record_completions(runtime)
  runtime.tick(60, point(0))
  local x = 0
  for _ = 1, 40 do
    if not runtime.pd.get_all()[1] then break end
    x = x + .01; runtime.tick(1, point(x))
  end
  equal(runtime.pd.get_all()[1], nil)
  equal(completions[1], true, "sub-.03 per-tick progress must accumulate rather than time out")
  assert(math.abs(x - .8) <= .515)
end)

test("continuous flight checks still abandon genuine stationary jitter after the configured timeout", function()
  local state, runtime = fixture("character", 60, .01)
  state.flying = true
  state.player_settings["c2m-stuck-threshold"].value = 5
  runtime.events[6]({setting = "c2m-stuck-threshold", player_index = 1})
  runtime.command(point(.8))
  local completions = record_completions(runtime)
  runtime.tick(60, point(0))
  for index = 1, 10 do
    if not runtime.pd.get_all()[1] then break end
    runtime.tick(1, point(index % 2 * .005))
  end
  equal(runtime.pd.get_all()[1], nil)
  equal(completions[1], false, "small stationary jitter must not indefinitely hide a stalled route")
  equal(state.entity.walking_state.walking, false)
end)

test("hovercraft final waypoint retains braking and queue ownership until drift settles", function()
  local state, runtime = fixture("hovercraft", 10, .2)
  local data = runtime.route({point(0), point(10), point(20), point(30)})
  runtime.command(point(100), true)
  local queued = data.goals[2]
  runtime.result(queued.path_id, {point(30), point(50), point(100)})
  runtime.tick(10, point(0)); runtime.tick(10, point(29))
  equal(data.current_waypoint, 4)
  assert(data.vehicle_arrival and #data.goals == 2)
  equal(state.entity.riding_state.acceleration, 2)
  state.entity.speed = 0
  for index = 1, 15 do runtime.tick(1, point(29 + index * .01, .1)) end
  equal(#data.goals, 2, "scripted movement must delay completion even at native speed zero")
  for _ = 1, 12 do runtime.tick(1, point(30)) end
  equal(#data.goals, 1)
  equal(data.goals[1], queued)
  equal(data.current_waypoint, 1)
  runtime.tick(state.interval - state.tick % state.interval, point(30))
  assert(data.current_waypoint <= 2, "old motion cannot consume a successor route")
end)

for _, discontinuity in ipairs({"path", "entity", "surface", "index", "time-gap", "teleport", "same-tick"}) do
  test(discontinuity .. " discontinuity discards motion evidence", function()
    local state, runtime = fixture("car", 60, 0)
    local data = runtime.route(straight())
    runtime.tick(60, point(0))
    local elapsed = 60
    if discontinuity == "path" then
      data.goals[1].path = path(straight())
    elseif discontinuity == "entity" then
      local replacement = {}; for key, value in pairs(state.entity) do replacement[key] = value end
      state.entity = replacement; state.player.vehicle = replacement; state.player.physical_vehicle = replacement; data.move_entity = replacement
    elseif discontinuity == "surface" then
      state.entity.surface = {index = 2, valid = true}
    elseif discontinuity == "index" then
      data.current_waypoint = 3
    elseif discontinuity == "time-gap" then elapsed = 120
    elseif discontinuity == "teleport" then elapsed = 1
    elseif discontinuity == "same-tick" then elapsed = 0 end
    state.entity.position = discontinuity == "teleport" and point(100) or point(24)
    state.tick = state.tick + elapsed; runtime.env.game.tick = state.tick
    local before = data.current_waypoint
    runtime.movement.handle_vehicle(1, data, state.player, state.entity)
    equal(data.current_waypoint, before, "untrusted sample must not consume passed-looking points")
  end)
end

test("a physical surface change cancels the whole route and releases input for every actor", function()
  for _, kind in ipairs({"character", "car", "hovercraft"}) do
    local state, runtime = fixture(kind, 60, kind == "character" and .5 or 0)
    local data = runtime.route(straight())
    runtime.command(point(300), true)
    runtime.tick(60, point(0))
    local old_request = data.goals[2].path_id
    state.entity.surface = {valid = true, index = 2}
    runtime.tick(60, point(24))
    equal(runtime.pd.get_all()[1], nil, "coordinates from another surface must not continue controlling the actor")
    assert(not next(state.storage.c2m_path_requests))
    if kind == "character" then equal(state.entity.walking_state.walking, false)
    else equal(state.entity.riding_state.acceleration, 2) end
    runtime.result(old_request, {point(200), point(300)})
    equal(runtime.pd.get_all()[1], nil, "a delayed old-surface callback must not recreate the route")
  end
end)

test("passenger commands cannot start a car or hovercraft route or change the driver's input", function()
  for _, kind in ipairs({"car", "hovercraft"}) do
    local state, runtime = fixture(kind, 60, .2)
    local input = replace_driver(state)
    runtime.command(point(200))
    equal(runtime.pd.get_all()[1], nil)
    equal(state.next_path, 0)
    equal(state.entity.riding_state, input)
    equal(state.entity.speed, .25)
  end
end)

test("car ownership accepts LuaPlayer and remote character driver identities", function()
  for _, representation in ipairs({"player", "remote character"}) do
    local state, runtime = fixture("car", 60, .2)
    if representation == "player" then state.driver = state.player
    else
      state.character.object_name = "LuaEntity"; state.character.player = state.player
      state.player.character = nil; state.player.controller_type = 2
    end
    local data = runtime.route(straight())
    runtime.tick(60, point(0)); runtime.tick(60, point(24))
    equal(runtime.pd.get_all()[1], data)
    equal(data.current_waypoint, 4)
    equal(state.entity.riding_state.acceleration, 1)
  end
end)

test("an active driver handoff cancels the old route without braking the replacement driver", function()
  for _, kind in ipairs({"car", "hovercraft"}) do
    local state, runtime = fixture(kind, 60, .2)
    runtime.route(straight()); runtime.tick(60, point(0))
    local input = replace_driver(state)
    runtime.tick(60, point(24))
    equal(runtime.pd.get_all()[1], nil)
    equal(state.entity.riding_state, input)
    equal(state.entity.speed, .25)
  end
end)

test("a pending path callback cannot seize a vehicle after the driver changes", function()
  local state, runtime = fixture("car", 60, .2)
  runtime.command(point(200))
  local goal = runtime.pd.get_all()[1].goals[1]
  local request = goal.path_id
  local input = replace_driver(state)
  runtime.result(request, straight())
  equal(runtime.pd.get_all()[1], nil)
  equal(goal.path, nil)
  equal(state.entity.riding_state, input)
  equal(state.entity.speed, .25)
  assert(not next(state.storage.c2m_path_requests))
end)

test("an old owner's callback preserves a new player's route, pending request and vehicle input", function()
  for _, kind in ipairs({"car", "hovercraft"}) do
    local state, runtime = fixture(kind, 60, .2)
    runtime.command(point(200))
    local old_data = runtime.pd.get_all()[1]
    local old_request = old_data.goals[1].path_id
    local second = {}
    for key, value in pairs(state.player) do second[key] = value end
    second.index = 2; second.object_name = "LuaPlayer"; second.gui = {top = Fake.gui()}
    second.character = {valid = true, type = "character", position = point(0), surface = state.surface}
    runtime.env.game.players[2] = second
    state.driver = second
    runtime.events["c2m-move-command"]({player_index = 2, input_name = "c2m-move-command", cursor_position = point(300)})
    local new_data = assert(runtime.pd.get_all()[2], "new driver must receive an independent route")
    equal(new_data.owner_index, 2)
    local new_goal = new_data.goals[1]
    local new_request = assert(new_goal.path_id)
    local new_rendering = new_goal.rendering
    local input = {acceleration = 1, direction = 2}
    state.entity.riding_state = input
    state.entity.speed = .25
    runtime.result(old_request, straight())
    equal(runtime.pd.get_all()[1], nil)
    equal(runtime.pd.get_all()[2], new_data, "old callback must remove only its own player's state")
    equal(state.entity.riding_state, input)
    equal(state.entity.speed, .25)
    local association = assert(state.storage.c2m_path_requests[new_request], "old cleanup must retain the new pending request")
    equal(association.player_index, 2)
    equal(association.data, new_data)
    equal(association.goal, new_goal)
    for _, object in ipairs(new_rendering.markers) do assert(object.valid, "old cleanup destroyed the new route's rendering") end
    runtime.result(new_request, {point(0), point(150), point(300)})
    equal(runtime.pd.get_all()[2], new_data)
    assert(new_goal.path and new_goal.path[3].position.x == 300, "new callback must attach its own path after old-owner cleanup")
    equal(state.storage.c2m_path_requests[new_request], nil)
    equal(state.entity.riding_state, input)
  end
end)

test("continuous pending-path brakes yield to a replacement driver before the next interval", function()
  local state, runtime = fixture("hovercraft", 60, .2)
  runtime.command(point(200))
  assert(runtime.events[1], "waiting vehicles must originally receive continuous braking updates")
  local input = replace_driver(state)
  runtime.tick(1, point(0))
  equal(runtime.pd.get_all()[1], nil)
  equal(state.entity.riding_state, input)
  equal(state.entity.speed, .25)
  assert(not runtime.events[1])
end)

for _, action in ipairs({"manual input", "cancel command", "GUI cancel", "seat event", "disconnect", "migration", "path invalidation"}) do
  test(action .. " clears stale driver ownership without changing replacement vehicle input", function()
    local state, runtime = fixture("car", 60, .2)
    runtime.route(straight()); runtime.tick(60, point(0))
    local input = replace_driver(state)
    if action == "manual input" then
      runtime.events["c2m-manual-move-left"]({player_index = 1})
    elseif action == "cancel command" then
      runtime.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
    elseif action == "GUI cancel" then
      runtime.events[3]({player_index = 1, element = {valid = true, name = "c2m_cancel_button"}})
    elseif action == "seat event" then
      runtime.events[7]({player_index = 1})
    elseif action == "disconnect" then
      state.player.connected = false; runtime.tick(60, point(0))
    elseif action == "migration" then runtime.migrate()
    elseif action == "path invalidation" then
      runtime.pathfinding.invalidate_goal(1)
      equal(state.entity.riding_state, input)
      runtime.pathfinding.request_paths_for_player(1, true)
    end
    equal(runtime.pd.get_all()[1], nil)
    equal(state.entity.riding_state, input)
    equal(state.entity.speed, .25)
  end)
end

test("disconnect still brakes the owned car when the offline character is only available through its driver", function()
  local state, runtime = fixture("car", 60, .2)
  runtime.route(straight()); runtime.tick(60, point(0))
  state.character.object_name = "LuaEntity"; state.character.player = state.player
  state.player.character = nil; state.player.connected = false
  state.entity.riding_state = {acceleration = 1, direction = 0}
  runtime.tick(60, point(0))
  equal(runtime.pd.get_all()[1], nil)
  equal(state.entity.riding_state.acceleration, 2)
end)

test("remote camera surface changes preserve the actor's physical route", function()
  for _, kind in ipairs({"character", "car", "hovercraft"}) do
    local state, runtime = fixture(kind, 60, kind == "character" and .5 or 0)
    local data = runtime.route(straight())
    runtime.tick(60, point(0))
    state.player.controller_type = 2
    state.player.surface = {valid = true, index = 2}
    runtime.tick(60, point(24))
    equal(runtime.pd.get_all()[1], data)
    equal(data.current_waypoint, 4)
    equal(data.route_surface_index, 1)
  end
end)

test("a delayed path result cancels a physically transferred actor before any movement tick", function()
  local state, runtime = fixture("character", 60, .5)
  runtime.command(point(200))
  local data = runtime.pd.get_all()[1]
  local goal = data.goals[1]
  local request = goal.path_id
  state.entity.walking_state = {walking = true, direction = 4}
  state.entity.surface = {valid = true, index = 2}
  runtime.result(request, straight())
  equal(runtime.pd.get_all()[1], nil)
  equal(goal.path, nil, "the callback must not attach an old-surface path")
  equal(state.entity.walking_state.walking, false)
  assert(not next(state.storage.c2m_path_requests))
end)

test("migration recovers the original surface from saved rendering before checking a transferred actor", function()
  local state, runtime = fixture("character", 60, .5)
  local data = runtime.route(straight())
  runtime.tick(60, point(0))
  equal(data.goals[1].rendering.surface.index, 1)
  data.route_surface_index = nil
  state.entity.surface = {valid = true, index = 2}
  runtime.migrate()
  equal(runtime.pd.get_all()[1], nil)
  equal(state.entity.walking_state.walking, false)
end)

test("migration safely cancels a route whose saved rendering surface has been deleted", function()
  local state, runtime = fixture("character", 60, .5)
  local data = runtime.route(straight())
  runtime.tick(60, point(0))
  data.route_surface_index = nil
  data.goals[1].rendering.surface = setmetatable({valid = false}, {
    __index = function(_, name) if name == "index" then error("deleted LuaSurface index was accessed") end end})
  runtime.migrate()
  equal(runtime.pd.get_all()[1], nil)
  equal(state.entity.walking_state.walking, false)
end)

test("fresh module load preserves valid history but stationary reload cannot fabricate skipped nodes", function()
  local state, runtime = fixture("car", 60, 0)
  local data = runtime.route(straight())
  equal(data.owner_index, 1, "saved ownership must use the numeric player index")
  runtime.tick(60, point(0))
  local reloaded = vm(state); reloaded.env.game = nil; reloaded.load()
  equal(reloaded.pd.get_all()[1].owner_index, 1, "fresh load must retain the persistent driver identity")
  reloaded.env.game = Fake.game(state)
  reloaded.tick(60, point(0)); equal(data.current_waypoint, 2)
  reloaded.tick(60, point(24)); equal(data.current_waypoint, 4)
end)

test("reset, recovery, manual takeover and flight leave no reusable ground sweep", function()
  local state, runtime = fixture("character", 60, .5)
  local data = runtime.route(straight()); runtime.tick(60, point(0))
  assert(data.waypoint_motion)
  runtime.pd.reset_movement_state(data)
  equal(data.waypoint_motion, nil)
  data.current_waypoint = 2
  runtime.tick(60, point(24)); equal(data.current_waypoint, 2)
  data.closest_dist_to_goal, data.no_progress_ticks, data.last_progress_tick = 0, 240, state.tick
  runtime.tick(60, point(24))
  equal(data.stuck_state, "sliding", "fixture must enter actual production recovery")
  equal(data.waypoint_motion, nil)
  runtime.tick(1, point(25))
  equal(data.waypoint_motion, nil)
  state.entity.walking_state = {walking = true, direction = 12}
  runtime.events["c2m-manual-move-left"]({player_index = 1})
  equal(runtime.pd.get_all()[1], nil)
  equal(data.waypoint_motion, nil)
  equal(state.entity.walking_state.direction, 12)
  data = runtime.route(straight())
  runtime.tick(state.interval - state.tick % state.interval, point(0))
  state.flying = true; runtime.command(point(300), true)
  equal(data.waypoint_motion, nil); assert(data.is_straight_line_move)
  state.entity.position = point(24); state.flying = false
  runtime.tick(state.interval - state.tick % state.interval)
  equal(data.waypoint_motion, nil)
  assert(data.goals[1].path_id and not data.is_straight_line_move)
end)

test("bounded scans drain continuously while stopping input instead of steering toward consumed nodes", function()
  local state, runtime = fixture("car", 60, 0)
  local points = {}
  for index = 0, 230 do points[#points + 1] = point(index / 10) end
  points[#points + 1] = point(30)
  points[#points + 1] = point(200)
  local data = runtime.route(points)
  runtime.tick(60, point(0)); runtime.tick(60, point(24))
  assert(data.waypoint_scan_pending, "dense crossed nodes must defer bounded work")
  equal(state.entity.riding_state.acceleration, 2)
  assert(runtime.events[1], "pending scan must register continuous updates")
  local iterations = 0
  while data.waypoint_scan_pending do
    runtime.tick(1, point(24)); iterations = iterations + 1
    assert(iterations < 30, "saved sweep never finished draining")
    if data.waypoint_scan_pending then equal(state.entity.riding_state.acceleration, 2) end
  end
  assert(data.current_waypoint > 230 and data.current_waypoint < #points,
    "bounded continuation lost its original observed crossing evidence")
  equal(state.entity.riding_state.acceleration, 1)
  assert(not runtime.events[1], "completed scan must release the extra tick subscription")
end)

test("load resumes a bounded character sweep and cancellation clears the retained proof", function()
  local state, runtime = fixture("character", 60, .5)
  local points = {}
  for index = 0, 230 do points[#points + 1] = point(index / 10) end
  points[#points + 1] = point(30); points[#points + 1] = point(200)
  local data = runtime.route(points)
  runtime.tick(60, point(0)); runtime.tick(60, point(24))
  assert(data.waypoint_scan_pending and data.waypoint_motion.sweep_start)
  equal(state.entity.walking_state.walking, false)
  local reloaded = vm(state); reloaded.env.game = nil; reloaded.load()
  reloaded.env.game = Fake.game(state)
  assert(reloaded.events[1], "load must restore the pending scan subscription without accessing game")
  local iterations = 0
  while data.waypoint_scan_pending do
    reloaded.tick(1, point(24)); iterations = iterations + 1
    assert(iterations < 30)
    if data.waypoint_scan_pending then equal(state.entity.walking_state.walking, false) end
  end
  assert(data.current_waypoint > 230 and data.current_waypoint < #points)
  equal(state.entity.walking_state.direction, 4)
  assert(not reloaded.events[1], "a distant final target must not preserve scan subscriptions")
  reloaded.events["c2m-cancel-command"]({player_index = 1, input_name = "c2m-cancel-command"})
  equal(reloaded.pd.get_all()[1], nil)
  equal(data.waypoint_motion, nil)
  equal(data.waypoint_scan_pending, nil)
  equal(state.entity.walking_state.walking, false)
end)

test("lateral drift during a bounded scan cannot erase an already observed straight sweep", function()
  local state, runtime = fixture("hovercraft", 60, 0)
  local points = {}
  for x = 0, 300 do points[#points + 1] = point(x) end
  local data = runtime.route(points)
  runtime.tick(60, point(0)); runtime.tick(60, point(24))
  equal(data.current_waypoint, 18)
  assert(data.waypoint_scan_pending)
  equal(state.entity.riding_state.acceleration, 2)
  runtime.tick(1, point(24, .02))
  equal(data.current_waypoint, 26, "a saved crossing remains proven when later drift leaves its corridor")
  assert(not data.waypoint_scan_pending)
  assert(data.goals[1].path[data.current_waypoint].position.x > state.entity.position.x,
    "losing frozen proof would steer back toward already consumed nodes")
  equal(state.entity.riding_state.acceleration, 1)
end)

test("a full budget spent on saved proof retains the independently crossed newer segment", function()
  local state, runtime = fixture("hovercraft", 60, 0)
  local points = {}
  for index = 0, 100 do points[#points + 1] = point(index / 10) end
  points[#points + 1] = point(20)
  local data = runtime.route(points)
  for _, sample in ipairs({{tick = 60, x = 0}, {tick = 120, x = 6.45}, {tick = 121, x = 6.35},
      {tick = 122, x = 6.4}, {tick = 123, x = 7.1}}) do
    state.entity.position = point(sample.x)
    runtime.navigation.advance_waypoints(data, state.entity, data.goals[1].path, .000001, sample.tick)
  end
  assert(data.waypoint_scan_pending, "newly crossed nodes must remain pending when old proof uses the entire budget")
  local tick = 123
  while data.waypoint_scan_pending do
    tick = tick + 1
    assert(tick < 130, "independent newer sweep was lost while draining")
    runtime.navigation.advance_waypoints(data, state.entity, data.goals[1].path, .000001, tick)
  end
  assert(data.goals[1].path[data.current_waypoint].position.x > 7.1,
    "a spent scan budget must not make the controller return to the newer crossed segment")
end)

test("overlapping forward motion survives a denser saved backlog and a small reversal", function()
  local state, runtime = fixture("hovercraft", 60, 0)
  local points = {}
  for index = 0, 200 do points[#points + 1] = point(index / 20) end
  points[#points + 1] = point(20)
  local data = runtime.route(points)
  for _, sample in ipairs({{tick = 60, x = 0}, {tick = 120, x = 6.45}, {tick = 121, x = 6.35},
      {tick = 122, x = 6.4}, {tick = 123, x = 6.6}, {tick = 124, x = 6.8}, {tick = 125, x = 7.1}}) do
    state.entity.position = point(sample.x)
    runtime.navigation.advance_waypoints(data, state.entity, data.goals[1].path, .000001, sample.tick)
  end
  assert(data.waypoint_scan_pending, "dense backlog must still be drained within bounded updates")
  local tick = 125
  while data.waypoint_scan_pending do
    tick = tick + 1
    assert(tick < 140, "overlapping observed segments failed to finish")
    runtime.navigation.advance_waypoints(data, state.entity, data.goals[1].path, .000001, tick)
  end
  assert(data.goals[1].path[data.current_waypoint].position.x > 7.1,
    "new forward travel after reversal must extend old evidence while the backlog is large")
end)

test("long paths have bounded node inspection and never consume the final index", function()
  local state, runtime = fixture("car", 60, 0)
  local data = runtime.route(straight())
  local values = {}
  for index = 1, 10000 do values[index] = {position = point((index - 1) / 100)} end
  local reads = 0
  local proxy = setmetatable({}, {__len = function() return #values end,
    __index = function(_, key) reads = reads + 1; return values[key] end})
  data.current_waypoint = 1
  state.entity.position = point(0)
  runtime.navigation.advance_waypoints(data, state.entity, proxy, .000001, 60)
  reads = 0
  state.entity.position = point(24)
  local advanced = runtime.navigation.advance_waypoints(data, state.entity, proxy, .000001, 120)
  assert(advanced <= 16 and reads <= 512, "a single update performed unbounded work")
  assert(data.current_waypoint <= 18 and data.current_waypoint < #proxy)
  data.current_waypoint = #proxy
  runtime.navigation.advance_waypoints(data, state.entity, proxy, 1000000, 180)
  equal(data.current_waypoint, #proxy)
end)

test("a long run of duplicate nodes keeps node inspection bounded", function()
  local state, runtime = fixture("car", 60, 0)
  local values = {{position = point(0)}}
  for index = 2, 10000 do values[index] = {position = point(10)} end
  values[10001] = {position = point(10, 20)}
  local reads = 0
  local proxy = setmetatable({}, {__len = function() return #values end,
    __index = function(_, key) reads = reads + 1; return values[key] end})
  local data = {current_waypoint = 9990}
  state.entity.position = point(12)
  runtime.navigation.advance_waypoints(data, state.entity, proxy, 5 ^ 2, 60, 0, 1)
  assert(reads <= 512, "duplicate lookback performed unbounded work: " .. reads .. " reads")
end)

test("dense non-intersecting turns remain non-ambiguous while crossings and parallel tracks are flagged", function()
  local _, runtime = fixture("car", 1, 0)
  local dense_obtuse = {}
  for i = 0, 30 do dense_obtuse[#dense_obtuse + 1] = point(i) end
  for i = 1, 30 do dense_obtuse[#dense_obtuse + 1] = point(30 + 15 * i / 30, 25.981 * i / 30) end
  local dense_right = {}
  for i = 0, 20 do dense_right[#dense_right + 1] = point(i) end
  for i = 1, 20 do dense_right[#dense_right + 1] = point(20, i) end
  for _, case in ipairs({{"dense obtuse", dense_obtuse}, {"dense 90 deg", dense_right},
      {"sparse 90 deg", {point(0), point(4), point(4, 30)}},
      {"sparse hairpin", {point(-30), point(10), point(-30, 8), point(-50, 8)}}}) do
    local p = path(case[2])
    runtime.navigation.prepare_path(p)
    for i = 1, #p do
      assert(not runtime.navigation.is_ambiguous_waypoint(p, i, 6 ^ 2),
        case[1] .. " falsely marked waypoint " .. i .. " ambiguous")
    end
  end
  local crossing = path(Sim.densify({point(0, 0), point(10, 0), point(10, 10), point(5, 10), point(5, -10)}))
  runtime.navigation.prepare_path(crossing)
  -- Node 6 is at (5, 0), directly on the orthogonal crossing.
  assert(runtime.navigation.is_ambiguous_waypoint(crossing, 6, 6 ^ 2), "orthogonal crossing node must be ambiguous")
  -- Node 18 is at (10, 7), more than 6 tiles from the crossing and non-parallel.
  assert(not runtime.navigation.is_ambiguous_waypoint(crossing, 18, 4 ^ 2), "distant loop node must stay non-ambiguous")
end)

test("orthogonal crossing blocks passed_waypoint off-branch while observed forward crossing advances", function()
  local corners = {point(0, 0), point(5, 0), point(10, 0), point(10, 10), point(5, 10), point(5, 0), point(5, -10)}
  local route_pts = Sim.densify(corners)
  local state, runtime = fixture("car", 1, 0)
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  local data = runtime.route(route_pts)
  -- Node 6 is (5, 0) on the first (eastbound) pass.
  data.current_waypoint = 6
  -- Stationary past x=5 on the crossing vertical leg must NOT trigger passed_waypoint.
  runtime.tick(1, point(5.4, 2.5))
  equal(data.current_waypoint, 6, "stationary vehicle on crossing branch falsely advanced")
  -- Perpendicular southbound motion with slight east wobble must NOT advance the eastbound crossing node.
  runtime.tick(1, point(4.9, 3.0))
  runtime.tick(1, point(5.1, 2.0))
  equal(data.current_waypoint, 6, "perpendicular crossing motion falsely advanced")
  -- Genuine observed eastbound crossing of x=5 along y=0 advances cleanly.
  runtime.tick(1, point(4.6, 0.1))
  equal(data.current_waypoint, 6)
  runtime.tick(1, point(5.4, 0.1))
  equal(data.current_waypoint, 7, "observed forward crossing must advance")
  -- Full closed-loop simulation around an orthogonal crossing completes both legs without cutting the loop.
  local sim = Sim.simulate({points = route_pts, margin = 2, max_ticks = 2000})
  assert(sim.arrived, "orthogonal crossing simulation did not arrive")
  equal(sim.stuck, 0)
end)

test("figure-8 crossing protects both loops in waypoint stepping and closed-loop simulation", function()
  local fig8 = Sim.densify({
    point(0, 0), point(12, 0), point(24, 0), point(24, 16), point(12, 16),
    point(12, 0), point(12, -16), point(0, -16), point(0, 0), point(-12, 0)
  })
  local state, runtime = fixture("car", 1, 0)
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  local data = runtime.route(fig8)
  -- Waypoint 13 is (12, 0) on the first pass.
  equal(data.goals[1].path[13].position.x, 12)
  equal(data.goals[1].path[13].position.y, 0)
  assert(runtime.navigation.is_ambiguous_waypoint(data.goals[1].path, 13, 6 ^ 2))
  data.current_waypoint = 13
  runtime.tick(1, point(12.5, 2.0))
  equal(data.current_waypoint, 13, "figure-8 crossing must not advance from off-branch position")
  runtime.tick(1, point(11.6, 0))
  runtime.tick(1, point(12.4, 0))
  equal(data.current_waypoint, 14, "figure-8 crossing must advance on observed eastbound crossing")

  for _, margin in ipairs({0, 2}) do
    local sim = Sim.simulate({points = fig8, margin = margin, max_ticks = 4000})
    assert(sim.arrived, "figure-8 simulation failed at margin " .. margin)
    equal(sim.stuck, 0, "figure-8 simulation got stuck at margin " .. margin)
  end
end)

test("parallel tracks separated by 0.5, 1 and 3 tiles resist cross-track skipping", function()
  for _, sep in ipairs({0.5, 1, 3}) do
    local pts = Sim.densify({point(0, 0), point(20, 0), point(20, sep), point(0, sep)})
    local state, runtime = fixture("car", 1, 0)
    state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
    runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
    local data = runtime.route(pts)
    local p = data.goals[1].path
    -- Waypoint 11 is (10, 0) on Track 1; Track 2 runs back along y = sep.
    local is_ambig, conflict_sq = runtime.navigation.is_ambiguous_waypoint(p, 11, 6 ^ 2)
    assert(is_ambig, "parallel track sep=" .. sep .. " must be ambiguous")
    assert(math.abs(conflict_sq - sep * sep) < 1e-6, "conflict_sq mismatch for sep=" .. sep)
    -- Stationary or parallel motion on Track 2 (y = sep) must not advance Track 1's waypoint (10, 0).
    data.current_waypoint = 11
    runtime.tick(1, point(10.3, sep))
    equal(data.current_waypoint, 11, "stationary car on track 2 (sep=" .. sep .. ") skipped track 1")
    runtime.tick(1, point(9.6, sep))
    runtime.tick(1, point(10.4, sep))
    equal(data.current_waypoint, 11, "motion on track 2 (sep=" .. sep .. ") crossed track 1 plane")
    -- Genuine observed motion on Track 1 (y = 0) advances cleanly.
    runtime.tick(1, point(9.6, 0))
    runtime.tick(1, point(10.4, 0))
    equal(data.current_waypoint, 12, "motion on track 1 (sep=" .. sep .. ") must advance")
  end
end)

test("exoskeleton character crosses an ambiguous intersection cleanly including diagonal steps", function()
  local speed = 1.125
  local route_pts = Sim.densify({point(0, 0), point(10, 0), point(10, 8), point(5, 8), point(5, -8)})
  local state, runtime = fixture("character", 1, speed)
  state.player_settings["c2m-character-proximity-threshold"].value = 2
  runtime.events[6]({setting = "c2m-character-proximity-threshold", player_index = 1})
  local data = runtime.route(route_pts)
  -- Waypoint 6 is (5, 0) at the crossing.
  assert(runtime.navigation.is_ambiguous_waypoint(data.goals[1].path, 6, (2 + speed * 1.5) ^ 2))
  data.current_waypoint = 6
  -- Stationary off-line past x=5 does not skip.
  runtime.tick(1, point(5.3, 1.0))
  equal(data.current_waypoint, 6)
  -- 45-degree diagonal step crossing x=5 right through (5, 0) advances.
  local step = speed / math.sqrt(2)
  runtime.tick(1, point(5 - step * 0.4, -step * 0.4))
  runtime.tick(1, point(5 + step * 0.6, step * 0.6))
  equal(data.current_waypoint, 7, "boosted character diagonal crossing must advance")
end)

test("reversing car advances through an ambiguous crossing by observed displacement", function()
  local route_pts = Sim.densify({point(10, 0), point(0, 0), point(0, 8), point(5, 8), point(5, -8)})
  local state, runtime = fixture("car", 1, -0.3)
  state.entity.orientation = 0.25 -- facing east while reversing west along y=0
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  local data = runtime.route(route_pts)
  -- Waypoint 6 is (5, 0) at the crossing, approached westbound in reverse.
  assert(runtime.navigation.is_ambiguous_waypoint(data.goals[1].path, 6, 6 ^ 2))
  data.current_waypoint = 6
  runtime.tick(1, point(4.5, 2.0))
  equal(data.current_waypoint, 6, "stationary reversing car off-branch must not skip")
  runtime.tick(1, point(5.2, 0))
  runtime.tick(1, point(4.8, 0))
  equal(data.current_waypoint, 7, "reversing displacement across incoming plane must advance")
end)

test("save/load directly at an ambiguous crossing preserves protection and resumes cleanly", function()
  local route_pts = Sim.densify({point(0, 0), point(10, 0), point(10, 10), point(5, 10), point(5, -10)})
  for _, kind in ipairs({"character", "car"}) do
    local state, runtime = fixture(kind, 1, kind == "character" and 0.5 or 0.3)
    if kind == "car" then
      state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
      runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
    end
    local data = runtime.route(route_pts)
    data.current_waypoint = 6 -- (5, 0) crossing
    runtime.tick(1, point(4.7, 0))
    -- Reload fresh VM right at the crossing.
    local reloaded = vm(state); reloaded.env.game = nil; reloaded.load()
    reloaded.env.game = Fake.game(state)
    -- Stationary off-branch position right after reload must NOT jump.
    reloaded.tick(1, point(5.4, 1.5))
    equal(data.current_waypoint, 6, kind .. " falsely skipped crossing after reload")
    -- Observed forward crossing after reload advances cleanly (step 0.4 <= speed 0.5).
    reloaded.tick(1, point(4.8, 0))
    reloaded.tick(1, point(5.2, 0))
    equal(data.current_waypoint, 7, kind .. " failed to cross intersection after reload")
  end
end)

test("intervals 1, 10 and 60 drop to per-tick control approaching an ambiguous crossing", function()
  local route_pts = Sim.densify({point(0, 0), point(20, 0), point(20, 10), point(10, 10), point(10, -10)})
  for _, interval in ipairs({1, 10, 60}) do
    local state, runtime = fixture("character", interval, 0.5)
    state.player_settings["c2m-character-proximity-threshold"].value = 2
    runtime.events[6]({setting = "c2m-character-proximity-threshold", player_index = 1})
    local data = runtime.route(route_pts)
    -- Start straight along y=0, approaching the crossing at (10, 0) (node 11).
    -- At x=8, distance to (10, 0) is 2 tiles; within 1 update at interval 10/60.
    data.current_waypoint = 9 -- (8, 0)
    runtime.tick(interval, point(8, 0))
    if interval > 1 then
      assert(data.corner_approach and runtime.events[1],
        "interval " .. interval .. " must enable per-tick updates before ambiguous crossing")
    end
    -- Move straight through (10, 0) on the incoming line (step 0.4 <= speed 0.5).
    data.current_waypoint = 11
    runtime.tick(1, point(9.8, 0))
    runtime.tick(1, point(10.2, 0))
    equal(data.current_waypoint, 12, "interval " .. interval .. " must cross ambiguous node cleanly")
  end
end)

test("unprepared large path with a mid-route crossing keeps inspection bounded to 64 nodes", function()
  local state, runtime = fixture("car", 1, 0)
  local values = {}
  for i = 1, 5000 do values[i] = {position = point(i, 0)} end
  -- Loop back across (4995, 0) near the middle of the 10000-node path.
  values[5001] = {position = point(5000, 3)}
  values[5002] = {position = point(4995, 3)}
  values[5003] = {position = point(4995, 0)}
  values[5004] = {position = point(4995, -5)}
  for i = 5005, 10000 do values[i] = {position = point(4995, -(i - 4999))} end
  local reads = 0
  local proxy = setmetatable({}, {__len = function() return #values end,
    __index = function(_, key) reads = reads + 1; return values[key] end})
  local data = {current_waypoint = 4995}
  state.entity.position = point(4995.4, 1.5)
  local advanced = runtime.navigation.advance_waypoints(data, state.entity, proxy, 6 ^ 2, 1, 0, 1)
  equal(advanced, 0, "unprepared crossing must still block off-branch passed_waypoint")
  equal(data.current_waypoint, 4995)
  assert(reads <= 512, "local spatial check exceeded bounded reads: " .. reads)
end)

test("lockstep determinism: host and reloaded client agree across radii and dense parallel tracks", function()
  for _, sep in ipairs({10, 12, 14}) do
    local pts = Sim.densify({point(0, 0), point(40, 0), point(40, sep), point(0, sep)})
    local state, host = fixture("car", 1, 0.5)
    local data = host.route(pts)
    local p = data.goals[1].path
    -- Host queries radius 16 first, then 8, then 32.
    local host_a16, host_sq16 = host.navigation.is_ambiguous_waypoint(p, 21, 16 ^ 2)
    local host_a8, host_sq8 = host.navigation.is_ambiguous_waypoint(p, 21, 8 ^ 2)
    local host_a32, host_sq32 = host.navigation.is_ambiguous_waypoint(p, 21, 32 ^ 2)
    -- Reload into a fresh client VM with no per-VM cache and query radius 8 first.
    local client = vm(state); client.env.game = nil; client.load()
    client.env.game = Fake.game(state)
    local cli_a8, cli_sq8 = client.navigation.is_ambiguous_waypoint(p, 21, 8 ^ 2)
    local cli_a16, cli_sq16 = client.navigation.is_ambiguous_waypoint(p, 21, 16 ^ 2)
    local cli_a32, cli_sq32 = client.navigation.is_ambiguous_waypoint(p, 21, 32 ^ 2)
    equal(cli_a8, host_a8, "sep=" .. sep .. " r=8 lockstep mismatch")
    equal(cli_sq8, host_sq8, "sep=" .. sep .. " r=8 conflict_sq mismatch")
    equal(cli_a16, host_a16, "sep=" .. sep .. " r=16 lockstep mismatch")
    equal(cli_sq16, host_sq16, "sep=" .. sep .. " r=16 conflict_sq mismatch")
    equal(cli_a32, host_a32, "sep=" .. sep .. " r=32 lockstep mismatch")
    equal(cli_sq32, host_sq32, "sep=" .. sep .. " r=32 conflict_sq mismatch")
    assert(not cli_a8, "sep=" .. sep .. " must not be ambiguous at r=8")
    assert(cli_a16, "sep=" .. sep .. " must be ambiguous at r=16")
  end

  -- Dense 0.5-tile-spaced parallel track at radius 16 must not drop conflict to adjacent-segment budget.
  local dense = {}
  for i = 0, 80 do dense[#dense + 1] = point(i * 0.5, 0) end
  dense[#dense + 1] = point(40, 2)
  for i = 80, 0, -1 do dense[#dense + 1] = point(i * 0.5, 2) end
  local state, host = fixture("car", 1, 0.5)
  local data = host.route(dense)
  local p = data.goals[1].path
  local a16, sq16 = host.navigation.is_ambiguous_waypoint(p, 41, 16 ^ 2)
  assert(a16 and math.abs(sq16 - 4) < 1e-6, "dense 0.5-tile parallel track missed conflict at radius 16")
  local client = vm(state); client.env.game = nil; client.load()
  client.env.game = Fake.game(state)
  local ca16, csq16 = client.navigation.is_ambiguous_waypoint(p, 41, 16 ^ 2)
  equal(ca16, a16, "dense parallel track lockstep mismatch")
  equal(csq16, sq16, "dense parallel track conflict_sq mismatch")
end)

test("long prepared paths over 4096 nodes protect distant parallel returns and localize ambiguity", function()
  local pts = {}
  for i = 0, 2049 do pts[#pts + 1] = point(i, 0) end
  pts[#pts + 1] = point(2049, 0.5)
  for i = 2049, 0, -1 do pts[#pts + 1] = point(i, 0.5) end
  assert(#pts > 4096)
  local state, runtime = fixture("car", 1, 0)
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  local data = runtime.route(pts)
  local p = data.goals[1].path
  local is_ambig, sq = runtime.navigation.is_ambiguous_waypoint(p, 100, 6 ^ 2)
  assert(is_ambig and math.abs(sq - 0.25) < 1e-6, "4100-node prepared path must detect distant 0.5-tile return")
  data.current_waypoint = 100
  runtime.tick(1, point(99.3, 0.5))
  equal(data.current_waypoint, 100, "off-track car on 4100-node path must not skip outbound waypoint")

  -- Local path_has_ambiguity stays false far from an isolated crossing on the same route.
  local localized = path(Sim.densify({
    point(0, 0), point(80, 0), point(90, 0), point(90, 10), point(85, 10), point(85, -10)
  }))
  runtime.navigation.prepare_path(localized)
  assert(not runtime.navigation.path_has_ambiguity(localized, 5, 6 ^ 2),
    "path_has_ambiguity must be false far before an isolated crossing")
  assert(runtime.navigation.path_has_ambiguity(localized, 75, 6 ^ 2),
    "path_has_ambiguity must be true approaching the crossing")
end)

test("combined waypoint and smooth-trajectory advancement stays bounded to 16 per update", function()
  local pts = {}
  for i = 0, 120 do pts[#pts + 1] = point(i * 0.2, 0) end
  pts[#pts + 1] = point(80, 0)
  local state, runtime = fixture("car", 1, 0.9)
  state.player_settings["c2m-vehicle-path-margin"].value = 2
  state.player_settings["c2m-vehicle-proximity-threshold"].value = 6
  runtime.events[6]({setting = "c2m-vehicle-path-margin", player_index = 1})
  runtime.events[6]({setting = "c2m-vehicle-proximity-threshold", player_index = 1})
  local data = runtime.route(pts)
  -- Prime previous position at (0,0), then jump 8 tiles (40 dense nodes) in one tick.
  runtime.tick(1, point(0, 0))
  local start_wp = data.current_waypoint
  runtime.tick(1, point(8, 0))
  assert(data.current_waypoint - start_wp <= 16,
    "single update advanced more than 16 waypoints: " .. tostring(data.current_waypoint - start_wp))
end)

for _, entry in ipairs(tests) do entry[2](); print("PASS " .. entry[1]) end
print(#tests .. " waypoint skipping tests passed")
