--[[
  Click2Move control.lua
  Author: Me
  Description: Allows players to click to move their character.

  This is the orchestrator — it requires all modules and wires up events.
]]

local Config = require("scripts/config")
local CompatProfiles = require("scripts/compat-profiles")
local PlayerData = require("scripts/player-data")
local Navigation = require("scripts/navigation")
local Rendering = require("scripts/rendering")
local GUI = require("scripts/gui")
local Pathfinding = require("scripts/pathfinding")
local Movement = require("scripts/movement")
local Mode = require("scripts/mode")
local RouteInvalidation = require("scripts/route-invalidation")
local VehicleSpeed = require("scripts/vehicle-speed")

CompatProfiles.set_change_handler(function(clear_references)
  VehicleSpeed.invalidate_caches()
  if clear_references ~= false then
    for _, data in pairs(PlayerData.get_all()) do
      for _, goal in ipairs(data.goals or {}) do
        goal.vehicle_reference = nil
      end
    end
  end
end)
CompatProfiles.register_remote_interface()

PlayerData.set_cancel_handler(Pathfinding.cancel_player)
if Pathfinding.set_route_change_handler then
  Pathfinding.set_route_change_handler(function(player_index, data)
    if data then RouteInvalidation.index_player(player_index, data)
    else RouteInvalidation.unindex_player(player_index) end
  end)
end

local on_tick
local registered_update_interval
local registered_continuous_handler = false
local registered_world_handlers = false

local function on_entity_built(event) RouteInvalidation.on_entity_changed(event, true, false) end
local function on_entity_removed(event) RouteInvalidation.on_entity_changed(event, false, false) end
local function on_entity_rotated(event) RouteInvalidation.on_entity_changed(event, true, true) end
local function on_tiles_changed(event) RouteInvalidation.on_tiles_changed(event) end

local function set_world_event(event_id, handler)
  if event_id then script.on_event(event_id, handler) end
end

local function register_world_handlers()
  -- Derive handler registration strictly from persisted storage state so
  -- host and joining/reloaded clients always bind the exact same handlers.
  local active = RouteInvalidation.has_persisted_routes()
  if active == registered_world_handlers then return end
  registered_world_handlers = active
  local ev = defines.events
  set_world_event(ev.on_built_entity, active and on_entity_built or nil)
  set_world_event(ev.on_robot_built_entity, active and on_entity_built or nil)
  set_world_event(ev.script_raised_built, active and on_entity_built or nil)
  set_world_event(ev.script_raised_revive, active and on_entity_built or nil)
  set_world_event(ev.on_player_mined_entity, active and on_entity_removed or nil)
  set_world_event(ev.on_robot_mined_entity, active and on_entity_removed or nil)
  set_world_event(ev.on_entity_died, active and on_entity_removed or nil)
  set_world_event(ev.script_raised_destroy, active and on_entity_removed or nil)
  set_world_event(ev.on_player_rotated_entity, active and on_entity_rotated or nil)
  set_world_event(ev.on_player_built_tile, active and on_tiles_changed or nil)
  set_world_event(ev.on_robot_built_tile, active and on_tiles_changed or nil)
  set_world_event(ev.on_player_mined_tile, active and on_tiles_changed or nil)
  set_world_event(ev.on_robot_mined_tile, active and on_tiles_changed or nil)
  set_world_event(ev.script_raised_set_tiles, active and on_tiles_changed or nil)
end

local function needs_continuous_updates(data)
  local entity = data.move_entity
  local goal = data.goals and data.goals[1]
  if data.preview then return data.preview_braking ~= nil end
  -- An exhausted recovery stays paused and only needs periodic ownership checks.
  if data.repath_pause and goal and goal.repath_retried then return false end
  return entity and entity.valid and (data.stuck_state == "sliding" or data.stuck_state == "reversing"
    or data.stuck_state == "repathing"
    or data.character_arrival or data.corner_approach or data.waypoint_scan_pending or entity.type == "spider-vehicle"
    or (entity.type == "car" and (data.vehicle_arrival ~= nil or (goal and not goal.path))))
end

local function between_movement_updates(event)
  if event.tick % registered_update_interval ~= 0 then on_tick(event, true) end
end

local function register_tick_handler()
  local interval = Config.get().update_interval
  if registered_update_interval ~= interval then
    if registered_update_interval then script.on_nth_tick(registered_update_interval, nil) end
    script.on_nth_tick(interval, on_tick)
    registered_update_interval = interval
  end
  local needs_continuous_handler = false
  if interval > 1 then
    if RouteInvalidation.has_pending_flush() then
      needs_continuous_handler = true
    else
      for _, data in pairs(PlayerData.get_all()) do
        if needs_continuous_updates(data) then needs_continuous_handler = true; break end
      end
    end
  end
  if needs_continuous_handler ~= registered_continuous_handler then
    script.on_event(defines.events.on_tick, needs_continuous_handler and between_movement_updates or nil)
    registered_continuous_handler = needs_continuous_handler
  end
  register_world_handlers()
end

RouteInvalidation.set_handlers({
  request_background_repath = Pathfinding.request_background_repath,
  begin_urgent_repath = Movement.begin_world_repath,
  on_subscription_changed = register_tick_handler
})

local function enable_click2move_mode(player)
  if player and player.valid then
    player.set_shortcut_toggled(Mode.SHORTCUT_NAME, true)
  end
end

local function on_lua_shortcut(event)
  if event.prototype_name ~= Mode.SHORTCUT_NAME then return end
  Mode.toggle(game.players[event.player_index])
end

local function on_player_created(event)
  enable_click2move_mode(game.players[event.player_index])
end

local function on_runtime_mod_setting_changed(event)
  Config.on_setting_changed(event)
  if event.setting == "c2m-update-interval" then
    register_tick_handler()
  end
  if event.player_index then
    local data = PlayerData.get_all()[event.player_index]
    if data then
      local entity = data.move_entity
      local player = game.players[event.player_index]
      -- Settings can arrive before the next tick notices a destroyed actor or
      -- a different driver. Never draw through invalid references or brake them.
      if not entity or not entity.valid or not PlayerData.can_control_entity(player, entity)
          or not PlayerData.check_route_surface(data, entity) then return end
      if event.setting == "c2m-debug-preview" and Config.get(event.player_index).debug_preview then
        data.preview = true
        RouteInvalidation.unindex_player(event.player_index)
        PlayerData.stop_input(data.move_entity, data)
        PlayerData.reset_movement_state(data, true)
        PlayerData.begin_preview_stop(data)
      end
      if data.preview and (event.setting == "c2m-character-margin" or event.setting == "c2m-vehicle-path-margin") then
        -- Recalculate from the stationary actor; never widen a saved corridor.
        Pathfinding.cancel_player(event.player_index, data)
        for index in ipairs(data.goals) do Pathfinding.invalidate_goal(event.player_index, index) end
        PlayerData.reset_movement_state(data, true)
        Pathfinding.request_paths_for_player(event.player_index, true)
      end
      Rendering.render_paths_for_player(event.player_index, PlayerData.get_all())
      GUI.update(event.player_index)
      PlayerData.notify_changed()
    end
  end
end

local function get_command_entity(player)
  if not player then return nil end
  if player.physical_vehicle and player.physical_vehicle.valid then return player.physical_vehicle end
  if player.vehicle and player.vehicle.valid then return player.vehicle end
  return player.character
end

local function on_manual_movement(event)
  local player = game.players[event.player_index]
  local data = PlayerData.get_all()[event.player_index]
  local entity = data and data.move_entity
  if player and entity and entity.valid
      and (entity.type == "car" or entity.type == "character" or entity.type == "spider-vehicle")
      and player.controller_type ~= defines.controllers.remote
      and not event.in_gui and player.opened_gui_type == defines.gui_type.none then
    if entity.type == "spider-vehicle" then entity.autopilot_destination = nil end
    GUI.cancel_movement(player, "manual control", true)
  end
end

local function on_player_driving_changed_state(event)
  local player = game.players[event.player_index]
  local data = PlayerData.get_all()[event.player_index]
  local vehicle = data and data.move_entity
  if vehicle and vehicle.valid and (get_command_entity(player) ~= vehicle
      or not PlayerData.can_control_entity(player, vehicle)) then
    GUI.cancel_movement(player, "vehicle changed", true)
  end
end

local function on_spider_command_completed(event)
  for _, data in pairs(PlayerData.get_all()) do
    Movement.on_spider_command_completed(data, event.vehicle)
  end
end

-- Remote commands are raised before the spider moves, so a route cannot later
-- mistake the remote destination's completion for its own.
local function on_player_used_spidertron_remote(event)
  local remote_player = game.players[event.player_index]
  local selection = remote_player and remote_player.valid and remote_player.spidertron_remote_selection or {}
  for player_index, data in pairs(PlayerData.get_all()) do
    local spider = data.move_entity
    if spider and spider.valid and spider.type == "spider-vehicle" then
      local selected = false
      for _, entity in pairs(selection) do
        if entity == spider then selected = true; break end
      end
      if selected or (data.spider_destination and not Movement.owns_spider_autopilot(data, spider)) then
        GUI.cancel_movement(game.players[player_index], "spidertron remote", true)
      end
    end
  end
end

local function register_override_handlers()
  for _, control in ipairs({"move-up", "move-down", "move-left", "move-right"}) do
    script.on_event("c2m-manual-" .. control, on_manual_movement)
  end
  script.on_event(defines.events.on_player_driving_changed_state, on_player_driving_changed_state)
  script.on_event(defines.events.on_spider_command_completed, on_spider_command_completed)
  script.on_event(defines.events.on_player_used_spidertron_remote, on_player_used_spidertron_remote)
end

-- Handles the custom input to initiate movement
---@param event EventData.CustomInputEvent
local function on_custom_input(event)
  local player = game.players[event.player_index]
  if event.input_name == "c2m-cancel-command" then
    GUI.cancel_movement(player, "input")
    return
  end
  if event.input_name == "c2m-toggle-mode" then
    Mode.toggle(player)
    return
  end
  if event.input_name ~= "c2m-move-command" and event.input_name ~= "c2m-move-command-queue" then return end
  local entity_to_move = get_command_entity(player)
  if not entity_to_move or not entity_to_move.valid or not player.connected then return end
  if entity_to_move.type ~= "character" and entity_to_move.type ~= "car"
      and entity_to_move.type ~= "spider-vehicle" then return end
  if not PlayerData.can_control_entity(player, entity_to_move) then return end
  if not event.cursor_position then return end

  if event.in_gui or (event.element and event.element.valid) then return end

  if player.surface and entity_to_move.surface and player.surface.index ~= entity_to_move.surface.index then
    if Config.is_debug(player.index, "path") then
      player.print("Click2Move: Ignored remote-view command because the viewed surface differs from the vehicle surface.")
    end
    return
  end

  -- Prevents the mod to be triggered when interacting with other GUIs, leading to unintentional movement.
  if player.opened_gui_type ~= defines.gui_type.none then return end
  if not Mode.is_enabled(player) then
    if Config.is_debug(player.index, "queue") then player.print("Click2Move: Ignored movement click because mode is disabled.") end
    return
  end

  local data = PlayerData.ensure(player.index)
  local goal = {x = event.cursor_position.x, y = event.cursor_position.y}
  local preview = Config.get(player.index).debug_preview
  local queue = event.input_name == "c2m-move-command-queue"
    and (data.preview == true) == preview
    and data.move_entity == entity_to_move and #data.goals > 0
    and PlayerData.check_route_surface(data, entity_to_move)

  if not queue then
    Pathfinding.cancel_player(player.index, data)
    PlayerData.cleanup_movement(data.move_entity, data)
    data.move_entity = entity_to_move
    data.goals = {{position = goal}}
  else
    table.insert(data.goals, {position = goal})
  end
  data.preview = preview or nil
  if data.preview then PlayerData.begin_preview_stop(data) end
  PlayerData.check_route_surface(data, entity_to_move)
  local straight_line = entity_to_move.type == "character" and PlayerData.is_bypassing_pathfinding(player)
  if straight_line ~= (data.is_straight_line_move == true) then
    Pathfinding.cancel_player(player.index, data)
    PlayerData.stop_input(entity_to_move, data)
    PlayerData.reset_movement_state(data)
    for index in ipairs(data.goals) do Pathfinding.invalidate_goal(player.index, index) end
  end
  data.is_straight_line_move = straight_line or nil

  if data.is_straight_line_move then
    Rendering.render_paths_for_player(player.index, PlayerData.get_all())
  else
    Pathfinding.request_paths_for_player(player.index, true)
  end
  if not data.preview and entity_to_move.type == "spider-vehicle" and not data.spider_destination then
    Movement.command_spider(data, entity_to_move)
  end
  PlayerData.notify_changed()
  GUI.update(player.index)
end

-- Main per-interval update
on_tick = function(event, continuous_only)
  RouteInvalidation.on_tick(event.tick)
  if not continuous_only then Pathfinding.on_tick(event.tick) end
  for player_index, data in pairs(PlayerData.get_all()) do
    if continuous_only and not needs_continuous_updates(data) then goto continue_player_loop end
    local player = game.players[player_index]
    if not player or not player.connected then
      PlayerData.cleanup_movement(data.move_entity, data)
      PlayerData.remove(player_index)
      if player and player.valid then GUI.update(player_index) end
      goto continue_player_loop
    end

    local stop_movement = false
    local entity_to_move = data.move_entity
    if not entity_to_move or not entity_to_move.valid then
      PlayerData.cleanup_movement(nil, data)
      PlayerData.remove(player_index)
      if player and player.valid then GUI.update(player_index) end
      goto continue_player_loop
    end

    if not PlayerData.can_control_entity(player, entity_to_move)
        or not PlayerData.check_route_surface(data, entity_to_move) then
      PlayerData.cleanup_movement(entity_to_move, data)
      PlayerData.remove(player_index)
      GUI.update(player_index)
      goto continue_player_loop
    end

    -- A preview is latched to this route, including across setting changes and
    -- save/load. Only a fresh movement command may start it.
    if data.preview then
      if PlayerData.update_preview_stop(data) then PlayerData.notify_changed() end
      goto continue_player_loop
    end

    local changed = false
    local gui_update_from_handler = false

    -- Mech-armor straight-line
    if data.is_straight_line_move then
      stop_movement, gui_update_from_handler = Movement.handle_straight_line(player_index, data, player,
        Pathfinding.request_paths_for_player)
      changed = changed or gui_update_from_handler
    elseif data.vehicle_arrival or data.stuck_state == "repathing" then
      stop_movement = Movement.handle_vehicle(player_index, data, player, entity_to_move)
    else
      local goal = data.goals and data.goals[1]
      if not goal then
        PlayerData.cleanup_movement(entity_to_move, data)
        PlayerData.remove(player_index)
        GUI.update(player_index)
        goto continue_player_loop
      end
      if not goal.path then
        PlayerData.stop_input(entity_to_move, data)
        goto continue_player_loop
      end
      local vehicle = entity_to_move.type ~= "character" and entity_to_move or nil
      if vehicle then
        stop_movement = Movement.handle_vehicle(player_index, data, player, vehicle)
      else
        stop_movement = Movement.handle_character(player_index, data, player, entity_to_move)
      end
    end

    -- If movement stopped (arrived, stuck, manual override, or invalid state)
    if stop_movement then
      changed = Movement.cleanup_and_next_goal(player_index, data, entity_to_move)
    end

    if changed then
      GUI.update(player_index)
    end

    ::continue_player_loop::
  end
end

-- Event wiring is identical on first initialization and save load.
local function register_handlers()
  Config.load()
  register_override_handlers()
  script.on_event("c2m-move-command", on_custom_input)
  script.on_event("c2m-move-command-queue", on_custom_input)
  script.on_event("c2m-cancel-command", on_custom_input)
  script.on_event("c2m-toggle-mode", on_custom_input)
  script.on_event(defines.events.on_script_path_request_finished, Pathfinding.on_path_request_finished)
  script.on_event(defines.events.on_gui_click, GUI.on_click)
  script.on_event(defines.events.on_lua_shortcut, on_lua_shortcut)
  script.on_event(defines.events.on_player_created, on_player_created)
  script.on_event(defines.events.on_runtime_mod_setting_changed, on_runtime_mod_setting_changed)
  PlayerData.set_change_handler(register_tick_handler)
  register_tick_handler()
end

script.on_init(function()
  CompatProfiles.init()
  PlayerData.init()
  Pathfinding.init()
  RouteInvalidation.init()
  register_handlers()
  for _, player in pairs(game.players) do enable_click2move_mode(player) end
end)

script.on_configuration_changed(function()
  PlayerData.migrate()
  CompatProfiles.init()
  CompatProfiles.invalidate_profiles()
  Pathfinding.init()
  RouteInvalidation.init()
  register_handlers()
  for player_index, data in pairs(PlayerData.get_all()) do
    if data.is_straight_line_move then
      -- Flying routes have no paths to refresh but still need current markers.
      Rendering.render_paths_for_player(player_index, PlayerData.get_all())
    else
      -- Paths saved before 0.1.16 do not record their clearance. Replace them,
      -- so shortcuts are judged against the corridor the pathfinder checked.
      -- Keep the paused leg visible until recovery actually requests its replacement.
      if data.move_entity.type ~= "spider-vehicle" then
        for index = math.min(#data.goals, Pathfinding.PREFETCH_GOALS), 1, -1 do
          local goal = data.goals[index]
          if goal.path and goal.path_clearance == nil and not (index == 1 and data.repath_pause) then
            Pathfinding.invalidate_goal(player_index, index)
          end
        end
      end
      Pathfinding.request_paths_for_player(player_index, true)
    end
  end
  RouteInvalidation.rebuild_index()
  for _, player in pairs(game.players) do GUI.update(player.index) end
end)

script.on_load(function()
  CompatProfiles.load()
  PlayerData.load()
  Pathfinding.load()
  Navigation.prepare_persisted_paths(PlayerData.get_all())
  RouteInvalidation.load()
  register_handlers()
end)
