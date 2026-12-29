--!strict
-- Leonida Maps: a navigation app for the in-game phone (VISE script).
--
-- This file only schedules. It reads the player and the waypoint, decides which module runs, and fills the
-- view table the UI draws from. Each module lists what it does at the top of its own file:
--   lmaps_app           home screen icon, opening and closing the app
--   lmaps_dest          the destination (map waypoint) and picking one on the map
--   lmaps_line          sends a list of points to the plugin, which draws it as a GPS line
--   lmaps_ui            phone canvas, pages, buttons, notifications
--   lmaps_lang          translations
--   lmaps_calc          clock, distances, formatting, learned speeds, recommendations
--   lmaps_walk          walking directions
--   lmaps_transit       stops, arrival times and transit plans
--   lmaps_transit_trip  guidance during a transit trip
--   lmaps_drive         driving and cycling
--
-- Natives may only be called from vise.on_tick, never from an event or UI callback.

local App = require("lmaps_app")
local Dest = require("lmaps_dest")
local Line = require("lmaps_line")
local Calc = require("lmaps_calc")
local Lang = require("lmaps_lang")
local Ui = require("lmaps_ui")
local Transit = require("lmaps_transit")
local Trip = require("lmaps_transit_trip")

local N = vise.native
local Walk = require("lmaps_walk")
local Drive = require("lmaps_drive")

local WAYPOINT_POLL = 0.5
local CAR_TO_STOP = true
local CAR_NEAR = 250.0

local clock = 0.0

local next_waypoint_poll = 0.0

local nav_wanted = false
local nav_active = false
local arrived_at = -math.huge
-- What the player chose: "walk" / "drive" / "bike" / "trip" (transit). nil = nothing yet:
-- routes are computed but not drawn.
local choice: string? = nil
local choice_wp: { number } = { 0, 0, 0 }
local choice_id = 0
local told_id = 0

local player_xyz: { number } = { 0, 0, 0 }
local in_vehicle = false

local function log(msg: string)
    vise.log("[LMAPS] " .. msg)
end

local REASONS_MAX = 64
local reasons: { [string]: boolean } = {}
local reasons_n = 0
local function log_once(reason: string)
    if reasons[reason] or reasons_n >= REASONS_MAX then
        return
    end
    reasons[reason] = true
    reasons_n += 1
    log(reason)
    if reasons_n == REASONS_MAX then
        log("too many different errors, new ones are not logged until the script is reloaded")
    end
end

-- Runs one module; an error is logged and does not stop the others.
local function guarded(what: string, f: any, ...: any): boolean
    local ok, e = pcall(f, ...)
    if not ok then
        log_once(what .. " error: " .. tostring(e))
    end
    return ok
end

local function script_now(): number
    return clock
end
Calc.init({ log = log, text = Lang.t })
local call_native = Calc.gate(N.call, log)
Ui.init({ call = call_native, handle_valid = N.handle_valid, input = vise.input,
    app_name = App.LABEL, app_icon = App.icon, ui_ready = vise.gameui.available,
    log = log, log_once = log_once, now = script_now, calc = Calc, lang = Lang })
do
    local old = vise.hot.take()
    if type(old) == "table" and type(old.canvas) == "number" then
        Ui.canvas_adopt(old.canvas)
        log("canvas taken over from the previous version: " .. old.canvas)
    end
end
-- After a hot reload the new version frees the canvas: the engine may still have queued draws that use it.
vise.hot.keep(function()
    return { canvas = Ui.canvas_id() }
end)
Line.init({ emit = vise.events.emit })
Dest.init({ call = call_native, log = log, now = script_now, dist2 = Calc.dist2, moved = Calc.TARGET_MOVED })
App.init({ gameui = vise.gameui, ui = Ui, log = log, log_once = log_once, now = script_now })

Walk.init({ call = call_native, log = log, now = script_now, calc = Calc, draw_line = Line.draw,
    wide_path = Line.wide_path, parked = Drive.parked })

Drive.init({ call = call_native, handle_valid = N.handle_valid, log = log, now = script_now, calc = Calc, events = vise.events,
    memory = vise.memory, draw_line = Line.draw, slot_free = function()
        return Trip.current() == nil
    end })
local DRIVE_KEY = "drive_speeds"
local DRIVE_KEY_OLD = "drive_speeds_old"
local DRIVE_SAVE_EVERY = 30.0
local next_drive_save = DRIVE_SAVE_EVERY
do
    local ok, saved = pcall(vise.storage.get, DRIVE_KEY)
    local used = ok and Calc.drive_load(saved)
    log("drive speeds " .. (if used then "loaded from storage" elseif not ok then "not readable, defaults: " .. tostring(saved)
        elseif saved == nil then "not stored yet, defaults" else "stored in an old format, defaults"))
    if ok and saved ~= nil and not used then
        local kept, done = pcall(vise.storage.set, DRIVE_KEY_OLD, saved)
        log("old drive speeds " .. (if kept and done == true then "kept as " .. DRIVE_KEY_OLD else "not kept: " .. tostring(done)))
    end
end

local function drive_save()
    local st = Calc.drive_state()
    if st ~= nil then
        local ok, e = pcall(vise.storage.set, DRIVE_KEY, st)
        if ok and e == true then
            Calc.drive_saved()
        else
            log_once("drive speeds not saved, trying again later: " .. tostring(e))
        end
    end
end

Trip.init({ transit = Transit, calc = Calc, call = call_native, events = vise.events, log = log, log_once = log_once,
    now = script_now, notice = Ui.notice, text = Lang.t, draw_line = Line.draw, reached = Walk.reached,
    arrive_height = Walk.ARRIVE_HEIGHT })

local view = Ui.new_view(Trip.stop_label)
local function fill_view()
    local v = view
    v.has_waypoint = Dest.active()
    v.since_arrived = clock - arrived_at
    local wi = Walk.info()
    v.dest_name = wi.dest_name
    v.walk_state = wi.state
    v.left, v.lift_s = wi.left, wi.lift_s
    v.route_kind, v.route_short = wi.kind, wi.short
    v.ride = wi.ride
    v.walk_started = wi.started
    v.way = choice
    v.fetch = wi.fetch
    v.trip = Trip.current()
    v.transit = Transit
    v.transit_opts = Trip.options()
    v.picks = Trip.picks()
    v.transit_live = Transit.data_age(clock) >= 0
    v.px, v.py = player_xyz[1], player_xyz[2]
    local wp = Dest.xyz()
    v.wx, v.wy = wp[1], wp[2]
    v.drive = Drive.info()
end

local function hint_tick()
    fill_view()
    Ui.hints(view, App.is_open(), nav_wanted, in_vehicle)
end

local function read_player()
    local ped = call_native("PLAYER::PLAYER_PED_ID", "->h")
    player_xyz = { call_native("ENTITY::GET_ENTITY_COORDS", "h,b->v3", ped, true) }
    in_vehicle = call_native("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", ped, false, false, false) == true
end

local function end_nav(why: string, trip_msg: string?)
    nav_wanted, nav_active, choice = false, false, nil
    Trip.stop(why, trip_msg)
    Walk.stop(why)
    Drive.ride_stop(why)
end

local function clock_tick()
    local h = call_native("CLOCK::GET_CLOCK_HOURS", "->i32")
    local m = call_native("CLOCK::GET_CLOCK_MINUTES", "->i32")
    local sec = call_native("CLOCK::GET_CLOCK_SECONDS", "->i32")
    if type(h) ~= "number" or type(m) ~= "number" or type(sec) ~= "number" then
        return
    end
    Calc.clock_update(clock, h, m, sec)
end

local function bike_for_station(): { [string]: any }?
    local d = Drive.info()
    if not Dest.active() then
        return nil
    elseif in_vehicle then
        return if d.mode == "bike" then { kind = "own", at = player_xyz } else nil
    end
    local spot = d.spot
    return d.share or (if spot ~= nil then { kind = spot.kind, at = spot.at, spot = true } else nil)
end

local function car_for_station(): { [string]: any }?
    local d = Drive.info()
    if not CAR_TO_STOP or not Dest.active() or d.car_at == nil then
        return nil
    elseif in_vehicle then
        return if d.driving and d.mode ~= "bike" then { kind = "car", at = player_xyz } else nil
    end
    return if Calc.dist2(d.car_at, player_xyz) <= CAR_NEAR then { kind = "car", at = d.car_at } else nil
end

local function nav_update()
    clock_tick()
    local active = Dest.read()
    read_player()
    if not active then
        if nav_active then
            nav_active, nav_wanted, choice = false, false, nil
        end
        Trip.stop("no waypoint", "trip ended (no waypoint)")
        Walk.stop("no waypoint")
        return
    end
    if not nav_wanted then
        return
    end
    local wp = Dest.xyz()
    local x, y, z = wp[1], wp[2], wp[3]
    local px, py, pz = player_xyz[1], player_xyz[2], player_xyz[3]
    nav_active = true

    local st = Walk.tick(px, py, pz, in_vehicle)

    local ride = Drive.info().ride
    local tp = Trip.step(x, y, px, py, pz, st, { riding = Drive.info().driving, ride_s = if ride ~= nil then ride.seconds else nil,
        fetch = Walk.info().fetch, in_vehicle = in_vehicle, share = Drive.info().share })
    if tp ~= nil then
        choice_wp = wp
    elseif choice == "trip" or (not in_vehicle and Calc.dist2(wp, choice_wp) > Calc.TARGET_MOVED) then
        choice = nil
    end
    if tp == nil or tp.to == nil then
        Drive.ride_stop("not going to a station")
    end
    if tp ~= nil then
        if tp.wrong ~= nil then
            Walk.stop("on another line")
            return
        elseif tp.to ~= nil then
            local bike, found = Trip.bike_target(Drive.info().share, px, py, car_for_station())
            if found then
                Walk.fetch(bike)
            end
            if tp.hold or Walk.fetch_step(bike) then
                return
            end
            local riding = false
            if in_vehicle then
                Walk.stop("in a vehicle on the way to the station")
                riding = Drive.ride_to(tp.to)
            else
                Drive.ride_stop("off the bike")
            end
            if not riding then
                Walk.go(tp.to, { to_stop = true, label = tp.to_word })
            end
            return
        elseif tp.phase ~= "to_dest" then
            Walk.stop("on the " .. tp.kind.vehicle)
            return
        end
    end

    local bike, start = Drive.info().share, false
    if tp ~= nil and not in_vehicle then
        bike, start = Trip.bike_target(bike, px, py, car_for_station())
    end
    if start then
        Walk.fetch(bike)
    end
    if Walk.fetch_step(bike) then
        return
    end

    local draw = tp ~= nil or choice == "walk"

    if draw and Walk.reached(x, y) then
        arrived_at = clock
        Dest.clear()
        end_nav("arrived", "trip: arrived")
        return
    end

    Walk.go({ x, y, z }, { preview = tp == nil })
end

-- Publishes trip progress on the event bus. Nothing in the mod listens to it; it is there for logging tools.
local function report_progress()
    if choice == nil then
        if told_id ~= 0 then
            told_id = 0
            vise.events.emit("lmaps.progress", { arrived = clock - arrived_at < WAYPOINT_POLL })
        end
        return
    end
    local t = Trip.current()
    local d, wi, wp = Drive.info(), Walk.info(), Dest.xyz()
    local ride = d.ride
    local msg: { [string]: any } = { id = choice_id, way = choice, t = clock, min = Calc.now_min(), in_vehicle = in_vehicle, driving = d.driving,
        x = player_xyz[1], y = player_xyz[2], z = player_xyz[3], wx = wp[1], wy = wp[2],
        walk_s = if wi.left ~= nil then Calc.walk_seconds(wi.left, wi.lift_s) else nil,
        ride_s = if ride ~= nil then ride.seconds elseif t ~= nil and t.to ~= nil then nil else d.live_s }
    if t ~= nil then
        msg.phase, msg.leg, msg.going, msg.check, msg.near_vehicle = t.phase, t.leg, t.going, t.check_off == true, t.hold == true
        msg.rem, msg.bus, msg.at_stop, msg.missed, msg.wrong = t.rem, t.bus, t.at_stop, t.missed == true, t.wrong ~= nil
        msg.da = Calc.dist2({ t.ax, t.ay }, player_xyz)
    end
    if told_id ~= choice_id then
        told_id = choice_id
        local plan: { [string]: any } = { v = Calc.walk_speed() }
        if t ~= nil then
            plan.walk2, plan.bike2, plan.aboard, plan.legs = t.walk2_m, t.bike2_s, t.phase == "ride", {}
            for i, l in t.legs do
                plan.legs[i] = { name = l.name, walk = l.walk_m, lift = l.lift_s, bike = l.bike_s, wait = l.wait_s, ride = l.ride_s }
            end
        end
        msg.plan = plan
    end
    vise.events.emit("lmaps.progress", msg)
end

local function drive_tick()
    Drive.tick()
    if Dest.active() and nav_wanted then
        Drive.go(Dest.xyz(), player_xyz[1], player_xyz[2], player_xyz[3])
    else
        Drive.stop(if Dest.active() then "app not used" else "no waypoint")
    end
    if clock >= next_drive_save then
        next_drive_save = clock + DRIVE_SAVE_EVERY
        drive_save()
    end
end

-- Every way of travelling starts here: clears the previous guidance, then starts the new one.
-- n = which transit plan (way = "trip").
local function choose(way: string, n: number?)
    local wp = Dest.xyz()
    if way == "trip" then
        Drive.release_slot()
        if n == nil or not Trip.start(n, wp[1], wp[2]) then
            return
        end
        local tp = Trip.current()
        local bike = if tp ~= nil then tp.bike else nil
        if bike ~= nil and bike.kind ~= "own" then
            Walk.fetch(bike)
        elseif Walk.info().fetch ~= nil then
            Walk.stop("trip started")
        end
    else
        local why = if way == "walk" then "walking instead" elseif way == "drive" then "driving instead" else "cycling instead"
        Trip.stop(why, "trip cancelled: " .. why)
        Drive.ride_stop(why)
        if way == "walk" then
            Walk.go(wp)
        elseif way == "drive" or not Walk.fetch(Drive.info().share) then
            Walk.stop(why)
        end
    end
    choice, choice_wp, choice_id = way, wp, choice_id + 1
    next_waypoint_poll = clock
end

local function run_command(cmd: string, arg: number?)
    if cmd == "page" then
        Trip.refresh_now()
    elseif cmd == "choose_destination" then
        Dest.pick()
        nav_wanted = true
    elseif cmd == "end_route" then
        Dest.clear()
        end_nav("cleared")
        log("waypoint cleared")
    elseif cmd == "share" then
        if Drive.info().share ~= nil and not in_vehicle then
            choose("bike")
        end
    elseif cmd == "walk" or cmd == "drive" or cmd == "bike" or cmd == "trip" then
        choose(cmd, arg)
    end
end

-- Work that takes many frames. VISE stops on_tick after 120,000 steps, all modules together, so only one of
-- these runs per frame, in turn.
local HEAVY = {
    { what = "walk route", busy = Walk.busy, frame = Walk.frame },
    { what = "drive route", busy = Drive.busy, frame = Drive.frame },
    { what = "transit plans", busy = Trip.busy, frame = Trip.frame },
    { what = "language", busy = Ui.language_due, frame = function() Ui.language(App.is_open()) end },
}
local heavy_last = 0
local function heavy_frame()
    for k = 1, #HEAVY do
        local i = (heavy_last + k - 1) % #HEAVY + 1
        if HEAVY[i].busy() then
            heavy_last = i
            guarded(HEAVY[i].what, HEAVY[i].frame)
            return
        end
    end
end

local function tick_open()
    if not App.keep() then
        return
    end
    fill_view()
    local act, arg = Ui.keys(view, Dest.picking())
    if Dest.picking() then
        Dest.pick_step(act == "back", Walk.info().state)
    elseif act == "back" then
        App.close("back")
        return
    elseif act ~= nil then
        run_command(act, arg)
        fill_view()
    end

    if not Ui.canvas_tick(view) then
        App.no_phone()
    end
end

local function transit_frame()
    local show = App.is_open() and Ui.shows_transit(view)
    local to = if Dest.active() then Dest.xyz() else player_xyz
    Trip.tick(player_xyz[1], player_xyz[2], to[1], to[2], show, if show then bike_for_station() else nil,
        Drive.info().driving, if show then car_for_station() else nil)
end

local function poll_app()
    if App.poll() == "opened" then
        Dest.cancel_pick()
        nav_wanted = true
        next_waypoint_poll = clock
        log(string.format("opened by tile (game clock: %.0f ms per game minute, measured over %.0f s)",
            Calc.ms_per_game_minute(), Calc.rate_span()))
    end
end

vise.on_tick(function(dt: number)
    clock += dt
    guarded("canvas", Ui.canvas_release_due)
    guarded("back key", Ui.guard_home_back)
    if clock >= next_waypoint_poll then
        next_waypoint_poll = clock + WAYPOINT_POLL
        guarded("nav", nav_update)
        guarded("hint", hint_tick)
        guarded("drive", drive_tick)
        guarded("progress", report_progress)
    end
    guarded("heavy work", heavy_frame)
    guarded("transit", transit_frame)
    guarded("map key", Dest.frame)
    guarded("home screen", poll_app)
    if App.is_open() and not guarded("app", tick_open) then
        guarded("closing the app", App.close, "error")
    end
end)

vise.on_unload(function(reason: string)
    local was_open = App.is_open()
    guarded("closing the app", App.close, "unload")
    guarded("walk", Walk.stop, "unload")
    guarded("trip", Trip.stop, "unload")
    guarded("drive", Drive.stop, "unload")
    guarded("saving", drive_save)
    guarded("canvas", Ui.canvas_unload, was_open, reason == "reload")
    guarded("icon", App.remove)
end)
