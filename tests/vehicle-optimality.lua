-- Run from the mod directory:
--   lua tests/vehicle-optimality.lua          (safety, optimality and regression suite)
--   lua tests/vehicle-optimality.lua --bench  (print the benchmark tables instead of testing)
--
-- Tick-by-tick Factorio 2.0/2.1 vehicle physics simulator, geometric & physical
-- lower-bound benchmarks, and strict corridor/tracking/arrival assertions.

local Sim = dofile("tests/support/vehicle-sim.lua")
local Fake, Trajectory = Sim.Fake, Sim.Trajectory

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
local TAU = 2 * math.pi

local BENCH = false
for _, flag in ipairs(arg or {}) do
  if flag == "--bench" then BENCH = true else error("unknown flag " .. flag .. " (only --bench)") end
end

local point, copy_points, to_path, densify, polyline_length, segment_distance_sq, polyline_distance, CAR, TANK, prototype_padding =
  Sim.point, Sim.copy_points, Sim.to_path, Sim.densify, Sim.polyline_length, Sim.segment_distance_sq, Sim.polyline_distance, Sim.CAR, Sim.TANK, Sim.prototype_padding
local FUELS, TILES_VANILLA, TILES_SPACE_AGE, fuel_multipliers, effective_friction, physics_params, turning_cap, step_vehicle =
  Sim.FUELS, Sim.TILES_VANILLA, Sim.TILES_SPACE_AGE, Sim.fuel_multipliers, Sim.effective_friction, Sim.physics_params, Sim.turning_cap, Sim.step_vehicle
local curve_lower_bound, install_fuel, plan_metrics, simulate, load_native_hairpin, make_turn90, make_turn45, make_sbend =
  Sim.curve_lower_bound, Sim.install_fuel, Sim.plan_metrics, Sim.simulate, Sim.load_native_hairpin, Sim.make_turn90, Sim.make_turn45, Sim.make_sbend
local make_uturn, make_grid_jog_90, make_chamfer90, make_detour10, make_slalom15, make_staircase, make_straight, build_via_speed =
  Sim.make_uturn, Sim.make_grid_jog_90, Sim.make_chamfer90, Sim.make_detour10, Sim.make_slalom15, Sim.make_staircase, Sim.make_straight, Sim.build_via_speed
local measure_outside_swing, measure_max_y, fmt_r =
  Sim.measure_outside_swing, Sim.measure_max_y, Sim.fmt_r

-- ============================================================================
-- BENCHMARK MODE (--bench)
-- ============================================================================
local function run_bench()
  local hairpin = load_native_hairpin()
  print("## Physics Simulation Benchmarks")
  print("| Scenario | Ticks | LB | Ratio | minR | PlanLen | MaxCorr/Avail | MaxTrk/Res | Coast | Reapp | Stuck | Work | Status |")
  print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|")

  local sim_cases = {
    -- Turns (coal vs nuclear, margins 2, 3, 5)
    {name = "turn90-nuc-m2", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 2},
    {name = "turn90-nuc-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn90-nuc-m5", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "turn90-coal-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.coal, margin = 3},
    {name = "turn90-rocket-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.rocket, margin = 3},
    {name = "turn90-tank-m3", points = make_turn90(200, 100), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn45-nuc-m3", points = make_turn45(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn45-coal-m3", points = make_turn45(200, 100), proto = CAR, fuel = FUELS.coal, margin = 3},
    -- S-bend dead zone sweep at margin 3
    {name = "sbend-8-m3", points = make_sbend(8, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-12-m3", points = make_sbend(12, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-16-m3", points = make_sbend(16, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-20-m3", points = make_sbend(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-25-m3", points = make_sbend(25, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "sbend-30-m3", points = make_sbend(30, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    -- U-turns / hairpins
    {name = "uturn-8-m3", points = make_uturn(8, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "uturn-14-m3", points = make_uturn(14, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "uturn-14-m5", points = make_uturn(14, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "uturn-20-m3", points = make_uturn(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    -- Grid-jog, chamfer, detour, native hairpin, slalom, staircase
    {name = "gridjog90-m3", points = make_grid_jog_90(150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "chamfer-k0-m3", points = make_chamfer90(0, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "chamfer-k5-m3", points = make_chamfer90(5, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "detour10-m3", points = make_detour10(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "detour10-m5", points = make_detour10(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "hairpin-nat-m2", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 2},
    {name = "hairpin-nat-m3", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "hairpin-nat-m4", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 4},
    {name = "hairpin-nat-m5", points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = 5},
    {name = "slalom15-m3", points = make_slalom15(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "stair256-m3", points = make_staircase(256), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    -- Terrain friction & transitions & coasting trap
    {name = "grass-sa-turn90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end},
    {name = "concrete-turn90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_VANILLA, tile_fn = function() return "concrete" end},
    {name = "sand-turn90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_VANILLA, tile_fn = function() return "sand-1" end},
    {name = "grass2conc-t90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_VANILLA, tile_fn = function(x) return x < 170 and "grass-1" or "concrete" end},
    {name = "grass2ice-t90", points = make_turn90(250, 80), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function(x) return x < 150 and "grass-1" or "smooth-ice" end},
    -- Update interval = 10 & goal arrival straight runs
    {name = "turn90-i10-m3", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "sbend20-i10-m3", points = make_sbend(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "straight300-nuc", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight600-nuc", points = make_straight(600), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight300-sa", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end},
    {name = "straight300-i10", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "straight300-tnk", points = make_straight(300), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3}
  }

  for _, spec in ipairs(sim_cases) do
    local r = simulate(spec)
    local flags = {}
    if not r.arrived then flags[#flags + 1] = "NO_ARR" end
    if r.max_corridor > r.available + 1e-4 then flags[#flags + 1] = "CORR!" end
    if r.stuck > 0 then flags[#flags + 1] = "STUCK" end
    local status = #flags == 0 and "OK" or table.concat(flags, ",")
    print(string.format("| %s | %d | %.0f | %.2fx | %s | %.1f | %.2f/%.2f | %.2f/%.2f | %d | %d | %d | %d | %s |",
      r.name, r.ticks, r.lb_ticks, r.ratio, fmt_r(r.min_r), r.plan_len,
      r.max_corridor, r.available, r.max_arc_track, r.tracking_reserve,
      r.coast_ticks, r.reapproach, r.stuck, r.build_work, status))
  end

  print("\n## Geometry Sweep (Margin 3, geom_c ≈ 2.08)")
  print("### S-bend Sweep (`mid = 6..40`)")
  print("| mid | m1 minR | m2 minR | m3 minR | m4 minR | m5 minR | m3 PlanLen |")
  print("|---:|---:|---:|---:|---:|---:|---:|")
  for _, mid in ipairs({6, 8, 10, 12, 16, 20, 25, 30, 40}) do
    local pts = make_sbend(mid, 150)
    local rs, len3 = {}, 0
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = plan_metrics(plan, pts)
      rs[m] = fmt_r(pm.min_r)
      if m == 3 then len3 = pm.plan_len end
    end
    print(string.format("| %d | %s | %s | %s | %s | %s | %.1f |", mid, rs[1], rs[2], rs[3], rs[4], rs[5], len3))
  end

  print("\n### U-turn Sweep (`gap = 8, 10, 14, 20`)")
  print("| gap | m1 minR | m2 minR | m3 minR | m4 minR | m5 minR |")
  print("|---:|---:|---:|---:|---:|---:|")
  for _, gap in ipairs({8, 10, 14, 20}) do
    local pts = make_uturn(gap, 150)
    local rs = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      rs[m] = fmt_r(plan_metrics(plan, pts).min_r)
    end
    print(string.format("| %d | %s | %s | %s | %s | %s |", gap, rs[1], rs[2], rs[3], rs[4], rs[5]))
  end

  print("\n### Chamfered 90-deg (`k = 0..12`), Grid-Jog, Detour-10, Native Hairpin, Turns Outside Swing")
  print("| Case | m1 | m2 | m3 | m4 | m5 |")
  print("|---|---|---|---|---|---|")
  for _, k in ipairs({0, 3, 5, 8, 12}) do
    local pts = make_chamfer90(k, 150)
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = plan_metrics(plan, pts)
      cols[m] = fmt_r(pm.min_r)
    end
    print(string.format("| chamfer-k%d minR | %s | %s | %s | %s | %s |", k, cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  do
    local pts = make_grid_jog_90(60)
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      cols[m] = fmt_r(plan_metrics(plan, pts).min_r)
    end
    print(string.format("| grid-jog+90 minR | %s | %s | %s | %s | %s |", cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  do
    local pts = make_detour10()
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = plan_metrics(plan, pts)
      cols[m] = string.format("L=%.1f y=%.2f", pm.plan_len, measure_max_y(plan))
    end
    print(string.format("| detour-10 | %s | %s | %s | %s | %s |", cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  do
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(hairpin, CAR, FUELS.nuclear_leg, m)
      cols[m] = fmt_r(plan_metrics(plan, hairpin).min_r)
    end
    print(string.format("| native-hairpin minR | %s | %s | %s | %s | %s |", cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
  for _, tc in ipairs({
    {"turn45-nuc swing", make_turn45(200, 100), FUELS.nuclear_leg},
    {"turn90-coal swing", make_turn90(200, 100), FUELS.coal},
    {"turn90-nuc swing", make_turn90(200, 100), FUELS.nuclear_leg}
  }) do
    local cols = {}
    for m = 1, 5 do
      local plan = build_via_speed(tc[2], CAR, tc[3], m)
      cols[m] = string.format("sw=%.2f L=%.1f", measure_outside_swing(plan), plan.total_length)
    end
    print(string.format("| %s | %s | %s | %s | %s | %s |", tc[1], cols[1], cols[2], cols[3], cols[4], cols[5]))
  end
end

if BENCH then
  run_bench()
  os.exit(0)
end

-- ============================================================================
-- AUTOMATED TEST SUITE
-- ============================================================================
local tests = {}
local function test(name, body) tests[#tests + 1] = {name, body} end

local function assert_safe_geometry(plan, raw_points, geom_clearance, label)
  local pm = plan_metrics(plan, raw_points)
  assert(pm.max_err <= geom_clearance + 1e-6,
    string.format("%s left geometric corridor: %.6f > %.6f", label, pm.max_err, geom_clearance))
  assert(pm.mono_ok, label .. " source_distance is not monotonic")
  assert(pm.g1_ok, label .. " has segment position discontinuity")
  assert(pm.build_work <= pm.work_limit,
    string.format("%s exceeded work budget: %d > %d", label, pm.build_work, pm.work_limit))
  return pm
end

local function assert_safe_sim(r, label)
  assert(r.arrived, string.format("%s did not arrive (ticks=%d, end_dist=%.2f)", label, r.ticks, r.end_dist))
  assert(r.stuck == 0, string.format("%s entered stuck recovery (%d ticks)", label, r.stuck))
  assert(r.max_corridor <= r.available + 1e-3,
    string.format("%s breached corridor: %.4f > %.4f", label, r.max_corridor, r.available))
  assert(r.mono_ok, label .. " trajectory source mapping was non-monotonic")
  assert(r.build_work <= Trajectory.WORK_LIMIT, label .. " exceeded trajectory work limit")
end

test("physics simulator matches Factorio 2.0/2.1 energy equilibrium and turning laws", function()
  -- Verify car on legendary nuclear fuel on grass-1 approaches ~1.29 tiles/tick
  -- and reaches >= 1.24 tiles/tick within 500 ticks, matching native measurements.
  local defines = Fake.defines()
  local entity = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = defines.riding.acceleration.accelerating, direction = 0}}
  local grass = function() return "grass-1" end
  for _ = 1, 500 do
    step_vehicle(entity, CAR, FUELS.nuclear_leg, grass, TILES_VANILLA, defines)
  end
  assert(entity.speed > 1.24 and entity.speed < 1.31,
    "legendary nuclear car grass top speed mismatch: " .. tostring(entity.speed))
  -- Verify coal car on grass-1 reaches ~0.43 tiles/tick.
  local coal_car = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = defines.riding.acceleration.accelerating, direction = 0}}
  for _ = 1, 800 do
    step_vehicle(coal_car, CAR, FUELS.coal, grass, TILES_VANILLA, defines)
  end
  assert(coal_car.speed > 0.41 and coal_car.speed < 0.45,
    "coal car grass top speed mismatch: " .. tostring(coal_car.speed))
  -- Verify tank turns while stationary, car does not.
  local tank_e = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = 0, direction = defines.riding.direction.right}}
  step_vehicle(tank_e, TANK, FUELS.nuclear_leg, grass, TILES_VANILLA, defines)
  assert(tank_e.orientation > 0.25, "tank must rotate in place")
  local car_e = {position = point(0, 0), speed = 0, orientation = 0.25,
    riding_state = {acceleration = 0, direction = defines.riding.direction.right}}
  step_vehicle(car_e, CAR, FUELS.nuclear_leg, grass, TILES_VANILLA, defines)
  assert(car_e.orientation == 0.25, "stationary car must not rotate")
end)

test("90-deg and 45-deg turns stay strictly inside corridor across margins 1..5", function()
  local t90 = make_turn90(200, 100)
  local t45 = make_turn45(200, 100)
  for m = 1, 5 do
    for _, case in ipairs({
      {"turn90-nuc", t90, FUELS.nuclear_leg},
      {"turn90-coal", t90, FUELS.coal},
      {"turn45-nuc", t45, FUELS.nuclear_leg},
      {"turn45-coal", t45, FUELS.coal}
    }) do
      local plan, avail, track = build_via_speed(case[2], CAR, case[3], m)
      local geom_c = avail - track
      assert_safe_geometry(plan, case[2], geom_c, case[1] .. "-m" .. m)
      if m >= 3 then
        -- When inside fillet already exceeds R_crit, do not waste distance swinging outside.
        if case[1] == "turn45-nuc" or case[1] == "turn45-coal" then
          assert(measure_outside_swing(plan) <= 0.15,
            case[1] .. "-m" .. m .. " unnecessarily swung outside: " .. measure_outside_swing(plan))
        end
        if case[1] == "turn90-coal" and m >= 4 then
          assert(measure_outside_swing(plan) <= 0.15,
            case[1] .. "-m" .. m .. " unnecessarily swung outside for coal car: " .. measure_outside_swing(plan))
        end
      end
    end
  end
  for _, spec in ipairs({
    {name = "turn90-nuc-m3", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn90-coal-m3", points = t90, proto = CAR, fuel = FUELS.coal, margin = 3},
    {name = "turn45-nuc-m3", points = t45, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "turn90-tank-m3", points = t90, proto = TANK, fuel = FUELS.nuclear_leg, margin = 3}
  }) do
    assert_safe_sim(simulate(spec), spec.name)
  end
end)

test("S-bend sweep (mid=6..40) stays safe across margins 1..5 and avoids dead zone", function()
  for _, mid in ipairs({6, 8, 10, 12, 16, 20, 25, 30, 40}) do
    local pts = make_sbend(mid, 150)
    for m = 1, 5 do
      local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, pts, avail - track, "sbend-" .. mid .. "-m" .. m)
      if m == 3 and mid >= 10 and mid <= 30 then
        assert(pm.min_r >= 10.1,
          string.format("sbend-%d-m3 fell into dead zone: minR=%.2f", mid, pm.min_r))
      end
    end
  end
  for _, mid in ipairs({8, 12, 20, 30}) do
    local r = simulate({name = "sbend-" .. mid .. "-m3", points = make_sbend(mid, 150),
      proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
    assert_safe_sim(r, r.name)
  end
end)

test("U-turn / hairpin sweep (gap=8,10,14,20) stays safe across margins 1..5", function()
  for _, gap in ipairs({8, 10, 14, 20}) do
    local pts = make_uturn(gap, 150)
    local prev_r = 0
    for m = 1, 5 do
      local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, pts, avail - track, "uturn-" .. gap .. "-m" .. m)
      if m >= 3 then
        local geom_c = avail - track
        local target_r = gap * 0.5 + geom_c * 0.6
        assert(pm.min_r >= math.min(target_r, 13.0),
          string.format("uturn-%d-m%d underused outer wall: minR=%.2f < %.2f", gap, m, pm.min_r, target_r))
        assert(pm.min_r >= prev_r - 0.1,
          string.format("uturn-%d non-monotonic at m%d: %.2f < %.2f", gap, m, pm.min_r, prev_r))
      end
      prev_r = pm.min_r
    end
  end
  for _, gap in ipairs({8, 14, 20}) do
    local r = simulate({name = "uturn-" .. gap .. "-m3", points = make_uturn(gap, 150),
      proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
    assert_safe_sim(r, r.name)
  end
end)

test("grid-jog + 90-deg and chamfer monotonicity (k=0..12) stay safe across margins 1..5", function()
  local jog_short = make_grid_jog_90(60)
  for m = 1, 5 do
    local plan, avail, track = build_via_speed(jog_short, CAR, FUELS.nuclear_leg, m)
    local pm = assert_safe_geometry(plan, jog_short, avail - track, "gridjog-m" .. m)
    if m == 3 then
      assert(pm.min_r >= 10.5, string.format("grid-jog+90 starved corner radius at m3: minR=%.2f", pm.min_r))
    end
  end
  assert_safe_sim(simulate({name = "gridjog90-m3", points = make_grid_jog_90(150),
    proto = CAR, fuel = FUELS.nuclear_leg, margin = 3}), "gridjog90-m3")

  for m = 1, 5 do
    local r_k0
    for _, k in ipairs({0, 3, 5, 8, 12}) do
      local pts = make_chamfer90(k, 150)
      local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, pts, avail - track, "chamfer-k" .. k .. "-m" .. m)
      if k == 0 then r_k0 = pm.min_r end
      if m >= 3 and k > 0 then
        assert(pm.min_r >= math.min(r_k0 - 0.2, 13.0),
          string.format("chamfer-k%d-m%d regressed below k=0: %.2f < %.2f", k, m, pm.min_r, r_k0))
      end
    end
  end
end)

test("obstacle detour (detour-10) stays safe and cuts corner-to-corner at high margins", function()
  local pts = make_detour10()
  for m = 1, 5 do
    local plan, avail, track = build_via_speed(pts, CAR, FUELS.nuclear_leg, m)
    local pm = assert_safe_geometry(plan, pts, avail - track, "detour10-m" .. m)
    if m == 5 then
      -- Either the wide S-bend shifts or the pulled-in detour, whichever
      -- turns wider; never the plain grid corners.
      assert(pm.min_r >= 20 or measure_max_y(plan) < 10 - (avail - track) * 0.4,
        string.format("detour10-m5 kept tight corners: minR=%.2f max_y=%.2f", pm.min_r, measure_max_y(plan)))
    end
  end
  local r3 = simulate({name = "detour10-m3", points = pts, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
  local r5 = simulate({name = "detour10-m5", points = pts, proto = CAR, fuel = FUELS.nuclear_leg, margin = 5})
  assert_safe_sim(r3, "detour10-m3")
  assert_safe_sim(r5, "detour10-m5")
  do
    assert(r3.ticks <= 265 and r3.min_r >= 10.0,
      string.format("detour10-m3 was not optimized: ticks=%d minR=%.2f", r3.ticks, r3.min_r))
    -- Master took 314/242 ticks; the 160-tile grid route shortens to < 144.
    assert(r5.ticks <= math.min(r3.ticks, 242) and r5.plan_len < 144.0,
      string.format("detour10-m5 did not cut corner-to-corner: ticks=%d len=%.1f", r5.ticks, r5.plan_len))
  end
end)

test("detour-10 revision upgrade at tick 92 preserves steering and corridor clearance", function()
  local function replay(upgrade, migrate, warm)
    local direction, projected_s
    local result = simulate({points = make_detour10(), margin = 3, tiles = TILES_SPACE_AGE,
      observe = function(tick, car, data, state)
        if tick == 93 then
          direction, projected_s = car.riding_state.direction, data.vehicle_trajectory.s
        end
        if tick ~= 92 then return end
        local goal = data.goals[1]
        if upgrade then
          -- detour-10 has the same curve in revisions 7 and 8. Restore the
          -- revision 7 save format, which only records curve arc length.
          goal.vehicle_reference.revision = 7
          data.vehicle_trajectory.revision, data.vehicle_trajectory.source = 7, nil
        end
        local loaded = Fake.vm(state)
        loaded.env.prototypes = {tile = TILES_SPACE_AGE}
        loaded.env.game = nil; loaded.load(); loaded.env.game = Fake.game(state)
        if migrate then loaded.migrate() end
        if warm then loaded.vehicle_speed.trajectory(car, goal.path, goal.path_clearance, nil, goal) end
        return loaded
      end})
    assert(result.max_corridor <= result.available, string.format("detour upgrade breached corridor: %.4f > %.4f",
      result.max_corridor, result.available))
    assert_safe_sim(result, "detour upgrade")
    return direction, projected_s, result.max_corridor
  end
  local direction, projected_s, deviation = replay(false, false, false)
  assert(direction ~= Fake.defines().riding.direction.straight, "fixture missed the steering change")
  for _, migrate in ipairs({false, true}) do
    for _, warm in ipairs({false, true}) do
      local upgraded_direction, resumed_s, resumed_deviation = replay(true, migrate, warm)
      assert(upgraded_direction == direction, "upgrade flipped steering on the first resumed tick")
      assert(resumed_s == projected_s and resumed_deviation == deviation, "upgrade changed the detour replay")
    end
  end
  print(string.format("  tick-92 detour upgrade peak deviation %.6f tiles", deviation))
end)

test("revision 5 save resumes mid-slalom when its curve length differs from the rebuild", function()
  local raw_s
  local result = simulate({points = make_slalom15(), margin = 5, tiles = TILES_SPACE_AGE,
    observe = function(tick, car, data, state)
      if tick == 196 then
        local resumed = data.vehicle_trajectory
        assert(resumed.revision == Trajectory.REVISION and math.abs(resumed.source - raw_s) < 3,
          "legacy upgrade resumed on the wrong slalom leg")
        assert(math.abs(resumed.s - raw_s) > 30, "fixture needs substantially different curve lengths")
      end
      if tick ~= 195 then return end
      local goal, progress = data.goals[1], data.vehicle_trajectory
      raw_s = progress.source
      local reference = goal.vehicle_reference
      -- Model a revision 5 curve that retained the raw legs. Its saved arc
      -- length is the raw-path distance here, unlike the shorter rebuild.
      reference.geometry = Trajectory.build(goal.path, 0)
      reference.revision, reference.route_model = 5, nil
      progress.s, progress.revision, progress.source = raw_s, 5, nil
      local loaded = Fake.vm(state)
      loaded.env.prototypes = {tile = TILES_SPACE_AGE}
      loaded.env.game = nil; loaded.load(); loaded.env.game = Fake.game(state)
      loaded.migrate()
      return loaded
    end})
  assert_safe_sim(result, "revision 5 slalom upgrade")
end)

test("detour bridges require at least 5% predicted savings over the two S-bends", function()
  local points = {point(0, 0), point(120, 0), point(120, 5), point(160, 5), point(160, 0), point(280, 0)}
  local margin = 4
  local plan = build_via_speed(points, CAR, FUELS.nuclear_leg, margin)
  -- The wider bridge pulled inward to y=3.52 and took 375 ticks in simulation.
  -- The separate shifts meet on the centreline of the plateau.
  assert(measure_max_y(plan) >= 4.99, "radius gain alone selected the detour bridge")
  local r = simulate({name = "shallow-detour-m4", points = points, margin = margin})
  assert_safe_sim(r, r.name)
  assert(r.ticks <= 374, string.format("%s took %d ticks", r.name, r.ticks))

  local deeper = {point(0, 0), point(120, 0), point(120, 10), point(138, 10), point(138, 0), point(258, 0)}
  local bridged = build_via_speed(deeper, CAR, FUELS.nuclear_leg, 5)
  assert(measure_max_y(bridged) < 8, "a bridge with a 5.8% time gain was rejected")
end)

test("native hairpin trace stays safe and monotonic across margins 2, 3, 4, 5", function()
  local hairpin = load_native_hairpin()
  local prev_r = 0
  local prev_ticks = math.huge
  for m = 2, 5 do
    local plan, avail, track = build_via_speed(hairpin, CAR, FUELS.nuclear_leg, m)
    local pm = assert_safe_geometry(plan, hairpin, avail - track, "hairpin-m" .. m)
    local r = simulate({name = "hairpin-m" .. m, points = hairpin, proto = CAR, fuel = FUELS.nuclear_leg, margin = m})
    assert_safe_sim(r, r.name)
    do
      assert(pm.min_r >= 5.0 and pm.min_r >= prev_r - 0.25,
        string.format("native hairpin collapsed at m%d: minR=%.2f (prev %.2f)", m, pm.min_r, prev_r))
      if prev_ticks < math.huge then
        assert(r.ticks <= prev_ticks + 10,
          string.format("native hairpin got slower at m%d: %d > %d ticks", m, r.ticks, prev_ticks))
      end
    end
    prev_r = pm.min_r
    prev_ticks = r.ticks
  end
end)

test("multi-bend factory slalom (15-tile blocks) and >128-node diagonal staircases stay smooth and safe", function()
  local slalom = make_slalom15()
  for m = 1, 5 do
    local plan, avail, track = build_via_speed(slalom, CAR, FUELS.nuclear_leg, m)
    assert_safe_geometry(plan, slalom, avail - track, "slalom15-m" .. m)
  end
  assert_safe_sim(simulate({name = "slalom15-m3", points = slalom, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3}),
    "slalom15-m3")

  for _, count in ipairs({256, 512}) do
    local stair = make_staircase(count)
    for m = 1, 5 do
      local plan, avail, track = build_via_speed(stair, CAR, FUELS.nuclear_leg, m)
      local pm = assert_safe_geometry(plan, stair, avail - track, "stair" .. count .. "-m" .. m)
      if m >= 2 then
        assert(pm.segments <= 3,
          string.format("stair%d-m%d kept chunk seam artifacts: %d segments", count, m, pm.segments))
      end
    end
  end
  assert_safe_sim(simulate({name = "stair256-m3", points = make_staircase(256),
    proto = CAR, fuel = FUELS.nuclear_leg, margin = 3}), "stair256-m3")
end)

test("terrain friction transitions (grass->concrete, grass->ice) are safe and grass avoids coasting trap", function()
  local t90 = make_turn90(250, 80)
  local grass_sa = simulate({
    name = "grass-sa-turn90", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end
  })
  assert_safe_sim(grass_sa, grass_sa.name)
  do
    assert(grass_sa.coast_ticks < 60,
      "grass coasting trap under Space Age tiles: coast_ticks=" .. grass_sa.coast_ticks)
  end

  local grass2conc = simulate({
    name = "grass2conc-t90", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = TILES_VANILLA, tile_fn = function(x) return x < 170 and "grass-1" or "concrete" end
  })
  assert_safe_sim(grass2conc, grass2conc.name)

  local grass2ice = simulate({
    name = "grass2ice-t90", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = TILES_SPACE_AGE, tile_fn = function(x) return x < 150 and "grass-1" or "smooth-ice" end
  })
  assert_safe_sim(grass2ice, grass2ice.name)

  local grass2ice_i10 = simulate({
    name = "grass2ice-i10", points = t90, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10,
    tiles = TILES_SPACE_AGE, tile_fn = function(x) return x < 150 and "grass-1" or "smooth-ice" end
  })
  assert_safe_sim(grass2ice_i10, grass2ice_i10.name)
end)

test("arc tracking stays within corridor and update interval 10 matches interval 1 safety", function()
  local cases = {
    {name = "turn90-i10", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "sbend20-i10", points = make_sbend(20, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "uturn14-i10", points = make_uturn(14, 150), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "turn90-tank-i10", points = make_turn90(200, 100), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3, interval = 10}
  }
  for _, spec in ipairs(cases) do
    local r = simulate(spec)
    assert_safe_sim(r, r.name)
    do
      assert(r.max_arc_track <= r.tracking_reserve + 0.05,
        string.format("%s exceeded tracking reserve on arc: %.3f > %.3f", r.name, r.max_arc_track, r.tracking_reserve))
    end
  end
end)

test("goal arrival brakes cleanly without unnecessary reapproach or excessive early crawl", function()
  for _, spec in ipairs({
    {name = "straight300-nuc", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight600-nuc", points = make_straight(600), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight300-coal", points = make_straight(300), proto = CAR, fuel = FUELS.coal, margin = 3},
    {name = "straight300-tank", points = make_straight(300), proto = TANK, fuel = FUELS.nuclear_leg, margin = 3},
    {name = "straight300-i10", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, interval = 10},
    {name = "straight300-sa", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
      tiles = TILES_SPACE_AGE, tile_fn = function() return "grass-1" end}
  }) do
    local r = simulate(spec)
    assert_safe_sim(r, r.name)
    do
      assert(r.reapproach == 0, spec.name .. " triggered unnecessary vehicle_reapproach: " .. r.reapproach)
      assert(r.crawl_ticks <= 25, spec.name .. " crawled early for " .. r.crawl_ticks .. " ticks")
      assert(r.ratio <= 1.25, string.format("%s was too slow vs physical LB: %.2fx", spec.name, r.ratio))
    end
  end
end)

-- ============================================================================
-- REGRESSIONS (review of the time-optimal trajectory overhaul)
-- ============================================================================

-- A production VM with a driven car on a mutable surface: `state.tile_fn`
-- and the entity's fuel/friction can change between calls.
local function speed_fixture(spec)
  local state = {storage = {}, tick = 0, next_path = 0, requests = {},
    active_mods = {base = spec.engine == "2.0" and "2.0.77" or "2.1.24"}}
  local tiles = spec.tiles or TILES_VANILLA
  state.tile_fn = spec.tile_fn or function() return "grass-1" end
  state.surface = {index = 1, valid = true,
    request_path = function() state.next_path = state.next_path + 1; return state.next_path end,
    get_tile = function(x, y)
      local name = state.tile_fn(x, y)
      return {valid = true, name = name, prototype = tiles[name]}
    end}
  state.character = {valid = true, name = "character", type = "character", position = point(0), surface = state.surface}
  state.entity = {valid = true, name = (spec.proto or CAR).name, type = "car", position = point(spec.x or 0, spec.y or 0),
    surface = state.surface, speed = spec.speed or 0, orientation = spec.orientation or 0.25, prototype = spec.proto or CAR,
    riding_state = {acceleration = 0, direction = 0}, friction_modifier = spec.friction_modifier}
  state.entity.get_driver = function() return state.character end
  install_fuel(state.entity, spec.fuel or FUELS.nuclear_leg)
  state.player = Fake.player(state, {character = state.character, surface = state.surface,
    vehicle = state.entity, physical_vehicle = state.entity})
  state.global_settings = {["c2m-update-interval"] = {value = 1}}
  state.player_settings = Fake.player_settings({["c2m-vehicle-path-margin"] = spec.margin or 3,
    ["c2m-debug-curve"] = spec.debug_curve})
  local function boot()
    local runtime = Fake.vm(state)
    runtime.env.prototypes = {tile = tiles}
    return runtime
  end
  local runtime = boot()
  runtime.init()
  local points = spec.points
  runtime.command_at(points[#points])
  local data = runtime.pd.get_all()[1]
  runtime.events[2]({id = data.goals[1].path_id, path = to_path(points)})
  return state, runtime, data, boot
end

local function same_geometry(a, b, label)
  assert(#a.segments == #b.segments, string.format("%s: %d ~= %d pieces", label, #a.segments, #b.segments))
  for index, piece in ipairs(a.segments) do
    local other = b.segments[index]
    assert(piece.kind == other.kind and piece.radius == other.radius and piece.a.x == other.a.x
      and piece.a.y == other.a.y and piece.b.x == other.b.x and piece.b.y == other.b.y,
      label .. ": piece " .. index .. " differs")
  end
end

-- Master (v0.1.17) simulated ticks for the 15-tile-block slalom.
local SLALOM_MASTER = {car = {[3] = 630, [4] = 361, [5] = 332}, tank = {[3] = 996, [4] = 832, [5] = 585}}

test("15-tile slaloms match master and get no slower as the margin grows", function()
  for _, vehicle in ipairs({{"car", CAR}, {"tank", TANK}}) do
    local previous = math.huge
    for m = 3, 5 do
      local r = simulate({name = "slalom15-" .. vehicle[1] .. "-m" .. m, points = make_slalom15(),
        proto = vehicle[2], fuel = FUELS.nuclear_leg, margin = m})
      assert_safe_sim(r, r.name)
      local master = SLALOM_MASTER[vehicle[1]][m]
      assert(r.ticks <= math.ceil(master * 1.01), string.format("%s regressed: %d ticks > master %d", r.name, r.ticks, master))
      assert(r.ticks <= previous, string.format("%s slower than the narrower margin: %d > %s", r.name, r.ticks, tostring(previous)))
      previous = r.ticks
    end
  end
end)

test("a short final leg after a turn stops inside the corridor", function()
  local r = simulate({name = "short-final-leg", points = densify({point(0, 0), point(53, 0), point(53, 25), point(39, 25)}),
    proto = CAR, fuel = FUELS.nuclear_leg, margin = 3})
  assert_safe_sim(r, r.name)
  assert(r.reapproach == 0, "short final leg needed a reapproach")
end)

test("an exact reversal brakes, reverses and arrives inside the corridor", function()
  local r = simulate({name = "reversal", points = densify({point(0, 0), point(16, 0), point(-10, 0)}),
    proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, max_ticks = 1200})
  assert_safe_sim(r, r.name)
  assert(r.ticks <= 566, "exact reversal took " .. r.ticks .. " ticks (master natively: 566)")
end)

test("a strip of single-tile ice the stride could skip is always seen", function()
  local function ice(x) return x > 32 and math.floor(x) % 2 == 1 and "smooth-ice" or "grass-1" end
  local tiles = {["grass-1"] = {vehicle_friction_modifier = 1.6}, ["smooth-ice"] = {vehicle_friction_modifier = 0.1}}
  local points = densify({point(0.03, 0.5), point(160.03, 0.5)})
  local limits = {}
  for name, tile_fn in pairs({strips = ice, ice = function() return "smooth-ice" end, grass = function() return "grass-1" end}) do
    local state, runtime, data = speed_fixture({points = points, tiles = tiles, tile_fn = tile_fn, x = 0.03, y = 0.5, speed = 1.2})
    limits[name] = runtime.vehicle_speed.limit(state.entity, data.goals[1].path, 1, 3, 1.2)
  end
  assert(limits.grass > limits.ice, "fixture must make grass faster than ice")
  assert(limits.strips == limits.ice, string.format("strips allowed %.6f, all ice %.6f", limits.strips, limits.ice))
  local r = simulate({name = "ice-strips", points = points, proto = CAR, fuel = FUELS.nuclear_leg, margin = 3,
    tiles = tiles, tile_fn = ice})
  assert_safe_sim(r, r.name)
  -- Below its conservative profile the planner reads no tiles at all.
  assert(r.tile_reads < r.ticks * 4, "terrain scan read " .. r.tile_reads .. " tiles in " .. r.ticks .. " ticks")
end)

test("a negative friction modifier is never modelled as safe braking", function()
  local state, runtime, data = speed_fixture({points = make_straight(200), friction_modifier = -5, speed = 0.8})
  local speed = runtime.vehicle_speed
  local path = data.goals[1].path
  assert(speed.limit(state.entity, path, 1, 3, 0) == nil, "negative friction returned a speed limit")
  assert(speed.stopping_distance(state.entity, 0.8) == nil, "negative friction returned a stopping distance")
  state.entity.friction_modifier = 0
  assert(speed.stopping_distance(state.entity, 0.8) > 0, "zero friction must still be modelled")
end)

test("Factorio 2.0 brakes ignore the fuel's top speed and stay inside the corridor", function()
  local function stop(engine, fuel)
    local state, runtime = speed_fixture({points = make_straight(50), engine = engine, fuel = fuel})
    return runtime.vehicle_speed.stopping_distance(state.entity, 1)
  end
  local coal20, nuclear20 = stop("2.0", FUELS.coal), stop("2.0", FUELS.nuclear_leg)
  assert(math.abs(coal20 - nuclear20) < 1e-12, "2.0 braking used the fuel multiplier")
  local nuclear21 = stop("2.1", FUELS.nuclear_leg)
  -- Friction does part of the braking either way.
  assert(nuclear21 < nuclear20 * 0.8, string.format("2.1 braking ignored the fuel multiplier: %.2f vs %.2f", nuclear21, nuclear20))
  for _, spec in ipairs({
    {name = "straight300-2.0", points = make_straight(300), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, engine = "2.0"},
    {name = "turn90-2.0", points = make_turn90(200, 100), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, engine = "2.0"},
    {name = "slalom15-2.0", points = make_slalom15(), proto = CAR, fuel = FUELS.nuclear_leg, margin = 3, engine = "2.0"}
  }) do
    local r = simulate(spec)
    assert_safe_sim(r, r.name)
    assert(r.reapproach == 0, r.name .. " overshot and reapproached")
  end
end)

test("reload and join rebuild the same >128-piece curve after tile, fuel and friction changes", function()
  local corners = {point(0, 0)}
  for block = 1, 40 do
    local x, y = block * 30, block % 2 == 1 and 0 or 15
    corners[#corners + 1] = point(x, y)
    corners[#corners + 1] = point(x, 15 - y)
  end
  local points = densify(corners, 2)
  assert(#points <= 1024, "fixture must stay within committed-route size")
  local state, runtime, data, boot = speed_fixture({points = points, margin = 3})
  local goal = data.goals[1]
  local path = goal.path
  runtime.vehicle_speed.control(state.entity, path, 1, 3, 0, data)
  local warm = runtime.vehicle_speed.trajectory(state.entity, path, 3, nil, goal)
  assert(#warm.segments > 128, "fixture needs more than 128 pieces, got " .. #warm.segments)
  local reference = goal.vehicle_reference
  assert(reference and reference.route_model and not reference.geometry,
    "a long route must save its build inputs instead of its pieces")
  -- Everything the build read changes; the committed curve must not.
  state.tile_fn = function() return "concrete" end
  install_fuel(state.entity, FUELS.coal)
  state.entity.friction_modifier = 0.5
  assert(runtime.vehicle_speed.trajectory(state.entity, path, 3, nil, goal) == warm, "warm host swapped its curve")
  local joined = boot()
  joined.env.game = nil; joined.load(); joined.env.game = Fake.game(state)
  same_geometry(warm, joined.vehicle_speed.trajectory(state.entity, path, 3, nil, goal), "joining peer")
  joined.vehicle_speed.control(state.entity, path, 1, 3, 0, data)
  assert(goal.vehicle_reference == reference, "joining peer replaced the committed reference")

  -- Before the first commit, a cached curve is reused only while a cold build
  -- would read the same inputs.
  local fresh_state, fresh, fresh_data = speed_fixture({points = points, margin = 3})
  local fresh_goal = fresh_data.goals[1]
  fresh.vehicle_speed.trajectory(fresh_state.entity, fresh_goal.path, 3, nil, fresh_goal)
  fresh_state.tile_fn = function() return "concrete" end
  fresh.vehicle_speed.control(fresh_state.entity, fresh_goal.path, 1, 3, 0, fresh_data)
  local cold_state, cold, cold_data = speed_fixture({points = points, margin = 3})
  cold_state.tile_fn = function() return "concrete" end
  local cold_goal = cold_data.goals[1]
  cold.vehicle_speed.control(cold_state.entity, cold_goal.path, 1, 3, 0, cold_data)
  same_geometry(cold.vehicle_speed.trajectory(cold_state.entity, cold_goal.path, 3, nil, cold_goal),
    fresh.vehicle_speed.trajectory(fresh_state.entity, fresh_goal.path, 3, nil, fresh_goal), "pre-commit cache")
end)

test("control redraws the debug overlay when a long route commits after a tile change", function()
  local points = {point(0, 0), point(120, 0), point(120, 60)}
  for block = 1, 40 do
    local x, y = 120 + block * 30, block % 2 == 1 and 60 or 75
    points[#points + 1] = point(x, y)
    points[#points + 1] = point(x, 135 - y)
  end
  local state, runtime, data = speed_fixture({points = points, margin = 5,
    tiles = TILES_SPACE_AGE, debug_curve = true})
  local goal, speed = data.goals[1], runtime.vehicle_speed
  local grass = speed.trajectory(state.entity, goal.path, goal.path_clearance, nil, goal)
  local old_objects = goal.rendering.path_objects
  assert(#old_objects > 0 and not goal.vehicle_reference, "fixture needs an uncommitted overlay")

  state.tile_fn = function() return "smooth-ice" end
  runtime.advance(1)
  local ice = speed.trajectory(state.entity, goal.path, goal.path_clearance, nil, goal)
  local reference = goal.vehicle_reference
  assert(reference and reference.route_model and not reference.geometry,
    "fixture needs a committed route that only saves its build inputs")
  assert(#ice.segments ~= #grass.segments, "the tile change must alter geometry")
  for _, object in ipairs(old_objects) do assert(not object.valid, "grass overlay stayed visible") end
  local ice_objects = goal.rendering.path_objects
  assert(#ice_objects > 0 and goal.rendering.curve_reference == reference, "ice overlay was not drawn")
  runtime.advance(1)
  assert(goal.rendering.path_objects == ice_objects, "unchanged reference was redrawn")
end)

test("changing sampled tiles before committing a curve gives warm and cold VMs the same route", function()
  local state, warm, data, boot = speed_fixture({
    points = {point(0, 0), point(120, 0), point(120, 60)}, margin = 5, tiles = TILES_SPACE_AGE
  })
  local goal, speed = data.goals[1], warm.vehicle_speed
  local grass = speed.trajectory(state.entity, goal.path, 5, nil, goal)
  assert(not goal.vehicle_reference, "the overlay must leave the route uncommitted")
  state.tile_fn = function() return "smooth-ice" end
  local cold = boot()
  local ice = cold.vehicle_speed.trajectory(state.entity, goal.path, 5, nil, goal)
  assert(#grass.segments ~= #ice.segments, "the tile change must alter geometry")
  speed.control(state.entity, goal.path, 1, 5, 0, data)
  same_geometry(goal.vehicle_reference.geometry, ice, "committing a curve after a tile change")

  local tile_reads = 0
  local get_tile = state.surface.get_tile
  state.surface.get_tile = function(x, y)
    tile_reads = tile_reads + 1
    return get_tile(x, y)
  end
  speed.control(state.entity, goal.path, 1, 5, 0, data)
  assert(tile_reads == 0, "committed geometry must skip route resampling")
end)

test("live friction changes refresh local braking even when global friction is zero", function()
  local tiles = {["grass-1"] = TILES_VANILLA["grass-1"], ice = {vehicle_friction_modifier = 0}}
  local state, warm, data, boot = speed_fixture({
    points = {point(0, 0), point(100, 0)}, speed = 1, friction_modifier = 1, tiles = tiles
  })
  local entity, goal = state.entity, data.goals[1]
  local function braking_prediction(runtime)
    local speed = runtime.vehicle_speed
    local context = speed.create_context(entity)
    local limit = speed.control(entity, goal.path, 1, 3, 0, data, context)
    return limit, speed.stopping_distance(entity, entity.speed, context)
  end
  local _, before = braking_prediction(warm)
  local reference = assert(goal.vehicle_reference)
  entity.friction_modifier = 0
  local cold_limit, cold_stop = braking_prediction(boot())
  local warm_limit, warm_stop = braking_prediction(warm)
  assert(goal.vehicle_reference == reference, "live friction must keep the committed reference")
  assert(cold_stop > before, "removing local grip must lengthen the stop")
  assert(warm_limit == cold_limit and warm_stop == cold_stop,
    string.format("stale local grip: warm %.4f tiles vs cold %.4f", warm_stop, cold_stop))
end)

test("update interval 60 stays safe and is no slower than master", function()
  -- Master (v0.1.17) simulated ticks at interval 60.
  for _, spec in ipairs({
    {name = "turn90-m3-i60", points = make_turn90(200, 100), margin = 3, master = 494},
    {name = "turn90-m2-i60", points = make_turn90(200, 100), margin = 2, master = 614},
    {name = "slalom15-m5-i60", points = make_slalom15(), margin = 5, master = 394},
    {name = "detour10-m5-i60", points = make_detour10(), margin = 5, master = 303},
    {name = "detour10-m3-i60", points = make_detour10(), margin = 3, master = 466}
  }) do
    spec.proto, spec.fuel, spec.interval = CAR, FUELS.nuclear_leg, 60
    local r = simulate(spec)
    assert_safe_sim(r, r.name)
    assert(r.ticks <= spec.master, string.format("%s took %d ticks > master %d", r.name, r.ticks, spec.master))
  end
end)

for _, entry in ipairs(tests) do
  entry[2]()
  print("PASS " .. entry[1])
end
print(#tests .. " vehicle optimality tests passed")
