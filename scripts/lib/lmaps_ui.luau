--!strict
-- The user interface: draws the pages on the phone, reads the buttons, shows notifications.
--
-- The phone model's screen is a render target. The mod creates its own (512 x 1024), puts it in place of the phone's, and
-- draws into it every frame with VISE's ui_kit_draw. Coordinates are 540 x 1080 units.
--
-- A frame may draw at most 360 sprites. Each letter is one and a rounded rectangle is seven, so texts are kept short.
--
-- Replacing the canvas and the list of phone controls are based on Leonida Exchange 1.2.1 (MIT License,
-- Copyright (c) 2026 Geovannisz), which credits Palmshift and Phone Kit. See THIRD_PARTY_NOTICES.md.

local Draw = require("ui_kit_draw")

local Ui = {}

local RT_W, RT_H = 512, 1024
local FORMAT_RGBA8 = 28
local WARMUP_DRAWS = 3 -- frames drawn before the canvas is swapped in
local ALLOC_RETRY = 1.0
local RELEASE_DELAY = 0.5 -- seconds; the engine may still be using the canvas
local DEFAULT_RENDER_ID = 0

-- The phone's own controls, disabled while the app is open so that Back does not also close the phone.
local PHONE_CONTROLS = {
    0x911CB09E, 0x0DC15ADD, 0x6319DB71, 0x4403F97F, 0xB1DA5574, 0x05CA7C52,
    0xAD7FCC5B, 0x1AF81D9E, 0xA65EBAB4, 0x65F9EC5B, 0x82A9B758, 0xDEB34313,
    0x43DBF61F, 0x37933367, 0xC7B5340A, 0x308588E6, 0x22A3B800, 0x156F7119,
    0xD596CFB0, 0x771D6E13, 0x7C0162C0, 0x4CF871D0,
}
local CAMERA_LOOK = {
    0x3C38CE23, 0x18597A71, 0xA987235F, 0xD2047988,
    0x08F8BC6D, 0xA1EB1353, 0xC0651D40, 0x8ED92E16,
}
-- Kept disabled for a moment after closing, for the same reason.
local HOME_BACK = { 0x308588E6, 0x22A3B800, 0x156F7119, 0x4CF871D0 }
local HOME_BACK_HOLD = 0.18

local SPLASH_PATH = "leonida_maps/splash.png"
local SPLASH_SECONDS = 1.0
local SPLASH_MAX = 3.0

local ARRIVED_SHOW = 60.0
local NOTICE_SECONDS = 8

local HINT_WAYPOINT_AFTER = 3.0
local HINT_WAYPOINT_AGAIN = 7200.0
local NEARBY_R = 150.0

local C = {
    bg = { 255, 255, 255, 1 },
    text = { 32, 33, 36, 1 },
    muted = { 95, 99, 104, 1 },
    card = { 241, 243, 244, 1 },
    accent = { 26, 115, 232, 1 },
    accent_soft = { 232, 240, 254, 1 },
    line = { 218, 220, 224, 1 },
    pin = { 234, 67, 53, 1 },
    white = { 255, 255, 255, 1 },
}

local TABS = { "Picks", "Drive", "Transit", "Walk", "Bike" }
local TAB_TITLES = { "Recommended", "Driving", "Transit", "Walking", "Cycling" }
local TAB_PICKS, TAB_DRIVE, TAB_TRANSIT, TAB_WALK, TAB_BIKE = 1, 2, 3, 4, 5

export type View = {
    has_waypoint: boolean,
    since_arrived: number,
    dest_name: string?,
    walk_state: string,
    left: number?,
    lift_s: number,
    route_kind: string,
    route_short: number,
    ride: { [string]: any }?,
    walk_started: boolean,
    way: string?,
    trip: { [string]: any }?,
    transit: any,
    transit_opts: { any },
    picks: { cheap: any, easy: any, both: boolean },
    transit_live: boolean,
    stop_label: (number) -> string,
    drive: { [string]: any }?,
    fetch: { [string]: any }?,
    px: number,
    py: number,
    wx: number,
    wy: number,
}

function Ui.new_view(stop_label: (number) -> string): View
    return {
        has_waypoint = false, since_arrived = math.huge, dest_name = nil, walk_state = "planning", left = nil,
        lift_s = 0, route_kind = "walk", route_short = 0, ride = nil, walk_started = false, way = nil, trip = nil, transit = nil,
        transit_opts = {}, picks = { cheap = nil, easy = nil, both = false }, transit_live = false, stop_label = stop_label, drive = nil,
        fetch = nil, px = 0, py = 0, wx = 0, wy = 0,
    }
end

local call: any = nil
local handle_valid: any = nil
local input: any = nil
local app_name = ""
local app_icon: () -> any = function()
    return nil
end
local ui_ready: any = nil
local log: (string) -> () = function(_) end
local log_once: (string) -> () = function(_) end
local now: () -> number = function()
    return 0
end
local Calc: any = nil

local tab = TAB_PICKS
local last_wp = false
local selected = 1

local rt_id: number? = nil
local rt_entity: any = nil
local rt_original: number? = nil
local rt_draws = 0
local rt_release_at: number? = nil
local rt_adopted = false
local rt_next_try = 0.0
local home_back_until: number? = nil

local splash: any = nil
local splash_until = -math.huge
local splash_seen = true

function Ui.init(host: { [string]: any })
    call, handle_valid, input = host.call, host.handle_valid, host.input
    app_name, app_icon, ui_ready = host.app_name, host.app_icon, host.ui_ready
    log, log_once, now, Calc = host.log, host.log_once, host.now, host.calc
end

local function ride_text(r: { [string]: any }): string
    local dir = if r.up then "up" else "down"
    if r.stops <= 2 then
        return dir
    end
    if r.name ~= nil then
        return dir .. " to " .. r.name
    end
    if r.stop == r.stops then
        return dir .. " to the top stop"
    elseif r.stop == 1 then
        return dir .. " to the lowest stop"
    end
    return dir .. " to stop " .. r.stop .. " of " .. r.stops .. " from the bottom"
end

local function find_phone(): any
    local ped = call("PLAYER::PLAYER_PED_ID", "->h")
    if not handle_valid(ped) then
        return nil
    end
    local model = call("MOBILE::_GET_MOBILE_PHONE_MODEL_FOR_PED", "h->u32", ped)
    if type(model) ~= "number" or model == 0 then
        return nil
    end
    for _, name in { "ENTITY::_GET_ENTITY_ATTACHED_TO_PED_RIGHT_HAND", "ENTITY::_GET_ENTITY_ATTACHED_TO_PED_LEFT_HAND" } do
        local object = call(name, "h->h", ped)
        if handle_valid(object) and call("ENTITY::GET_ENTITY_MODEL", "h->u32", object) == model then
            return object
        end
    end
    return nil
end

local function current_target(entity: any): number?
    local id = call("HUD::_GET_ENTITY_RENDER_TARGET_ID", "h,i32->i32", entity, 0)
    return if type(id) == "number" then id else nil
end

-- The native always returns 1, so the result says nothing about success.
local function set_target(entity: any, id: number)
    call("GRAPHICS::_UPDATE_RENDER_TARGET_ON_ENTITY", "h,i32,i32->i32", entity, 0, id)
end

function Ui.canvas_restore()
    if rt_id == nil then
        return
    end
    if rt_original ~= nil and rt_entity ~= nil and handle_valid(rt_entity) then
        pcall(set_target, rt_entity, rt_original)
    end
    rt_entity, rt_original, rt_draws = nil, nil, 0
    rt_release_at = now() + RELEASE_DELAY
end

local function free_canvas()
    pcall(call, "GRAPHICS::_DEALLOCATE_RENDER_TARGET", "i32->", rt_id)
    rt_id, rt_release_at = nil, nil
end

function Ui.canvas_release_due()
    if rt_adopted then
        rt_adopted = false
        rt_release_at = now() + RELEASE_DELAY
    end
    if rt_id ~= nil and rt_release_at ~= nil and now() >= rt_release_at then
        free_canvas()
    end
end

function Ui.canvas_id(): number?
    return rt_id
end

function Ui.canvas_adopt(id: number?)
    rt_id, rt_adopted = id, id ~= nil
end

function Ui.canvas_unload(was_open: boolean, handed_over: boolean)
    if not was_open and not handed_over and rt_id ~= nil and rt_release_at ~= nil then
        free_canvas()
    end
end

function Ui.preload()
    pcall(Draw.begin_frame, 0)
    local ok, picture = pcall(Draw.picture, SPLASH_PATH)
    splash = if ok then picture else nil
    if splash == nil then
        log_once("splash not loaded: " .. tostring(picture))
    end
end

local function splash_on(): boolean
    return splash ~= nil and now() < splash_until
end

function Ui.sprite_peaks(): (number, number)
    return Draw.state.peak, Draw.state.dropped_peak
end

local function disable_controls(keys: { number }, flag: boolean)
    for _, key in keys do
        call("PAD::DISABLE_CONTROL_ACTION", "i32,u32,b->", 0, key, flag)
    end
end

local function pressed(pad: string, key: string): boolean
    return input.pad_just_pressed(pad) or input.just_pressed(key)
end

function Ui.hold_home_back()
    home_back_until = now() + HOME_BACK_HOLD
end

function Ui.guard_home_back()
    if home_back_until == nil then
        return
    end
    if input.is_down("BACKSPACE") or input.pad_is_down("B") then
        home_back_until = now() + 0.10
    elseif now() >= home_back_until then
        home_back_until = nil
        return
    end
    disable_controls(HOME_BACK, false)
end

local function game_time(sec: number): string
    return Calc.fmt_game_time(Calc.gmin(sec))
end

local function arrive_at(sec: number): string
    return Calc.fmt_clock(Calc.arrive_min(sec))
end

local function final_walk(t: { [string]: any }): boolean
    return t.phase == "to_dest" and t.to == nil
end

local function on_transit(v: View): boolean
    return v.trip ~= nil and not final_walk(v.trip :: { [string]: any })
end

local function going(t: { [string]: any }): string?
    if t.phase ~= "to_stop" and t.phase ~= "to_dest" then
        return nil
    elseif final_walk(t) and not t.out_on then
        return if t.bike2 ~= nil then "fetch" else "walk"
    elseif t.going ~= nil then
        return t.going
    end
    return if t.bike == nil then "walk" elseif t.bike.walk_m == 0 then "ride" else "fetch"
end

local function by_car(v: View, t: { [string]: any }): boolean
    local d = v.drive
    if d ~= nil and d.driving and d.mode ~= nil then
        return d.mode ~= "bike"
    end
    return t.bike ~= nil and t.bike.kind == "car"
end

local function fetch_on(v: View, page: number): { [string]: any }?
    local f = v.fetch
    return if f ~= nil and page == (if f.kind == "car" then TAB_DRIVE else TAB_BIKE) then f else nil
end

local function here_text(kind: string): string
    return "The " .. Calc.SHARE_NAMES[kind] .. " is right here. Get " .. (if kind == "car" then "in." else "on.")
end

-- Metres and seconds on foot from here to the destination, and whether they come from a real route
-- (otherwise estimated from the straight line).
local function walk_all(v: View): (number?, number?, boolean)
    if v.fetch == nil and not on_transit(v) then
        if v.walk_state == "ready" and v.left ~= nil then
            return v.left, Calc.walk_seconds(v.left :: number, v.lift_s), true
        elseif v.walk_state == "failed" then
            return nil, nil, false
        end
    end
    local m = Calc.dist2({ v.px, v.py }, { v.wx, v.wy }) * v.transit.WALK_DETOUR
    return m, Calc.walk_seconds(m, 0), false
end

local function aboard_text(v: View): string?
    local d, t = v.drive, v.trip
    local how
    if t ~= nil and t.phase == "ride" then
        how = "on the " .. t.kind.vehicle
    elseif v.walk_state ~= "vehicle" then
        return nil
    else
        how = if d ~= nil and d.driving and d.mode == "bike" then "riding" else "in a vehicle"
    end
    return "You are " .. how .. ". Times are from where you are now."
end

local function drive_seconds(v: View, page: number): (number?, boolean)
    local d = v.drive
    if d == nil or d.state ~= "ready" then
        return nil, false
    end
    local bike = page == TAB_BIKE
    if d.driving and d.live_s ~= nil and (d.mode == "bike") == bike then
        return d.live_s, true
    end
    return if bike then d.bike_s else d.car_s, false
end

type Recommended = {
    order: { number }, fastest: number?, secs: { [number]: number? }, titles: { [number]: string }, subs: { [number]: string },
}
local rec: Recommended? = nil
local rec_top: number? = nil
local rec_wx, rec_wy = 0.0, 0.0

local function option_text(op: any): string
    local leg = op.legs[1]
    local ride = if #op.legs > 1 then "1 transfer" elseif leg.kind.id == "bus" then Calc.cap(leg.label) else leg.name
    if op.bike ~= nil then
        ride = Calc.cap(Calc.SHARE_NAMES[op.bike.kind] or "ride") .. " + " .. ride
    end
    if op.bike2 ~= nil then
        ride ..= " + " .. Calc.cap(Calc.SHARE_NAMES[op.bike2.kind])
    end
    return "$" .. op.fare .. " · " .. ride
end

local ROW_TRIP = 6

local function same_plan(v: View, t: { [string]: any }, op: any): boolean
    local first = if t.phase == "to_dest" then t.leg + 1 else t.leg
    if #op.legs ~= #t.legs - first + 1 or (op.bike2 ~= nil) ~= (t.bike2 ~= nil) then
        return false
    end
    for k, leg in op.legs do
        local mine = t.legs[first + k - 1]
        if leg.line ~= mine.line or (leg.board ~= mine.board and not (k == 1 and t.phase == "ride")) then
            return false
        end
    end
    local by, kind = going(t), if op.bike ~= nil then op.bike.kind else "own"
    if by == "fetch" then
        return kind == t.bike.kind
    end
    return kind == "own" or (kind == "car" and by == "ride" and by_car(v, t))
end

local CHEAP_TITLE, EASY_TITLE = "Cheap", "Less walking"
local BOTH_TITLE = "Easy & cheap"
local function plan_title(v: View, op: any): string
    local p = v.picks
    if op ~= nil and op == p.cheap then
        return if p.both then BOTH_TITLE else CHEAP_TITLE
    end
    return if op ~= nil and op == p.easy then EASY_TITLE else "Transit"
end
local trip_title = "Transit"
local function start_trip(v: View, n: number): (string, number)
    trip_title = plan_title(v, v.transit_opts[n])
    return "trip", n
end

local function rec_data(v: View): Recommended
    if rec ~= nil then
        return rec
    end
    local ROW = Calc.MODE
    local secs: { [number]: number? } = {}
    local titles = { [ROW.CHEAP] = plan_title(v, v.picks.cheap), [ROW.EASY] = EASY_TITLE, [ROW.DRIVE] = "Drive", [ROW.BIKE] = "Bike", [ROW.WALK] = "Walk" }
    local subs: { [number]: string } = {}

    local t = v.trip
    local cheap, easy = v.picks.cheap, v.picks.easy
    if t ~= nil then
        cheap = if cheap ~= nil and not same_plan(v, t, cheap) then cheap else nil
        easy = if easy ~= nil and not same_plan(v, t, easy) then easy else nil
        local taken = (cheap ~= nil and trip_title == titles[ROW.CHEAP]) or (easy ~= nil and trip_title == EASY_TITLE)
        titles[ROW_TRIP], subs[ROW_TRIP] = if taken then "Current trip" else trip_title, Calc.cap(t.label)
        secs[ROW_TRIP] = t.rem
    end
    if cheap ~= nil then
        subs[ROW.CHEAP] = option_text(cheap)
    end
    if easy ~= nil then
        subs[ROW.EASY] = option_text(easy)
    end
    secs[ROW.CHEAP] = if cheap ~= nil then cheap.total_s else nil
    secs[ROW.EASY] = if easy ~= nil then easy.total_s else nil

    local left, walk_s, exact = walk_all(v)
    if left ~= nil then
        secs[ROW.WALK], subs[ROW.WALK] = walk_s, (if exact then "" else "About ") .. Calc.fmt_dist(left)
    end

    local d = v.drive
    local driving = d ~= nil and d.driving
    local share = if d ~= nil and not driving then d.share else nil
    for row, page in { [ROW.DRIVE] = TAB_DRIVE, [ROW.BIKE] = TAB_BIKE } do
        local s, live = drive_seconds(v, page)
        secs[row] = s
        subs[row] = if live then "Time left" elseif s ~= nil then Calc.fmt_dist((d :: { [string]: any }).meters) else ""
    end
    local bike_s = secs[ROW.BIKE]
    if bike_s ~= nil and share ~= nil then
        secs[ROW.BIKE] = bike_s + Calc.walk_seconds(share.meters * v.transit.WALK_DETOUR, 0)
        subs[ROW.BIKE] = Calc.cap(Calc.SHARE_NAMES[share.kind]) .. " " .. Calc.fmt_dist(share.meters) .. " away"
    end

    local riding = driving and (d :: { [string]: any }).mode == "bike"
    local on = if t ~= nil then ROW.CHEAP elseif riding then ROW.BIKE elseif driving then ROW.DRIVE
        elseif v.way == "bike" then ROW.BIKE elseif v.way == "drive" then ROW.DRIVE elseif v.way == "walk" then ROW.WALK else nil
    if Calc.dist2({ v.wx, v.wy }, { rec_wx, rec_wy }) > Calc.TARGET_MOVED then
        rec_top, rec_wx, rec_wy = nil, v.wx, v.wy
    end
    local res = Calc.recommend({ dist = Calc.dist2({ v.px, v.py }, { v.wx, v.wy }), cheap = cheap, easy = easy,
        walk_s = secs[ROW.WALK], car_s = secs[ROW.DRIVE], bike_s = bike_s,
        fetch_m = if riding then 0 elseif share ~= nil then share.meters else nil, on = on }, rec_top)
    local order, fastest = res.order, res.fastest
    if t == nil then
        rec_top = res.top
    else
        if cheap == nil then
            table.remove(order, table.find(order, ROW.CHEAP))
        end
        table.insert(order, 1, ROW_TRIP)
        if t.rem ~= nil and (fastest == nil or t.rem <= (secs[fastest] :: number)) then
            fastest = ROW_TRIP
        end
    end
    local out: Recommended = { order = order, fastest = fastest, secs = secs, titles = titles, subs = subs }
    rec = out
    return out
end

local function row_tab(row: number): (number, string)
    local ROW = Calc.MODE
    if row == ROW.DRIVE then
        return TAB_DRIVE, "drive"
    elseif row == ROW.BIKE then
        return TAB_BIKE, "bike"
    elseif row == ROW.WALK then
        return TAB_WALK, "walk"
    end
    return TAB_TRANSIT, "trip"
end

local function watch_waypoint(v: View)
    if v.has_waypoint and not last_wp then
        tab, selected = TAB_PICKS, 1
    end
    last_wp = v.has_waypoint
end

local function on_foot(v: View): boolean
    local d, t = v.drive, v.trip
    return v.has_waypoint and not (d ~= nil and d.driving) and v.walk_state ~= "vehicle"
        and not (t ~= nil and t.phase == "ride")
end

local function share_offer(v: View): { [string]: any }?
    local d = v.drive
    return if d ~= nil and fetch_on(v, TAB_BIKE) == nil and on_foot(v) then d.share else nil
end

local function middle_items(v: View): number
    if tab == TAB_PICKS then
        return #rec_data(v).order
    elseif tab == TAB_WALK or tab == TAB_DRIVE then
        return 0
    elseif tab == TAB_BIKE then
        return if share_offer(v) ~= nil then 1 else 0
    elseif v.trip ~= nil then
        return 0
    end
    return #v.transit_opts
end

local function route_items(v: View): number
    return if v.has_waypoint then 2 + middle_items(v) else 1
end

local seen_tab, seen_items = 0, 0
-- Items come and go while a page is open; the selection stays on the same item.
local function keep_selection(v: View): number
    local row = if rec ~= nil then rec.order[selected - 1] else nil
    rec = nil
    local items = route_items(v)
    if tab == seen_tab then
        if selected > 1 and selected == seen_items then
            selected = items
        elseif tab == TAB_PICKS and row ~= nil then
            if row == Calc.MODE.EASY and v.picks.both then
                row = Calc.MODE.CHEAP
            end
            selected = if v.has_waypoint then (table.find(rec_data(v).order, row) or 0) + 1 else 1
        elseif items ~= seen_items and selected >= items then
            selected = 1
        end
    end
    selected = math.min(selected, items)
    seen_tab, seen_items = tab, items
    return items
end

local OPEN_GUARD = 0.3
local opened_at = -math.huge

function Ui.opened()
    opened_at = now()
    rt_next_try = 0.0
    splash_until, splash_seen = opened_at + SPLASH_MAX, false
end

function Ui.shows_transit(v: View): boolean
    return not v.has_waypoint or tab == TAB_PICKS or tab == TAB_TRANSIT
end

local function confirm(v: View): (string?, number?)
    local items = route_items(v)
    if selected == 1 then
        tab = TAB_PICKS
        return "choose_destination", nil
    elseif not v.has_waypoint then
        return nil, nil
    elseif selected == items then
        return "end_route", nil
    elseif tab == TAB_PICKS then
        local row = rec_data(v).order[selected - 1]
        local way
        tab, way = row_tab(row)
        selected = 1
        if way ~= "trip" then
            return if way == v.way then "page" else way, nil
        elseif row == ROW_TRIP then
            return "page", nil
        end
        local n = table.find(v.transit_opts, if row == Calc.MODE.EASY then v.picks.easy else v.picks.cheap)
        if n == nil then
            return "page", nil
        end
        return start_trip(v, n)
    elseif tab == TAB_BIKE then
        selected = 1
        return "share", nil
    end
    local n = selected - 1
    selected = 1
    return start_trip(v, n)
end

-- Reads the buttons and returns a command for the main script, with an optional argument:
-- "back", "page", "choose_destination", "end_route", "walk", "drive", "bike", "share", "trip" (n = which plan).
-- map_mode = the map is open: only Back is reported.
function Ui.keys(v: View, map_mode: boolean): (string?, number?)
    watch_waypoint(v)
    local items = keep_selection(v)
    if map_mode then
        if pressed("B", "BACKSPACE") or input.just_pressed("ESCAPE") then
            return "back", nil
        end
        return nil, nil
    end
    local covered = splash_on()
    if not covered and pressed("B", "BACKSPACE") then
        return "back", nil
    end
    disable_controls(CAMERA_LOOK, true)
    disable_controls(PHONE_CONTROLS, false)
    if covered then
        return nil, nil
    end
    local step = 0
    if pressed("DPAD_UP", "UP") then
        selected = math.max(1, selected - 1)
    elseif pressed("DPAD_DOWN", "DOWN") then
        selected = math.min(items, selected + 1)
    elseif v.has_waypoint and (pressed("LB", "LEFT") or input.pad_just_pressed("DPAD_LEFT")) then
        step = -1
    elseif v.has_waypoint and (pressed("RB", "RIGHT") or input.pad_just_pressed("DPAD_RIGHT")) then
        step = 1
    elseif pressed("A", "ENTER") and now() - opened_at > OPEN_GUARD then
        return confirm(v)
    end
    if step ~= 0 then
        tab = (tab - 1 + step) % #TABS + 1
        if selected == items then
            selected = route_items(v)
        end
        return "page", nil
    end
    return nil, nil
end

-- Looks like a text message, but is not stored in the phone. The last two arguments (picture, duration)
-- are needed: without them messages are never freed, and after 32 no more appear.
local NOTIFY = "VISE::_PHONE_NOTIFY"
local NOTIFY_SMS = 1

local function cstr(s: string): buffer
    local b = buffer.create(#s + 1)
    buffer.writestring(b, 0, s)
    return b
end

function Ui.notice(text: string)
    if not ui_ready() then
        log("notice not shown: " .. text)
        return
    end
    local name = cstr(app_name)
    local ok = pcall(call, NOTIFY, "u32,buf,buf,buf,u32,u64,u32->u32", 0, name, name, cstr(text), NOTIFY_SMS,
        app_icon() or 0, NOTICE_SECONDS * 1000)
    log((if ok then "notice shown: " else "notice failed: ") .. text)
end

local h_trip: any = nil
local h_phase: string? = nil
local h_here = false
local h_had_wp = false
local h_wp_since = 0.0
local h_wp_next = 0.0
local h_near: any = nil
local h_ride: string? = nil

-- Call every 0.5 s. Reminders during a trip come from lmaps_transit_trip.
function Ui.hints(v: View, app_open: boolean, routed: boolean, veh: boolean)
    watch_waypoint(v)
    local clock = now()

    local r = v.ride
    if r ~= nil then
        local text = if r.inside then ride_text(r) else nil
        if text ~= nil and text ~= h_ride then
            Ui.notice("Take this elevator " .. text .. ".")
        end
        h_ride = text
    end

    local t = v.trip
    if t ~= h_trip then
        h_trip, h_phase, h_here = t, if t ~= nil then t.phase else nil, false
    elseif t ~= nil then
        local waiting = t.phase == "wait"
        local here = waiting and t.at_stop == true
        if app_open then
        elseif here and not h_here then
            Ui.notice(Calc.cap(t.label) .. " is here. Get on.")
        elseif waiting and h_phase ~= "wait" and not here and t.bus ~= nil then
            Ui.notice("Next " .. t.kind.vehicle .. " in " .. game_time(t.bus) .. ". Details in the app.")
        end
        h_phase, h_here = t.phase, here
    end

    local f = v.fetch
    if f ~= nil and f.near and f ~= h_near and not app_open then
        h_near = f
        Ui.notice(here_text(f.kind))
    end

    if v.has_waypoint and not h_had_wp then
        h_wp_since = clock
    end
    h_had_wp = v.has_waypoint
    if app_open or veh or t ~= nil then
        return
    end
    if v.has_waypoint and not routed and clock - h_wp_since >= HINT_WAYPOINT_AFTER and clock >= h_wp_next then
        h_wp_next = clock + HINT_WAYPOINT_AGAIN
        Ui.notice("You can open Leonida Maps for directions to your waypoint.")
    end
end

local function tone(sel: boolean, rest: { number }?): ({ number }, { number }, { number })
    if sel then
        return C.accent, C.white, C.white
    end
    return rest or C.card, C.text, C.muted
end

local function draw_button(W: number, y: number, text: string, sel: boolean)
    local bg, fg = tone(sel)
    Draw.round_rect(32, y, W - 64, 72, 36, bg)
    Draw.text(text, W / 2, y + 20, { size = 26, color = fg, bold = sel, align = "center" })
end

-- Draw.line is not used: the game rotates sprites the other way round, and in 0..1 coordinates, which
-- stretches them on this tall canvas.
local function draw_line(x1: number, y1: number, x2: number, y2: number, thick: number, c: { number })
    if x1 == x2 or y1 == y2 then
        Draw.line(x1, y1, x2, y2, thick, c)
        return
    end
    local k = 1080 / Draw.width()
    local dx, dy = x2 - x1, y2 - y1
    local w = math.sqrt((k * dx) ^ 2 + dy ^ 2) / k
    local h = math.sqrt(dx ^ 2 + dy ^ 2) * thick / w
    Draw.rect((x1 + x2 - w) / 2, (y1 + y2 - h) / 2, w, h, c, -math.deg(math.atan2(dy, k * dx)))
end

local function draw_tab_icon(i: number, mid: number, y: number, c: { number }, bg: { number })
    if i == TAB_PICKS then
        Draw.shape("tri_down", mid - 14, y + 10.5, 28, 22.4, c)
        Draw.shape("tri_down", mid - 14, y - 2.9, 28, 22.4, c, 180)
    elseif i == TAB_DRIVE then
        Draw.rect(mid - 9, y + 5, 18, 9, c)
        Draw.rect(mid - 16, y + 12, 32, 11, c)
        Draw.shape("circle", mid - 13, y + 19, 10, 10, c)
        Draw.shape("circle", mid + 3, y + 19, 10, 10, c)
    elseif i == TAB_TRANSIT then
        Draw.rect(mid - 12, y + 1, 24, 25, c)
        Draw.rect(mid - 9, y + 5, 18, 9, bg)
        Draw.shape("circle", mid - 8, y + 18, 5, 5, bg)
        Draw.shape("circle", mid + 3, y + 18, 5, 5, bg)
        Draw.rect(mid - 11, y + 26, 5, 4, c)
        Draw.rect(mid + 6, y + 26, 5, 4, c)
    elseif i == TAB_WALK then
        Draw.shape("circle", mid - 2, y, 8, 8, c)
        draw_line(mid + 2, y + 10, mid, y + 20, 4, c)
        draw_line(mid, y + 20, mid - 6, y + 30, 4, c)
        draw_line(mid, y + 20, mid + 6, y + 30, 4, c)
        draw_line(mid + 1, y + 12, mid - 7, y + 18, 3, c)
        draw_line(mid + 1, y + 12, mid + 8, y + 17, 3, c)
    else
        Draw.shape("ring", mid - 17, y + 14, 15, 15, c)
        Draw.shape("ring", mid + 2, y + 14, 15, 15, c)
        draw_line(mid - 10, y + 21, mid - 2, y + 11, 3, c)
        draw_line(mid - 2, y + 11, mid + 9, y + 21, 3, c)
        draw_line(mid - 4, y + 11, mid + 6, y + 11, 3, c)
    end
end

local function draw_vehicle_icon(kind_id: string, mid: number, y: number, c: { number }, bg: { number })
    if kind_id == "coach" then
        Draw.rect(mid - 18, y + 4, 36, 20, c)
        Draw.rect(mid - 15, y + 8, 8, 7, bg)
        Draw.rect(mid - 5, y + 8, 8, 7, bg)
        Draw.rect(mid + 5, y + 8, 13, 7, bg)
        Draw.shape("circle", mid - 13, y + 19, 10, 10, c)
        Draw.shape("circle", mid + 4, y + 19, 10, 10, c)
        return
    elseif kind_id ~= "rail" then
        draw_tab_icon(TAB_TRANSIT, mid, y, c, bg)
        return
    end
    draw_line(mid - 7, y - 5, mid, y + 1, 2, c)
    draw_line(mid + 7, y - 5, mid, y + 1, 2, c)
    Draw.rect(mid - 9, y - 6, 18, 2, c)
    Draw.rect(mid - 12, y + 1, 24, 24, c)
    Draw.rect(mid - 9, y + 5, 18, 9, bg)
    Draw.shape("circle", mid - 8, y + 17, 5, 5, bg)
    Draw.shape("circle", mid + 3, y + 17, 5, 5, bg)
    Draw.rect(mid - 16, y + 28, 32, 3, c)
end

local function draw_leg_icon(id: string, mid: number, y: number, c: { number }, bg: { number })
    if id == "walk" then
        draw_tab_icon(TAB_WALK, mid, y, c, bg)
    elseif id == "bike" then
        draw_tab_icon(TAB_BIKE, mid, y, c, bg)
    elseif id == "car" then
        draw_tab_icon(TAB_DRIVE, mid, y, c, bg)
    else
        draw_vehicle_icon(id, mid, y, c, bg)
    end
end

local function draw_tab_bar(W: number)
    Draw.rect(0, 968, W, 2, C.line)
    local tw = (W - 40) / #TABS
    for i, name in TABS do
        local x = 20 + (i - 1) * tw
        local sel = i == tab
        local bg = if sel then C.accent_soft else C.bg
        if sel then
            Draw.round_rect(x + 4, 978, tw - 8, 86, 20, bg)
        end
        local c = if sel then C.accent else C.muted
        draw_tab_icon(i, x + tw / 2, 990, c, bg)
        Draw.text(name, x + tw / 2, 1030, { size = 20, color = c, bold = sel, align = "center" })
    end
end

local function draw_hints(y: number, items: { { string } })
    local pad = input.pad_connected()
    local x = 40
    for _, it in items do
        local key = if pad then it[1] else it[2]
        local w = Draw.text(key, x, y, { size = 20, color = C.text, bold = true })
        local w2 = Draw.text(it[3], x + w + 8, y, { size = 20, color = C.muted })
        x += w + 8 + w2 + 28
    end
end

local nearby_at = -math.huge
local nearby_stop: number? = nil
local nearby_arr: { any } = {}
local function draw_nearby(W: number, v: View)
    local T = v.transit
    local clock = now()
    if clock - nearby_at >= 1.0 then
        nearby_at = clock
        local near = T.stops_near(v.px, v.py, NEARBY_R, 1)
        nearby_stop = if near[1] ~= nil then near[1].stop else nil
        nearby_arr = if nearby_stop ~= nil then T.arrivals(nearby_stop, clock, 1) else {}
    end
    local st = nearby_stop
    if st == nil then
        return
    end
    local kind = T.lines[T.stops[st].serves[1].line].kind
    local y = 400
    Draw.text("Near you", 40, y, { size = 22, color = C.muted })
    local n = math.min(#nearby_arr, 3)
    Draw.round_rect(32, y + 36, W - 64, 84 + math.max(n, 1) * 48, 28, C.card)
    draw_vehicle_icon(kind.id, 70, y + 56, C.accent, C.card)
    Draw.text(v.stop_label(st), 104, y + 54, { size = 28, color = C.text, bold = true, max_width = W - 168 })
    if n == 0 then
        Draw.text(if v.transit_live then "No " .. kind.vehicle .. " on the way." else "Getting live times...",
            64, y + 114, { size = 24, color = C.muted })
        return
    end
    for k = 1, n do
        local a = nearby_arr[k]
        local ry = y + 110 + (k - 1) * 48
        Draw.text(T.lines[a.line].name, 64, ry, { size = 24, color = C.text, max_width = W - 300 })
        Draw.text(if a.at_stop then "Now" else game_time(a.eta_s), W - 64, ry,
            { size = 24, color = if a.at_stop then C.accent else C.text, bold = true, align = "right" })
    end
end

local function draw_home(W: number, v: View)
    Draw.text("Leonida Maps", 40, 120, { size = 52, color = C.text, bold = true })
    Draw.round_rect(32, 210, W - 64, 96, 48, C.card)
    Draw.shape("circle", 64, 244, 28, 28, C.pin)
    Draw.text("Where to?", 116, 240, { size = 30, color = C.text, bold = true })
    if v.since_arrived < ARRIVED_SHOW then
        Draw.text("You have arrived.", 40, 334, { size = 26, color = C.accent, bold = true })
    end
    draw_nearby(W, v)
    draw_hints(1000, { { "A", "Enter", "Choose on map" }, { "B", "Backspace", "Close" } })
end

local function draw_dest_bar(W: number, v: View)
    local sel = selected == 1
    local bg, fg, mg = tone(sel)
    Draw.round_rect(32, 96, W - 64, 96, 48, bg)
    Draw.shape("circle", 60, 130, 28, 28, if sel then C.white else C.pin)
    Draw.text(v.dest_name or "Dropped pin", 108, 110, { size = 28, color = fg, bold = true, max_width = W - 172 })
    Draw.text(if sel then "Change" else "Destination", 108, 148, { size = 22, color = mg })
end

local function draw_note(W: number, y: number, text: string, c: { number }?): number
    Draw.shape("circle", 44, y + 9, 10, 10, c or C.accent)
    local _, h = Draw.text(text, 66, y, { size = 22, color = c or C.text, wrap = W - 106 })
    return y + h + 14
end

local function draw_info_card(W: number, meters: number?, sec: number?, live: boolean): number
    local rows = {
        { "Distance", if meters ~= nil then Calc.fmt_dist(meters) else "--" },
        { if live then "Time left" else "Time", if sec ~= nil then game_time(sec) else "--" },
        { "Arrive", if sec ~= nil then arrive_at(sec) else "--" },
    }
    local h = 30 + #rows * 60
    Draw.round_rect(32, 300, W - 64, h, 28, C.card)
    for i, r in rows do
        local y = 324 + (i - 1) * 60
        Draw.text(r[1], 64, y + 4, { size = 24, color = C.muted })
        Draw.text(r[2], W - 64, y, { size = 28, color = C.text, bold = true, align = "right" })
    end
    return 300 + h
end

local function draw_fetch(W: number, y: number, v: View, f: { [string]: any }): number
    local name = Calc.SHARE_NAMES[f.kind]
    if f.near then
        return draw_note(W, y, here_text(f.kind))
    elseif v.walk_state == "failed" then
        return draw_note(W, y, "No walking route to the " .. name .. ".", C.pin)
    elseif v.walk_state == "ready" and v.left ~= nil then
        return draw_note(W, y, "Follow the red line to the " .. name .. ": " .. Calc.fmt_dist(v.left :: number) .. ".")
    end
    return draw_note(W, y, "Finding a way to the " .. name .. "...")
end

local function draw_drive(W: number, v: View, page: number)
    local d = v.drive
    local bike = page == TAB_BIKE
    local sec, live = drive_seconds(v, page)
    local meters = if sec ~= nil then (d :: { [string]: any }).meters else nil
    local y = draw_info_card(W, meters, sec, live) + 30
    local st = if d ~= nil then d.state else "none"
    local t, fetch = v.trip, fetch_on(v, page)
    if fetch ~= nil then
        y = draw_fetch(W, y, v, fetch)
    elseif t ~= nil and on_transit(v) and going(t) == "ride" and by_car(v, t) ~= bike then
        y = draw_note(W, y, "You are " .. (if bike then "riding" else "driving") .. " to the " .. t.to_word .. ".")
        y = draw_note(W, y, if bike then "To ride all the way instead, choose Bike on the Picks tab."
            else "To drive all the way instead, choose Drive on the Picks tab.")
    elseif st == "planning" or st == "none" then
        y = draw_note(W, y, "Finding a road route...")
    elseif st == "failed" then
        y = draw_note(W, y, "No road route found to your destination.", C.pin)
    elseif live then
        y = draw_note(W, y, "Follow the route the game shows on the map.")
    elseif aboard_text(v) ~= nil then
        y = draw_note(W, y, aboard_text(v) :: string)
    else
        y = draw_note(W, y, if bike then "Get on a bike: the game shows the route on the map."
            else "Get in a vehicle: the game shows the route on the map.")
    end
    if bike then
        local sh = share_offer(v)
        if sh ~= nil then
            if not sh.paid then
                draw_note(W, y, "Rental: $" .. v.transit.RENT[sh.kind], C.muted)
            end
            draw_button(W, 738, "Go to " .. Calc.SHARE_NAMES[sh.kind] .. " · " .. Calc.fmt_dist(sh.meters), selected == 2)
        elseif fetch == nil and on_foot(v) then
            local spot = if v.drive ~= nil then v.drive.spot else nil
            draw_note(W, y, if spot ~= nil then "Nearest " .. Calc.SHARE_NAMES[spot.kind] .. " spot: "
                .. Calc.fmt_dist(spot.meters) else "No shared bike or scooter nearby.", C.muted)
        end
    end
end

local function draw_walk(W: number, v: View)
    local st = v.walk_state
    local left, secs, exact = walk_all(v)
    local y = draw_info_card(W, left, secs, false) + 30

    local note = aboard_text(v)
    if note ~= nil then
        y = draw_note(W, y, note)
    elseif on_transit(v) or v.fetch ~= nil then
        draw_note(W, y, "To walk instead, choose Walk on the Picks tab.")
        return
    elseif st == "planning" then
        y = draw_note(W, y, "Finding a walking route...")
    elseif st == "failed" then
        y = draw_note(W, y, "No walking route found from here.", C.pin)
    else
        if v.walk_started then
            y = draw_note(W, y, "Follow the red line on the map.")
        else
            y = draw_note(W, y, "To walk there, choose Walk on the Picks tab.")
        end
        if v.route_kind == "road" then
            y = draw_note(W, y, "No sidewalks here: the route follows the road.", C.pin)
        elseif v.route_kind == "hybrid" then
            y = draw_note(W, y, "The far part follows roads until you get closer.")
        elseif v.route_short > 5 then
            y = draw_note(W, y, "No path reaches the pin: the route ends " .. Calc.fmt_dist(v.route_short) .. " short.", C.pin)
        end
        local r = v.ride
        if r ~= nil then
            y = draw_note(W, y, (if r.of > 1 then "Elevator " .. r.n .. " of " .. r.of .. ": take it "
                else "Take the elevator ") .. ride_text(r) .. ".")
        end
    end
    if left ~= nil and not exact then
        draw_note(W, y, "Estimated: the real route may be longer.", C.muted)
    end
end

local function draw_recommended(W: number, v: View)
    local b = rec_data(v)
    local pitch = if #b.order > 5 then 86 else 100
    for n, row in ipairs(b.order) do
        local y = 300 + (n - 1) * pitch - (100 - pitch) // 3
        local sel = selected == n + 1
        local bg, fg, mg = tone(sel, C.bg)
        local hl = if sel then C.white else C.accent
        if sel then
            Draw.round_rect(24, y + (100 - pitch) // 3 - 4, W - 48, pitch - 4, 28, bg)
        elseif n > 1 and selected ~= n then
            Draw.rect(32, y + (100 - pitch) // 3 - 2, W - 64, 2, C.line)
        end
        draw_tab_icon(row_tab(row), 64, y + 30, hl, bg)
        Draw.text(b.titles[row], 104, y + 18, { size = 28, color = fg, bold = true })
        local tag = if row == b.fastest then (if n == 1 then "Pick · Fastest" else "Fastest") elseif n == 1 then "Pick" else nil
        local tw = if tag ~= nil then Draw.text(tag, 104, y + 56, { size = 20, color = hl, bold = true }) + 16 else 0
        local s = b.secs[row]
        Draw.text(if s ~= nil then game_time(s) else "--", W - 40, y + 16, { size = 28, color = if s ~= nil then fg else mg,
            bold = s ~= nil, align = "right" })
        if s ~= nil then
            Draw.text(b.subs[row], W - 40, y + 54, { size = 22, color = mg, align = "right", max_width = W - 40 - 104 - tw })
        end
    end
end

local function draw_bus_option(W: number, y: number, op: any, sel: boolean, v: View): number
    local bg, fg, mg = tone(sel)
    local h = if sel then 136 else 104
    Draw.round_rect(32, y, W - 64, h, 28, bg)
    local car = op.bike ~= nil and op.bike.kind == "car"
    local n = 0
    local function icon(id: string)
        local mid = 70 + n * 56
        draw_leg_icon(id, mid, y + 18, fg, bg)
        if n > 0 then
            Draw.shape("chevron_right", mid - 38, y + 23, 20, 20, mg)
        end
        n += 1
    end
    if op.bike ~= nil then
        icon(if car then "car" else "bike")
    end
    for _, leg in op.legs do
        icon(leg.kind.id)
    end
    if op.bike2 ~= nil then
        icon("bike")
    end
    local tw = Draw.text(game_time(op.total_s), W - 60, y + 16, { size = 30, color = fg, bold = true,
        align = "right" })
    local transfer = #op.legs > 1
    if not transfer then
        local x = 44 + n * 56
        Draw.text(op.legs[1].name, x, y + 16, { size = 30, color = fg, bold = true, max_width = W - 60 - tw - 24 - x })
    end
    local at, walk, bike, wait, ride = 0.0, 0.0, 0.0, 0.0, 0.0
    local function part(s: number): number
        local m = Calc.gmin(s, at)
        at += s
        return m
    end
    for _, leg in op.legs do
        walk += part(Calc.walk_seconds(leg.walk_m, leg.lift_s))
        bike += part(leg.bike_s)
        wait += part(leg.wait_s)
        ride += part(leg.ride_s)
    end
    walk += part(Calc.walk_seconds(op.walk2_m, 0))
    if op.bike2 ~= nil then
        bike += part(op.bike2_s)
    end
    Draw.text(string.format("$%d · Walk %d%s · wait %d · ride %dm", op.fare, math.round(walk),
        if op.bike ~= nil or op.bike2 ~= nil then string.format(" · %s %d", if car then "drive" else "bike", math.round(bike)) else "", math.round(wait), math.round(ride)), 60, y + 62, { size = 22, color = mg })
    if not sel then
        return h
    end
    local arrive = "Arrive " .. arrive_at(op.total_s)
    arrive ..= " · " .. (if transfer then op.legs[1].name .. " " else "") .. "from " .. v.stop_label(op.board)
    Draw.text(arrive, 60, y + 96, { size = 22, color = mg, max_width = W - 120 })
    return h
end

local function towards(t: { [string]: any }, v: View): string?
    local T = v.transit
    local l = T.lines[t.line]
    local n, s = #l.seg_len, t.bseg
    for _ = 1, n do
        s = (s + 1) % n
        local st = l.seg_stop[s + 1]
        if st > 0 then
            return v.stop_label(st)
        end
    end
    return nil
end

local function trip_steps(t: { [string]: any }, v: View): { { [string]: any } }
    local steps: { { [string]: any } } = {}
    local legs = t.legs
    local final = final_walk(t)
    local cur = if final then #legs + 1 elseif t.phase == "to_dest" then t.leg + 1 else t.leg
    local walking = t.phase == "to_stop" or t.phase == "to_dest"
    local by = going(t)
    local function riding(to: string, s: number)
        local car = by_car(v, t)
        if by == "fetch" then
            local b = v.fetch or (if final and not t.out_on then t.bike2 else t.bike)
            table.insert(steps, { icon = "walk", text = "Walk to the " .. Calc.SHARE_NAMES[b.kind], s = 0, now = true, done = false })
        end
        table.insert(steps, { icon = if car then "car" else "bike", text = (if car then "Drive to " else "Ride to ") .. to, s = s, now = by == "ride", done = false })
    end
    for i, leg in legs do
        local has_walk = leg.walk_m > 0 or leg.bike_s > 0 or (i == cur and by == "ride")
        if i == cur and (by == "fetch" or by == "ride") then
            riding("the " .. leg.kind.stop_word, leg.bike_s)
        elseif has_walk then
            local change = if leg.kind.id == "rail" then "Change to the next station" else "Change to the " .. leg.kind.stop_word
            table.insert(steps, { icon = "walk", text = if i > 1 then change else "Walk to the " .. leg.kind.stop_word,
                s = Calc.walk_seconds(leg.walk_m, leg.lift_s), now = i == cur and walking, done = i < cur or (i == cur and not walking) })
        end
        local now_here = i == cur and not (walking and has_walk)
        local text = leg.name
        if now_here and t.phase == "wait" then
            text = (if t.at_stop then "Get on " else "Wait for ") .. leg.label
        elseif now_here and t.phase == "ride" then
            text = "On " .. leg.label
        end
        table.insert(steps, { icon = leg.kind.id, text = text, s = leg.wait_s + leg.ride_s, now = now_here,
            done = i < cur })
    end
    if final and (by == "fetch" or by == "ride") then
        riding("destination", t.bike2_s)
    elseif not final and t.bike2 ~= nil then
        table.insert(steps, { icon = "bike", text = Calc.cap(Calc.SHARE_NAMES[t.bike2.kind]) .. " to destination",
            s = Calc.walk_seconds(t.walk2_m, 0) + t.bike2_s, now = false, done = false })
    else
        table.insert(steps, { icon = "walk", text = "Walk to destination", s = Calc.walk_seconds(t.walk2_m, 0),
            now = final, done = false })
    end
    local tail = 0.0
    for i = #steps, 1, -1 do
        local s = steps[i]
        tail += s.s
        s.min = Calc.gmin(s.s, math.max(0, (t.rem or 0) - tail))
    end
    return steps
end

local function step_details(t: { [string]: any }, v: View): { { string } }
    local rows: { { string } } = {}
    local bus = t.bus
    local by = going(t)
    local left = v.left
    if by == "ride" then
        local line = if v.drive ~= nil then v.drive.ride else nil
        left = if line ~= nil then line.meters else nil
    end
    local distance = if by == "ride" and final_walk(t) then { "Time left", if t.rem ~= nil then game_time(t.rem) else "--" }
        else { "Distance", if left ~= nil then Calc.fmt_dist(left) else "--" }
    local bus_txt = if t.at_stop then "At the stop" elseif bus ~= nil then "in " .. game_time(bus) else "--"
    if t.phase == "to_dest" then
        local nxt = if final_walk(t) then nil else t.legs[t.leg + 1]
        if nxt ~= nil then
            table.insert(rows, { nxt.kind.stop_title, v.stop_label(nxt.board) })
        end
        table.insert(rows, distance)
    elseif t.phase == "ride" then
        table.insert(rows, { "Get off at", if t.missed then "The next stop" else v.stop_label(t.alight) })
        if not t.missed then
            table.insert(rows, { "Stops left", tostring(t.stops_left or t.nstops) })
        end
    elseif by == "fetch" then
        table.insert(rows, distance)
    elseif t.phase == "to_stop" then
        table.insert(rows, { t.kind.stop_title, v.stop_label(t.board) })
        table.insert(rows, { "Next " .. t.kind.vehicle, bus_txt })
    else
        table.insert(rows, { "Next " .. t.kind.vehicle, bus_txt })
        local dir = towards(t, v)
        if dir ~= nil then
            table.insert(rows, { "Towards", dir })
        end
    end
    return rows
end

local function draw_trip(W: number, t: { [string]: any }, v: View)
    if t.rem ~= nil then
        Draw.text("Arrive " .. arrive_at(t.rem), W - 40, 238,
            { size = 26, color = C.text, bold = true, align = "right" })
    end
    local steps, rows = trip_steps(t, v), step_details(t, v)
    local h = 28 + #steps * 44 + #rows * 34
    Draw.round_rect(32, 290, W - 64, h, 28, C.card)
    local y = 306
    for _, s in steps do
        local c = if s.now then C.accent elseif s.done then C.muted else C.text
        draw_leg_icon(s.icon, 70, y + 2, c, C.card)
        local right = W - 64
        if not s.now and not s.done then
            right -= Draw.text(Calc.fmt_game_time(s.min), right, y + 6, { size = 22, color = C.muted, align = "right" }) + 16
        end
        Draw.text(s.text, 104, y + 4, { size = 24, color = c, bold = s.now, max_width = right - 104 })
        y += 44
        if s.now then
            for _, r in rows do
                local lw = Draw.text(r[1], 104, y + 2, { size = 22, color = C.muted })
                Draw.text(r[2], W - 64, y + 2, { size = 22, color = C.text, bold = true, align = "right",
                    max_width = W - 64 - 104 - lw - 16 })
                y += 34
            end
        end
    end
    y = 290 + h + 16
    if t.phase == "ride" and t.missed then
        draw_note(W, y, "You missed your stop. Get off next.", C.pin)
    elseif not v.transit_live and not final_walk(t) then
        draw_note(W, y, "Estimated times.", C.muted)
    elseif going(t) == "ride" and final_walk(t) then
        draw_note(W, y, "Follow the route the game shows on the map.")
    elseif going(t) == "ride" then
        draw_note(W, y, if by_car(v, t) then "Drive along the line, then park." else "Ride along the line, then get off.")
    elseif t.phase == "to_stop" or t.phase == "to_dest" then
        draw_note(W, y, "Follow the red line on the map.")
    elseif t.phase == "ride" then
        draw_note(W, y, if t.kind.game_line or t.leg < #t.legs then "We'll tell you when to get off."
            else "Get off where the green line ends.")
    end
end

local function draw_transit(W: number, v: View)
    local t = v.trip
    if t ~= nil then
        draw_trip(W, t, v)
        return
    end
    local opts = v.transit_opts
    if #opts == 0 then
        draw_note(W, 300, "No bus or train is better than walking for this trip.", C.muted)
        return
    end
    local y = 290
    for k, op in opts do
        y += draw_bus_option(W, y, op, selected == k + 1, v) + 14
    end
    y += 8
    if not opts[1].live then
        draw_note(W, y, "Estimated waits.", C.muted)
    end
end

local function draw_route_page(W: number, v: View)
    draw_dest_bar(W, v)
    Draw.text(TAB_TITLES[tab], 40, 226, { size = 40, color = C.text, bold = true })
    if tab == TAB_WALK then
        draw_walk(W, v)
    elseif tab == TAB_PICKS then
        draw_recommended(W, v)
    elseif tab == TAB_TRANSIT then
        draw_transit(W, v)
    else
        draw_drive(W, v, tab)
    end
    draw_button(W, 826, "End route", selected == route_items(v))
    if tab ~= TAB_TRANSIT and not (tab == TAB_PICKS and #rec_data(v).order > 5) then
        draw_hints(926, { { "LB/RB", "Left/Right", "Mode" }, { "A", "Enter", "Select" }, { "B", "Backspace", "Close" } })
    end
    draw_tab_bar(W)
end

local function draw_screen(v: View)
    local W = Draw.width()
    if splash_on() then
        Draw.image(splash, 0, 0, W, 1080)
        return
    end
    Draw.rect(0, 0, W, 1080, C.bg)
    if v.has_waypoint then
        draw_route_page(W, v)
    else
        draw_home(W, v)
    end
end

local function render_into_target(id: number, v: View)
    Draw.begin_frame(nil)
    Draw.set_screen(RT_W, RT_H)
    call("HUD::SET_TEXT_RENDER_ID", "i32->", id)
    local ok, err = pcall(draw_screen :: any, v)
    call("HUD::SET_TEXT_RENDER_ID", "i32->", DEFAULT_RENDER_ID)
    Draw.end_frame()
    if not ok then
        log_once("draw failed: " .. tostring(err))
    end
end

function Ui.canvas_tick(v: View): boolean
    local entity = find_phone()
    if entity == nil then
        return false
    end
    if rt_entity ~= nil and rt_entity ~= entity then
        Ui.canvas_restore()
    end

    if rt_id == nil then
        if now() < rt_next_try then
            return true
        end
        rt_next_try = now() + ALLOC_RETRY
        local id = call("GRAPHICS::_ALLOCATE_RENDER_TARGET", "i32,i32,i32,b->i32", RT_W, RT_H, FORMAT_RGBA8, false)
        if type(id) ~= "number" or id <= 0 then
            log_once("render target allocation failed")
            return true
        end
        rt_id, rt_next_try = id, 0.0
        log("render target allocated: " .. tostring(id))
    end
    rt_release_at = nil
    rt_entity = entity
    local id = rt_id :: number

    if rt_draws >= WARMUP_DRAWS then
        local cur = current_target(entity)
        if cur ~= id and cur ~= nil and cur > 0 and (rt_original == nil or cur == rt_original) then
            if rt_original == nil then
                log("swapping phone render target " .. tostring(cur) .. " -> " .. tostring(id))
            end
            rt_original = cur
            set_target(entity, id)
        end
        if not splash_seen then
            splash_seen = true
            splash_until = math.min(splash_until, now() + SPLASH_SECONDS)
        end
    end

    render_into_target(id, v)
    rt_draws += 1
    return true
end

return Ui
