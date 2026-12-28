--!strict
-- Plans a walking route.
--
-- 1. Describe both ends in the same way: on the ground, indoors, or no walkable ground.
-- 2. List the candidates: with an elevator, without one, along the road as a last resort.
-- 3. Each candidate is a list of legs, carried out in order; the best result wins.
--    walk = game pathfinding, ride = elevator, line = straight, road = points of a road route,
--    pave = pavement network, plan = plan again from here with the same rules.
-- Then the chosen route is smoothed.
--
-- _FIND_CLOSEST_NAVMESH_POINT does not see floors inside buildings, but NAVMESH_REQUEST_PATH can walk there. So a
-- point that does not snap is a hint, not a failure.

local Geo = require("lmaps_walk_geo")
local Path = require("lmaps_walk_path")
local STATION_PLATFORMS = require("lmaps_walk_stations")
local dist2, dist3, together, lerp, feet = Geo.dist2, Geo.dist3, Geo.together, Geo.lerp, Geo.feet
local poly_len, push_point, append_points = Geo.poly_len, Geo.push_point, Geo.append_points
local LEVEL_DZ, ELEV_PED_Z = Geo.LEVEL_DZ, Geo.PED_Z
local snap_navmesh, snap_either, area_loaded = Path.snap_navmesh, Path.snap_either, Path.area_loaded
local path_new, road_new = Path.path_new, Path.road_new
local NAV_CLOSE = Path.NAV_CLOSE

local Plan = {}

-- A waypoint this close to a station means its platform; the height of a waypoint is not reliable.
local STATION_RADIUS = 15.0
local STOP_ON_PLATFORM = 1.0
local STATION_SNAP = 10.0
local UPPER_SNAP = 15.0
local UPPER_DZ = 4.0
local ELEV_SNAP = 3.0
local ELEV_SNAP_DZ = 1.5
local ELEV_DEST_R = 30.0
local ELEV_START_R = 40.0
local ELEV_NEAR_MISS = 10.0

-- Metres. One path request only searches a limited area (about 150 m in the city), so longer walks
-- are split.
local NAV_LEG = 90.0
-- A road route longer than this many times the straight line (one-way streets) is not used.
local SIM_DETOUR = 1.5
local VIA_TRIM = 15.0
-- If a point cannot be reached, step back towards the start by this much and try again.
local REACH_STEP = 20.0
local REACH_TRIES = 3
local NAV_SKIP = 140.0
-- Far destinations: this much on foot, then along the road until the player gets closer.
local WALK_PART = 200.0
local MAX_ROUTE_POINTS = 450
local ROAD_REACH = 140.0
local PAVE_JOIN = 5.0
local PAVE_TRIES = 2
local PAVE_POINTS = 380
-- Gaps in the pavement network up to this long are checked with the game's pathfinding.
local GAP_WALK = 140.0
local GAP_ROAD = 40.0
local GAP_DETOUR = 2.5
local GAP_SEGS = 4
local GAP_MAX = 12
local NAV_MAX_SEGMENTS = 12
local SMOOTH_SPAN = 30.0
local SMOOTH_MIN = 1.5
local SMOOTH_MAX = 4
local SMOOTH_GAIN = 0.5
local ROUND_CUT = 5.0
-- Curves stay this close to the corner, because paths often run right along a wall.
local ROUND_OFF = 1.0

type Pt = { number }
type Tab = { [string]: any }
type Request = {
    x: number, y: number, z: number,
    from: Pt,
    quiet: boolean?,
    to_stop: boolean?,
    z_ok: boolean?,
}
type Dest = { name: string? }
-- One end of the route. kind = "ground" / "indoors" / nil (no walkable ground); pt = where the route starts or ends;
-- z_ok = the height can be trusted; door = elevator door on that floor.
type End = { kind: string?, pt: Pt?, final: Pt, z_ok: boolean, door: any?, name: string?, why: string? }
type Route = {
    pts: { Pt },
    walk_n: number,
    kind: string,
    mode: string,
    legs: number,
    requests: number,
    len: number,
    walk_len: number,
    dest: Pt,
    end_3d: boolean,
    handoff: Pt?,
    lift: Tab?,
    lifts: { Tab },
    joints: { number },
}

local H: any = nil
local job: Tab? = nil
local w: Tab? = nil
local Elev: any = nil
local Pave: any = nil

local function call(...: any): ...any
    return H.call(...)
end

local function log(msg: string)
    H.log(msg)
end

local function navmesh_loaded(p: Pt, t: Pt): boolean
    return area_loaded(p, t) == true and area_loaded(t, t) == true
end

local function load_module(label: string, get: () -> any): any
    local ok, m = pcall(get)
    if not ok then
        log(label .. " module not loaded: " .. tostring(m))
    end
    return ok and m
end

local function elev_module(): any
    if Elev == nil then
        Elev = load_module("elevator", function()
            return require("lmaps_elevator")
        end)
    end
    return Elev
end

local function pave_load(what: string): boolean
    if Pave == nil then
        Pave = load_module("pavement", function()
            return require("lmaps_pavement")
        end)
    end
    if not Pave then
        return false
    end
    local ok, ready = pcall(Pave[what])
    if not ok then
        Pave = false
        log("pavement data not loaded: " .. tostring(ready))
    end
    return ok and ready == true
end

local function pave_ready(): boolean
    return pave_load("load")
end

local function station_platform(x: number, y: number, radius: number): (string?, Pt?)
    local at: Pt = { x, y }
    local best, name, pos = radius, nil, nil
    for _, e in STATION_PLATFORMS do
        local d = dist2(e.p, at)
        if d < best then
            best, name, pos = d, e.n, e.p
        end
    end
    return name, pos
end

local function foot_len(pts: { Pt }, lifts: { Tab }): number
    local len = 0.0
    for i = 2, #pts do
        len += dist3(pts[i - 1], pts[i])
    end
    for _, lift in lifts do
        len -= dist3(lift.enter_pt, lift.exit_pt)
    end
    return len
end

local function reaches(pts: { Pt }, dest: Pt): boolean
    return together(pts[#pts], dest, NAV_CLOSE)
end

local function line_vias(a: Pt, b: Pt, z: number): ({ Pt }?, string?)
    local legs = math.ceil(dist2(a, b) / NAV_LEG)
    local vias: { Pt } = {}
    for k = 1, legs - 1 do
        local p = lerp(a, b, k / legs)
        local via = snap_navmesh(p[1], p[2], z)
        if via == nil then
            local prev = vias[#vias] or a
            if dist2(lerp(a, b, (k + 1) / legs), prev) > NAV_SKIP then
                return nil, string.format("no navmesh near via point %d of %d", k, legs - 1)
            end
            log(string.format("no navmesh near via point %d of %d, left out", k, legs - 1))
        else
            table.insert(vias, via)
        end
    end
    return vias, nil
end

local function via_legs(legs: { any }, vias: { Pt })
    for _, p in vias do
        table.insert(legs, { kind = "walk", to = p, via = true })
    end
end

local function await(t: Tab, done: (string) -> ())
    t.done = done;
    (w :: Tab).task = t
end

local LOWEST = -1e6
local function door_toward(el: any, lim_z: number, below: boolean, z: number): any
    local best, bd = nil, math.huge
    for _, d in el.doors do
        if (below and d.z < lim_z - LEVEL_DZ) or (not below and d.z > lim_z + LEVEL_DZ) then
            if math.abs(d.z - z) < bd then
                best, bd = d, math.abs(d.z - z)
            end
        end
    end
    return best
end

local function doors_near(x: number, y: number, gz: number, r: number, n: number): { any }
    if not elev_module() then
        return {}
    end
    return Elev.near(x, y, gz, r, n)
end

local function door_by(x: number, y: number, z: number): any
    local hit = doors_near(x, y, z - ELEV_PED_Z, ELEV_DEST_R, 1)[1]
    return if hit ~= nil then hit.door else nil
end

local function end_at_door(d: Tab, door: any)
    d.kind, d.door, d.z_ok = "indoors", door, true
    d.pt, d.final = { door.x, door.y, door.z }, { door.x, door.y, door.z }
end

local function dest_end(req: Request): End
    local x, y, z, from = req.x, req.y, req.z, req.from
    local pz = from[3]
    local quiet = req.quiet
    local d: Tab = { final = { x, y, if z ~= 0 then z else pz }, z_ok = false }
    local plat: Pt? = nil
    if not req.z_ok then
        d.name, plat = station_platform(x, y, if req.to_stop then STOP_ON_PLATFORM else STATION_RADIUS)
    end
    if plat ~= nil then
        d.pt = snap_navmesh(plat[1], plat[2], plat[3], STATION_SNAP)
        d.final = d.pt or { plat[1], plat[2], plat[3] }
        d.z_ok = true
        if not quiet then
            log(string.format("destination: %s platform (z %.1f)%s", d.name :: string, d.final[3],
                if d.pt == nil then ", not loaded yet" else ""))
        end
    elseif (not req.to_stop or req.z_ok) and z ~= 0 and math.abs(z - pz) > LEVEL_DZ then
        local up = snap_navmesh(x, y, z, UPPER_SNAP)
        local door: any = nil
        if up ~= nil and math.abs(up[3] - z) < UPPER_DZ then
            d.pt, d.final, d.z_ok = up, { up[1], up[2], up[3] }, true
        else
            door = door_by(x, y, z)
            if door ~= nil then
                end_at_door(d, door)
            end
        end
        if not quiet then
            log(string.format("destination height: waypoint z %.1f, player z %.1f, %s", z, pz,
                if door ~= nil then string.format("no walkable ground on that level; ends at the door of elevator %s "
                    .. "(z %.1f, %.0f m from the waypoint)", door.elevator.key, door.z,
                    dist2({ door.x, door.y }, { x, y }))
                elseif up == nil then "no walkable ground near the waypoint height"
                elseif d.z_ok then string.format("ends on that level (z %.1f, %.0f m from the waypoint)", up[3],
                    dist2(up, { x, y }))
                else string.format("nearest walkable ground is at z %.1f, using the player's level", up[3])))
        end
    end
    if d.pt == nil and plat == nil then
        d.pt = snap_either(x, y, pz, z)
    end
    if d.pt == nil and plat == nil and not req.to_stop and z ~= 0 and math.abs(z - pz) <= LEVEL_DZ then
        local door = door_by(x, y, z)
        if door ~= nil and door_toward(door.elevator, door.z, true, door.z) ~= nil then
            end_at_door(d, door)
            if not quiet then
                log(string.format("destination: no walkable ground near the waypoint (z %.1f, player z %.1f); ends at the "
                    .. "door of elevator %s (z %.1f, %.0f m from the waypoint)", z, pz, door.elevator.key, door.z,
                    dist2({ door.x, door.y }, { x, y })))
            end
        end
    end
    if d.kind == nil and d.pt ~= nil then
        d.kind = "ground"
    end
    return d :: any
end

-- Doors are snapped to the navmesh; indoors that fails, and the door itself is used.
local function make_lift(el: any, e: any, x: any): Tab
    local function ground(dd: any): (Pt, string, boolean)
        local g = snap_navmesh(dd.x, dd.y, dd.z, ELEV_SNAP)
        if g ~= nil and math.abs(g[3] - dd.z) <= ELEV_SNAP_DZ then
            local fx, fy = Elev.facing(dd)
            return g, string.format("%.1f m off, side %+.1f", dist2(g, { dd.x, dd.y }),
                (g[1] - dd.x) * fx + (g[2] - dd.y) * fy), true
        end
        return { dd.x, dd.y, dd.z }, (if g == nil then "nothing to snap to" else string.format("snapped to z %.1f", g[3]))
            .. ", the door itself", false
    end
    local a, ia, sa = ground(e)
    local b, ib, sb = ground(x)
    if sa ~= sb and math.abs(e.heading - x.heading) < 1 then
        if sa then
            b, ib = { x.x + a[1] - e.x, x.y + a[2] - e.y, x.z }, "outside the door like the entry (nothing to snap to there)"
        else
            a, ia = { e.x + b[1] - x.x, e.y + b[2] - x.y, e.z }, "outside the door like the exit (nothing to snap to there)"
        end
    end
    local up = x.z > e.z
    return { key = el.key, id = el.id, up = up, stop = Elev.stop_of(el, x), enter = e, exit = x, enter_pt = a, exit_pt = b,
        secs = Elev.trip_seconds(math.abs(x.z - e.z)),
        way = string.format("%s from z %.1f to z %.1f (floor %d -> %d)", if up then "up" else "down", e.z, x.z, e.floor, x.floor),
        doors = string.format("entry %s; exit %s", ia, ib) }
end

local function lift_plan(from: Pt, target: Pt): Tab?
    if not elev_module() then
        return nil
    end
    local plan, why = Elev.pick(feet(from), target)
    if plan == nil then
        log("no elevator: " .. tostring(why))
        return nil
    end
    local lift = make_lift(plan.elevator, plan.enter, plan.exit)
    if not navmesh_loaded(from, lift.enter_pt) then
        log(string.format("elevator %s not used: navmesh not loaded on the way to it", lift.key))
        return nil
    end
    log(string.format("elevator %s: %s, %.0f m to it, %.0f m after it (straight); %s", lift.key, lift.way, plan.walk_in,
        plan.walk_out, lift.doors))
    return lift
end

local function start_end(req: Request): End
    local from = req.from
    local function e(kind: string?, why: string, door: any?): End
        return { kind = kind, pt = from, final = from, z_ok = true, door = door, why = why }
    end
    if snap_navmesh(from[1], from[2], from[3]) ~= nil then
        return e("ground", "")
    end
    local _, h = Path.safe("INTERIOR::GET_INTERIOR_FROM_ENTITY", "h->i32", Path.ped())
    if type(h) == "number" and h ~= 0 then
        return e("indoors", "inside interior " .. tostring(h))
    end
    local hits = doors_near(from[1], from[2], from[3] - ELEV_PED_Z, ELEV_START_R, 1)
    if #hits > 0 then
        return e("indoors", string.format("elevator %s %.0f m away on this level", hits[1].elevator.key, hits[1].dist),
            hits[1].door)
    end
    return e(nil, "")
end

-- Close and on the same level: one path request is enough. Distance alone is not, as platforms can be
-- stacked.
local function near_level(a: Pt, b: Pt): boolean
    return together(a, b, NAV_LEG)
end

local function lifts_both_ends(from: Pt, s_in: boolean, D: End, lt: Pt): (Tab?, Tab?)
    if not elev_module() then
        return nil, nil
    end
    local first: Tab?, last: Tab? = nil, nil
    local d_in = D.kind == "indoors"
    local top = if d_in then D.door else nil
    local g = if top ~= nil then (door_toward(top.elevator, top.z, true, LOWEST) or top).z else lt[3]
    if s_in then
        for _, h in doors_near(from[1], from[2], from[3] - ELEV_PED_Z, ELEV_START_R, 3) do
            local x = door_toward(h.elevator, h.door.z, true, g)
            if x ~= nil then
                first = make_lift(h.elevator, h.door, x)
                break
            end
        end
    end
    if top ~= nil then
        local e = door_toward(top.elevator, top.z, true, if first then first.exit.z else from[3] - ELEV_PED_Z)
        if e ~= nil then
            last = make_lift(top.elevator, e, top)
        end
    end
    if last == nil and top ~= nil then
        first = nil
    end
    local function report(which: string, lf: Tab?)
        if lf ~= nil then
            log(string.format("elevators at both ends: %s %s %s; %s", which, lf.key, lf.way, lf.doors))
        end
    end
    report("first", first)
    report("last", last)
    return first, last
end

local function candidates(req: Request, S: End, D: End): { Tab }
    local from = req.from
    local list: { Tab } = {}
    local t: Pt? = D.pt
    local ok = S.kind ~= nil
    local s_in, d_in = S.kind == "indoors", D.kind == "indoors"
    if s_in and not req.quiet then
        log("start: no walkable ground found under the player, but " .. tostring(S.why) .. "; planning on foot anyway")
    end
    local far = true
    if t ~= nil then
        far = not ok or not navmesh_loaded(from, if d_in then { t[1], t[2], from[3] } else t)
    end
    local lt: Pt = t or D.final
    local first: Tab? = nil
    local rise = lt[3] - (from[3] - ELEV_PED_Z)
    if ok and (not far or s_in or rise < 0) and math.abs(rise) > LEVEL_DZ then
        first = lift_plan(from, lt)
    end
    local direct = first ~= nil
    local last: Tab? = nil
    if ok and not direct then
        first, last = lifts_both_ends(from, s_in, D, lt)
    end
    if first ~= nil or last ~= nil then
        table.insert(list, { kind = "lift", first = first, last = last, lift = first or last, target = t, final = D.final,
            end_3d = D.z_ok, can_reach = true })
    end
    if d_in then
        local below = snap_either(req.x, req.y, from[3], req.z)
        table.insert(list, { kind = "plain", target = below, final = { req.x, req.y, if req.z ~= 0 then req.z else from[3] },
            end_3d = false, far = not ok or below == nil or not navmesh_loaded(from, below :: Pt), can_reach = false })
    else
        if ok and not far and not s_in and t ~= nil and dist2(from, t) <= NAV_LEG and not near_level(feet(from), t) and pave_ready() then
            table.insert(list, { kind = "plain", direct = true, target = t, final = D.final, end_3d = D.z_ok, far = false,
                can_reach = true })
        end
        table.insert(list, { kind = "plain", target = t, final = D.final, end_3d = D.z_ok, far = far, can_reach = true })
    end
    if s_in then
        table.insert(list, { kind = "plain", target = t, final = D.final, end_3d = false, far = true, can_reach = false,
            last_resort = true })
    end
    return list
end

local start_next: () -> ()

-- Elevator routes are compared at 90% of their length, so that they are chosen a little more often.
local LIFT_BIAS = 0.9

local function compare_len(r: Tab): number
    return if r.lift ~= nil then r.foot * LIFT_BIAS else r.foot
end

local function cannot_lose(best: Tab, nxt: Tab): boolean
    if best.lift == nil or not best.reach or nxt.target == nil then
        return false
    end
    local straight = dist2((job :: Tab).from, nxt.target)
    if compare_len(best) >= straight - NAV_CLOSE then
        return false
    end
    log(string.format("elevator route: %.0f m on foot (counted as %.0f m), the straight line is already %.0f m: not compared",
        best.foot, compare_len(best), straight))
    return true
end

local function cand_next(why: string?, note: string?)
    local j = job :: Tab
    local best, nxt = j.best, j.cands[j.ci + 1]
    w = nil
    if nxt ~= nil and (nxt.can_reach or best == nil or not best.reach) and (best == nil or not cannot_lose(best, nxt)) then
        if j.cands[j.ci].kind == "lift" and note ~= nil then
            log(note)
        end
        start_next()
    elseif best ~= nil then
        if why ~= nil then
            log(string.format("the route without the elevator failed (%s), using %s", why,
                if best.lift ~= nil then "the elevator route" else "the direct path"))
        end
        j.result = { ok = true, route = best }
    else
        j.result = { ok = false, why = why }
    end
end

local function cand_fail(why: string)
    local j = job :: Tab
    j.last_target = (w :: Tab).target
    cand_next(why, "elevator route failed (" .. why .. "), using the stairs instead")
end

-- Reaching the destination comes first, then the shorter walk.
local function better(a: Tab, b: Tab): boolean
    if (a.last == true) ~= (b.last == true) then
        return b.last == true
    end
    return (a.reach and not b.reach) or (a.reach == b.reach and compare_len(a) < compare_len(b))
end

local function cand_done()
    local j = job :: Tab
    local wc = w :: Tab
    local c = j.cands[j.ci]
    local pts = wc.pts
    local walk_n = wc.walk_n or #pts
    local kind = if wc.road_only then "road" elseif wc.hybrid then "hybrid" else "walk"
    local dest = wc.end_dest or wc.dest
    local lifts: { Tab } = {}
    for _, lf in { c.first, c.last } do
        table.insert(lifts, lf)
    end
    local r: Tab = { pts = pts, walk_n = walk_n, kind = kind, mode = wc.mode, legs = wc.walk_legs, direct = c.direct,
        len = poly_len(pts, #pts), walk_len = poly_len(pts, walk_n), dest = dest,
        end_3d = (kind == "walk" and not wc.loose_end) or c.end_3d == true, lift = c.lift, lifts = lifts,
        handoff = if kind == "road" then pts[1] elseif kind == "hybrid" then pts[walk_n] else wc.pave_hand,
        joints = wc.joints,
        foot = foot_len(pts, lifts), reach = c.can_reach and kind == "walk" and reaches(pts, dest),
        last = c.last_resort or (wc.road_only == true and j.S.kind == "indoors") }
    local prev = j.best
    if prev ~= nil then
        local lr, nr = if prev.lift ~= nil then prev else r, if prev.lift ~= nil then r else prev
        local keep_prev = better(prev, r)
        if lr.lift ~= nil and nr.lift == nil then
            log(string.format("compare: with elevator %s %.0f m (counted as %.0f m)%s, without %.0f m%s -> %s", lr.lift.key,
                lr.foot, compare_len(lr), if lr.reach then "" else " (ends short)", nr.foot, if nr.reach then "" else " (ends short)",
                if (keep_prev and prev == lr) or (not keep_prev and r == lr) then "elevator" else "no elevator"))
        end
        if lr.lift == nil and prev.direct then
            log(string.format("compare: direct path to the other level %.0f m, by the pavement %.0f m%s -> %s", prev.foot, r.foot,
                if r.reach then "" else " (ends short)", if keep_prev then "direct" else "pavement"))
        end
        if not keep_prev then
            j.best = r
        end
    else
        j.best = r
    end
    cand_next(nil, string.format("elevator route: %.0f m on foot; now planning the route without it to compare", r.foot))
end

local start_leg: (L: Tab) -> ()
local plan_from: (c: Tab) -> ()

local advance: () -> ()

local function next_leg()
    (w :: Tab).leg += 1
    advance()
end

function advance()
    local wc = w :: Tab
    while true do
        local L = wc.legs[wc.leg]
        if L == nil then
            cand_done()
            return
        end
        if L.kind == "walk" then
            wc.from, wc.target, wc.reach_try = wc.pts[#wc.pts], L.to, 0
            start_leg(L)
            return
        elseif L.kind == "plan" then
            wc.prefix_legs = wc.walk_legs
            wc.after = table.move(wc.legs, wc.leg + 1, #wc.legs, 1, {})
            plan_from(L)
            return
        elseif L.kind == "ride" then
            table.insert(wc.pts, table.clone(L.to))
            L.lift.exit_i = #wc.pts
        elseif L.kind == "line" then
            push_point(wc.pts, L.to, 1.0)
        elseif L.kind == "road" then
            wc.walk_n = #wc.pts
            for _, p in L.pts do
                push_point(wc.pts, p, 0.5)
            end
            local same: number
            wc.pts, wc.walk_n, same = Geo.thin_points(wc.pts, wc.walk_n, MAX_ROUTE_POINTS)
            for i = #wc.joints, 1, -1 do
                if wc.joints[i] > same then
                    table.remove(wc.joints, i)
                end
            end
        elseif L.kind == "pave" then
            local keep = #wc.pts
            append_points(wc.pts, L.pts, #L.pts)
            wc.pts = Geo.thin_points(wc.pts, keep, math.max(PAVE_POINTS, keep + 20))
        end
        wc.leg += 1
    end
end

local function run_legs(legs: { any }, walks: number, mode: string)
    local wc = w :: Tab
    table.move(wc.after or {}, 1, #(wc.after or {}), #legs + 1, legs)
    wc.legs, wc.leg, wc.walk_legs = legs, 1, walks + (wc.prefix_legs or 0)
    if wc.prefix_legs == nil then
        wc.mode = mode
    end
    advance()
end

local function set_legs(vias: { Pt }, mode: string)
    local wc = w :: Tab
    local legs: { any } = {}
    via_legs(legs, vias)
    table.insert(legs, { kind = "walk", to = wc.dest, miss = if wc.exact_end and wc.tail == nil then "door" else nil, door = wc.exact_door })
    if wc.tail ~= nil then
        table.insert(legs, { kind = "road", pts = wc.tail })
    end
    run_legs(legs, #vias + 1, mode)
end

local function straight_goals(why: string)
    local wc = w :: Tab
    local vias, err = line_vias(wc.from, wc.dest, wc.from[3])
    if vias == nil then
        cand_fail(err or "no navmesh near a via point")
        return
    end
    log("walking route: via points on the straight line (" .. why .. ")")
    set_legs(vias, "straight")
end

local function goals_on_road(samples: { Pt }, cum: { number }, last_k: number)
    local wc = w :: Tab
    local from = wc.from
    local lead: Pt? = wc.lead
    local road, straight = cum[last_k], dist2(from, wc.dest)
    local walk_len = road + (if lead then dist2(from, lead) else 0)
    if walk_len > straight * SIM_DETOUR then
        straight_goals(string.format("road route %.0f m vs straight %.0f m, a detour", walk_len, straight))
        return
    end
    local legs = math.ceil(road / NAV_LEG)
    local vias: { Pt } = {}
    if lead then
        table.insert(vias, lead)
    end
    local k = 1
    for j = 1, legs - 1 do
        while k < last_k and cum[k] < road * j / legs do
            k += 1
        end
        local p = samples[k]
        local via = snap_navmesh(p[1], p[2], from[3])
        if via == nil then
            straight_goals(string.format("no navmesh near road via point %d", j))
            return
        end
        table.insert(vias, via)
    end
    log(string.format("walking route: via points on the road route (%.0f m road, %.0f m straight, %d legs)", road,
        straight, legs))
    set_legs(vias, "road")
end

local function road_rest(samples: { Pt }, first: number, final: Pt): { Pt }
    local pts: { Pt } = table.move(samples, first, #samples, 1, {})
    if dist2(samples[#samples], final) > 5 then
        table.insert(pts, final)
    end
    return pts
end

local function road_only(samples: { Pt }, why: string)
    local wc = w :: Tab
    log("walking route: " .. why .. ", following the road route from here")
    if wc.prefix_legs ~= nil then
        wc.hybrid = true
    else
        wc.road_only = true
    end
    run_legs({ { kind = "road", pts = road_rest(samples, 1, wc.final) } }, 0, "road only")
end

local function hybrid_goals(samples: { Pt }, cum: { number })
    local wc = w :: Tab
    local from = wc.from
    if not wc.from_ok then
        road_only(samples, "no walkable ground near the player")
        return
    end
    local d0 = dist2(samples[1], from)
    wc.lead = nil
    if d0 > 40 then
        if d0 > ROAD_REACH then
            cand_fail(string.format("the road route starts %.0f m away", d0))
            return
        end
        local p = samples[1]
        local lead = snap_either(p[1], p[2], from[3], p[3])
        if lead == nil then
            cand_fail(string.format("no navmesh at the start of the road route (%.0f m away)", d0))
            return
        end
        wc.lead = lead
        log(string.format("walking route: the road route starts %.0f m away, walk there first", d0))
    end
    local k = #samples
    while k > 1 and cum[k] > WALK_PART do
        k -= 1
    end
    local hand: Pt? = nil
    while k > 1 do
        local p = samples[k]
        local s = snap_either(p[1], p[2], from[3], p[3])
        if s ~= nil and navmesh_loaded(from, s) then
            hand = s
            break
        end
        k -= 1
    end
    if hand == nil then
        road_only(samples, string.format("no loaded navmesh along the first %.0f m of the road", WALK_PART))
        return
    end
    wc.tail = road_rest(samples, k + 1, wc.final)
    wc.dest, wc.target = hand, hand
    log(string.format("walking route: walk %.0f m (road) to the hand-over point, then %.0f m on the road route",
        cum[k], cum[#cum] - cum[k] + dist2(samples[#samples], wc.final)))
    goals_on_road(samples, cum, k)
end

local function road_goals(r: string, t: Tab)
    local wc = w :: Tab
    if r == "timeout" then
        if wc.hybrid then
            cand_fail("the road route to the far destination timed out")
        else
            straight_goals("simulated route timed out")
        end
        return
    end
    local samples: { Pt }, cum: { number } = t.samples, t.cum
    if wc.hybrid then
        hybrid_goals(samples, cum)
        return
    end
    local d0, d1 = dist2(samples[1], wc.from), dist2(samples[#samples], wc.dest)
    if d0 > 40 or d1 > 40 then
        straight_goals(string.format("simulated route ends %.0f m / %.0f m off", d0, d1))
        return
    end
    goals_on_road(samples, cum, #samples)
end

local function ask_road(to: Pt): boolean
    local t = road_new((w :: Tab).from, to)
    if t ~= nil then
        await(t, function(r)
            road_goals(r, t)
        end)
    end
    return t ~= nil
end

local function begin(c: Tab)
    local j = job :: Tab
    local from = j.from
    local wc: Tab = { from = from, target = c.target or c.final, dest = c.target or c.final,
        final = c.final, pts = { from }, joints = {}, legs = {}, leg = 1, seg = 0, mode = "", walk_legs = 0,
        from_ok = j.S.kind ~= nil and not c.last_resort }
    w = wc
    if c.kind == "lift" then
        local first, last = c.first, c.last
        local legs: { any } = {}
        if first ~= nil and dist2(from, first.enter_pt) > NAV_LEG and j.S.kind == "ground" and pave_ready() then
            table.insert(legs, { kind = "plan", target = first.enter_pt, final = first.enter_pt, exact_end = true,
                door = first.key, far = false, by_line = true })
            table.insert(legs, { kind = "ride", to = first.exit_pt, lift = first })
        elseif first ~= nil then
            local va, ea = line_vias(from, first.enter_pt, from[3])
            if va == nil then
                cand_fail(tostring(ea))
                return
            end
            via_legs(legs, va)
            table.insert(legs, { kind = "walk", to = first.enter_pt, miss = "door", door = first.key })
            table.insert(legs, { kind = "ride", to = first.exit_pt, lift = first })
        end
        if last ~= nil then
            table.insert(legs, { kind = "plan", target = last.enter_pt, final = last.enter_pt, exact_end = true,
                door = last.key })
            table.insert(legs, { kind = "ride", to = last.exit_pt, lift = last })
        end
        if j.D.kind == "indoors" then
            local top = (last or first) :: Tab
            local t = { j.req.x, j.req.y, top.exit_pt[3] }
            wc.end_dest = t
            table.insert(legs, { kind = "walk", to = t, miss = "line" })
        else
            table.insert(legs, { kind = "plan", target = c.target, final = c.final })
        end
        local n = 0
        for _, L in legs do
            if L.kind == "plan" then
                break
            elseif L.kind == "walk" then
                n += 1
            end
        end
        wc.legs, wc.mode, wc.walk_legs = legs, "elevator", n
        advance()
    else
        plan_from(c)
    end
end

local pave_goals: (any) -> ()

local function pave_step(t: Tab): string?
    return if Pave.step(t.job, Pave.BUDGET) then "ready" else nil
end

local function pave_begin(c: Tab, far: boolean): boolean
    local wc = w :: Tab
    local j = job :: Tab
    local first = #wc.pts == 1
    if wc.pave_c ~= c then
        wc.no_pave, wc.avoid = false, {}
        wc.gap_n = 0
        wc.gap_skip = {}
        wc.hand_keep = wc.pave_hand
    end
    local at: Pt = if first then feet(wc.from) else wc.from
    if wc.no_pave or c.direct or (first and j.S.kind == "indoors")
        or (not far and near_level(at, c.target)) or not pave_ready() then
        return false
    end
    local t: Pt = if far then c.final else c.target
    wc.pave_c, wc.pave_far, wc.pave_keep = c, far, #wc.pts
    local tz: number? = if not far or c.end_3d then t[3] else nil
    local pj = Pave.start(at, { t[1], t[2], tz :: any }, wc.avoid)
    await({ step = pave_step, job = pj }, function()
        pave_goals(pj)
    end)
    return true
end

local function pave_give_up(why: string)
    local wc = w :: Tab
    while #wc.pts > wc.pave_keep do
        table.remove(wc.pts)
    end
    wc.pave_hand, wc.loose_end = wc.hand_keep, nil
    log("pavement route not used: " .. why)
    local best = (job :: Tab).best
    if best ~= nil and best.direct and best.reach then
        cand_fail(why)
        return
    end
    wc.no_pave = true
    plan_from(wc.pave_c)
end

local function gap_done(g: Tab, state: string, pts: { Pt }?)
    if state ~= "" then
        Pave.gap_set(g, state, pts)
        log(string.format("pavement gap (%.0f, %.0f) - (%.0f, %.0f), %.0f m wide: %s", g.a[1], g.a[2], g.b[1], g.b[2], g.d,
            if state == "walk" then string.format("walkable, %.0f m", poly_len(pts :: { Pt }, #(pts :: { Pt })))
            elseif state == "none" then "not walkable, going another way"
            elseif state == "road" then "along the road, too wide to check"
            elseif state == "car" then "no walking path, along the road if there is no other way"
            else "along the road for now, checked when near"))
    end
    plan_from((w :: Tab).pave_c)
end

local function gap_road(g: Tab, failed: boolean)
    local wc = w :: Tab
    local function no_road()
        wc.gap_skip[g.c] = true
        gap_done(g, if failed then "none" else "")
    end
    local t = if g.d >= GAP_ROAD then road_new(g.a, g.b) else nil
    if t == nil then
        no_road()
        return
    end
    await(t, function(r)
        local off = math.min(40, g.d * 0.4)
        local q: { Pt }, cum = t.samples, t.cum
        if r ~= "ready" or dist2(q[1], g.a) > off or dist2(q[#q], g.b) > off or cum[#cum] > g.d * GAP_DETOUR then
            no_road()
            return
        end
        local pts: { Pt } = { g.a }
        append_points(pts, q, #q)
        table.insert(pts, g.b)
        gap_done(g, if failed then "car" elseif g.d > GAP_WALK then "road" else "guess", pts)
    end)
end

local function gap_walk(g: Tab)
    local p = path_new(g.a, g.b, GAP_SEGS, { g.a })
    p.level = true
    await(p, function(r)
        if r == "refused" or r == "timeout" then
            (w :: Tab).gap_skip[g.c] = true
            gap_done(g, "")
        elseif r == "done" and together(p.seg[#p.seg], g.b, NAV_CLOSE) then
            append_points(p.pts, p.seg, #p.seg)
            table.insert(p.pts, g.b)
            gap_done(g, "walk", p.pts)
        else
            gap_road(g, true)
        end
    end)
end

local function gap_next(gaps: { Tab }): (boolean, Pt?)
    local wc = w :: Tab
    local p = (job :: Tab).from
    local later: Pt? = nil
    for _, g in gaps do
        if g.state == nil or g.state == "guess" then
            local near = g.d <= GAP_WALK
            if not wc.gap_skip[g.c] and wc.gap_n < GAP_MAX then
                if near and navmesh_loaded(p, g.a) and navmesh_loaded(p, g.b) then
                    wc.gap_n += 1
                    gap_walk(g)
                    return true, nil
                elseif g.state == nil and g.d >= GAP_ROAD then
                    wc.gap_n += 1
                    gap_road(g, false)
                    return true, nil
                end
            end
            if (near or wc.gap_n >= GAP_MAX) and later == nil then
                later = g.a
            end
        end
    end
    return false, later
end

function pave_goals(pj: any)
    local wc = w :: Tab
    local r, why = Pave.result(pj)
    if r == nil then
        pave_give_up(tostring(why))
        return
    end
    local c, j = wc.pave_c, job :: Tab
    local pts: { Pt } = r.pts
    local a, z = pts[1], pts[#pts]
    local goal: Pt = if wc.pave_far then c.final else c.target
    if r.enter_d + r.exit_d >= dist3(wc.from, goal) then
        pave_give_up(string.format("it is %.0f m and %.0f m away from the two ends", r.enter_d, r.exit_d))
        return
    end
    local busy, later = gap_next(r.gaps)
    if busy then
        return
    end
    log(string.format("walking route: pavement %.0f m, %d crossings, %.0f m of unchecked gaps; %.0f m to get on, %.0f m to the end%s",
        poly_len(pts, #pts), r.crossings, r.gap_len, r.enter_d, r.exit_d, if wc.pave_far then " (not loaded yet)" else ""))
    local legs: { any } = {}
    local n = 0
    if (j.S.kind == nil and #wc.pts == 1) or r.enter_d <= PAVE_JOIN then
        table.insert(legs, { kind = "line", to = a })
    else
        table.insert(legs, { kind = "walk", to = a, miss = "access" })
        n += 1
    end
    table.insert(legs, { kind = "pave", pts = pts })
    local joined = r.exit_d <= PAVE_JOIN and math.abs(z[3] - goal[3]) < LEVEL_DZ
    wc.pave_hand = wc.hand_keep or later
    if wc.pave_far then
        table.insert(legs, { kind = "line", to = goal })
        wc.loose_end = true
        wc.pave_hand = wc.hand_keep or later or (if joined then nil else z)
    elseif wc.exact_end then
        table.insert(legs, { kind = "walk", to = goal, miss = "pave_door", door = wc.exact_door })
        n += 1
    elseif joined then
        table.insert(legs, { kind = "line", to = goal })
    else
        table.insert(legs, { kind = "walk", to = goal, miss = "stop" })
        n += 1
    end
    wc.dest = goal
    run_legs(legs, n, "pavement")
end

local function pave_retry(why: string)
    local wc = w :: Tab
    if #wc.avoid >= PAVE_TRIES then
        pave_give_up(why)
        return
    end
    local a = wc.target
    log(string.format("cannot get on the pavement at (%.0f, %.0f): %s, trying another place", a[1], a[2], why))
    table.insert(wc.avoid, a)
    wc.pave_hand, wc.loose_end = wc.hand_keep, nil
    plan_from(wc.pave_c)
end

function plan_from(c: Tab)
    local wc = w :: Tab
    local from = wc.pts[#wc.pts]
    wc.from = from
    wc.target, wc.dest, wc.final = c.target or c.final, c.target or c.final, c.final
    wc.exact_end, wc.exact_door = c.exact_end, c.door
    local far = c.far
    if far == nil then
        far = c.target == nil or not navmesh_loaded(from, c.target)
    end
    if pave_begin(c, far) then
        return
    end
    if c.by_line then
        straight_goals("on the way to the elevator")
        return
    end
    if far then
        wc.hybrid, wc.target, wc.dest = true, c.final, c.final
        if not ask_road(c.final) then
            cand_fail("the road route to the far destination was not created")
        end
    elseif dist2(from, c.target) <= NAV_LEG then
        if c.direct then
            run_legs({ { kind = "walk", to = wc.dest, miss = "level" } }, 1, "direct")
        else
            set_legs({}, "direct")
        end
    elseif not ask_road(c.target) then
        straight_goals("simulated route not created")
    end
end

function start_next()
    local j = job :: Tab
    j.ci += 1
    begin(j.cands[j.ci])
end

local NEAR_ONLY = { door = true, level = true, access = true, pave_door = true }

local function stop_short()
    local wc = w :: Tab
    log(string.format("the destination is not reachable from the pavement, the route ends %.0f m short",
        dist2(wc.pts[#wc.pts], wc.legs[wc.leg].to)))
    next_leg()
end

local function miss_why(r: string, p: Tab): string
    return if r == "short" then string.format("the path stops %.0f m from it", dist2(p.seg[#p.seg], p.to))
        elseif r == "none" then "no path" else "status " .. tostring(p.status)
end

local function off_door(p: Tab, L: Tab): string
    local t: Pt, last: Pt = L.to, p.seg[#p.seg]
    return string.format("the path stops %.1f m from the door of elevator %s at (%.1f, %.1f, z %.1f), ends at (%.1f, %.1f, z %.1f)",
        dist2(last, t), tostring(L.door), t[1], t[2], t[3], last[1], last[2], last[3])
end

local function leg_failed(r: string, p: Tab)
    local wc = w :: Tab
    cand_fail(string.format("leg %d of %d, request %d: %s from (%.0f, %.0f)", wc.leg, wc.walk_legs, wc.seg,
        (if r == "none" then "" else "timed out, ") .. miss_why(r, p), wc.from[1], wc.from[2]))
end

local function back_off(r: string, p: Tab, L: Tab)
    local wc = w :: Tab
    if r == "timeout" and L.miss == "stop" then
        stop_short()
        return
    elseif r == "timeout" or wc.reach_try >= REACH_TRIES then
        leg_failed(r, p)
        return
    end
    local len = dist2(wc.from, L.to)
    while wc.reach_try < REACH_TRIES do
        wc.reach_try += 1
        local d = REACH_STEP * wc.reach_try
        if d < len - 5 then
            local q = lerp(L.to, wc.from, d / len)
            local cand = snap_navmesh(q[1], q[2], wc.from[3], 10.0)
            if cand ~= nil then
                wc.target = cand
                start_leg(L)
                return
            end
        end
    end
    local nxt = wc.legs[wc.leg + 1]
    if L.via and nxt ~= nil and nxt.kind == "walk" and dist2(wc.from, nxt.to) <= NAV_SKIP then
        log(string.format("via point %d is not reachable on foot, going straight to the next point (%.0f m)",
            wc.leg, dist2(wc.from, nxt.to)))
        table.remove(wc.legs, wc.leg)
        wc.walk_legs -= 1
        wc.reach_try, wc.target = 0, nxt.to
        start_leg(nxt)
    elseif L.miss == "stop" then
        stop_short()
    else
        cand_fail(string.format("%s is not reachable on foot (no reachable point within %.0f m)",
            if L.via then string.format("via point %d of %d", wc.leg, wc.walk_legs - 1) else "the destination",
            REACH_STEP * REACH_TRIES))
    end
end

-- What to do when a leg does not reach its target, by the leg's `miss` field.
local MISS: { [string]: (string, Tab, Tab) -> () } = {
    stop = back_off,
    level = function(r, p, _)
        cand_fail("no direct path to the other level: " .. miss_why(r, p))
    end,
    access = function(r, p, _)
        pave_retry(miss_why(r, p))
    end,
    pave_door = function(r, p, L)
        pave_give_up("from the pavement to elevator " .. tostring(L.door) .. ": " .. miss_why(r, p))
    end,
    line = function(r, p, L)
        local wc = w :: Tab
        log(string.format("no path on that level (%s), a straight line to the waypoint instead (%.0f m)", miss_why(r, p),
            dist2(wc.pts[#wc.pts], L.to)))
        push_point(wc.pts, L.to, 1.0)
        next_leg()
    end,
    door = function(r, p, L)
        if r ~= "short" then
            leg_failed(r, p)
            return
        end
        cand_fail(off_door(p, L))
    end,
}

local function leg_arrived(p: Tab, L: Tab)
    local wc = w :: Tab
    local t: Pt, last: Pt = p.to, p.seg[#p.seg]
    if L.miss == "door" and dist2(last, t) > NAV_CLOSE then
        log(off_door(p, L) .. ": a straight line to the door")
    end
    local leg_start = #wc.pts
    append_points(wc.pts, p.seg, #p.seg)
    push_point(wc.pts, t, 1.0)
    if L.via then
        Geo.trim_tail(wc.pts, leg_start, VIA_TRIM)
        table.insert(wc.joints, #wc.pts)
        if dist2(t, L.to) > 1.0 then
            log(string.format("via point %d moved %.0f m to reachable ground", wc.leg, dist2(t, L.to)))
        end
    end
    next_leg()
end

function start_leg(L: Tab)
    local wc = w :: Tab
    local p = path_new(wc.from, wc.target, NAV_MAX_SEGMENTS - wc.seg, wc.pts)
    await(p, function(r)
        wc.seg += p.n
        wc.from = p.from
        if r == "refused" then
            cand_fail("navmesh requests refused for " .. Path.NAV_REFUSED_FOR .. " s")
        elseif r == "stuck" then
            cand_fail(string.format("segment %d has %d waypoints", wc.seg, #p.seg))
        elseif r == "done" and (p.cut or not NEAR_ONLY[L.miss] or together(p.seg[#p.seg], p.to, ELEV_NEAR_MISS)) then
            leg_arrived(p, L)
        else
            (MISS[L.miss] or back_off)(if r == "done" then "short" else r, p, L)
        end
    end)
end

local function step()
    local wc = w :: Tab
    local t = wc.task
    local r = t.step(t)
    if r ~= nil then
        wc.task = nil
        t.done(r)
    end
end

local function shift_marks(r: Tab, at: number, delta: number)
    if r.walk_n >= at then
        r.walk_n += delta
    end
    for _, lf in r.lifts do
        if lf.exit_i >= at then
            lf.exit_i += delta
        end
    end
end

-- Points inserted between legs can leave a kink. The stretch around each one is requested again and
-- replaced if that is shorter.
local function joint_span(r: Tab, i: number): Tab
    local first, last = 1, r.walk_n
    for _, lf in r.lifts do
        if lf.exit_i <= i then
            first = math.max(first, lf.exit_i)
        else
            last = math.min(last, lf.exit_i - 1)
        end
    end
    local a, lo, da = Geo.along(r.pts, i, -1, first, SMOOTH_SPAN)
    local b, hi, db = Geo.along(r.pts, i, 1, last, SMOOTH_SPAN)
    return { a = a, b = b, lo = lo, hi = hi, len = da + db }
end

local function next_joint(sm: Tab): Tab?
    local best, best_k, best_extra = nil, 0, SMOOTH_MIN
    if sm.tries < SMOOTH_MAX then
        for k, i in sm.joints do
            local c = joint_span(sm.r, i)
            local extra = c.len - dist2(c.a, c.b)
            if extra > best_extra then
                best, best_k, best_extra = c, k, extra
            end
        end
    end
    if best ~= nil then
        table.remove(sm.joints, best_k)
    end
    return best
end

local function take_shortcut(sm: Tab, c: Tab, seg: { Pt })
    if #seg < 2 or not together(seg[#seg], c.b, 2.0) then
        return
    end
    local len = poly_len(seg, #seg)
    if len > c.len - SMOOTH_GAIN then
        return
    end
    local r = sm.r
    local pts: { Pt } = r.pts
    local out = table.move(pts, 1, c.lo - 1, 1, {})
    local mid: { Pt } = { c.a }
    append_points(mid, seg, #seg - 1)
    if dist2(mid[#mid], c.b) < 0.5 and #mid > 1 then
        table.remove(mid)
    end
    table.insert(mid, c.b)
    table.move(mid, 1, #mid, #out + 1, out)
    table.move(pts, c.hi + 1, #pts, #out + 1, out)
    local delta = #out - #pts
    r.pts = out
    shift_marks(r, c.hi, delta)
    local joints = {}
    for _, i in sm.joints do
        if i < c.lo then
            table.insert(joints, i)
        elseif i > c.hi then
            table.insert(joints, i + delta)
        end
    end
    sm.joints = joints
    sm.done += 1
    sm.saved += c.len - len
end

local function round_corners(r: Tab)
    local keep: { [number]: boolean } = {}
    for _, lf in r.lifts do
        keep[lf.exit_i - 1], keep[lf.exit_i] = true, true
    end
    local out, index = H.calc.round_corners(r.pts, { cut = ROUND_CUT, off = ROUND_OFF, max = MAX_ROUTE_POINTS,
        last = r.walk_n, keep = keep })
    r.pts, r.walk_n = out, index[r.walk_n]
    for _, lf in r.lifts do
        lf.exit_i = index[lf.exit_i]
    end
end

local function polish(j: Tab): boolean
    local r = j.result.route
    local sm = j.sm
    if sm == nil then
        sm = { r = r, joints = table.clone(r.joints), tries = 0, done = 0, saved = 0.0 }
        j.sm, w = sm, sm
    end
    while true do
        if sm.task == nil then
            sm.cur = next_joint(sm)
            if sm.cur == nil then
                break
            end
            sm.task = path_new(sm.cur.a, sm.cur.b, 1, {})
        end
        local p = sm.task
        local got = p.step(p)
        if got == nil then
            return false
        end
        sm.task = nil
        sm.tries += p.n
        if got == "refused" then
            break
        elseif got == "done" and not p.cut then
            take_shortcut(sm, sm.cur, p.seg)
        end
    end
    w = nil
    local n = #r.pts
    round_corners(r)
    r.len, r.walk_len = poly_len(r.pts, #r.pts), poly_len(r.pts, r.walk_n)
    if #r.joints > 0 or #r.pts > n then
        log(string.format("walking route smoothed: %d of %d via points straightened (%.0f m shorter, %d requests), "
            .. "corners rounded (%d -> %d points)", sm.done, #r.joints, sm.saved, sm.tries, n, #r.pts))
    end
    return true
end

local function diagnose(j: Tab): string
    local f = j.from
    local all = call("PATH::ARE_ALL_NAVMESH_REGIONS_LOADED", "->b")
    local s = string.format("all navmesh loaded=%s; player on navmesh=%s", tostring(all),
        tostring(snap_navmesh(f[1], f[2], f[3]) ~= nil))
    local t: Pt? = j.last_target
    if t ~= nil then
        local area = area_loaded(f, t)
        s ..= string.format("; area loaded=%s; target (%.0f, %.0f, %.1f) %.0f m away", tostring(area), t[1], t[2], t[3],
            dist2(f, t))
    end
    return s
end

function Plan.init(host: any)
    H = host
end

function Plan.cancel()
    if w ~= nil and w.task ~= nil then
        Path.release(w.task)
    end
    w, job = nil, nil
end

local function plan_begin(j: Tab)
    j.reading = false
    j.cands = candidates(j.req, j.S, j.D)
    start_next()
end

function Plan.start(req: Request): Dest
    Plan.cancel()
    Path.requests = 0
    local D = dest_end(req)
    local S = start_end(req)
    local j: Tab = { req = req, from = req.from, S = S, D = D, ci = 0 }
    job = j
    j.reading = not (dist2(req.from, D.final) <= NAV_LEG and near_level(feet(req.from), D.final))
    if not j.reading then
        plan_begin(j)
    end
    return { name = D.name }
end

function Plan.busy(): boolean
    return job ~= nil
end

function Plan.tick(): Tab?
    local j = job
    if j == nil then
        return nil
    end
    if j.reading then
        if pave_load("load_step") or Pave == false then
            plan_begin(j)
        end
    elseif j.result == nil and w ~= nil then
        step()
    end
    local r = j.result
    if r == nil or (r.ok and not polish(j)) then
        return nil
    end
    job = nil
    if r.ok then
        r.route.requests = Path.requests
    else
        r.diag = diagnose(j)
    end
    return r
end

return Plan
