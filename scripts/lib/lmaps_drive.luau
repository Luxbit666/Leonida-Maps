--!strict
-- Driving and cycling: learns the player's speed, plans the road route to the destination, estimates travel times,
-- finds rental bikes and scooters and the player's own car, and guides a ride to a given point (Drive.ride_to).
--
-- The route to the destination is not drawn: the game shows its own line while driving.

local Drive = {}

-- Seconds and m/s. A longer gap = pause, faster = teleport, stopped for longer than park_after = parked.
local MOTION = { gap = 2.0, max_speed = 100.0, stop_speed = 1.0, park_after = 30.0 }
local WINDOW_S = 60.0
local WINDOW_M = 800.0
local WINDOW_MIN_M = 200.0

-- Borrowed for a moment to calculate a route. Shared with the green transit line, so never during a trip.
local GPS_SLOT = 3
local GPS_FLAGS = 1
local MAX_POINTS = 450 -- the game's limit for one GPS route
local NO_ENTITY = string.rep("\0", 16)
local SIM_STEP = 25.0
local SIM_MAX_POINTS = 400
local COPY_PER_FRAME = 150
local LIMITS_PER_FRAME = 30
local REPLAN_MOVED = 300.0
local ARRIVE = 40.0
local LIVE_SLOT = 0

local RIDE_SLOT = 2
local RIDE_COLOR = 0x333FC632
local RIDE_DRAW = 3.0
local RIDE_RETRY = 10.0
local RIDE_OFF = 25.0
local RIDE_OFF_CHECKS = 2
local RIDE_REDRAW = 5.0

local SHARE_REPLY = "lmaps.vehicles.list"
local SHARE_EVERY = 2.0
local SHARE_STALE = 5.0
local SHARE_STILL = 0.3
-- Ignore vehicles farther away: after a teleport the game keeps the old ones loaded for a few seconds.
local SHARE_NEAR = 250.0
local PARKED_SAME = 1.0
local SHARE_MODELS: { [string]: string } = { ["51FE21298AB08763"] = "bike", ["8EA8FC103C513F9A"] = "scooter" }
local SPOT_MAX = 1000.0

type Pt = { number }

local H: { [string]: any } = {}
local Calc: any = nil

local function log(msg: string)
    H.log(msg)
end

local call: (string, string, ...any) -> (boolean, ...any) = nil :: any

local dist2: (Pt, Pt) -> number = nil :: any

local head_buf = buffer.create(16)
local lanes_buf = buffer.create(16)

local function limit_at(at: Pt): number?
    local ok, id = call("PATH::GET_NTH_CLOSEST_VEHICLE_NODE_ID_WITH_HEADING", "v3,i32,buf,buf,i32->i32",
        at[1], at[2], at[3], 1, head_buf, lanes_buf, 0)
    if not ok or type(id) ~= "number" or id == -1 or bit32.band(id, 0xFFFF) == 0xFFFF then
        return nil
    end
    local ok2, lim = call("PATH::_GET_ROAD_NODE_SPEED_LIMIT", "i32,b->f32", id, false)
    if not ok2 or type(lim) ~= "number" or lim <= 0 then
        return nil
    end
    return lim
end

local last_veh: any = nil
local last_class: number? = nil
local cur_class: number? = nil
local motion: any = nil

type Window = { class: number, m: number, t: number, lim_m: number, lim_s: number }
local win: Window? = nil

type Plan = {
    target: Pt,
    from: Pt,
    phase: string,
    src: Source?,
    src_name: string,
    t0: number,
    n: number,
    known_len: number,
    sim_id: number?,
    pts: { Pt },
    k: number,
    len: number,
    lim_len: number,
    lim_s: number,
    ref1: number,
    ref2: number?,
    arrived: boolean,
    sources: { Source },
    what: string,
    copied: (Plan) -> (),
}
type Source = {
    name: string,
    timeout: number,
    start: (Plan) -> boolean,
    poll: (Plan) -> number?,
    point: (Plan, number) -> boolean,
    stop: (Plan) -> (),
}
local plan: Plan? = nil

type Trip = { class: number, kind: string, t: number, r1: number, r2: number, est: number }
local trip: Trip? = nil

type Ride = {
    target: Pt,
    phase: string,
    t0: number,
    plan: Plan?,
    way: number,
    line: any,
    off: number,
}
local ride: Ride? = nil
local ride_at: Pt? = nil
local blue_hidden = false

type Share = { kind: string, at: Pt, meters: number, paid: boolean? }
local share_id = 0
local share_next = 0.0
local share_reply: any = nil
local share_seen: { [string]: { Pt } } = {}
local share_at = -math.huge
local share_from: Pt = { 0, 0, 0 }
type Ridden = {
    veh: any,
    kind: string,
    at: Pt?,
    still: boolean,
}
local ridden: { [string]: Ridden } = {}
local ridden_next = 0.0
-- Decorator that the game sets on the player's own cars.
local OWN_MARK = 0x8966D371
local owned: { [any]: boolean } = {}
local share_off = false

local has_spots, spots_mod = pcall(function(): any
    return require("lmaps_drive_spots")
end)
local SPOTS: { [string]: { number } } = if has_spots then spots_mod else {}

local pos_buf = buffer.create(16)
local dir_buf = buffer.create(16)
local idx_buf = buffer.create(8)
local near_buf = buffer.create(16)

local info = {
    state = "none",
    meters = 0.0,
    car_s = nil :: number?,
    bike_s = nil :: number?,
    driving = false,
    live_s = nil :: number?,
    mode = nil :: string?,
    ride = nil :: { meters: number, seconds: number }?,
    share = nil :: Share?,
    spot = nil :: Share?,
    car_at = nil :: Pt?,
}

function Drive.init(host: { [string]: any })
    H = host
    Calc = host.calc
    call, dist2 = Calc.guard(host.call, host.log, "drive"), Calc.dist2
    host.events.on(SHARE_REPLY, function(reply: any)
        if type(reply) == "table" and reply.id == share_id then
            share_reply = reply
        end
    end)
end

local function close_window(why: string)
    local w = win
    win = nil
    if w == nil or w.m < WINDOW_MIN_M or w.t <= 0 then
        return
    end
    local ref1, ref2 = Calc.drive_refs(w.m, w.lim_m, w.lim_s)
    Calc.drive_learn(w.class, w.m, ref1, ref2, w.t)
    log(string.format("drive learned class %d: %.0f m in %.0f s (%s); k now l1 %.2f, l2 %.2f, using %s",
        w.class, w.m, w.t, why, Calc.drive_k(w.class, "l1"), Calc.drive_k(w.class, "l2"), Calc.drive_kind(w.class)))
end

local function add_segment(class: number, d: number, dt: number, at: Pt)
    local w = win
    if w == nil or w.class ~= class then
        close_window("vehicle changed")
        w = { class = class, m = 0, t = 0, lim_m = 0, lim_s = 0 }
        win = w
    end
    local ww = w :: Window
    local lim = limit_at(at)
    ww.m += d
    ww.t += dt
    if lim ~= nil then
        ww.lim_m += d
        ww.lim_s += d / lim
    end
    local tr, p = trip, plan
    if tr ~= nil and p ~= nil then
        tr.t += dt
        tr.r1 += d / Calc.DRIVE_V_REF
        tr.r2 += if lim ~= nil then d / lim else d * (p.ref2 or p.ref1) / math.max(p.len, 1)
    end
    if ww.t >= WINDOW_S or ww.m >= WINDOW_M then
        close_window("full")
    end
end

local function note_ridden(veh: any, class: number)
    local _, model = call("ENTITY::GET_ENTITY_MODEL", "h->u64", veh)
    local shared: string? = if type(model) == "string" then SHARE_MODELS[string.upper(string.sub(model, 3))] else nil
    local kind: string = shared or (if Calc.drive_group(class) == "bike" then "personal" else "car")
    ridden[if kind == "car" then "car" else "bike"] = { veh = veh, kind = kind, at = nil, still = false }
end

local function where(veh: any): Pt?
    local _, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    return if type(x) == "number" then { x, y, z } else nil
end

local function vehicle_class(veh: any): (number?, number?, number?)
    local _, class = call("VEHICLE::GET_VEHICLE_CLASS", "h->u32", veh)
    if type(class) ~= "number" then
        return nil, nil, nil
    end
    local _, top = call("VEHICLE::GET_VEHICLE_ESTIMATED_MAX_SPEED", "h->f32", veh)
    local speed: number? = if type(top) == "number" then top else nil
    return Calc.drive_class(class, speed), class, speed
end

local function read_vehicle(): (number?, Pt?)
    local ok, ped = call("PLAYER::PLAYER_PED_ID", "->h")
    if not ok then
        return nil, nil
    end
    local _, veh = call("PED::GET_VEHICLE_PED_IS_USING", "h,b->h", ped, false)
    if not H.handle_valid(veh) then
        return nil, nil
    end
    local _, drv = call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", veh, -1)
    if drv ~= ped then
        return nil, nil
    end
    if veh ~= last_veh then
        local used, class, top = vehicle_class(veh)
        last_veh, last_class = veh, used
        if used ~= nil then
            if class ~= nil and top ~= nil and used ~= class then
                log(string.format("drive: class %d with top speed %.1f m/s counts as class %d", class, top, used))
            end
            if Calc.drive_road_class(used) then
                note_ridden(veh, used)
            end
        end
    end
    local class = last_class
    if class == nil or not Calc.drive_road_class(class) then
        return nil, nil
    end
    local at = where(veh)
    if at == nil then
        return nil, nil
    end
    return class, at
end

local function end_trip(why: string)
    local tr = trip
    trip = nil
    if tr == nil then
        return
    end
    log(string.format("drive trip ended (%s), class %d: estimated %.0f s at start (%s), drove %.0f s; this trip k l1 %.2f, l2 %.2f",
        why, tr.class, tr.est, tr.kind, tr.t, if tr.r1 > 0 then tr.t / tr.r1 else 0,
        if tr.r2 > 0 then tr.t / tr.r2 else 0))
end

local function slot_length(slot: number): number?
    local _, has = call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
    if has ~= true then
        return nil
    end
    local _, len = call("PATH::_GET_ROUTE_LENGTH_IN_GPS_SLOT", "i32->f32", slot)
    return if type(len) == "number" then len else 0
end

local function read_point(slot: number, k: number): boolean
    buffer.writei32(idx_buf, 0, k)
    local _, got = call("PATH::_GET_POINT_OF_ROUTE_IN_GPS_SLOT", "i32,buf,buf->b", slot, idx_buf, pos_buf)
    return got == true
end

local function slot_count(slot: number): number
    local _, n = call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
    return if type(n) == "number" then n else 0
end

local function left_meters(p: Plan, at: Pt): number
    local len = slot_length(LIVE_SLOT)
    if len ~= nil and len > 0 then
        return len
    end
    return dist2(at, p.target) * p.len / math.max(dist2(p.from, p.target), 1)
end

local function seconds_left(class: number, left: number): number
    local p, tr = plan, trip
    local ref1 = left / Calc.DRIVE_V_REF
    local ref2 = if p ~= nil and p.phase == "ready" and p.ref2 ~= nil then left * p.ref2 / math.max(p.len, 1) else nil
    if tr ~= nil and tr.class == class then
        local l2 = tr.kind == "l2"
        return Calc.drive_live(class, tr.kind, if l2 then ref2 or ref1 else ref1, tr.t, if l2 then tr.r2 else tr.r1)
    end
    return (Calc.drive_seconds(class, ref1, ref2))
end

local function live_tick(class: number, at: Pt)
    local p = plan
    if p == nil or p.phase ~= "ready" or p.arrived then
        return
    end
    local tr = trip
    if tr == nil or tr.class ~= class then
        end_trip("vehicle changed")
        local est, kind = Calc.drive_seconds(class, p.ref1, p.ref2)
        tr = { class = class, kind = kind, t = 0, r1 = 0, r2 = 0, est = est }
        trip = tr
        log(string.format("drive trip started, class %d: %.0f m, estimated %.0f s (%s)", class, p.len, est, kind))
    end
    if dist2(at, p.target) < ARRIVE then
        end_trip("arrived")
        p.arrived = true
        return
    end
    info.live_s = seconds_left(class, left_meters(p, at))
    info.mode = Calc.drive_group(class)
end

-- A route from the game's own navigation, through a GPS slot.
local function game_source(slot: number, color: number, usable: () -> boolean): Source
    local function pending(): boolean
        local _, is = call("PATH::_IS_PENDING_ROUTE_IN_GPS_SLOT", "i32->b", slot)
        return is == true
    end
    local function start(p: Plan): boolean
        if not usable() or pending() then
            return false
        end
        local t = p.target
        local ok, started = call("VISE::_START_GPS_ROUTE", "i32,u32,u32,v3,h->i32", slot, color, GPS_FLAGS,
            t[1], t[2], t[3], NO_ENTITY)
        return ok and started ~= 0
    end
    local function poll(p: Plan): number?
        local len = slot_length(slot)
        if len == nil or pending() then
            return nil
        end
        p.known_len = len
        return slot_count(slot)
    end
    local function point(_: Plan, k: number): boolean
        return read_point(slot, k)
    end
    local function stop(_: Plan)
        call("PATH::_STOP_ROUTE_IN_GPS_SLOT", "i32->", slot)
    end
    return { name = "game", timeout = 2.5, start = start, poll = poll, point = point, stop = stop }
end

local SIMULATED: Source = {
    name = "simulated",
    timeout = 4.0,
    start = function(p: Plan): boolean
        local a, t = p.from, p.target
        local ok, id = call("PATH::_SIMULATED_ROUTE_CREATE", "v3,v3->i32", a[1], a[2], a[3], t[1], t[2], t[3])
        if not ok or type(id) ~= "number" or id < 0 then
            return false
        end
        p.sim_id = id
        return true
    end,
    poll = function(p: Plan): number?
        local _, loaded = call("PATH::SIMULATED_ROUTE_IS_LOADED", "i32->b", p.sim_id)
        if loaded ~= true then
            return nil
        end
        local _, eta = call("PATH::SIMULATED_ROUTE_GET_ETA", "i32->f32", p.sim_id)
        local est = math.max(dist2(p.from, p.target) * 1.2, if type(eta) == "number" then eta else 0)
        return math.clamp(math.ceil(est / SIM_STEP), 8, SIM_MAX_POINTS) + 1
    end,
    point = function(p: Plan, k: number): boolean
        return (call("PATH::_SIMULATED_ROUTE_GET_COORD_AND_DIRECTION", "i32,f32,buf,buf->", p.sim_id, k / (p.n - 1),
            pos_buf, dir_buf))
    end,
    stop = function(p: Plan)
        call("PATH::_SIMULATED_ROUTE_DELETE", "i32->", p.sim_id)
    end,
}

local GAME = game_source(GPS_SLOT, 0, function(): boolean
    return H.slot_free() and slot_length(GPS_SLOT) == nil
end)
local SOURCES = { GAME, SIMULATED }
local RIDE_SOURCES = { game_source(RIDE_SLOT, RIDE_COLOR, function(): boolean
    if slot_length(RIDE_SLOT) ~= nil then
        call("PATH::_STOP_ROUTE_IN_GPS_SLOT", "i32->", RIDE_SLOT)
    end
    return true
end), SIMULATED }

local function new_plan(target: Pt, from: Pt, sources: { Source }, what: string, copied: (Plan) -> ()): Plan
    return {
        target = table.clone(target), from = from, phase = "wait", src = nil, src_name = "", t0 = 0, n = 0, known_len = 0,
        sim_id = nil, pts = {}, k = 0, len = 0, lim_len = 0, lim_s = 0, ref1 = 0, ref2 = nil, arrived = false,
        sources = sources, what = what, copied = copied,
    }
end

local function release(p: Plan)
    local src = p.src
    p.src = nil
    if src ~= nil then
        src.stop(p)
    end
end

local function use_source(p: Plan, i: number)
    release(p)
    for k = i, #p.sources do
        local src = p.sources[k]
        if src.start(p) then
            p.src, p.src_name, p.phase = src, src.name, "wait"
            p.t0, p.n, p.known_len, p.pts = H.now(), 0, 0, {}
            return
        end
    end
    p.phase = "failed"
    log(p.what .. " failed: no road route")
end

local function next_source(p: Plan)
    log(string.format("%s: the %s way gave no route to %.1f, %.1f, %.1f (%.0f m away)", p.what, p.src_name, p.target[1],
        p.target[2], p.target[3], dist2(p.from, p.target)))
    use_source(p, (table.find(p.sources, p.src :: Source) :: number) + 1)
end

local STEPS: { [string]: (Plan) -> () } = {}

function STEPS.wait(p: Plan)
    local src = p.src :: Source
    local n = src.poll(p)
    if n ~= nil then
        p.n, p.phase = math.min(n, MAX_POINTS), "copy"
    elseif H.now() - p.t0 > src.timeout then
        next_source(p)
    end
end

function STEPS.copy(p: Plan)
    local src = p.src :: Source
    for _ = 1, COPY_PER_FRAME do
        if #p.pts >= p.n then
            break
        end
        if not src.point(p, #p.pts) then
            p.n = #p.pts
            break
        end
        table.insert(p.pts, { buffer.readf32(pos_buf, 0), buffer.readf32(pos_buf, 4), buffer.readf32(pos_buf, 8) })
    end
    if #p.pts < p.n then
        return
    end
    if p.n < 2 then
        next_source(p)
        return
    end
    p.copied(p)
end

local function hide_blue(hide: boolean)
    if hide ~= blue_hidden then
        blue_hidden = hide
        call("PATH::_SET_ROUTE_IN_GPS_SLOT_ENABLED", "i32,b->", LIVE_SLOT, not hide)
    end
end

local function ride_erase(r: Ride)
    if r.plan ~= nil then
        release(r.plan)
        r.plan = nil
    end
    call("PATH::_STOP_ROUTE_IN_GPS_SLOT", "i32->", RIDE_SLOT)
    hide_blue(false)
    info.ride = nil
end

function Drive.ride_stop(why: string)
    local r = ride
    ride = nil
    if r ~= nil and r.phase ~= "failed" then
        ride_erase(r)
        log("ride line stopped (" .. why .. ")")
    end
end

local function ride_draw(r: Ride, p: Plan)
    local pts = p.pts
    if #pts < 2 then
        pts = { p.from }
    end
    if #pts >= MAX_POINTS then
        table.remove(pts)
    end
    table.insert(pts, r.target)
    r.plan, r.line = nil, Calc.line_new(pts)
    r.phase, r.t0 = "draw", H.now()
    H.draw_line(RIDE_SLOT, RIDE_COLOR, pts)
end

local function ride_start(target: Pt, at: Pt, way: number)
    if ride ~= nil and ride.plan ~= nil then
        release(ride.plan)
    end
    local r: Ride = { target = table.clone(target), phase = "plan", t0 = H.now(), plan = nil, way = way, line = nil, off = 0 }
    ride = r
    local p = new_plan(target, at, RIDE_SOURCES, "ride line", function(p: Plan)
        r.way = table.find(RIDE_SOURCES, p.src :: Source) or 1
        release(p)
        ride_draw(r, p)
    end)
    r.plan = p
    use_source(p, way)
end

-- Guides the player, who is already riding or driving, to a point without changing the waypoint.
-- Returns false when that is not possible now.
function Drive.ride_to(target: Pt): boolean
    local at = ride_at
    if cur_class == nil or at == nil then
        return false
    end
    local r = ride
    if r ~= nil and dist2(r.target, target) <= Calc.TARGET_MOVED then
        if r.phase ~= "failed" then
            return true
        elseif H.now() - r.t0 < RIDE_RETRY then
            return false
        end
    end
    info.ride = nil
    ride_start(target, at, 1)
    return true
end

local function ride_frame(r: Ride, p: Plan)
    if p.phase == "failed" then
        r.way = #RIDE_SOURCES
        ride_draw(r, p)
    else
        STEPS[p.phase](p)
    end
end

local function ride_slot(pts: { Pt }): (number, boolean)
    local n = if slot_length(RIDE_SLOT) ~= nil then slot_count(RIDE_SLOT) else 0
    if n < 2 or n > #pts or not read_point(RIDE_SLOT, n - 1) then
        return n, false
    end
    return n, dist2({ buffer.readf32(pos_buf, 0), buffer.readf32(pos_buf, 4) }, pts[#pts]) < 1
end

local function ride_step(class: number, at: Pt)
    local r = ride
    if r == nil or r.line == nil or r.phase == "failed" then
        return
    end
    local line = r.line
    local _, pending = call("PATH::_IS_PENDING_ROUTE_IN_GPS_SLOT", "i32->b", RIDE_SLOT)
    local n, ours = ride_slot(line.pts)
    Calc.line_measure(line, at[1], at[2])
    local off, why = line.off, "off the line"
    if r.phase == "draw" then
        if ours and pending ~= true then
            r.phase, r.t0 = "ready", H.now()
            hide_blue(true)
            log(string.format("ride line drawn (%s): %.0f m, %d points (straight %.0f m)",
                if #line.pts > 2 then RIDE_SOURCES[r.way].name else "straight", line.rem[1], #line.pts, dist2(at, r.target)))
        elseif H.now() - r.t0 > RIDE_DRAW then
            log(string.format("ride line failed: it did not appear in %.1f s (slot has %d of %d points, last one is ours: %s, pending: %s, %.0f m to go)",
                H.now() - r.t0, n, #line.pts, tostring(ours), tostring(pending), dist2(at, r.target)))
            ride_erase(r)
            r.phase, r.t0 = "failed", H.now()
            return
        else
            return
        end
    elseif n < 2 then
        off, why = dist2(at, r.target), "from the end, the line was used up"
    elseif not ours then
        off, why = math.huge, "another route is in our slot"
    end
    r.off = if pending ~= true and off > RIDE_OFF then r.off + 1 else 0
    if r.off >= RIDE_OFF_CHECKS and H.now() - r.t0 >= RIDE_REDRAW then
        log(string.format("ride line: drawing it again (%.0f m, %s)", off, why))
        ride_start(r.target, at, r.way)
        return
    end
    local left = math.max(line.left + line.off, dist2(at, r.target))
    info.ride = { meters = left, seconds = seconds_left(class, left) }
end

function Drive.tick()
    local class, at = read_vehicle()
    if class ~= cur_class then
        if cur_class ~= nil then
            close_window(if class == nil then "left the driver seat" else "vehicle changed")
        end
        cur_class = class
        motion = Calc.motion_new(MOTION)
    end
    info.driving = class ~= nil
    ride_at = at
    info.live_s, info.mode = nil, nil
    if class == nil or at == nil then
        Drive.ride_stop("not driving")
        return
    end
    local d, dt, event = Calc.motion_step(motion, H.now(), at[1], at[2])
    if event ~= nil then
        close_window(event)
    elseif d > 0 then
        add_segment(class, d, dt, at)
    end
    live_tick(class, at)
    ride_step(class, at)
end

local function plan_start(target: Pt, from: Pt)
    if plan ~= nil then
        release(plan)
    end
    end_trip("new route")
    local p = new_plan(target, from, SOURCES, "drive route", function(p: Plan)
        release(p)
        p.k, p.phase = 1, "limits"
    end)
    plan = p
    use_source(p, 1)
end

function Drive.release_slot()
    local p = plan
    if p ~= nil and p.src == GAME then
        use_source(p, 2)
    end
end

local function plan_busy(): boolean
    local p = plan
    return p ~= nil and p.phase ~= "ready" and p.phase ~= "failed"
end

function Drive.busy(): boolean
    return plan_busy() or (ride ~= nil and ride.plan ~= nil)
end

local function plan_finish(p: Plan)
    local first, last = p.pts[1], p.pts[#p.pts]
    p.len = dist2(p.from, first) + math.max(p.known_len, p.len)
        + (if #p.pts < MAX_POINTS then dist2(last, p.target) else 0)
    p.ref1, p.ref2 = Calc.drive_refs(p.len, p.lim_len, p.lim_s)
    p.phase, p.pts = "ready", {}
    local i = Drive.info()
    log(string.format("drive route (%s): %.0f m (straight %.0f m), limits on %.0f m, ref %.0f s / %s s; car %.0f s, bike %.0f s",
        p.src_name, p.len, dist2(p.from, p.target), p.lim_len,
        p.ref1, if p.ref2 ~= nil then string.format("%.0f", p.ref2) else "-", i.car_s or 0, i.bike_s or 0))
end

function STEPS.limits(p: Plan)
    for _ = 1, LIMITS_PER_FRAME do
        if p.k >= #p.pts then
            plan_finish(p)
            return
        end
        local to = p.pts[p.k + 1]
        local d, lim = dist2(p.pts[p.k], to), limit_at(to)
        p.len += d
        if lim ~= nil then
            p.lim_len += d
            p.lim_s += d / lim
        end
        p.k += 1
    end
end

local ride_turn = false
function Drive.frame()
    local r = ride
    local rp = if r ~= nil then r.plan else nil
    ride_turn = rp ~= nil and (not ride_turn or not plan_busy())
    if ride_turn then
        ride_frame(r :: Ride, rp :: Plan)
    elseif plan_busy() then
        local p = plan :: Plan
        STEPS[p.phase](p)
    end
end

local function share_clear()
    share_id += 1
    share_reply, share_seen, share_at, info.share, info.spot = nil, {}, -math.huge, nil, nil
    share_next = 0.0
end

local function nearest_spot(at: Pt): Share?
    local best, kind, from = SPOT_MAX * SPOT_MAX, nil :: string?, 0
    local x, y = at[1], at[2]
    for k, list in SPOTS do
        for i = 1, #list, 3 do
            local dx, dy = list[i] - x, list[i + 1] - y
            local d = dx * dx + dy * dy
            if d < best and d > Calc.SPOT_SEEN * Calc.SPOT_SEEN then
                best, kind, from = d, k, i
            end
        end
    end
    if kind == nil then
        return nil
    end
    local l = SPOTS[kind]
    return { kind = kind, at = { l[from], l[from + 1], l[from + 2] }, meters = math.sqrt(best) }
end

-- The native writes the address of an array that is only valid this frame: count at +8, capacity at +12,
-- 16-byte handles from +0x28.
local function nearby_vehicles(ped: any): { any }
    local list = {}
    buffer.fill(near_buf, 0, 0)
    if H.memory == nil or not call("PED::GET_PED_NEARBY_VEHICLES", "h,buf->", ped, near_buf) then
        return list
    end
    local addr = buffer.readu32(near_buf, 4) * 4294967296 + buffer.readu32(near_buf, 0)
    local head = if addr ~= 0 then H.memory.read(addr, 16) else nil
    local n = if head ~= nil and buffer.readu32(head, 12) == 32 then buffer.readu32(head, 8) else 0
    local body = if n >= 1 and n <= 32 then H.memory.read(addr + 0x28, n * 16) else nil
    if body ~= nil then
        for i = 0, n - 1 do
            local veh = buffer.readstring(body, i * 16, 16)
            if H.handle_valid(veh) then
                table.insert(list, veh)
            end
        end
    end
    return list
end

local function is_own_car(veh: any): boolean
    local _, marked = call("DECORATOR::DECOR_EXIST_ON", "h,u32->b", veh, OWN_MARK)
    if marked ~= true then
        return false
    end
    local _, preset = call("DECORATOR::DECOR_GET_INT", "h,u32->i32", veh, OWN_MARK)
    if type(preset) ~= "number" or preset == 0 then
        return false
    end
    local class = vehicle_class(veh)
    return class ~= nil and Calc.drive_road_class(class) and Calc.drive_group(class) ~= "bike"
end

local function own_car_at(at: Pt): Pt?
    local ok, ped = call("PLAYER::PLAYER_PED_ID", "->h")
    if not ok then
        return nil
    end
    for _, veh in nearby_vehicles(ped) do
        if not owned[veh] and is_own_car(veh) then
            owned[veh] = true
            log("own car found nearby")
        end
    end
    local best: Pt? = nil
    for veh in owned do
        local _, exists = call("ENTITY::DOES_ENTITY_EXIST", "h->b", veh)
        if exists ~= true then
            owned[veh] = nil
        else
            local pos = where(veh)
            local _, driver = call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", veh, -1)
            local free = driver == ped or not H.handle_valid(driver)
            if pos ~= nil and free and (best == nil or dist2(pos, at) < dist2(best, at)) then
                best = pos
            end
        end
    end
    return best
end

local function ridden_step(at: Pt)
    if H.now() < ridden_next then
        return
    end
    ridden_next = H.now() + SHARE_EVERY
    for key, r in ridden do
        local ok, exists = call("ENTITY::DOES_ENTITY_EXIST", "h->b", r.veh)
        if not ok or exists ~= true then
            ridden[key] = nil
            log(string.format("last used %s (%s) is gone", key, r.kind))
        else
            local now_at = where(r.veh)
            r.still = now_at ~= nil and r.at ~= nil and dist2(now_at, r.at) <= SHARE_STILL
            r.at = now_at
        end
    end
    local used, own = if ridden.car ~= nil then ridden.car.at else nil, own_car_at(at)
    info.car_at = if used == nil or (own ~= nil and dist2(own, at) < dist2(used, at)) then own else used
end

local function ridden_share(at: Pt): Share?
    local r = ridden.bike
    if r == nil or r.at == nil or not r.still then
        return nil
    end
    local kind: string, m = r.kind, dist2(r.at, at)
    return if m < SHARE_NEAR then { kind = kind, at = r.at, meters = m, paid = true } else nil
end

-- The plugin cannot tell parked from ridden, so a vehicle counts as parked when two replies in a row
-- show it at the same place.
local function share_update(reply: any, at: Pt)
    local mine = ridden_share(at)
    local best = mine
    local seen: { [string]: { Pt } } = {}
    for model, kind in SHARE_MODELS do
        local list: { Pt } = {}
        local before: { Pt } = share_seen[kind] or {}
        for x, y, z in string.gmatch(reply.vehicles[model] or "", "([^,;]+),([^,;]+),([^,;]+)") do
            local p: Pt = { tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0 }
            table.insert(list, p)
            local m = dist2(p, at)
            if mine == nil and m < (if best ~= nil then best.meters else SHARE_NEAR) then
                for _, q in before do
                    if dist2(p, q) <= SHARE_STILL then
                        best = { kind = kind, at = p, meters = m }
                        break
                    end
                end
            end
        end
        seen[kind] = list
    end
    local old = info.share
    if (best == nil) ~= (old == nil) or (best ~= nil and old ~= nil and best.paid ~= old.paid) then
        log(if best ~= nil then string.format("%s %s parked %.0f m away%s", if best.kind == "personal" then "own" else "shared",
                if best.kind == "personal" then "bicycle" else best.kind, best.meters,
                if best.paid then " (ridden before)" else "")
            else "no parked shared bike nearby")
    end
    local known = H.now() - share_at <= SHARE_STALE
    if not known then
        share_next = 0.0
    end
    local spot = if best == nil and known then nearest_spot(at) else nil
    if spot ~= nil and (info.spot == nil or dist2(spot.at, info.spot.at) > 0) then
        log(string.format("no shared bike in sight, nearest %s spot %.0f m away at %d, %d", spot.kind, spot.meters,
            spot.at[1], spot.at[2]))
    end
    share_seen, share_at, share_from, info.share, info.spot = seen, H.now(), at, best, spot
end

local function share_step(at: Pt)
    if share_off then
        return
    end
    if cur_class ~= nil then
        if info.share ~= nil or next(share_seen) ~= nil then
            share_clear()
        end
        return
    end
    local s = info.share or info.spot
    if s ~= nil and dist2(s.at, at) > s.meters + SHARE_NEAR then
        share_clear()
    end
    local now = H.now()
    local r = share_reply
    share_reply = nil
    if r ~= nil and r.ok == true and type(r.vehicles) == "table" then
        share_update(r, at)
    elseif r ~= nil and r.error == "game version not supported" then
        share_off = true
        share_clear()
        log("shared bikes off: the plugin does not support this game version")
        return
    elseif now - share_at > SHARE_STALE then
        share_seen, info.share, info.spot = {}, nil, nil
    end
    if now >= share_next then
        share_next = now + SHARE_EVERY
        share_id += 1
        local models = {}
        for model in SHARE_MODELS do
            table.insert(models, model)
        end
        H.events.emit("lmaps.vehicles.request", { id = share_id, models = table.concat(models, ",") })
    end
end

-- Is the vehicle at this point still there? nil = unknown (too far away, no recent data).
function Drive.parked(at: Pt): boolean?
    if plan == nil or cur_class ~= nil then
        return nil
    end
    local mine = ridden.bike
    if mine ~= nil and mine.at ~= nil and dist2(mine.at, at) <= PARKED_SAME then
        return true
    end
    if H.now() - share_at > SHARE_STALE then
        return nil
    end
    for _, list in share_seen do
        for _, p in list do
            if dist2(p, at) <= PARKED_SAME then
                return true
            end
        end
    end
    local far = math.sqrt(dist2(share_from, at) ^ 2 + (share_from[3] - at[3]) ^ 2)
    return if far < Calc.SPOT_SEEN then false else nil
end

function Drive.go(target: Pt, px: number, py: number, pz: number)
    local p, at = plan, { px, py, pz }
    ridden_step(at)
    share_step(at)
    if p == nil or dist2(p.target, target) > Calc.TARGET_MOVED then
        plan_start(target, at)
        return
    end
    if cur_class == nil and not plan_busy() and dist2(p.from, at) > REPLAN_MOVED then
        plan_start(target, at)
    end
end

function Drive.stop(why: string)
    Drive.ride_stop(why)
    local p = plan
    if p == nil then
        return
    end
    release(p)
    plan = nil
    share_clear()
    info.car_at = nil
    end_trip(why)
end

-- The same table every time, updated on each call. Times are real seconds.
--   state             "none" / "planning" / "ready" / "failed"
--   car_s, bike_s     whole route by car, by bicycle; live_s = time left while driving
--   share             a parked vehicle nearby that can be used; spot = a rental spot farther away
--   car_at            the player's car
function Drive.info(): typeof(info)
    local p = plan
    if p == nil then
        info.state, info.meters, info.car_s, info.bike_s = "none", 0, nil, nil
        return info
    end
    info.state = if p.phase == "ready" or p.phase == "failed" then p.phase else "planning"
    info.meters = p.len
    if p.phase ~= "ready" then
        info.car_s, info.bike_s = nil, nil
        return info
    end
    local car: number? = if cur_class ~= nil and Calc.drive_group(cur_class) ~= "bike" then cur_class
        else Calc.drive_last_car()
    info.car_s = (Calc.drive_seconds(car, p.ref1, p.ref2))
    info.bike_s = (Calc.drive_seconds(nil, p.ref1, p.ref2, "bike"))
    return info
end

return Drive
