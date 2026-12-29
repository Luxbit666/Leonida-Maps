--!strict
-- Languages. The English text is the lookup key; text without a translation stays English.
-- The app follows the game language and switches once VISE has the letters ready.
-- To add a language: write lmaps_lang_<tag>.luau (sentences) and lmaps_lang_names_<tag>.luau (place names),
-- then add a line to PACKS and to GAME_TAGS.

local Calc = require("lmaps_calc")

local Lang = {}

type Pack = { ui: { [string]: string }, names: { [string]: string } }

-- Loaded on first use.
local PACKS: { [string]: () -> Pack } = {
    zh = function()
        return { ui = require("lmaps_lang_zh"), names = require("lmaps_lang_names_zh") }
    end,
    zht = function()
        return { ui = require("lmaps_lang_zht"), names = require("lmaps_lang_names_zht") }
    end,
    ja = function()
        return { ui = require("lmaps_lang_ja"), names = require("lmaps_lang_names_ja") }
    end,
    ko = function()
        return { ui = require("lmaps_lang_ko"), names = require("lmaps_lang_names_ko") }
    end,
    de = function()
        return { ui = require("lmaps_lang_de"), names = require("lmaps_lang_names_de") }
    end,
    es = function()
        return { ui = require("lmaps_lang_es"), names = require("lmaps_lang_names_es") }
    end,
    fr = function()
        return { ui = require("lmaps_lang_fr"), names = require("lmaps_lang_names_fr") }
    end,
    it = function()
        return { ui = require("lmaps_lang_it"), names = require("lmaps_lang_names_it") }
    end,
    pt = function()
        return { ui = require("lmaps_lang_pt"), names = require("lmaps_lang_names_pt") }
    end,
    mx = function()
        return { ui = require("lmaps_lang_mx"), names = require("lmaps_lang_names_mx") }
    end,
    pl = function()
        return { ui = require("lmaps_lang_pl"), names = require("lmaps_lang_names_pl") }
    end,
    ru = function()
        return { ui = require("lmaps_lang_ru"), names = require("lmaps_lang_names_ru") }
    end,
}

-- Joaat of the lowercase language tag; one language can have several tags.
local GAME_TAGS: { [number]: string } = {
    [0xB45136C5] = "zh",
    [0xFD3F6CF4] = "zh",
    [0x137FA7AC] = "zh",
    [0x306BAA1C] = "zh",
    [0x1A5A82DA] = "zht",
    [0xC74B7D3D] = "zht",
    [0xC6F42CE2] = "zht",
    [0x49CEB189] = "zht",
    [0x8CC421EB] = "ja",
    [0x6B11CE27] = "ja",
    [0x05EB1317] = "ko",
    [0x25504CE8] = "ko",
    [0x64CB58DA] = "de",
    [0x2FCD635A] = "de",
    [0xC15B10C4] = "es",
    [0x4500CA9A] = "es",
    [0xA39448F0] = "mx",
    [0xDD3ECFEF] = "mx",
    [0xAA176149] = "fr",
    [0x16E0B732] = "it",
    [0xBCC4F740] = "pt",
    [0x6FCDF60B] = "pt",
    [0x0FFE1DB5] = "pl",
    [0xCF079985] = "ru",
}

local loaded: { [string]: Pack } = {}
local current = "en"
local pack: Pack? = nil

local function load(tag: string): Pack
    local p = loaded[tag] or PACKS[tag]()
    loaded[tag] = p
    return p
end

function Lang.t(en: string, ...: any): string
    local p = pack
    if p == nil then
        return Calc.fill(en, ...)
    end
    local s = p.ui[en] or p.names[en] or en
    if string.find(s, "{%d:") ~= nil then
        local args = { ... }
        s = string.gsub(s, "{(%d:%l+)}", function(hole)
            local word = tostring(args[tonumber(string.sub(hole, 1, 1)) :: number])
            return p.ui[word .. string.sub(hole, 2)] or word
        end)
    end
    return Calc.fill(s, ...)
end

function Lang.tag(): string
    return current
end

function Lang.set(tag: string)
    pack = if tag == "en" then nil else load(tag)
    current = tag
end

function Lang.from_game(hash: any): string
    return if type(hash) == "number" then GAME_TAGS[hash % 0x100000000] or "en" else "en"
end

function Lang.chars(tag: string): string
    local seen: { [string]: boolean } = {}
    local out: { string } = {}
    local p = load(tag)
    for _, texts in { p.ui, p.names } do
        for _, s in texts do
            for c in string.gmatch(s, "[\xC2-\xF4][\x80-\xBF]+") do
                if not seen[c] then
                    seen[c] = true
                    table.insert(out, c)
                end
            end
        end
    end
    return table.concat(out)
end

function Lang.english(say: () -> string): string
    local keep = pack
    pack = nil
    local ok, s = pcall(say)
    pack = keep
    return if ok then s else tostring(s)
end

return Lang
