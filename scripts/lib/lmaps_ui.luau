--!strict
-- The user interface: draws the pages on the phone, reads the buttons, shows notifications.
--
-- The phone model's screen is a render target. The mod creates its own (512 x 1024), puts it in place of the phone's, and
-- draws into it every frame with VISE's ui_kit_draw. Coordinates are 540 x 1080 units.
--
-- A frame may draw at most 360 sprites. Each letter is one and a rounded rectangle is one or three, so texts are kept short.
--
-- Replacing the canvas and the list of phone controls are based on Leonida Exchange 1.2.1 (MIT License,
-- Copyright (c) 2026 Geovannisz), which credits Palmshift and Phone Kit. See THIRD_PARTY_NOTICES.md.

local Draw = require("ui_kit_draw")
local Atlas = require("lmaps_ui_atlas")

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

local SHAPES_PATH = "leonida_maps/shapes.png"
local SPLASH_PATH = "leonida_maps/splash.png"
local SPLASH_SECONDS = 1.0
local SPLASH_MAX = 3.0

local ARRIVED_SHOW = 60.0
local NOTICE_SECONDS = 8

local LANGUAGE_POLL = 1.0

local HINT_WAYPOINT_AFTER = 3.0
local HINT_WAYPOINT_AGAIN = 7200.0
local NEARBY_R = 150.0

local HOME_SCENES = {
    { from = 0, name = "night", ink = { 255, 255, 255, 1 } },
    { from = 5 * 60 + 30, name = "dusk", ink = { 52, 26, 72, 1 } },
    { from = 7 * 60, name = "day", ink = { 14, 30, 60, 1 } },
    { from = 17 * 60 + 30, name = "dusk", ink = { 52, 26, 72, 1 } },
    { from = 20 * 60, name = "night", ink = { 255, 255, 255, 1 } },
}

local C = {
    bg = { 255, 255, 255, 1 },
    text = { 32, 33, 36, 1 },
    muted = { 68, 71, 70, 1 },
    card = { 206, 216, 232, 1 },
    accent = { 11, 87, 208, 1 },
    accent_soft = { 211, 227, 253, 1 },
    line = { 190, 195, 201, 1 },
    pin = { 234, 67, 53, 1 },
    white = { 255, 255, 255, 1 },
    done = { 98, 106, 116, 1 },
    bar_walk = { 120, 130, 145, 1 },
    bar_wait = { 178, 196, 226, 1 },
    home_box = { 255, 255, 255, 0.94 },
    home_row = { 255, 255, 255, 0.86 },
}

local INK = { 28, 28, 30, 1 }
local LINE_COLORS: { [string]: { { number } } } = {
    ["1050"] = { { 200, 40, 46, 1 }, C.white },
    ["1024"] = { { 32, 33, 36, 1 }, C.white },
    ["1032"] = { { 208, 88, 14, 1 }, C.white },
    ["1071"] = { { 58, 125, 208, 1 }, C.white },
    ["1618"] = { { 236, 190, 40, 1 }, INK },
    ["A55"] = { { 70, 200, 155, 1 }, INK },
    ["1029"] = { { 38, 34, 88, 1 }, C.white },
    ["69"] = { { 190, 56, 160, 1 }, C.white },
    ["420"] = { { 76, 200, 32, 1 }, INK },
    ["LC"] = { { 104, 52, 196, 1 }, C.white },
    ["N02"] = { { 164, 108, 54, 1 }, C.white },
    ["Mule Airport Line"] = { { 78, 154, 32, 1 }, C.white },
    ["Mule City Line"] = { { 226, 118, 14, 1 }, C.white },
    ["Central Line"] = { { 226, 130, 180, 1 }, C.white },
    ["Amloco Railway"] = { { 190, 40, 44, 1 }, C.white },
    ["State Loop"] = { { 228, 176, 36, 1 }, INK },
    ["Keys Loop"] = { { 56, 140, 204, 1 }, C.white },
    ["Capri Loop"] = { { 36, 48, 74, 1 }, C.white },
    ["Hamlet Loop"] = { { 36, 48, 74, 1 }, C.white },
}

local TABS = { "Picks", "Drive", "Transit", "Walk", "Bike" }
local TAB_TITLES = { "Recommended", "Driving", "Transit", "Walking", "Cycling" }
local TAB_PICKS, TAB_DRIVE, TAB_TRANSIT, TAB_WALK, TAB_BIKE = 1, 2, 3, 4, 5
local TAB_ICONS = { "picks", "car", "bus", "walk", "bike" }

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
local Lang: any = nil
local L: (string, ...any) -> string = function(en) return en end

local tab = TAB_PICKS
local last_wp = false
local selected = 1
local others = false

local rt_id: number? = nil
local rt_entity: any = nil
local rt_original: number? = nil
local rt_draws = 0
local rt_release_at: number? = nil
local rt_adopted = false
local rt_next_try = 0.0
local home_back_until: number? = nil

local shapes: any = nil
local splash: any = nil
local home_art: { [string]: any } = {}
local splash_until = -math.huge
local splash_seen = true

function Ui.init(host: { [string]: any })
    call, handle_valid, input = host.call, host.handle_valid, host.input
    app_name, app_icon, ui_ready = host.app_name, host.app_icon, host.ui_ready
    log, log_once, now, Calc = host.log, host.log_once, host.now, host.calc
    Lang, L = host.lang, host.lang.t
end

local function ride_text(r: { [string]: any }): string
    local dir = if r.up then "up" else "down"
    if r.stops <= 2 then
        return L(dir)
    end
    if r.name ~= nil then
        return L(dir .. " to {1}", L(r.name))
    end
    if r.stop == r.stops then
        return L(dir .. " to the top stop")
    elseif r.stop == 1 then
        return L(dir .. " to the lowest stop")
    end
    return L(dir .. " to stop {1} of {2} from the bottom", r.stop, r.stops)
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

local preloaded = false

function Ui.preload()
    pcall(Draw.begin_frame, 0)
    local function load(path: string): any
        local ok, picture = pcall(Draw.picture, path)
        if not ok or picture == nil then
            log_once(path .. " not loaded: " .. tostring(picture))
            return nil
        end
        return picture
    end
    splash, shapes = load(SPLASH_PATH), load(SHAPES_PATH)
    for _, scene in HOME_SCENES do
        home_art[scene.name] = load("leonida_maps/home_" .. scene.name .. ".png")
    end
    preloaded = true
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

local function real_time(sec: number): string
    local s = math.max(1, math.round(sec))
    return if s < 60 then L("{1} s", s) else Calc.fmt_game_time(s / 60)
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

local function seg_vehicle(t: { [string]: any }): { [string]: any }?
    return if final_walk(t) and not t.out_on then t.bike2 else t.bike
end

local function by_car(v: View, t: { [string]: any }): boolean
    local d = v.drive
    if d ~= nil and d.driving and d.mode ~= nil then
        return d.mode ~= "bike"
    end
    local b = seg_vehicle(t)
    return b ~= nil and b.kind == "car"
end

local function fetch_on(v: View, page: number): { [string]: any }?
    local f = v.fetch
    return if f ~= nil and page == (if f.kind == "car" then TAB_DRIVE else TAB_BIKE) then f else nil
end

local function here_text(kind: string): string
    return L(if kind == "car" then "The {1} is right here. Get in." else "The {1} is right here. Get on.", L(Calc.SHARE_NAMES[kind]))
end

local function stop_name(v: View, i: number): string
    return L(v.stop_label(i))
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
    if t ~= nil and t.phase == "ride" then
        return L("You are on the {1}. Times are from where you are now.", L(t.kind.vehicle))
    elseif v.walk_state ~= "vehicle" then
        return nil
    end
    return L(if d ~= nil and d.driving and d.mode == "bike" then "You are riding. Times are from where you are now."
        else "You are in a vehicle. Times are from where you are now.")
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
    plans: { [number]: any },
}
local rec: Recommended? = nil
local rec_top: number? = nil
local rec_wx, rec_wy = 0.0, 0.0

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
    others = false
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
    local plans: { [number]: any } = {}

    local t = v.trip
    local cheap, easy = v.picks.cheap, v.picks.easy
    if t ~= nil then
        cheap = if cheap ~= nil and not same_plan(v, t, cheap) then cheap else nil
        easy = if easy ~= nil and not same_plan(v, t, easy) then easy else nil
        local taken = (cheap ~= nil and trip_title == titles[ROW.CHEAP]) or (easy ~= nil and trip_title == EASY_TITLE)
        titles[ROW_TRIP], plans[ROW_TRIP] = if taken then "Current trip" else trip_title, t
        secs[ROW_TRIP] = t.rem
    end
    plans[ROW.CHEAP], plans[ROW.EASY] = cheap, easy
    secs[ROW.CHEAP] = if cheap ~= nil then cheap.total_s else nil
    secs[ROW.EASY] = if easy ~= nil then easy.total_s else nil

    local left, walk_s, exact = walk_all(v)
    if left ~= nil then
        secs[ROW.WALK], subs[ROW.WALK] = walk_s, if exact then Calc.fmt_dist(left) else L("About {1}", Calc.fmt_dist(left))
    end

    local d = v.drive
    local driving = d ~= nil and d.driving
    local share = if d ~= nil and not driving then d.share else nil
    for row, page in { [ROW.DRIVE] = TAB_DRIVE, [ROW.BIKE] = TAB_BIKE } do
        local s, live = drive_seconds(v, page)
        secs[row] = s
        subs[row] = if live then L("Time left") elseif s ~= nil then Calc.fmt_dist((d :: { [string]: any }).meters) else ""
    end
    local bike_s = secs[ROW.BIKE]
    if bike_s ~= nil and share ~= nil then
        secs[ROW.BIKE] = bike_s + Calc.walk_seconds(share.meters * v.transit.WALK_DETOUR, 0)
        subs[ROW.BIKE] = L("{1} {2} away", Calc.cap(L(Calc.SHARE_NAMES[share.kind])), Calc.fmt_dist(share.meters))
    end

    local riding = driving and (d :: { [string]: any }).mode == "bike"
    local on = if t ~= nil then ROW.CHEAP elseif riding then ROW.BIKE elseif driving then ROW.DRIVE
        elseif v.way == "bike" then ROW.BIKE elseif v.way == "drive" then ROW.DRIVE elseif v.way == "walk" then ROW.WALK else nil
    if Calc.dist2({ v.wx, v.wy }, { rec_wx, rec_wy }) > Calc.TARGET_MOVED then
        rec_top, rec_wx, rec_wy = nil, v.wx, v.wy
    end
    local res = Calc.recommend({ dist = Calc.dist2({ v.px, v.py }, { v.wx, v.wy }), cheap = cheap, easy = easy,
        walk_s = secs[ROW.WALK], car_s = secs[ROW.DRIVE], bike_s = bike_s,
        fetch_m = if riding then 0 elseif share ~= nil then share.meters else nil,
        rent = if share ~= nil and not share.paid then v.transit.RENT[share.kind] else nil, on = on }, rec_top)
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
    local out: Recommended = { order = order, fastest = fastest, secs = secs, titles = titles, subs = subs, plans = plans }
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

local MAX_OTHERS = 4
local function listed_plans(v: View): { number }
    local out = {}
    for n, op in v.transit_opts do
        if v.trip == nil or (#out < MAX_OTHERS and not same_plan(v, v.trip, op)) then
            table.insert(out, n)
        end
    end
    return out
end

local function middle_items(v: View): number
    if tab == TAB_PICKS then
        return #rec_data(v).order
    elseif tab == TAB_WALK or tab == TAB_DRIVE then
        return 0
    elseif tab == TAB_BIKE then
        return if share_offer(v) ~= nil then 1 else 0
    elseif v.trip ~= nil then
        return 1 + if others then #listed_plans(v) else 0
    end
    return #v.transit_opts
end

local function route_items(v: View): number
    return if v.has_waypoint then 2 + middle_items(v) else 1
end

local function others_item(v: View): number?
    return if tab == TAB_TRANSIT and v.has_waypoint and v.trip ~= nil then route_items(v) - 1 else nil
end

local seen_tab, seen_items = 0, 0
local seen_others: number? = nil
-- Items come and go while a page is open; the selection stays on the same item.
local function keep_selection(v: View): number
    local row = if rec ~= nil then rec.order[selected - 1] else nil
    rec = nil
    local items, button = route_items(v), others_item(v)
    if tab == seen_tab then
        if selected > 1 and selected == seen_items then
            selected = items
        elseif selected == seen_others then
            selected = button or 1
        elseif tab == TAB_PICKS and row ~= nil then
            if row == Calc.MODE.EASY and v.picks.both then
                row = Calc.MODE.CHEAP
            end
            selected = if v.has_waypoint then (table.find(rec_data(v).order, row) or 0) + 1 else 1
        elseif items ~= seen_items and selected >= (button or items) then
            selected = 1
        end
    end
    selected = math.min(selected, items)
    seen_tab, seen_items, seen_others = tab, items, button
    return items
end

local OPEN_GUARD = 0.3
local opened_at = -math.huge

function Ui.opened()
    opened_at = now()
    rt_next_try = 0.0
    splash_until, splash_seen = opened_at + SPLASH_MAX, false
    others = false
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
        others = false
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
    elseif selected == others_item(v) then
        others = not others
        selected = others_item(v) :: number
        seen_items, seen_others = route_items(v), selected
        return "page", nil
    end
    local n = listed_plans(v)[selected - 1]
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
        elseif selected >= route_items(v) then
            selected = 1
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

function Ui.notice(say: () -> string)
    local text, en = say(), Lang.english(say)
    if not ui_ready() then
        log("notice not shown: " .. en)
        return
    end
    local name = cstr(app_name)
    local ok = pcall(call, NOTIFY, "u32,buf,buf,buf,u32,u64,u32->u32", 0, name, name, cstr(text), NOTIFY_SMS,
        app_icon() or 0, NOTICE_SECONDS * 1000)
    log((if ok then "notice shown: " else "notice failed: ") .. en)
end

local language_at = 0.0

function Ui.language_due(): boolean
    return preloaded and now() >= language_at
end

function Ui.language(app_open: boolean)
    language_at = now() + LANGUAGE_POLL
    local want = Lang.from_game(call("LOCALIZATION::GET_CURRENT_LANGUAGE", "->u32"))
    if want == Lang.tag() then
        return
    end
    if want ~= "en" and not Draw.need_text(Lang.chars(want)) then
        if Lang.tag() ~= "en" then
            Lang.set("en")
            log("language: en until the letters for " .. want .. " are ready")
        end
        if not app_open then
            Draw.begin_frame(LANGUAGE_POLL)
            Draw.end_frame()
        end
        return
    end
    Lang.set(want)
    log("language: " .. want)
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
        local text = if r.inside then Lang.english(function() return ride_text(r) end) else nil
        if text ~= nil and text ~= h_ride then
            Ui.notice(function() return L("Take this elevator {1}.", ride_text(r)) end)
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
            Ui.notice(function() return L("{1} is here. Get on.", Calc.cap(L(t.label))) end)
        elseif waiting and h_phase ~= "wait" and not here and t.bus ~= nil then
            Ui.notice(function()
                return L("Next {1} in {2} ({3} real time). Details in the app.", L(t.kind.vehicle), game_time(t.bus), real_time(t.bus))
            end)
        end
        h_phase, h_here = t.phase, here
    end

    local f = v.fetch
    if f ~= nil and f.near and f ~= h_near and not app_open then
        h_near = f
        Ui.notice(function() return here_text(f.kind) end)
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
        Ui.notice(function() return L("You can open Leonida Maps for directions to your waypoint.") end)
    end
end

local function round_rect(x: number, y: number, w: number, h: number, r: number, c: { number })
    local by_r = Atlas.rounds[w]
    local uv = if by_r ~= nil then by_r[r] else nil
    if shapes == nil or uv == nil or h < 2 * r then
        Draw.round_rect(x, y, w, h, r, c)
    elseif h == 2 * r then
        Draw.image(shapes, x, y, w, h, c, uv)
    else
        local u1, v1, u2, v2 = uv[1], uv[2], uv[3], uv[4]
        local half = (v1 + v2) / 2
        Draw.image(shapes, x, y, w, r, c, { u1, v1, u2, half })
        Draw.rect(x, y + r, w, h - 2 * r, c)
        Draw.image(shapes, x, y + h - r, w, r, c, { u1, half, u2, v2 })
    end
end

local function tone(sel: boolean): ({ number }, { number }, { number })
    if sel then
        return C.accent, C.white, C.white
    end
    return C.card, C.text, C.muted
end

local function draw_card(W: number, y: number, h: number, sel: boolean)
    round_rect(32, y, W - 64, h, 28, if sel then C.accent else C.card)
    if sel then
        round_rect(36, y + 4, W - 72, h - 8, 24, C.accent_soft)
    end
end

local function draw_button(W: number, y: number, text: string, sel: boolean)
    local bg, fg = tone(sel)
    round_rect(32, y, W - 64, 72, 36, bg)
    Draw.text(text, W / 2, y + 20, { size = 26, color = fg, bold = sel, align = "center" })
end

-- Icons are drawn once into shapes.png, so each costs one sprite; a frame is limited to 360.
local function draw_icon(name: string, mid: number, y: number, c: { number }, scale: number?)
    if shapes ~= nil then
        local box, k = Atlas.icon_box, scale or 1
        Draw.image(shapes, mid + box[1] * k, y + box[2] * k, box[3] * k, box[4] * k, c, Atlas.icons[name])
    end
end

local function icon_tile(icon: string, x: number, y: number, k: number, bg: { number }, fg: { number })
    if shapes ~= nil then
        Draw.image(shapes, x, y, 44 * k, 40 * k, bg, Atlas.tiles.square)
    end
    draw_icon(icon, x + 22 * k, y + 7 * k, fg, 0.88 * k)
end

local SMALL = 0.8
local function badge_width(line: any, k: number): number
    return (if line.kind.id == "bus" then 84 else 44) * k
end
local function draw_badge(line: any, x: number, y: number, k: number)
    local c = LINE_COLORS[line.name]
    if line.kind.id ~= "bus" then
        icon_tile(line.kind.id, x, y, k, c[1], c[2])
        return
    end
    local w = badge_width(line, k)
    if shapes ~= nil then
        Draw.image(shapes, x, y, w, 40 * k, c[1], Atlas.tiles.wide)
    end
    Draw.text(L(line.name), x + w / 2, y + 5 * k, { size = 24 * k, color = c[2], bold = true, align = "center" })
end

local function chain_parts(op: any): { any }
    local parts: { any } = {}
    if op.bike ~= nil then
        table.insert(parts, if op.bike.kind == "car" then "car" else "bike")
    end
    for _, leg in op.legs do
        table.insert(parts, leg)
    end
    if op.bike2 ~= nil then
        table.insert(parts, "bike")
    end
    return parts
end
local function chain_scale(small: boolean): (number, number)
    return if small then SMALL else 1, if small then 8 else 26
end
local function chain_width(op: any, small: boolean): number
    local k, gap = chain_scale(small)
    local w = -gap
    for _, p in chain_parts(op) do
        w += gap + (if type(p) == "string" then 36 * k else badge_width(p, k))
    end
    return w
end
local function draw_chain(op: any, x: number, y: number, small: boolean, c: { number })
    local k, gap = chain_scale(small)
    for i, p in chain_parts(op) do
        if i > 1 then
            if not small then
                Draw.shape("chevron_right", x + 3, y + 10, 20, 20, C.muted)
            end
            x += gap
        end
        if type(p) == "string" then
            draw_icon(p, x + 18 * k, y + 5 * k, c, k)
            x += 36 * k
        else
            draw_badge(p, x, y, k)
            x += badge_width(p, k)
        end
    end
end
local function chain_name(op: any): string?
    return if #op.legs == 1 and op.legs[1].kind.id ~= "bus" then L(op.legs[1].name) else nil
end

local function draw_tab_bar(W: number)
    Draw.rect(0, 968, W, 2, C.line)
    local tw = (W - 40) / #TABS
    for i, name in TABS do
        local x = 20 + (i - 1) * tw
        local sel = i == tab
        if sel then
            round_rect(x + 4, 978, tw - 8, 86, 20, C.accent_soft)
        end
        local c = if sel then C.accent else C.muted
        draw_icon(TAB_ICONS[i], x + tw / 2, 990, c)
        Draw.text(L(name), x + tw / 2, 1030, { size = 20, color = c, bold = sel, align = "center" })
    end
end

local function draw_hints(y: number, items: { { string } })
    local pad = input.pad_connected()
    local x = 40
    for _, it in items do
        local key = if pad then it[1] else it[2]
        local w = Draw.text(L(key), x, y, { size = 20, color = C.text, bold = true })
        local w2 = Draw.text(L(it[3]), x + w + 8, y, { size = 20, color = C.muted })
        x += w + 8 + w2 + 28
    end
end

local nearby_at = -math.huge
local nearby_stop: number? = nil
local nearby_ride: any = nil
local function draw_nearby(W: number, y: number, v: View)
    local T = v.transit
    local clock = now()
    if clock - nearby_at >= 1.0 then
        nearby_at = clock
        local near = T.stops_near(v.px, v.py, NEARBY_R, 1)
        nearby_stop = if near[1] ~= nil then near[1].stop else nil
        nearby_ride = if nearby_stop ~= nil then T.arrivals(nearby_stop, clock, 1)[1] else nil
    end
    local st, a = nearby_stop, nearby_ride
    if st == nil or a == nil then
        return
    end
    round_rect(32, y, W - 64, 60, 30, C.home_row)
    local line = T.lines[a.line]
    draw_badge(line, 50, y + 14, SMALL)
    local tw = Draw.text(if a.at_stop then L("Now") else game_time(a.eta_s), W - 54, y + 17,
        { size = 24, color = if a.at_stop then C.accent else C.text, bold = true, align = "right" })
    local x = 50 + badge_width(line, SMALL) + 14
    Draw.text(stop_name(v, st), x, y + 17, { size = 24, color = C.text, max_width = W - 54 - tw - 16 - x })
end

local function draw_home(W: number, v: View)
    local min = Calc.now_min()
    local scene = HOME_SCENES[1]
    for _, s in HOME_SCENES do
        if min >= s.from then
            scene = s
        end
    end
    local art = home_art[scene.name]
    local ink = if art ~= nil then scene.ink else C.text
    if art ~= nil then
        Draw.image(art, 0, 0, W, 1080)
    end
    Draw.text("Leonida Maps", 40, 92, { size = 30, color = ink, bold = true })
    local clock = Calc.fmt_clock(min)
    local digits = string.match(clock, "%d+:%d+") :: string
    local half = string.gsub(string.gsub(clock, digits, ""), "^%s+", "")
    local w = Draw.text(digits, 38, 146, { size = 88, color = ink, bold = true })
    Draw.text(half, 38 + w + 14, 198, { size = 34, color = ink })

    round_rect(32, 276, W - 64, 96, 48, C.home_box)
    Draw.shape("circle", 64, 310, 28, 28, C.pin)
    Draw.text(L("Where to?"), 116, 288, { size = 30, color = C.text, bold = true })
    Draw.text(L("Choose on map"), 116, 328, { size = 22, color = C.muted })
    if v.since_arrived < ARRIVED_SHOW then
        round_rect(32, 384, W - 64, 60, 30, C.home_row)
        Draw.text(L("You have arrived."), 64, 401, { size = 24, color = C.accent, bold = true })
    else
        draw_nearby(W, 384, v)
    end
end

local function draw_dest_bar(W: number, v: View)
    local sel = selected == 1
    local bg, fg, mg = tone(sel)
    round_rect(32, 96, W - 64, 96, 48, bg)
    Draw.shape("circle", 60, 130, 28, 28, if sel then C.white else C.pin)
    Draw.text(L(v.dest_name or "Dropped pin"), 108, 110, { size = 28, color = fg, bold = true, max_width = W - 172 })
    Draw.text(L(if sel then "Change" else "Destination"), 108, 148, { size = 22, color = mg })
end

local function draw_note(W: number, y: number, text: string, c: { number }?): number
    Draw.shape("circle", 44, y + 9, 10, 10, c or C.accent)
    local _, h = Draw.text(text, 66, y, { size = 22, color = c or C.text, wrap = W - 106 })
    return y + h + 14
end

local function draw_info_card(W: number, meters: number?, sec: number?, live: boolean): number
    local rows = {
        { L("Distance"), if meters ~= nil then Calc.fmt_dist(meters) else "--" },
        { L(if live then "Time left" else "Time"), if sec ~= nil then game_time(sec) else "--" },
        { L("Arrive"), if sec ~= nil then arrive_at(sec) else "--" },
    }
    local h = 30 + #rows * 60
    round_rect(32, 300, W - 64, h, 28, C.card)
    for i, r in rows do
        local y = 324 + (i - 1) * 60
        Draw.text(r[1], 64, y + 4, { size = 24, color = C.muted })
        Draw.text(r[2], W - 64, y, { size = 28, color = C.text, bold = true, align = "right" })
    end
    return 300 + h
end

local function draw_fetch(W: number, y: number, v: View, f: { [string]: any }): number
    local name = L(Calc.SHARE_NAMES[f.kind])
    if f.near then
        return draw_note(W, y, here_text(f.kind))
    elseif v.walk_state == "failed" then
        return draw_note(W, y, L("No walking route to the {1}.", name), C.pin)
    elseif v.walk_state == "ready" and v.left ~= nil then
        return draw_note(W, y, L("Follow the red line to the {1}: {2}.", name, Calc.fmt_dist(v.left :: number)))
    end
    return draw_note(W, y, L("Finding a way to the {1}...", name))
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
        y = draw_note(W, y, L(if bike then "You are riding to the {1}." else "You are driving to the {1}.", L(t.to_word)))
        y = draw_note(W, y, L(if bike then "To ride all the way instead, choose Bike on the Picks tab."
            else "To drive all the way instead, choose Drive on the Picks tab."))
    elseif st == "planning" or st == "none" then
        y = draw_note(W, y, L("Finding a road route..."))
    elseif st == "failed" then
        y = draw_note(W, y, L("No road route found to your destination."), C.pin)
    elseif live then
        y = draw_note(W, y, L("Follow the route the game shows on the map."))
    elseif aboard_text(v) ~= nil then
        y = draw_note(W, y, aboard_text(v) :: string)
    else
        y = draw_note(W, y, L(if bike then "Get on a bike: the game shows the route on the map."
            else "Get in a vehicle: the game shows the route on the map."))
    end
    if bike then
        local sh = share_offer(v)
        if sh ~= nil then
            if not sh.paid then
                draw_note(W, y, L("Rental: ${1}", v.transit.RENT[sh.kind]), C.muted)
            end
            draw_button(W, 738, L("Go to {1} · {2}", L(Calc.SHARE_NAMES[sh.kind]), Calc.fmt_dist(sh.meters)), selected == 2)
        elseif fetch == nil and on_foot(v) then
            local spot = if v.drive ~= nil then v.drive.spot else nil
            draw_note(W, y, if spot ~= nil then L("Nearest {1} spot: {2}", L(Calc.SHARE_NAMES[spot.kind]),
                Calc.fmt_dist(spot.meters)) else L("No shared bike or scooter nearby."), C.muted)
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
        draw_note(W, y, L("To walk instead, choose Walk on the Picks tab."))
        return
    elseif st == "planning" then
        y = draw_note(W, y, L("Finding a walking route..."))
    elseif st == "failed" then
        y = draw_note(W, y, L("No walking route found from here."), C.pin)
    else
        y = draw_note(W, y, if v.walk_started then L("Follow the red line on the map.")
            else L("To walk there, choose Walk on the Picks tab."))
        if v.route_kind == "road" then
            y = draw_note(W, y, L("No sidewalks here: the route follows the road."), C.pin)
        elseif v.route_kind == "hybrid" then
            y = draw_note(W, y, L("The far part follows roads until you get closer."))
        elseif v.route_short > 5 then
            y = draw_note(W, y, L("No path reaches the pin: the route ends {1} short.", Calc.fmt_dist(v.route_short)), C.pin)
        end
        local r = v.ride
        if r ~= nil then
            y = draw_note(W, y, if r.of > 1 then L("Elevator {1} of {2}: take it {3}.", r.n, r.of, ride_text(r))
                else L("Take the elevator {1}.", ride_text(r)))
        end
    end
    if left ~= nil and not exact then
        draw_note(W, y, L("Estimated: the real route may be longer."), C.muted)
    end
end

local function draw_recommended(W: number, v: View)
    local b = rec_data(v)
    local pitch = if #b.order > 5 then 86 else 100
    local h = pitch - 8
    for n, row in ipairs(b.order) do
        local top = 296 + (n - 1) * pitch
        draw_card(W, top, h, selected == n + 1)
        local y = top + (h - 78) // 2
        draw_icon(TAB_ICONS[row_tab(row)], 64, y + 24, C.accent)
        Draw.text(L(b.titles[row]), 104, y + 5, { size = 28, color = C.text, bold = true })
        local s, plan = b.secs[row], b.plans[row]
        Draw.text(if s ~= nil then game_time(s) else "--", W - 56, y + 5, { size = 28, color = if s ~= nil then C.text else C.muted,
            bold = s ~= nil, align = "right" })
        local tag = if row == b.fastest then (if n == 1 then "Pick · Fastest" else "Fastest") elseif n == 1 then "Pick" else nil
        local right = W - 56
        if plan ~= nil then
            local tw = if tag ~= nil then Draw.text(L(tag), 0, 0, { size = 20, bold = true, measure = true }) + 16 else 0
            local chain = chain_width(plan, true)
            local name = chain_name(plan)
            if name ~= nil then
                local room = right - 104 - tw - chain - 8
                local nw = Draw.text(name, 0, 0, { size = 22, measure = true })
                right -= math.min(room, nw)
                Draw.text(name, right, y + 44, { size = 22, color = C.muted, max_width = room })
                right -= 8
            end
            right -= chain
            draw_chain(plan, right, y + 40, true, C.muted)
            local fare = if plan.fare ~= nil then "$" .. plan.fare else nil
            local fw = if fare ~= nil then Draw.text(fare, 0, 0, { size = 22, measure = true }) + 10 else 0
            if fare ~= nil and right - fw >= 104 + tw then
                Draw.text(fare, right - 10, y + 44, { size = 22, color = C.muted, align = "right" })
                right -= fw
            end
        end
        local tw = if tag ~= nil then Draw.text(L(tag), 104, y + 46, { size = 20, color = C.accent, bold = true, max_width = right - 16 - 104 }) + 16 else 0
        if plan == nil and s ~= nil then
            Draw.text(b.subs[row], right, y + 44, { size = 22, color = C.muted, align = "right", max_width = right - 104 - tw })
        end
    end
end

local function draw_bus_option(W: number, y: number, op: any, sel: boolean, v: View): number
    local h = if sel then 150 else 76
    draw_card(W, y, h, sel)
    local right = W - 56
    local room = right - Draw.text(game_time(op.total_s), right, if sel then y + 18 else y + 10, { size = 30, color = C.text, bold = true,
        align = "right" }) - 24 - 52
    local top = y + if sel then 14 else 18
    local small = chain_width(op, false) > room
    draw_chain(op, 52, if small then top + 4 else top, small, C.text)
    local name = chain_name(op)
    if name ~= nil then
        local w = chain_width(op, small) + 12
        Draw.text(name, 52 + w, top + 5, { size = 26, color = C.text, bold = true, max_width = room - w })
    end
    if not sel then
        Draw.text("$" .. op.fare, right, y + 44, { size = 22, color = C.muted, align = "right" })
        return h
    end
    local at, walk, bike, wait, ride = 0.0, 0.0, 0.0, 0.0, 0.0
    local bar: { { min: number, c: { number } } } = {}
    local function part(s: number, c: { number }): number
        local m = Calc.gmin(s, at)
        at += s
        if m > 0 then
            table.insert(bar, { min = m, c = c })
        end
        return m
    end
    for _, leg in op.legs do
        walk += part(Calc.walk_seconds(leg.walk_m, leg.lift_s), C.bar_walk)
        bike += part(leg.bike_s, C.accent)
        wait += part(leg.wait_s, C.bar_wait)
        ride += part(leg.ride_s, LINE_COLORS[leg.name][1])
    end
    walk += part(Calc.walk_seconds(op.walk2_m, 0), C.bar_walk)
    if op.bike2 ~= nil then
        bike += part(op.bike2_s, C.accent)
    end
    local car = op.bike ~= nil and op.bike.kind == "car"
    local by = if op.bike ~= nil or op.bike2 ~= nil then L(if car then " · drive {1}" else " · bike {1}", math.round(bike)) else ""
    Draw.text(L("${1} · Walk {2}{3} · wait {4} · ride {5}m", op.fare, math.round(walk), by, math.round(wait), math.round(ride)),
        56, y + 60, { size = 22, color = C.muted })
    local x, share = 56.0, (W - 112 - 3 * (#bar - 1) - 6 * #bar) / (walk + bike + wait + ride)
    for _, b in bar do
        local w = 6 + b.min * share
        Draw.rect(x, y + 93, w, 12, b.c)
        x += w + 3
    end
    local arrive = if #op.legs > 1 then L("Arrive {1} · {2} from {3}", arrive_at(op.total_s), L(op.legs[1].name), stop_name(v, op.board))
        else L("Arrive {1} · from {2}", arrive_at(op.total_s), stop_name(v, op.board))
    Draw.text(arrive, 56, y + 112, { size = 22, color = C.muted, max_width = W - 112 })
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
            return stop_name(v, st)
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
            local b = v.fetch or seg_vehicle(t) :: any
            table.insert(steps, { icon = "walk", text = L("Walk to the {1}", L(Calc.SHARE_NAMES[b.kind])), s = 0, now = true, done = false })
        end
        table.insert(steps, { icon = if car then "car" else "bike", text = L((if car then "Drive to " else "Ride to ") .. to), s = s, now = by == "ride", done = false })
    end
    for i, leg in legs do
        local has_walk = leg.walk_m > 0 or leg.bike_s > 0 or (i == cur and by == "ride")
        if i == cur and (by == "fetch" or by == "ride") then
            riding("the " .. leg.kind.stop_word, leg.bike_s)
        elseif has_walk then
            local change = if leg.kind.id == "rail" then "Change to the next station" else "Change to the {1}"
            table.insert(steps, { icon = "walk", text = L(if i > 1 then change else "Walk to the {1}", L(leg.kind.stop_word)),
                s = Calc.walk_seconds(leg.walk_m, leg.lift_s), now = i == cur and walking, done = i < cur or (i == cur and not walking) })
        end
        local now_here = i == cur and not (walking and has_walk)
        local text = L(leg.name)
        if now_here and t.phase == "wait" then
            text = L(if t.at_stop then "Get on {1}" else "Wait for {1}", L(leg.label))
        elseif now_here and t.phase == "ride" then
            text = L("On {1}", L(leg.label))
        end
        table.insert(steps, { icon = leg.kind.id, leg = leg, text = text, s = leg.wait_s + leg.ride_s, now = now_here,
            done = i < cur })
    end
    if final and (by == "fetch" or by == "ride") then
        riding("destination", t.bike2_s)
    elseif not final and t.bike2 ~= nil then
        table.insert(steps, { icon = "bike", text = L("{1} to destination", Calc.cap(L(Calc.SHARE_NAMES[t.bike2.kind]))),
            s = Calc.walk_seconds(t.walk2_m, 0) + t.bike2_s, now = false, done = false })
    else
        table.insert(steps, { icon = "walk", text = L("Walk to destination"), s = Calc.walk_seconds(t.walk2_m, 0),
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

local function step_details(t: { [string]: any }, v: View): { any }
    local rows: { any } = {}
    local bus = t.bus
    local by = going(t)
    local left = v.left
    if by == "ride" then
        local line = if v.drive ~= nil then v.drive.ride else nil
        left = if line ~= nil then line.meters else nil
    end
    local distance = if by == "ride" and final_walk(t) then { L("Time left"), if t.rem ~= nil then game_time(t.rem) else "--" }
        else { L("Distance"), if left ~= nil then Calc.fmt_dist(left) else "--" }
    local bus_txt = if t.at_stop then L("At the stop") elseif bus ~= nil then L("{1} ({2} real)", game_time(bus), real_time(bus)) else "--"
    local next_txt = L("Next {1}", L(t.kind.vehicle))
    if t.phase == "to_dest" then
        local nxt = if final_walk(t) then nil else t.legs[t.leg + 1]
        if nxt ~= nil then
            table.insert(rows, { L(nxt.kind.stop_title), stop_name(v, nxt.board) })
        end
        table.insert(rows, distance)
    elseif t.phase == "ride" then
        table.insert(rows, { L("Get off at"), if t.missed then L("The next stop") else stop_name(v, t.alight) })
        if not t.missed then
            table.insert(rows, { L("Stops left"), tostring(t.stops_left or t.nstops) })
        end
    elseif by == "fetch" then
        table.insert(rows, distance)
    elseif t.phase == "to_stop" then
        table.insert(rows, { L(t.kind.stop_title), stop_name(v, t.board) })
        table.insert(rows, { next_txt, bus_txt, whole = true })
    else
        table.insert(rows, { next_txt, bus_txt, whole = true })
        local dir = towards(t, v)
        if dir ~= nil then
            table.insert(rows, { L("Towards"), dir })
        end
    end
    return rows
end

local function draw_step_mark(s: { [string]: any }, y: number, len: number?, next_ride: boolean, c: { number })
    local col = if s.leg ~= nil then LINE_COLORS[s.leg.name] else nil
    if col ~= nil then
        local bg = if s.done then C.done else col[1]
        if len ~= nil then
            Draw.rect(65, y + 18, 10, len - (if next_ride then 17 else 21), bg)
        end
        icon_tile(s.icon, 52, y + 1, SMALL, bg, if s.done then C.white else col[2])
        return
    end
    draw_icon(s.icon, 70, y + 2, c)
    if len ~= nil then
        local from, room = y + 35, len - (if next_ride then 34 else 38)
        local n = math.clamp(room // 9, 1, 5)
        for k = 1, n do
            Draw.shape("circle", 67, from + room * (k - 0.5) / n - 3, 6, 6, if s.now then C.accent else C.done)
        end
    end
end

local function draw_trip(W: number, t: { [string]: any }, v: View)
    if t.rem ~= nil then
        Draw.text(L("Arrive {1}", arrive_at(t.rem)), W - 40, 238,
            { size = 26, color = C.text, bold = true, align = "right" })
    end
    local steps, rows = trip_steps(t, v), step_details(t, v)
    local room = W - 64 - 104
    local lines = #rows
    for _, r in rows do
        if r.whole then
            local lw = Draw.text(r[1], 0, 0, { size = 22, measure = true })
            local vw = Draw.text(r[2], 0, 0, { size = 22, bold = true, measure = true })
            r.below = (lw + vw) * 1.07 + 16 > room
            if r.below then lines += 1 end
        end
    end
    local pitch = math.clamp((742 - 290 - 28 - 58 - lines * 34) // #steps, 44, 58)
    local h = 28 + (#steps - 1) * pitch + 44 + lines * 34
    round_rect(32, 290, W - 64, h, 28, C.card)
    local y = 306
    for i, s in steps do
        local c = if s.now then C.accent elseif s.done then C.done else C.text
        local len = pitch + if s.now then lines * 34 else 0
        local nxt = steps[i + 1]
        draw_step_mark(s, y, if nxt ~= nil then len else nil, nxt ~= nil and nxt.leg ~= nil, c)
        local right = W - 64
        if not s.now and not s.done then
            right -= Draw.text(Calc.fmt_game_time(s.min), right, y + 6, { size = 22, color = C.muted, align = "right" }) + 16
        end
        Draw.text(s.text, 104, y + 4, { size = 24, color = c, bold = s.now, max_width = right - 104 })
        if s.now then
            local ry = y + 42
            for _, r in rows do
                local lw = Draw.text(r[1], 104, ry, { size = 22, color = C.muted })
                if r.below then ry += 34 end
                Draw.text(r[2], W - 64, ry, { size = 22, color = C.text, bold = true, align = "right",
                    max_width = if r.below then room else room - lw - 16 })
                ry += 34
            end
        end
        y += len
    end
    y = 290 + h + 16
    if t.phase == "ride" and t.missed then
        draw_note(W, y, L("You missed your stop. Get off next."), C.pin)
    elseif not v.transit_live and not final_walk(t) then
        draw_note(W, y, L("Estimated times."), C.muted)
    elseif going(t) == "ride" and final_walk(t) then
        draw_note(W, y, L("Follow the route the game shows on the map."))
    elseif going(t) == "ride" then
        draw_note(W, y, L(if by_car(v, t) then "Drive along the line, then park." else "Ride along the line, then get off."))
    elseif t.phase == "to_stop" or t.phase == "to_dest" then
        draw_note(W, y, L("Follow the red line on the map."))
    elseif t.phase == "ride" then
        draw_note(W, y, L(if t.kind.game_line or t.leg < #t.legs then "We'll tell you when to get off."
            else "Get off where the green line ends."))
    end
end

local function draw_transit(W: number, v: View)
    local t = v.trip
    if t ~= nil then
        draw_button(W, 742, L("Other routes"), selected == others_item(v))
        if not others then
            draw_trip(W, t, v)
            return
        end
    end
    local opts, list = v.transit_opts, listed_plans(v)
    if #list == 0 then
        draw_note(W, 300, if t ~= nil then L("No other routes right now.")
            else L("No bus or train is better than walking for this trip."), C.muted)
        return
    end
    local y = 290
    for k, n in list do
        y += draw_bus_option(W, y, opts[n], selected == k + 1, v) + 8
    end
    y += 4
    if not opts[1].live then
        draw_note(W, y, L("Estimated waits."), C.muted)
    end
end

local function draw_route_page(W: number, v: View)
    draw_dest_bar(W, v)
    Draw.text(L(TAB_TITLES[tab]), 40, 226, { size = 40, color = C.text, bold = true })
    if tab == TAB_WALK then
        draw_walk(W, v)
    elseif tab == TAB_PICKS then
        draw_recommended(W, v)
    elseif tab == TAB_TRANSIT then
        draw_transit(W, v)
    else
        draw_drive(W, v, tab)
    end
    draw_button(W, 826, L("End route"), selected == route_items(v))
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
