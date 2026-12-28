--!strict
-- Walking directions to a point: draws the line, plans again when the player leaves it, extends it on long
-- routes, detects arrival. Also leads to a parked rental vehicle (Walk.fetch).
-- The planning itself is in lmaps_walk_plan.
--
-- Every 0.5 s: Walk.tick measures the current line, then Walk.go sets the target. Every frame: Walk.frame.

local Geo = require("lmaps_walk_geo")
local Path = require("lmaps_walk_path")
local Plan = require("lmaps_walk_plan")
local dist2, together, LEVEL_DZ = Geo.dist2, Geo.together, Geo.LEVEL_DZ

local Walk = {}

type Pt = { number }
type Goal = { [any]: any }
export type Host = {
    call: (...any) -> ...any,
    log: (string) -> (),
    now: () -> number,
    calc: any,
    draw_line: (number, number, { { number } }) -> (),
    parked: (Pt) -> boolean?,
    wide_path: ((number) -> ())?,
}

local H: Host = nil :: any

local function call(...: any): ...any
    return H.call(...)
end

local function log(msg: string)
    H.log(msg)
end

-- GPS slot; slot 0 is the player's waypoint and slot 1 is used by missions.
local ROUTE_SLOT = 2
local ROUTE_COLOR = 0 -- the game's default, red
-- Metres. Stops on opposite sides of a road can be 8 m apart. The height is checked too: a station platform
-- can be right above the street.
local ARRIVE_RADIUS = 7.0
Walk.ARRIVE_HEIGHT = LEVEL_DZ
-- The game never recalculates a scripted route, so the mod does it when the player is this far away.
local OFF_ROUTE_DIST = 15.0
local OFF_ROUTE_CHECKS = 2
local OFF_ROUTE_HEIGHT = 6.0
local REROUTE_COOLDOWN = 5.0
-- On a long route only the near part follows walkable ground, because the navmesh is only loaded around
-- the player. The rest is planned again when the player gets this close to the end of that part.
local EXTEND_AT = 100.0
local EXTEND_MOVE = 50.0
local RIDE_NEAR = 12.0
local VERIFY_TIMEOUT = 1.5

-- _GET_POINT_OF_ROUTE_IN_GPS_SLOT takes pointers for the index and for the result.
local idx_buf = buffer.create(8)
local pt_buf = buffer.create(32)

type Line = {
    pts: { Pt },
    rem: { number },
    k: number,
    first: number,
    left: number,
    off: number,
    r: { [string]: any },
    drawn: boolean,
    lift_s: number,
    short: number,
    at_end: boolean?,
}
local line: Line? = nil
local ride: { [string]: any } = {}
local has_ride = false

local goal: Goal? = nil
local extend_from: Pt = { 1e9, 1e9 }
local failed_at: Pt? = nil
local route_failed = false
local dest_name: string? = nil
local nav_started_at: number? = nil
local nav_start_len = 0.0

local reroute_ok_at = 0.0
local off_count = 0
local is_off = false
local drawing: { [string]: any }? = nil

local at_px, at_py, at_pz = 0.0, 0.0, 0.0
local in_vehicle = false
local status = { state = "planning", at_end = nil :: boolean?, off = false, left = nil :: number?, lift_s = 0.0, to = nil :: Goal? }

local route_preview = false
local chosen: Goal? = nil

-- Seconds without seeing the vehicle before it counts as gone.
local FETCH_GONE = 5.0
local FETCH_SAME = 1.0
type Fetch = { kind: string, at: Pt, near: boolean, gone_since: number? }
local fetching: Fetch? = nil

local function now(): number
    return H.now()
end

-- How many points are left in the slot, and whether the line is ours. The game only removes points from
-- the start, so comparing the last one is enough.
local function slot_points(pts: { Pt }): (number, boolean)
    if call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", ROUTE_SLOT) ~= true then
        return 0, false
    end
    local count = call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", ROUTE_SLOT)
    if type(count) ~= "number" or count < 2 or count > #pts then
        return if type(count) == "number" then count else 0, false
    end
    buffer.writei32(idx_buf, 0, count - 1)
    buffer.writei32(idx_buf, 4, 0)
    local ok = call("PATH::_GET_POINT_OF_ROUTE_IN_GPS_SLOT", "i32,buf,buf->b", ROUTE_SLOT, idx_buf, pt_buf)
    local e = pts[#pts]
    return count, ok == true
        and math.abs(buffer.readf32(pt_buf, 0) - e[1]) + math.abs(buffer.readf32(pt_buf, 4) - e[2]) < 1.0
end

local function slot_pending(): boolean
    return call("PATH::_IS_PENDING_ROUTE_IN_GPS_SLOT", "i32->b", ROUTE_SLOT) == true
end

local function player_pos(): (number, number, number)
    local px, py, pz = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", Path.ped(), true)
    return px, py, pz
end

local function walk_cancel()
    Plan.cancel()
    drawing = nil
end

local function clear_line()
    pcall(call, "PATH::_STOP_ROUTE_IN_GPS_SLOT", "i32->", ROUTE_SLOT)
end

local function measure(L: Line)
    H.calc.line_measure(L, at_px, at_py)
    L.lift_s = 0
    for _, lf in L.r.lifts do
        if L.k < lf.exit_i then
            L.lift_s += lf.secs
        end
    end
end

local function set_line(r: { [string]: any }, drawn: boolean): Line
    local pts: { Pt } = r.pts
    local L: Line = H.calc.line_new(pts)
    L.r, L.drawn, L.lift_s = r, drawn, 0
    L.short = if r.kind == "walk" then dist2(pts[#pts], r.dest) else 0
    measure(L)
    line = L
    has_ride = false
    off_count, failed_at = 0, nil
    reroute_ok_at = now() + REROUTE_COOLDOWN
    return L
end

-- Walking pace is learned from how much shorter the line gets, not from the distance walked, because
-- estimates divide the length of the line by it. A sample ends after this many seconds or metres.
local PACE_S, PACE_M = 60.0, 300.0
local PACE_MIN_M = 50.0
local PACE_MOTION = { gap = 2.0, max_speed = 10.0, stop_speed = 0.5, park_after = 30.0 }
local pace: any = nil
local pace_m, pace_t, pace_z = 0.0, 0.0, 0.0
local live_m, live_t = 0.0, 0.0
local pace_left = 0.0
local pace_off: number? = nil

local function pace_close()
    if pace_m >= PACE_MIN_M and pace_m <= PACE_MOTION.max_speed * pace_t then
        H.calc.walk_learn(pace_m, pace_t)
        log(string.format("walk learned: route %.0f m shorter in %.0f s (%.1f m/s); walking times now use %.1f m/s", pace_m, pace_t,
            pace_m / pace_t, H.calc.walk_speed()))
    end
    pace_m, pace_t = 0, 0
end

local function pace_stop()
    pace_close()
    pace, pace_off = nil, nil
    live_m, live_t = 0, 0
end

local function pace_tick(px: number, py: number, pz: number)
    local L = line
    if chosen == nil or in_vehicle or L == nil then
        pace_stop()
        return
    end
    pace_off = if is_off then pace_off or now() else nil
    if pace_off ~= nil and now() - pace_off > PACE_MOTION.park_after then
        pace, pace_m, pace_t, live_m, live_t = nil, 0, 0, 0, 0
        return
    end
    if pace == nil then
        pace, pace_left = H.calc.motion_new(PACE_MOTION), L.left
    end
    local d, dt, event = H.calc.motion_step(pace, now(), px, py)
    if math.abs(pz - pace_z) > 0.5 and d == 0 then
        pace.stopped = 0
    end
    pace_z = pz
    local shorter = pace_left - L.left
    pace_left = L.left
    if event ~= nil then
        pace_close()
    else
        pace_m += shorter
        pace_t += dt
        live_m += shorter
        live_t += dt
        if live_t > 0 and live_m >= 0 and live_m <= PACE_MOTION.max_speed * live_t then
            H.calc.walk_live(live_m, live_t)
            live_m, live_t = 0, 0
        end
        if pace_t >= PACE_S or pace_m >= PACE_M then
            pace_close()
        end
    end
end

local function stop_route(why: string)
    pace_stop()
    walk_cancel()
    line = nil
    local t0 = nav_started_at
    if why == "arrived" and t0 ~= nil and now() > t0 then
        log(string.format("arrived: the route was %.0f m when drawn, took %.0f s (%.2f m/s average)",
            nav_start_len, now() - t0, nav_start_len / (now() - t0)))
    end
    nav_started_at = nil
    is_off, off_count = false, 0
    route_preview = false
    if goal ~= nil then
        goal = nil
        clear_line()
        log("route stopped (" .. why .. ")")
    end
end

local function plan_walk(aim: Goal, again: boolean)
    walk_cancel()
    goal = aim
    if not again then
        extend_from = { 1e9, 1e9 }
        route_failed, is_off, failed_at = false, false, nil
    end
    off_count = 0
    reroute_ok_at = now() + REROUTE_COOLDOWN
    local px, py, pz = player_pos()
    local d = Plan.start({ x = aim[1], y = aim[2], z = aim[3], from = { px, py, pz }, quiet = again,
        to_stop = aim.to_stop, z_ok = aim.z_ok })
    if not aim.to_stop then
        dest_name = d.name
    end
end

local function walk_failed(why: string, diag: string?)
    drawing = nil
    local fx, fy, fz = player_pos()
    failed_at = { fx, fy, fz }
    reroute_ok_at = now() + REROUTE_COOLDOWN
    local L = line
    if L ~= nil and (L.drawn or route_preview) then
        log("planning again failed, the old line stays: " .. why)
        return
    end
    line = nil
    if route_failed then
        return
    end
    clear_line()
    route_failed = true
    log(string.format("walking route failed: %s%s", why, if diag ~= nil then "; " .. diag else ""))
end

local function draw_route(r: { [string]: any })
    H.draw_line(ROUTE_SLOT, ROUTE_COLOR, r.pts)
    drawing = { route = r, t0 = now() + 0.1 }
end

local function preview_ready(r: { [string]: any })
    set_line(r, false)
    route_failed = false
    log(string.format("walking route planned, not drawn until walking starts: %.0f m, %d points, %d legs (%s), %d requests",
        r.len, #r.pts, r.legs, r.mode, r.requests))
end

local function verify_tick()
    local dr = drawing :: { [string]: any }
    local clock = now()
    if clock < dr.t0 then
        return
    end
    local r = dr.route
    local pts: { Pt } = r.pts
    local _, ours = slot_points(pts)
    if ours and not slot_pending() then
        drawing = nil
        route_failed = false
        log(string.format("walking route drawn: %.0f m, %d points, %d legs (%s), %d requests", r.len, #pts, r.legs,
            r.mode, r.requests))
        local L = set_line(r, true)
        is_off = false
        for _, lf in r.lifts do
            log(string.format("  takes elevator %s %s (%.1f m, about %.0f s door to door)", lf.key,
                if lf.up then "up" else "down", math.abs(lf.exit_pt[3] - lf.enter_pt[3]), lf.secs))
        end
        if nav_started_at == nil then
            nav_started_at, nav_start_len = clock, L.rem[1]
        end
        if r.kind == "road" then
            log("  all of it on the road route (no walking part)")
            extend_from = { pts[1][1], pts[1][2] }
        elseif r.kind == "hybrid" then
            log(string.format("  of which %.0f m on foot, then the road route", r.walk_len))
        elseif L.short > 5 then
            log(string.format("the destination is not reachable on foot: the route ends %.0f m short of it",
                L.short))
        end
    elseif clock - dr.t0 > VERIFY_TIMEOUT then
        walk_failed("the route did not appear: is lmaps_gps.asi in the plugins folder?")
    end
end

local function walk_step()
    if Plan.busy() then
        local r = Plan.tick()
        if r ~= nil then
            if r.ok and route_preview then
                preview_ready(r.route)
            elseif r.ok then
                draw_route(r.route)
            else
                walk_failed(r.why, r.diag)
            end
        end
    elseif drawing ~= nil then
        verify_tick()
    end
end

function Walk.init(host: Host)
    H = host
    local plan_host = table.clone(host)
    plan_host.log = function(msg: string)
        if not route_failed then
            host.log(msg)
        end
    end
    Path.init(plan_host)
    Plan.init(plan_host)
end

function Walk.busy(): boolean
    return Plan.busy() or drawing ~= nil
end

function Walk.frame()
    local ok, e = pcall(walk_step :: any)
    if not ok then
        log("walking route error: " .. tostring(e))
        walk_cancel()
        failed_at = { at_px, at_py, at_pz }
    end
end

local function in_car(lf: { [string]: any }): boolean
    local at: Pt = { at_px, at_py }
    if math.min(dist2(lf.enter_pt, at), dist2(lf.exit_pt, at)) > RIDE_NEAR then
        return false
    end
    local _, inside = Path.safe("MISC::_IS_ENTITY_IN_ELEVATOR", "u32,h->b", lf.id, Path.ped())
    return inside == true
end

local function ride_tick(L: Line)
    has_ride = false
    for i, lf in L.r.lifts do
        local inside = L.drawn and not lf.ridden and in_car(lf)
        if inside and not lf.inside then
            log(string.format("in elevator %s: get off at stop %d of %d (%s)", lf.key, lf.stop.stop, lf.stop.stops,
                tostring(lf.stop.name)))
        elseif lf.inside and not inside then
            lf.ridden = math.abs(at_pz - lf.exit.z) < LEVEL_DZ
        end
        lf.inside = inside
        if not has_ride and not lf.ridden and (inside or L.k < lf.exit_i) then
            has_ride = true
            ride.up, ride.stop, ride.stops, ride.name = lf.up, lf.stop.stop, lf.stop.stops, lf.stop.name
            ride.inside, ride.n, ride.of = inside, i, #L.r.lifts
        end
    end
end

-- state = "ready" / "failed" / "planning" / "vehicle"; at_end = reached the end of the line; off = left the line;
-- left = metres to go; lift_s = seconds for elevators still ahead.
function Walk.tick(px: number, py: number, pz: number, veh: boolean): { [string]: any }
    at_px, at_py, at_pz, in_vehicle = px, py, pz, veh
    local L = line
    local at_end: boolean? = nil
    if L ~= nil then
        measure(L)
        ride_tick(L)
        if L.drawn then
            local e = L.pts[#L.pts]
            at_end = together({ px, py, if L.r.end_3d then pz else e[3] }, e, ARRIVE_RADIUS)
        end
        L.at_end = at_end
    end
    if at_end then
        pace_stop()
    else
        pace_tick(px, py, pz)
    end
    local st = status
    local v = Walk.info()
    st.state, st.at_end, st.off, st.left, st.lift_s = v.state, at_end, is_off, v.left, v.lift_s
    st.to = if L ~= nil then goal else nil
    return st
end

-- With a line, only the end of the line counts. Pass z only when the height is exact (stops, not waypoints).
function Walk.reached(x: number, y: number, z: number?): boolean
    local L = line
    if L ~= nil and L.at_end ~= nil then
        return L.at_end
    end
    return together({ at_px, at_py, at_pz }, { x, y, z or at_pz }, ARRIVE_RADIUS)
end

function Walk.stop(why: string)
    fetching = nil
    chosen = nil
    stop_route(why)
end

local info: { [string]: any } = {}
function Walk.info(): { [string]: any }
    local v = info
    local L = line
    v.state = if in_vehicle then "vehicle" elseif L ~= nil then "ready" elseif route_failed then "failed" else "planning"
    if L ~= nil then
        v.left, v.lift_s, v.kind, v.short = L.left, L.lift_s, L.r.kind, L.short
    else
        v.left, v.lift_s, v.kind, v.short = nil, 0, "walk", 0
    end
    v.ride = if L ~= nil and has_ride then ride else nil
    v.dest_name = dest_name
    v.started = chosen ~= nil
    local f = fetching
    if f ~= nil then
        f.near = L ~= nil and L.at_end == true
    end
    v.fetch = f
    return v
end

local function same_target(a: Pt, b: Pt): boolean
    return dist2(a, b) <= H.calc.TARGET_MOVED
end

local function changed(): boolean
    return failed_at == nil or not together(failed_at :: Pt, { at_px, at_py, at_pz }, OFF_ROUTE_DIST)
end

local function should_replan(off: boolean): boolean
    off_count = if off then off_count + 1 else 0
    return off_count >= OFF_ROUTE_CHECKS and now() >= reroute_ok_at and changed()
end

local function start_drawing(aim: Goal)
    route_preview = false
    local L = line
    if Walk.busy() then
        log("walking started: the route is drawn when it is planned")
    elseif L ~= nil and L.off <= OFF_ROUTE_DIST then
        log("walking started: drawing the planned route")
        reroute_ok_at = now() + REROUTE_COOLDOWN
        draw_route(L.r)
    elseif L ~= nil then
        log(string.format("walking started: %.0f m away from the planned route, planning again", L.off))
        plan_walk(aim, true)
    else
        log("walking started, but no walking route was found")
    end
end

local function new_target(aim: Goal, draw: boolean, label: string)
    log(string.format("route started to (%.1f, %.1f)%s%s", aim[1], aim[2], if aim.to_stop then ", the " .. label else "",
        if draw then "" else ", planned only (not drawn until walking starts)"))
    pace_stop()
    H.calc.walk_live_reset()
    line = nil
    nav_started_at = nil
    if not draw and not route_preview and goal ~= nil then
        clear_line()
    end
    route_preview = not draw
    plan_walk(aim, false)
end

local function extend(aim: Goal, L: Line): boolean
    local at: Pt = { at_px, at_py }
    local h: Pt? = L.r.handoff
    if h == nil or now() < reroute_ok_at or dist2(extend_from, at) < EXTEND_MOVE then
        return false
    end
    local dh = dist2(h, at)
    if dh >= EXTEND_AT and dist2(L.pts[1], at) < dist2(L.pts[1], h) then
        return false
    end
    extend_from = at
    log(string.format("extending the walking part (%.0f m to the hand-over point)", dh))
    plan_walk(aim, true)
    return true
end

local function check_off(aim: Goal, L: Line)
    if slot_pending() then
        off_count = 0
        return
    end
    local count, ours = slot_points(L.pts)
    local best = L.off
    local far = best > OFF_ROUTE_DIST
    local note = ""
    if count < 2 then
        local e = L.pts[#L.pts]
        best = dist2(e, { at_px, at_py })
        local dz = if L.r.end_3d then math.abs(e[3] - at_pz) else 0
        far = best > OFF_ROUTE_DIST or dz > OFF_ROUTE_HEIGHT
        note = string.format(" (the line was used up; %.1f m up or down from its end)", dz)
    elseif ours then
        L.first = #L.pts - count + 1
    else
        far, note = true, " (another route is in our slot)"
    end
    local replan = should_replan(far)
    is_off = far and (is_off or off_count >= OFF_ROUTE_CHECKS)
    if replan then
        log(string.format("rerouted: %.0f m off the route%s", best, note))
        plan_walk(aim, true)
    end
end

local function go(target: Pt, o: { [string]: any })
    local aim: Goal = { target[1], target[2], target[3], to_stop = o.to_stop == true, z_ok = o.z_ok == true }
    if o.preview ~= true then
        chosen = aim
    elseif chosen ~= nil and not in_vehicle and not same_target(chosen, aim) then
        chosen = nil
    end
    local draw = chosen ~= nil
    if in_vehicle then
        stop_route("in vehicle, the game draws its own route")
    elseif goal == nil or not same_target(goal, aim) then
        new_target(aim, draw, tostring(o.label or "stop"))
    elseif line == nil and not Walk.busy() and now() >= reroute_ok_at and changed() then
        route_preview = not draw
        plan_walk(aim, true)
    elseif route_preview and draw then
        start_drawing(aim)
    else
        local L = line
        if Walk.busy() or L == nil or not (L.drawn or route_preview) then
            off_count = 0
        elseif route_preview then
            if should_replan(L.off > OFF_ROUTE_DIST) then
                log(string.format("preview replanned: %.0f m off it", L.off))
                plan_walk(aim, true)
            end
        elseif not extend(aim, L) then
            check_off(aim, L)
        end
    end
end

-- opts.preview = compute without drawing. opts.to_stop = the target is a boarding point, not the waypoint.
function Walk.go(target: Pt, opts: { to_stop: boolean?, label: string?, preview: boolean? }?)
    fetching = nil
    go(target, (opts or {}) :: any)
end

local function fetch_go(f: Fetch)
    go(f.at, { to_stop = true, z_ok = true, label = "shared " .. f.kind })
end

-- Leads to a parked vehicle instead; the waypoint is kept. Ends when the player gets on.
function Walk.fetch(share: { [string]: any }?): boolean
    if share == nil or in_vehicle then
        return false
    end
    local f: Fetch = { kind = share.kind, at = share.at, near = false, gone_since = nil }
    fetching = f
    fetch_go(f)
    return true
end

local function fetch_gone(f: Fetch, share: { [string]: any }?): boolean
    if share ~= nil and dist2(share.at, f.at) <= FETCH_SAME then
        return false
    elseif f.kind == "car" then
        local me: Pt = { at_px, at_py }
        return share == nil or dist2(share.at, me) >= dist2(f.at, me)
    end
    return H.parked(f.at) == false
end

function Walk.fetch_step(share: { [string]: any }?): boolean
    local f = fetching
    if f == nil then
        return false
    end
    if in_vehicle then
        Walk.stop("in a vehicle, no longer fetching the shared " .. f.kind)
        return false
    end
    if not fetch_gone(f, share) then
        f.gone_since = nil
    else
        local since = f.gone_since or now()
        f.gone_since = since
        if now() - since >= FETCH_GONE then
            if share == nil then
                Walk.stop(string.format("the %s is gone, no other one nearby", f.kind))
                return false
            end
            log(string.format("the %s is gone, going to the other one (%s, %.0f m away) now", f.kind,
                share.kind, dist2(share.at, { at_px, at_py })))
            return Walk.fetch(share)
        end
    end
    fetch_go(f)
    return true
end

return Walk
