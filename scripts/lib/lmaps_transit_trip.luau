--!strict
-- Guidance during a public transport trip: live vehicle positions, plans, the stages of a trip, the green line,
-- boarding and alighting, reminders.
--
-- Each ride goes through four phases: to_stop, wait, ride, to_dest. With a transfer they run once per ride.

local Trip = {}

local TRANSIT_REQUEST = "lmaps.transit.request"
local TRANSIT_REPLY = "lmaps.transit.vehicles"
local REAL_REQUEST = "lmaps.vehicles.request"
local REAL_REPLY = "lmaps.vehicles.list"
local REAL_ID0 = 500000
local OPTIONS_REFRESH = 2.0
local BIKE_TIP_SAVES = 30.0
local OUT_MAX = 500.0
local MAX_OPTIONS = 5
-- The trip survives a waypoint change if the new one is at most this much farther from the last stop.
local DEST_SLACK = 100.0
-- True while the player sits in a bus or train. IS_PED_IN_ANY_VEHICLE is false there.
-- Coaches still use distances (ride_point in KINDS).
local RIDE_POINT = "PED::_IS_PED_USING_VEHICLE_RIDE_POINT"
local ABOARD_CHECKS = 3
local ABOARD_GAP = 5.0
local TRIP_REFRESH = 1.0
local CHECKS = 2
local DATA_FRESH = 3.0
local SAME_LEVEL = 8.0
-- Moving this far within half a second means that the player skipped the ride.
local SKIP_JUMP = 150.0
local SKIP_NEAR = 150.0
-- GPS slot 3, so that it can be shown together with the red walking line.
local LINE_SLOT = 3
local LINE_COLOR = 0x30A77F66 -- joaat("COLOR_GREEN")
local LINE_MAX = 450 -- the game's limit for one GPS route
local LINE_SPUR = 15.0
local LINE_CUT, LINE_OFF = 40.0, 4.0
local LINE_REDRAW_LEFT = 60.0
local LINE_AHEAD = 150.0
local LINE_TRIES = 2
local LINE_SETTLE = 3.0
local PASS_NEAR = 60.0
local PASS_AWAY = 60.0

local Transit: any = nil
local Calc: any = nil
local call: (...any) -> ...any = function(...: any): ...any
    return nil
end
local safe_call: (string, string, ...any) -> (boolean, ...any) = function(_: string, _: string, ...: any): (boolean, ...any)
    return false
end
local emit: (string, any) -> any = function(_: string, _: any): any
    return nil
end
local log: (string) -> () = function(_: string) end
local log_once: (string) -> () = function(_: string) end
local now: () -> number = function(): number
    return 0
end
local notice: (() -> string) -> () = function(_: () -> string) end
local L: (string, ...any) -> string = function(en) return en end
local draw_line: (number, number, { { number } }) -> () = function(_: number, _: number, _: { { number } }) end
local reached: (number, number, number?) -> boolean = function(_: number, _: number, _: number?): boolean
    return false
end
local arrive_height = 0.0
local dist: (number, number, number, number) -> number = function(_: number, _: number, _: number, _: number): number
    return 0
end

local options: { any } = {}
local picks: { cheap: any, easy: any, both: boolean } = { cheap = nil, easy = nil, both = false }
local picks_wx, picks_wy = math.huge, math.huge
local job: { [string]: any }? = nil
local follow: { [number]: { n: number, x: number, y: number, on: boolean } } = {}
local follow_at = -math.huge
local maybe: { [number]: { [number]: number } }? = nil
local aboard: { line: number, veh: any }? = nil
local last_x, last_y = 0.0, 0.0
local bike_was = "none"
local next_request = 0.0
local next_plan = 0.0
local request_id = 0
local pending_reply: any = nil
local real_id = REAL_ID0
local pending_real: any = nil
local trip: { [string]: any }? = nil
local line_on = false
local Shapes: any = nil

function Trip.stop_label(i: number): string
    local st = Transit.stops[i]
    if st == nil then
        return "the stop"
    elseif st.name ~= "" then
        return st.name
    elseif st.near ~= "" then
        return st.near
    elseif st.area ~= "" then
        return st.area
    end
    return "the stop"
end
local stop_label = Trip.stop_label

local function trip_log(t: { [string]: any }, fmt: string, ...: any)
    log(t.kind.vehicle .. " trip: " .. string.format(fmt, ...))
end

local function ride_left(t: { [string]: any }, px: number, py: number): (number, number)
    local l = Transit.lines[t.line]
    local n = #l.seg_len
    local s, best, best_s = t.bseg, math.huge, t.aseg
    for _ = 1, n do
        local prev = s
        s = (s + 1) % n
        local d = Calc.project(px, py, l.seg_x[prev + 1], l.seg_y[prev + 1], l.seg_x[s + 1], l.seg_y[s + 1])
        if d < best then
            best, best_s = d, s
        end
        if s == t.aseg then
            break
        end
    end
    local rem = dist(px, py, l.seg_x[best_s + 1], l.seg_y[best_s + 1]) / l.speed + Transit.ride_s(t.line, best_s, t.aseg)
    return Transit.trip_s(t.line, t.bseg, t.aseg, rem), Transit.stops_between(t.line, (best_s - 1) % n, t.aseg)
end

local function walk_seconds(walk: { [string]: any }?, px: number, py: number, x: number, y: number, guess: number?): number
    if walk ~= nil and walk.left ~= nil and walk.to ~= nil and dist(walk.to[1], walk.to[2], x, y) <= Calc.TARGET_MOVED then
        return Calc.walk_seconds(walk.left, walk.lift_s)
    end
    return Calc.walk_seconds(guess or dist(px, py, x, y) * Transit.WALK_DETOUR, 0)
end

local function bike_speed(): number
    return 1 / Calc.drive_seconds(nil, 1 / Calc.DRIVE_V_REF, nil, "bike")
end

local function car_speed(): number
    return 1 / Calc.drive_seconds(Calc.drive_last_car(), 1 / Calc.DRIVE_V_REF, nil)
end

local function access_seconds(t: { [string]: any }, px: number, py: number, gx: number, gy: number,
    walk: { [string]: any }): number
    local v = if t.bike ~= nil and t.bike.kind == "car" then car_speed() else bike_speed()
    local to, from = nil :: number?, nil :: number?
    if t.phase == "to_stop" then
        to = t.board
    else
        from = t.alight
    end
    if t.going == "ride" then
        local s = t.ride_s
        return if s ~= nil then s + Transit.BIKE_PARK_S else Transit.bike_seconds(v, px, py, gx, gy, to)
    elseif t.going == "fetch" then
        local at = t.fetch_at
        return walk_seconds(walk, px, py, at[1], at[2])
            + Transit.bike_seconds(v, at[1], at[2], gx, gy, to, from)
    end
    return walk_seconds(walk, px, py, gx, gy, if to ~= nil then Transit.walk_m(to, px, py) else nil)
end

local function after_leg(t: { [string]: any }, i: number): number
    local s = Calc.walk_seconds(t.walk2_m, 0) + t.bike2_s
    for k = i + 1, #t.legs do
        local leg = t.legs[k]
        s += Calc.walk_seconds(leg.walk_m, leg.lift_s) + leg.wait_s + leg.ride_s
    end
    return s
end

local function trip_remaining(t: { [string]: any }, px: number, py: number, walk: { [string]: any }):
    (number?, number?, boolean)
    if t.phase == "to_dest" then
        local to = t.to
        local gx, gy = if to ~= nil then to[1] else t.wx, if to ~= nil then to[2] else t.wy
        if to == nil and t.out_on then
            return access_seconds(t, px, py, gx, gy, walk), nil, false
        end
        local later = 0.0
        if to ~= nil then
            local nxt = t.legs[t.leg + 1]
            later = nxt.wait_s + nxt.ride_s + after_leg(t, t.leg + 1)
        end
        return walk_seconds(walk, px, py, gx, gy) + later, nil, false
    end
    local later = after_leg(t, t.leg)
    if t.phase == "ride" then
        local rem = ride_left(t, px, py)
        return rem + later, nil, false
    end
    local walk1 = 0.0
    if t.phase == "to_stop" then
        walk1 = access_seconds(t, px, py, t.bx, t.by, walk)
    end
    local eta, at = Transit.next_vehicle(t.line, t.bseg, walk1, now())
    if eta == nil then
        return nil, nil, false
    end
    return eta + Transit.trip_s(t.line, t.bseg, t.aseg) + later, eta, at
end

local function line_stop(why: string)
    if line_on then
        line_on = false
        pcall(call, "PATH::_STOP_ROUTE_IN_GPS_SLOT", "i32->", LINE_SLOT)
        log("green line stopped (" .. why .. ")")
    end
end

local function leg_points(leg: { [string]: any }): { { number } }?
    if Shapes == nil then
        local ok, m = pcall(require, "lmaps_transit_shapes")
        if not ok then
            log_once("transit shapes not loaded: " .. tostring(m))
            return nil
        end
        Shapes = m
    end
    local sh = Shapes[Transit.lines[leg.line].key]
    if sh == nil then
        return nil
    end
    local path: { { number } } = {}
    for x, y, z in string.gmatch(sh.path, "([^,;]+),([^,;]+),([^;]+)") do
        table.insert(path, { tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0 })
    end
    local ends: { number } = {}
    for v in string.gmatch(sh.ends, "%d+") do
        table.insert(ends, tonumber(v) or 1)
    end
    local i0, i1 = ends[leg.bseg + 1], ends[leg.aseg + 1]
    if i0 == nil or i1 == nil then
        return nil
    end
    local pts: { { number } } = {}
    local i = i0
    for _ = 1, #path + 1 do
        table.insert(pts, path[i])
        if i == i1 then
            break
        end
        i += 1
        if i > #path then
            i = 2
        end
    end
    return Calc.drop_spurs(pts, LINE_SPUR)
end

local function line_build(t: { [string]: any }, first: number, only: boolean?): { [string]: any }?
    while t.legs[first] ~= nil and t.legs[first].kind.game_line do
        first += 1
    end
    local parts: { { { number } } } = {}
    local total = 0
    for i = first, if only then math.min(first, #t.legs) else #t.legs do
        local pts = if t.legs[i].kind.game_line then nil else leg_points(t.legs[i])
        if pts == nil or (i > first and total + #pts > LINE_MAX) then
            break
        end
        table.insert(parts, pts)
        total += #pts
    end
    if #parts == 0 then
        return nil
    end
    local all: { { number } } = {}
    local ends: { [number]: number } = {}
    for k, raw in parts do
        total -= #raw
        local pts = Calc.round_corners(raw, { cut = LINE_CUT, off = LINE_OFF, max = LINE_MAX - #all - total })
        table.move(pts, 1, #pts, #all + 1, all)
        ends[first + k - 1] = #all
    end
    return { pts = all, first = first, last = first + #parts - 1, ends = ends, from = 1, tries = 0 }
end

local function line_draw(t: { [string]: any }, first: number, why: string, from: number?)
    local r = t.line_route
    if r == nil or r.first ~= first then
        r = line_build(t, first)
    end
    if r ~= nil and line_on and from == nil and t.line_at ~= nil and t.line_route ~= nil and t.line_route.first == r.first then
        return
    end
    t.line_route = r
    if r == nil then
        line_stop(why)
        return
    end
    local pts = r.pts
    r.from = math.min(from or 1, #pts - 1)
    draw_line(LINE_SLOT, LINE_COLOR, if r.from > 1 then table.move(pts, r.from, #pts, 1, {}) else pts)
    line_on, t.line_at = true, now()
    log(string.format("green line drawn: %d points (from point %d of %d), %d of %d rides", #pts - r.from + 1, r.from, #pts,
        r.last - r.first + 1, #t.legs))
end

local function line_left(r: { [string]: any }, leg: number, px: number, py: number): (number, number)
    local pts, last = r.pts, r.ends[leg]
    local best, bi, bt = math.huge, 1, 0.0
    for i = r.ends[leg - 1] or 1, last - 1 do
        local a, b = pts[i], pts[i + 1]
        local d, k = Calc.project(px, py, a[1], a[2], b[1], b[2])
        if d < best then
            best, bi, bt = d, i, k
        end
    end
    local rem = Calc.dist2(pts[bi], pts[bi + 1]) * (1 - bt)
    for i = bi + 1, last - 1 do
        rem += Calc.dist2(pts[i], pts[i + 1])
    end
    return rem, bi
end

-- The game removes the part of the line already passed, and sometimes too much. Then it is drawn again
-- from where the player is.
local function line_watch(t: { [string]: any }, px: number, py: number)
    local r = t.line_route
    if not line_on or r == nil or now() - (t.line_at or 0) < LINE_SETTLE then
        return
    end
    local gone = call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", LINE_SLOT) ~= true
    if gone and call("PATH::_IS_PENDING_ROUTE_IN_GPS_SLOT", "i32->b", LINE_SLOT) == true then
        return
    end
    if t.phase ~= "ride" or r.ends[t.leg] == nil then
        if gone then
            log("green line gone before boarding: drawn again")
            line_draw(t, r.first, "", 1)
        end
        return
    end
    local left, k = line_left(r, t.leg, px, py)
    if gone then
        local da = dist(t.ax, t.ay, px, py)
        if left > LINE_REDRAW_LEFT then
            log(string.format("green line gone %.0f m before the stop (%.0f m away): drawn again", left, da))
            line_draw(t, r.first, "", k)
        else
            line_on = false
            log(string.format("green line used up at the stop (%.0f m along to go, %.0f m away)", left, da))
        end
        return
    end
    local n = if r.last > t.leg then call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", LINE_SLOT) else nil
    if type(n) ~= "number" or n < 1 or left <= LINE_REDRAW_LEFT then
        return
    end
    local start = #r.pts - n + 1
    local ahead = 0.0
    for i = k + 1, math.min(start, #r.pts) - 1 do
        ahead += Calc.dist2(r.pts[i], r.pts[i + 1])
    end
    if ahead > LINE_AHEAD then
        log(string.format("green line starts %.0f m ahead of the player: drawn again", ahead))
        r.tries += 1
        if r.tries > LINE_TRIES then
            r = line_build(t, t.leg, true) :: { [string]: any }
            t.line_route = r
            local _, k2 = line_left(r, t.leg, px, py)
            k = k2
        end
        line_draw(t, r.first, "", k)
    end
end

local function watch_vehicle(t: { [string]: any }, px: number, py: number, pz: number)
    local best = Transit.nearest_vehicle(t.line, px, py, pz, SAME_LEVEL)
    t.veh_d, t.veh_at = best, now()
    t.near_n = if best < t.kind.on_dist then t.near_n + 1 else 0
    t.far_n = if best > t.kind.off_dist then t.far_n + 1 else 0
    if t.near_n == 1 then
        t.near_x, t.near_y = px, py
    end
    t.near_moved = if t.near_n > 0 then dist(px, py, t.near_x, t.near_y) else 0
end

local function on_board(): boolean?
    local ok, on = safe_call(RIDE_POINT, "h,b->b", call("PLAYER::PLAYER_PED_ID", "->h"), false)
    if not ok then
        return nil
    end
    return on == true
end

-- Which line is the player on? Starts with every vehicle nearby and drops those that move away.
-- Taking the nearest one is wrong when two vehicles share a stop.
local function which_line(px: number, py: number, pz: number, was: { line: number, veh: any }?): { line: number, veh: any }?
    local known = maybe
    local left: { [number]: { [number]: number } } = {}
    local count, found = 0, nil :: { line: number, veh: any }?
    for li, l in Transit.lines do
        local mine = if known ~= nil then known[li] else nil
        if known ~= nil and mine == nil then
            continue
        end
        local keep: { [number]: number } = {}
        local any, best, best_veh = false, math.huge, nil :: any
        for i, veh in Transit.vehicles_of(li) do
            local misses = if mine ~= nil then mine[i] else 0
            if misses ~= nil then
                local d = if math.abs(veh.z - pz) < SAME_LEVEL then dist(px, py, veh.x, veh.y) else math.huge
                local near = d <= l.kind.off_dist
                misses = if near then 0 else misses + 1
                if near or (mine ~= nil and misses < CHECKS) then
                    keep[i], any = misses, true
                    if near and d < best then
                        best, best_veh = d, veh
                    end
                end
            end
        end
        if any then
            left[li] = keep
            count += 1
            found = if best_veh ~= nil then { line = li, veh = best_veh } elseif was ~= nil and was.line == li then was else nil
        end
    end
    maybe = if count > 0 then left else nil
    return if count == 1 then found else nil
end

local function watch_aboard(px: number, py: number, pz: number, driving: boolean, on: boolean?)
    if driving or now() - follow_at > ABOARD_GAP then
        follow, maybe = {}, nil
    end
    local was = aboard
    follow_at, aboard = now(), nil
    if driving then
        return
    end
    if on then
        follow = {}
        aboard = which_line(px, py, pz, was)
        return
    end
    maybe = nil
    local best = math.huge
    for li, l in Transit.lines do
        if on == false and l.kind.ride_point then
            continue
        end
        local d, veh = Transit.nearest_vehicle(li, px, py, pz, SAME_LEVEL)
        local f = follow[li]
        if d > l.kind.off_dist then
            follow[li] = nil
        elseif d < l.kind.on_dist or (f ~= nil and f.on) then
            f = f or { n = 0, x = px, y = py, on = false }
            f.n += 1
            f.on = f.on or (f.n >= ABOARD_CHECKS and dist(px, py, f.x, f.y) > l.kind.board_moved)
            follow[li] = f
            if f.on and d < best then
                best, aboard = d, { line = li, veh = veh }
            end
        elseif f ~= nil then
            follow[li] = nil
        end
    end
end

local function tell_here(t: { [string]: any })
    if not t.told_here then
        t.told_here = true
        local nxt = t.legs[t.leg + 1]
        if nxt == nil then
            notice(function() return L("{1}. You can get off now.", L(stop_label(t.alight))) end)
        else
            local dz = Transit.stops[nxt.board].walk_z - t.az
            local where = if dz > arrive_height then "{1}. Change here for {2}, upstairs."
                elseif dz < -arrive_height then "{1}. Change here for {2}, downstairs." else "{1}. Change here for {2}."
            notice(function() return L(where, L(stop_label(t.alight)), L(nxt.label)) end)
        end
    end
end

local function watching(t: { [string]: any }): boolean
    return t.phase ~= "to_dest" or t.check_off == true
end

local function my_vehicle(t: { [string]: any }): any
    local fresh = aboard ~= nil and aboard.line == t.line and now() - follow_at < ABOARD_GAP
    return if t.kind.ride_point and fresh then (aboard :: any).veh else nil
end

-- Checks the vehicle's segment, not only the distance: some trains pass the platform, turn around and
-- stop about a minute later.
local function passed_stop(t: { [string]: any }, da: number): boolean
    t.min_alight = math.min(t.min_alight or math.huge, da)
    if t.kind.ride_point then
        local veh = my_vehicle(t)
        if veh == nil then
            return false
        end
        t.reached_end = t.reached_end or veh.seg == t.aseg
        return t.reached_end and veh.seg ~= t.aseg and da > PASS_AWAY and not Transit.at_stop(t.line, veh, t.aseg)
    end
    return t.min_alight < PASS_NEAR and da > t.min_alight + PASS_AWAY
end

local function set_walk_target(t: { [string]: any })
    local leg = nil
    if t.phase == "to_stop" or t.phase == "wait" then
        leg = t.legs[t.leg]
    elseif t.phase == "to_dest" then
        leg = t.legs[t.leg + 1]
    end
    if leg == nil then
        t.to, t.to_word = nil, nil
        return
    end
    local st = Transit.stops[leg.board]
    t.to, t.to_word = { st.walk_x, st.walk_y, st.walk_z }, leg.kind.stop_word
end

local function set_leg(t: { [string]: any }, i: number)
    local leg = t.legs[i]
    local b, a = Transit.stops[leg.board], Transit.stops[leg.alight]
    t.leg, t.phase = i, "to_stop"
    t.line, t.kind, t.name, t.label = leg.line, leg.kind, leg.name, leg.label
    t.board, t.alight, t.bseg, t.aseg = leg.board, leg.alight, leg.bseg, leg.aseg
    t.bx, t.by, t.bz = b.walk_x, b.walk_y, b.walk_z
    t.ax, t.ay, t.az = a.walk_x, a.walk_y, a.walk_z
    t.nstops, t.stops_left = Transit.stops_between(leg.line, leg.bseg, leg.aseg), nil
    t.near_n, t.far_n, t.veh_d, t.veh_at = 0, 0, nil, nil
    t.off_n, t.on_x, t.on_y, t.reached_end = 0, nil, nil, nil
    t.told_here, t.told_next, t.missed, t.min_alight, t.check_off = nil, nil, nil, nil, nil
    set_walk_target(t)
end

type Facts = {
    ds: number,
    da: number,
    skipped: boolean,
    sure: boolean,
    near: boolean,
    away: boolean,
    with_vehicle: boolean,
}

local function observe(t: { [string]: any }, px: number, py: number): Facts
    local da = dist(t.ax, t.ay, px, py)
    local jumped = t.last_x ~= nil and dist(px, py, t.last_x, t.last_y) > SKIP_JUMP
    t.last_x, t.last_y = px, py
    if jumped then
        t.near_n, t.far_n, t.off_n = 0, 0, 0
    end
    local ds, skipped = dist(t.bx, t.by, px, py), jumped and da < SKIP_NEAR
    local on: boolean? = nil
    if t.kind.ride_point then
        on = on_board()
    end
    if on ~= nil then
        t.off_n = if on then 0 else t.off_n + 1
        return { ds = ds, da = da, skipped = skipped, sure = true, near = on, away = t.off_n >= CHECKS,
            with_vehicle = on and my_vehicle(t) ~= nil }
    end
    local near = t.near_n >= CHECKS and now() - t.veh_at < DATA_FRESH
    return {
        ds = ds, da = da, skipped = skipped, sure = false,
        near = near, away = t.far_n >= CHECKS,
        with_vehicle = near and t.near_moved > t.kind.board_moved,
    }
end

local function set_going(t: { [string]: any }, by: { [string]: any })
    local was = t.going
    t.ride_s = by.ride_s
    if (by.riding and t.to ~= nil) or (t.out_on and by.in_vehicle) then
        t.going = "ride"
    elseif by.fetch ~= nil then
        t.going, t.fetch_at = "fetch", by.fetch.at
    else
        t.going = "walk"
    end
    if t.going == was then
        return
    end
    if was ~= nil then
        trip_log(t, "going to the %s: %s -> %s", if t.out_on then "destination" else "stop", was, t.going)
    end
    if was == "fetch" and t.going == "walk" and not by.in_vehicle then
        trip_log(t, "no vehicle to fetch any more, walking")
        if t.out_on then
            t.bike2 = nil
        end
    end
end

local function tell_bike(t: { [string]: any }, px: number, py: number, walk: { [string]: any }, by: { [string]: any })
    local share = by.share
    if share == nil or by.in_vehicle or t.told_bike or t.bike2 ~= nil or t.phase ~= "to_dest" or t.check_off or t.leg < #t.legs then
        return
    end
    local at, word = share.at, Calc.SHARE_NAMES[share.kind]
    local on_foot = walk_seconds(walk, px, py, t.wx, t.wy)
    local by_bike = walk_seconds(nil, px, py, at[1], at[2])
        + Transit.bike_seconds(bike_speed(), at[1], at[2], t.wx, t.wy)
    if on_foot - by_bike >= BIKE_TIP_SAVES then
        t.told_bike = true
        notice(function()
            return L("{1} {2} away. See the Bike tab.", Calc.cap(L(word)), Calc.fmt_dist(dist(px, py, at[1], at[2])))
        end)
        trip_log(t, "%s nearby: %.0f s to the destination on foot, %.0f s by bike", word, on_foot, by_bike)
    end
end

local function trip_step(t: { [string]: any }, px: number, py: number, pz: number, off: boolean)
    local p, k = t.phase, t.kind
    local before_ride = p == "to_stop" or p == "wait"
    local on_foot = t.going == "walk"
    if before_ride and not on_foot then
        t.near_n = 0
    end
    local f = observe(t, px, py)
    t.hold = f.near and (p == "wait" or (f.sure and before_ride))
    if before_ride and f.with_vehicle and (f.sure or f.ds > k.board_moved) then
        t.phase = "ride"
        t.far_n = 0
        t.on_x, t.on_y = px, py
        trip_log(t, "on board %.0f m from the stop (%.0f m from the %s)", f.ds, t.veh_d or -1, k.vehicle)
    elseif p == "to_stop" and on_foot and reached(t.bx, t.by, t.bz) then
        t.phase = "wait"
        trip_log(t, "at the stop (%.0f m, %.1f m up or down), waiting for %s", f.ds, math.abs(t.bz - pz), t.name)
    elseif p == "wait" and (off or t.going == "ride") and not f.skipped and not t.hold then
        t.phase = "to_stop"
        trip_log(t, "left the stop (%.0f m, %.1f m up or down; %s), going back to it", f.ds,
            math.abs(t.bz - pz), if off then "off the walking line" else "on a bike")
    elseif (p == "ride" or (before_ride and f.ds > k.board_moved))
        and (f.skipped or (not f.sure and f.da < k.at_stop_r and math.abs(t.az - pz) < arrive_height)) then
        t.phase, t.check_off = "to_dest", true
        t.min_alight = math.min(t.min_alight or math.huge, f.da)
        tell_here(t)
        line_draw(t, t.leg + 1, "at the stop")
        trip_log(t, "at %s, counted as off the %s (%.0f m from the stop, %.0f m from the %s)", stop_label(t.alight),
            k.vehicle, f.da, t.veh_d or -1, k.vehicle)
    elseif p == "ride" and not t.missed and passed_stop(t, f.da) then
        t.missed = true
        notice(function() return L("You missed your stop. Get off at the next one.") end)
        trip_log(t, "passed the stop (closest %.0f m, now %.0f m)", t.min_alight, f.da)
    elseif p == "ride" and f.sure and f.away and t.on_x ~= nil and dist(px, py, t.on_x, t.on_y) <= k.board_moved then
        t.phase, t.told_next = "wait", nil
        trip_log(t, "got off again before the %s left", k.vehicle)
    elseif p == "ride" and f.away then
        t.phase = "to_dest"
        line_draw(t, t.leg + 1, "off the " .. k.vehicle)
        trip_log(t, "off the %s %.0f m from the planned stop (%.0f m from the %s)", k.vehicle, f.da, t.veh_d or -1, k.vehicle)
    elseif p == "to_dest" and t.check_off then
        if f.with_vehicle and f.da > k.board_moved then
            t.phase, t.check_off = "ride", false
            t.far_n = 0
            trip_log(t, "still on the %s, %.0f m past the stop (%.0f m from the %s)", k.vehicle, f.da, t.veh_d or -1, k.vehicle)
        elseif f.away or (not f.sure and f.da > k.board_moved) then
            t.check_off = false
            trip_log(t, "off the %s confirmed (%.0f m from the %s)", k.vehicle, t.veh_d or -1, k.vehicle)
        end
    end
end

function Trip.init(host: { [string]: any })
    Transit, Calc = host.transit, host.calc
    call, emit, log, log_once, now, notice, draw_line, reached =
        host.call, host.events.emit, host.log, host.log_once, host.now, host.notice, host.draw_line, host.reached
    arrive_height, L = host.arrive_height, host.text
    safe_call = Calc.guard(call, log, "transit")
    dist = Transit.dist
    host.events.on(TRANSIT_REPLY, function(reply: any)
        if type(reply) == "table" and reply.id == request_id then
            pending_reply = reply
        end
    end)
    host.events.on(REAL_REPLY, function(reply: any)
        if type(reply) == "table" and reply.id == real_id then
            pending_real = reply
        end
    end)
end

function Trip.current(): { [string]: any }?
    return trip
end

function Trip.options(): { any }
    return options
end

function Trip.picks(): { cheap: any, easy: any, both: boolean }
    return picks
end

function Trip.refresh_now()
    next_request, next_plan = now(), now()
end

local function plan_way(j: { [string]: any }, bike: { [string]: any }?, out: boolean, max: number): { any }
    local v = bike_speed()
    local b: any = nil
    if bike ~= nil then
        local at = bike.at
        local speed = if bike.kind == "car" then car_speed() else v
        b = { kind = bike.kind, at = at, speed = speed, spot = bike.spot, paid = bike.paid,
            walk_m = if bike.kind == "own" then 0 else dist(j.px, j.py, at[1], at[2]) * Transit.WALK_DETOUR }
    end
    return Transit.plan(j.px, j.py, j.wx, j.wy, now(), Calc.walk_speed(), max, b, if out then v else nil, j.aboard)
end

-- Only queues the work: Trip.frame computes one kind per call, and the list is replaced when all are done.
local function plan_start(px: number, py: number, wx: number, wy: number, bike: { [string]: any }?, car: { [string]: any }?)
    local on = if now() - follow_at < ABOARD_GAP then aboard else nil
    if on ~= nil then
        bike, car = nil, nil
    end
    local own = if bike ~= nil and bike.kind == "own" then bike else nil
    local todo: { any } = { { base = true }, { bike = own, out = true } }
    if bike ~= nil and own == nil then
        table.insert(todo, { bike = bike, out = false })
        table.insert(todo, { bike = bike, out = true })
    end
    if car ~= nil then
        table.insert(todo, { bike = car, out = false })
    end
    job = { px = px, py = py, wx = wx, wy = wy, todo = todo, rented = {}, aboard = on, own = own }
end

function Trip.busy(): boolean
    return job ~= nil
end

function Trip.frame()
    local j = job
    if j == nil then
        return
    end
    local way = table.remove(j.todo, 1)
    if way.base then
        j.base = plan_way(j, j.own, false, MAX_OPTIONS)
        if j.aboard ~= nil and #j.base == 0 then
            j.aboard = nil
            table.insert(j.todo, 1, way)
        end
    else
        for _, op in plan_way(j, way.bike, way.out, math.huge) do
            table.insert(j.rented, op)
        end
    end
    if #j.todo > 0 then
        return
    end
    job = nil
    local same_dest = dist(j.wx, j.wy, picks_wx, picks_wy) <= Calc.TARGET_MOVED
    picks = Transit.add_bike(j.base, j.rented, MAX_OPTIONS, if same_dest then picks else nil)
    picks_wx, picks_wy = j.wx, j.wy
    options = j.base
end

-- On a vehicle of another line: tell the player once. The plan is not changed for them.
local function check_wrong(t: { [string]: any })
    local on = aboard
    if (t.phase ~= "to_stop" and t.phase ~= "wait") or t.going ~= "walk" or on == nil or on.line == t.line then
        t.wrong = nil
    elseif t.wrong ~= on.line then
        t.wrong = on.line
        local name = Transit.lines[on.line].label
        if name ~= t.label then
            notice(function() return L("You are on {1}, not {2}. To change your route, choose again in the app.", L(name), L(t.label)) end)
        end
        trip_log(t, "on board %s instead (%s, planned %s)", name, Transit.lines[on.line].key, Transit.lines[t.line].key)
    end
end

-- Call every frame. show = a page with transit plans is open.
function Trip.tick(px: number, py: number, wx: number, wy: number, show: boolean, bike: { [string]: any }?,
    driving: boolean?, car: { [string]: any }?)
    local clock = now()
    last_x, last_y = px, py
    local real = pending_real
    if real ~= nil then
        pending_real = nil
        local gone, new = Transit.check(real)
        for _, model in new do
            log("real vehicles of model " .. model .. " can be listed: checked from now on")
        end
        for _, g in gone do
            log(string.format("no real %s at the record of %s at (%.1f, %.1f), %.0f m from the player, nearest one %.1f m off: not counted",
                Transit.lines[g.line].kind.vehicle, Transit.lines[g.line].name, g.veh.x, g.veh.y, dist(g.veh.x, g.veh.y, px, py), g.d))
        end
    end
    local r = pending_reply
    local t = trip
    if r ~= nil then
        pending_reply = nil
        local ok, why = Transit.update(r, clock)
        if not ok then
            log_once("transit live data unavailable: " .. tostring(why))
        else
            local ped = call("PLAYER::PLAYER_PED_ID", "->h")
            local x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", ped, true)
            if type(x) == "number" and type(y) == "number" and type(z) == "number" then
                local models = Transit.check_request(x, y, clock)
                if models ~= nil then
                    real_id += 1
                    emit(REAL_REQUEST, { id = real_id, models = models })
                end
                if t ~= nil and watching(t) and r.routes[Transit.lines[t.line].key] ~= nil then
                    watch_vehicle(t, x, y, z)
                end
                watch_aboard(x, y, z, driving == true, on_board())
                if t ~= nil then
                    check_wrong(t)
                end
            end
        end
    end
    local riding = t ~= nil and watching(t)
    local bike_now = if bike == nil then "none" elseif bike.spot then "spot" else "seen"
    if show and bike_now ~= bike_was then
        bike_was, next_request, next_plan = bike_now, clock, clock
    end
    if (riding or show) and clock >= next_request then
        next_request = clock + (if riding then TRIP_REFRESH else OPTIONS_REFRESH)
        request_id += 1
        emit(TRANSIT_REQUEST, { id = request_id, routes = Transit.ROUTES_ARG })
    end
    local unsure = t ~= nil and t.phase == "ride" and (aboard == nil or clock - follow_at >= ABOARD_GAP)
    if show and clock >= next_plan and not unsure then
        next_plan = clock + OPTIONS_REFRESH
        plan_start(px, py, wx, wy, bike, car)
    end
end

-- Call every 0.5 s, after Walk.tick. Returns the current trip; t.to = where the walking line should go
-- (nil = the waypoint).
function Trip.step(wx: number, wy: number, px: number, py: number, pz: number,
    walk: { [string]: any }, by: { [string]: any }): { [string]: any }?
    local tp = trip
    if tp ~= nil and (wx ~= tp.wx or wy ~= tp.wy) then
        local moved = dist(wx, wy, tp.wx, tp.wy)
        local last = Transit.stops[tp.legs[#tp.legs].alight]
        local d0 = dist(last.walk_x, last.walk_y, tp.wx, tp.wy)
        local d1 = dist(last.walk_x, last.walk_y, wx, wy)
        if d1 <= d0 + DEST_SLACK then
            if moved > Calc.TARGET_MOVED then
                trip_log(tp, "the destination moved %.0f m to (%.1f, %.1f), %.0f m from the stop: trip kept", moved, wx, wy, d1)
            end
            tp.wx, tp.wy = wx, wy
            local b = tp.bike2
            if b ~= nil then
                tp.bike2_s = Transit.bike_seconds(bike_speed(), b.at[1], b.at[2], wx, wy, nil, tp.legs[#tp.legs].alight)
            else
                tp.walk2_m, tp.bike2_s = Transit.walk_m(tp.legs[#tp.legs].alight, wx, wy), 0
            end
        else
            log(string.format("%s trip cancelled: the destination changed (moved %.0f m to (%.1f, %.1f))",
                tp.kind.vehicle, moved, wx, wy))
            trip, tp = nil, nil
            line_stop("the destination changed")
        end
    end
    if tp == nil then
        return nil
    end
    set_going(tp, by)
    trip_step(tp, px, py, pz, walk.off)
    if tp.phase == "to_dest" and not tp.check_off and tp.leg < #tp.legs then
        set_leg(tp, tp.leg + 1)
        trip_log(tp, "now leg %d of %d, %s from stop %d (%s)", tp.leg, #tp.legs, tp.name, tp.board, stop_label(tp.board))
        line_draw(tp, tp.leg, "the game draws its own")
    end
    set_walk_target(tp)
    tell_bike(tp, px, py, walk, by)
    line_watch(tp, px, py)
    local rem, bus, at = trip_remaining(tp, px, py, walk)
    if at and not tp.at_stop and tp.phase == "wait" then
        local d, v = Transit.nearest_vehicle(tp.line, tp.bx, tp.by, tp.bz, SAME_LEVEL)
        if v ~= nil then
            trip_log(tp, "%s is at the stop: segment %d (stop is %d), at (%.1f, %.1f), %.0f m from the boarding point", tp.name, v.seg, tp.bseg, v.x, v.y, d)
        end
    end
    tp.rem, tp.bus, tp.at_stop = rem, bus, at
    if tp.phase == "ride" then
        tp.out_on = nil
        local _, n = ride_left(tp, px, py)
        tp.stops_left = n
        if n == 1 and not tp.told_next and not tp.missed then
            tp.told_next = true
            notice(function() return L("Get off at the next stop") end)
        end
        local veh = my_vehicle(tp)
        local here = dist(tp.ax, tp.ay, px, py) < tp.kind.at_stop_m
        if veh ~= nil then
            here = Transit.at_stop(tp.line, veh, tp.aseg)
        end
        if here and not tp.missed then
            tell_here(tp)
        end
    end
    return tp
end

-- Which vehicle to fetch now. A rental spot stands in for the vehicle until a real one is in sight.
function Trip.bike_target(share: { [string]: any }?, px: number, py: number, car: { [string]: any }?): ({ [string]: any }?, boolean)
    local t = trip
    if t ~= nil and t.bike2 ~= nil and not t.out_on and t.phase == "to_dest" and t.leg == #t.legs then
        local at = t.bike2.at
        if dist(px, py, at[1], at[2]) > OUT_MAX then
            t.bike2 = nil
            return share, false
        end
        t.out_on, t.bike, t.going = true, t.bike2, "fetch"
        if share ~= nil and dist(px, py, share.at[1], share.at[2]) < dist(px, py, at[1], at[2]) then
            t.bike = { kind = share.kind, at = share.at, paid = share.paid }
        end
        t.fetch_at = t.bike.at
        trip_log(t, "off the last ride, going to the %s%s", t.bike.kind, if t.bike.spot then " spot" else "")
        return t.bike, true
    end
    local b = if t ~= nil and t.going == "fetch" then t.bike else nil
    if b ~= nil and b.kind == "car" then
        return car, false
    elseif t == nil or b == nil or not b.spot then
        return share, false
    end
    local left = dist(px, py, b.at[1], b.at[2])
    if share ~= nil and (left <= Calc.SPOT_SEEN or dist(px, py, share.at[1], share.at[2]) < left) then
        t.bike = { kind = share.kind, at = share.at, paid = share.paid }
        trip_log(t, "a real %s is in sight, going there instead of the spot %.0f m away", share.kind, left)
        return share, true
    end
    return if left > Calc.SPOT_SEEN then b else nil, false
end

-- Starts plan number k. wx, wy = the waypoint.
function Trip.start(k: number, wx: number, wy: number): boolean
    local op = options[k]
    if op == nil then
        return false
    end
    local t: { [string]: any } = { legs = op.legs, wx = wx, wy = wy, walk2_m = op.walk2_m, bike = op.bike,
        bike2 = op.bike2, bike2_s = op.bike2_s }
    set_leg(t, 1)
    trip = t
    trip_log(t, "%s from stop %d (%s) to stop %d (%s), %d stops, %.0f s planned%s", t.name, t.board, stop_label(t.board), t.alight, stop_label(t.alight), t.nstops, op.total_s,
        if op.aboard then " (already on board)" elseif op.live then "" else " (no live data)")
    for i = 2, #op.legs do
        local leg = op.legs[i]
        log(string.format("then leg %d: %s from stop %d (%s) to stop %d (%s), %.0f m walk, %.0f s wait", i, leg.label,
            leg.board, stop_label(leg.board), leg.alight, stop_label(leg.alight), leg.walk_m, leg.wait_s))
    end
    local from: number? = nil
    if op.aboard then
        t.phase, t.going = "ride", "walk"
        set_walk_target(t)
        t.line_route = line_build(t, 1)
        if t.line_route ~= nil and t.line_route.first == 1 then
            local _, k = line_left(t.line_route, 1, last_x, last_y)
            from = k
        end
    end
    line_draw(t, 1, "the game draws its own", from)
    return true
end

function Trip.stop(why: string, msg: string?)
    local t = trip
    trip = nil
    line_stop(why)
    if t ~= nil and msg ~= nil then
        log(t.kind.vehicle .. " " .. msg)
    end
end

return Trip
