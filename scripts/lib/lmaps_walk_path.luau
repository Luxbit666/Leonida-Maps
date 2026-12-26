--!strict
-- Asks the game for paths. Both kinds of request take several frames: create a task with path_new (pathfinding)
-- or road_new (road route), call its step every frame until it returns a result, and release it if you give up.

local Geo = require("lmaps_walk_geo")
local dist2, together, append_points = Geo.dist2, Geo.together, Geo.append_points

local Path = { requests = 0, safe = nil :: any }

type Pt = { number }

local SIM_TIMEOUT = 5.0
local SIM_STEP = 15.0
local SIM_MAX_SAMPLES = 300
-- The game returns at most 16 points, or 32 with the plugin. A result of exactly this size was probably cut off.
local NAV_SEG_FULL = 16
local NAV_SEG_WIDE = 32
-- The game refuses a request less than 1 s after the previous one; all scripts share that timer.
local NAV_GAP = 1.1
local NAV_REFUSED_WAIT = 0.3
local NAV_REFUSED_FOR = 3.0
local NAV_TIMEOUT = 3.0
local NAV_CLOSE = 5.0
Path.NAV_REFUSED_FOR, Path.NAV_CLOSE = NAV_REFUSED_FOR, NAV_CLOSE

local H: any = nil
local last_request = -math.huge
local sim_pos = buffer.create(16)
local sim_dir = buffer.create(16)

local function call(...: any): ...any
    return H.call(...)
end

local function log(msg: string)
    H.log(msg)
end

function Path.init(host: any)
    H = host
    Path.safe = host.calc.guard(host.call, host.log, "walk")
end

local function ped(): any
    return call("PLAYER::PLAYER_PED_ID", "->h")
end

local function snap_navmesh(x: number, y: number, z: number, radius: number?): Pt?
    local sx, sy, sz = call("PATH::_FIND_CLOSEST_NAVMESH_POINT", "v3,f32,i32->v3", x, y, z, radius or 30.0, 3)
    if type(sx) == "number" and (sx ~= 0 or sy ~= 0 or sz ~= 0) then
        return { sx, sy, sz }
    end
    return nil
end

local function snap_either(x: number, y: number, z1: number, z2: number?): Pt?
    return snap_navmesh(x, y, z1) or (if z2 ~= nil and z2 ~= 0 then snap_navmesh(x, y, z2) else nil)
end

local function area_loaded(a: Pt, b: Pt): any
    return call("PATH::IS_NAVMESH_LOADED_IN_AREA", "v3,v3->b", math.min(a[1], b[1]), math.min(a[2], b[2]),
        math.min(a[3], b[3]) - 20, math.max(a[1], b[1]), math.max(a[2], b[2]), math.max(a[3], b[3]) + 20)
end

-- The game only has 8 request slots.
local function release(t: { [string]: any })
    if t.nav_id ~= nil then
        pcall(call, "PATH::_NAVMESH_CLEAR_REQUESTED_PATH", "i32->b", t.nav_id)
        t.nav_id = nil
    end
    if t.sim_id ~= nil then
        pcall(call, "PATH::_SIMULATED_ROUTE_DELETE", "i32->", t.sim_id)
        t.sim_id = nil
    end
end

local wide_seen = false

local function path_step(p: { [string]: any }): string?
    local clock = H.now()
    if p.nav_id == nil then
        if clock < p.next_at or clock < last_request + NAV_GAP then
            return nil
        end
        local f: Pt, t: Pt = p.from, p.to
        local id = call("PATH::NAVMESH_REQUEST_PATH", "h,v3,v3,i32->i32", ped(), f[1], f[2], f[3],
            t[1], t[2], t[3], 0)
        if type(id) ~= "number" or id < 0 then
            p.refused_since = p.refused_since or clock
            p.next_at = clock + NAV_REFUSED_WAIT
            return if clock - p.refused_since > NAV_REFUSED_FOR then "refused" else nil
        end
        if H.wide_path ~= nil then
            H.wide_path(id)
        end
        last_request, Path.requests = clock, Path.requests + 1
        p.refused_since, p.nav_id, p.t0, p.n = nil, id, clock, p.n + 1
        return nil
    end

    local found = call("PATH::_NAVMESH_REQUESTED_PATH_WAYPOINTS_FOUND", "i32->b", p.nav_id) == true
    p.status = if found then 1 else call("PATH::_NAVMESH_REQUESTED_PATH_QUERY_STATUS", "i32->u32", p.nav_id)
    if not found and p.status ~= 1 and clock - p.t0 <= NAV_TIMEOUT then
        return nil
    end
    local seg: { Pt } = {}
    if found then
        local n = call("PATH::_NAVMESH_REQUESTED_PATH_NUM_WAYPOINTS", "i32->i32", p.nav_id)
        for i = 0, (if type(n) == "number" then n else 0) - 1 do
            local x, y, z = call("PATH::_NAVMESH_REQUESTED_PATH_WAYPOINT_BY_INDEX", "i32,i32->v3", p.nav_id, i)
            if type(x) == "number" then
                table.insert(seg, { x, y, z })
            end
        end
    end
    release(p)
    if not found then
        return if p.status == 1 then "none" else "timeout"
    end
    if #seg > NAV_SEG_FULL and not wide_seen then
        wide_seen = true
        log(string.format("one path came back with %d waypoints: the 32-waypoint limit works", #seg))
    end
    local last = seg[#seg]
    p.seg, p.cut = seg, #seg == NAV_SEG_FULL or #seg >= NAV_SEG_WIDE
    if last ~= nil and (not p.cut or (if p.level then together(last, p.to, NAV_CLOSE) else dist2(last, p.to) <= NAV_CLOSE)) then
        return "done"
    elseif #seg < 3 or p.n >= p.max then
        return "stuck"
    end
    append_points(p.pts, seg, #seg - 1)
    p.from = seg[#seg - 1]
    return nil
end

local function path_new(from: Pt, to: Pt, max: number, pts: { Pt }): { [string]: any }
    return { step = path_step, from = from, to = to, max = max, pts = pts, n = 0, next_at = 0.0 }
end

local function road_step(t: { [string]: any }): string?
    if call("PATH::SIMULATED_ROUTE_IS_LOADED", "i32->b", t.sim_id) ~= true then
        if H.now() - t.t0 <= SIM_TIMEOUT then
            return nil
        end
        release(t)
        return "timeout"
    end
    local eta = call("PATH::SIMULATED_ROUTE_GET_ETA", "i32->f32", t.sim_id)
    local est = math.max(t.straight * 1.2, if type(eta) == "number" then eta else 0)
    local n = math.clamp(math.ceil(est / SIM_STEP), 8, SIM_MAX_SAMPLES)
    local samples: { Pt }, cum = {}, { 0.0 }
    for k = 0, n do
        call("PATH::_SIMULATED_ROUTE_GET_COORD_AND_DIRECTION", "i32,f32,buf,buf->", t.sim_id, k / n, sim_pos, sim_dir)
        table.insert(samples, { buffer.readf32(sim_pos, 0), buffer.readf32(sim_pos, 4), buffer.readf32(sim_pos, 8) })
        if k > 0 then
            cum[k + 1] = cum[k] + dist2(samples[k + 1], samples[k])
        end
    end
    release(t)
    t.samples, t.cum = samples, cum
    return "ready"
end

local function road_new(from: Pt, to: Pt): { [string]: any }?
    local id = call("PATH::_SIMULATED_ROUTE_CREATE", "v3,v3->i32", from[1], from[2], from[3], to[1], to[2], to[3])
    if type(id) ~= "number" or id < 0 then
        return nil
    end
    return { step = road_step, sim_id = id, t0 = H.now(), straight = dist2(from, to) }
end

Path.ped = ped
Path.snap_navmesh = snap_navmesh
Path.snap_either = snap_either
Path.area_loaded = area_loaded
Path.release = release
Path.path_new = path_new
Path.road_new = road_new

return Path
