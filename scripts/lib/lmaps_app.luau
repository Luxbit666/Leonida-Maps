--!strict
-- The app shell: home screen icon, opening and closing, holding the phone screen.
-- It knows nothing about navigation; App.poll reports what happened and the main script decides.

local App = {}

local APP_NAME = "leonida_maps"
App.LABEL = "Leonida Maps"
local ICON_PATH = "leonida_maps/icon.png"
local RETRY_SECONDS = 5.0
local NO_PHONE_TIMEOUT = 2.0
local CLAIM_INTERVAL = 0.2

local gameui: any = nil
local phone: any = nil
local Ui: any = nil
local log: (string) -> () = function(_) end
local log_once: (string) -> () = function(_) end
local now: () -> number = function() return 0 end

local tile: number? = nil
local icon_key: string? = nil
local next_try = 0.0

local open = false
local opened_at = 0.0
local next_claim = 0.0

function App.init(host: any)
    gameui, phone, Ui = host.gameui, host.gameui.phone, host.ui
    log, log_once, now = host.log, host.log_once, host.now
end

function App.icon(): string?
    return icon_key
end

function App.is_open(): boolean
    return open
end

local function claim_phone(): boolean
    local state = phone.screen_state()
    if type(state) ~= "table" or not state.home_active then
        return false
    end
    if state.native_overlay_busy then
        return state.overlay_token == tile
    end
    return phone.overlay_set(tile, true, App.LABEL) == true
end

function App.close(why: string)
    if not open then
        return
    end
    open = false
    Ui.canvas_restore()
    if tile ~= nil then
        pcall(phone.overlay_set, tile, false)
    end
    if why == "back" then
        Ui.hold_home_back()
    end
    local peak, dropped = Ui.sprite_peaks()
    log(string.format("closed (%s) after %.1f s; sprites peak %d, dropped peak %d", why, now() - opened_at,
        peak, dropped))
end

-- Call every frame while open. Closes the app and returns false when the phone is gone or another mod took the screen.
function App.keep(): boolean
    if not phone.is_open() then
        App.close("phone closed")
        return false
    end
    if now() >= next_claim then
        next_claim = now() + CLAIM_INTERVAL
        if not claim_phone() then
            App.close("phone taken")
            return false
        end
    end
    return true
end

function App.no_phone()
    if now() - opened_at > NO_PHONE_TIMEOUT then
        App.close("no phone in hand")
    end
end

local function try_register()
    if not gameui.available() then
        log_once("waiting: gameui not available")
        return
    end
    if icon_key == nil then
        local key, why = gameui.picture_load(ICON_PATH)
        if type(key) ~= "string" then
            log_once("waiting: icon " .. tostring(why))
            return
        end
        icon_key = key
    end
    local id, why = phone.app_add(APP_NAME, App.LABEL, icon_key)
    if type(id) == "number" then
        tile = id
        log("tile registered as " .. tostring(id) .. (if why then " (" .. tostring(why) .. ")" else ""))
        Ui.preload()
    else
        log_once("waiting: app_add " .. tostring(why))
    end
end

-- Call every frame. Returns "opened" on the frame the app was opened, otherwise nil.
function App.poll(): string?
    if tile == nil then
        if now() >= next_try then
            next_try = now() + RETRY_SECONDS
            try_register()
        end
        return nil
    end
    local launched, err = phone.app_poll(tile)
    if launched == tile and not open then
        if phone.is_open() and claim_phone() then
            open, opened_at, next_claim = true, now(), now() + CLAIM_INTERVAL
            Ui.opened()
            return "opened"
        end
        log("open refused: phone busy")
    elseif err == "not_found" then
        App.close("tile lost")
        tile = nil
    end
    return nil
end

function App.remove()
    if tile ~= nil then
        phone.app_remove(tile)
        tile = nil
    end
end

return App
