--[[--
CloudLibrary 的配置存取。

配置全部落在 koreader/settings/cloudlibrary.lua 这一个文件里，键名平铺在顶层 ——
文件本身就是命名空间，不再像以前放在全局设置里那样还套一层 cloud_library_plugin：

  return {
      ["auto_sync_enabled"] = false,
      ["exclude_dirs"] = { "/mnt/us/documents/tmp" },
      ["server"] = "...",
      ["device_id"] = "...",
  }

旧版本把这些写在 G_reader_settings（koreader/settings.reader.lua）里，第一次读到本文件
不存在时会把它们整体搬过来（含那层壳），搬完就不再碰全局设置。

@module cloudlibrary_settings
--]]

local DataStorage = require("datastorage")
local logger = require("logger")

local S = {}

--- dofile 不做缓存：每个文件各 dofile 一次就是一份新表，config 变量彼此看不见。
--- 状态挂在 _G 上，所有副本共用同一份配置。
local STATE_KEY = "__cloudlibrary_settings_state"
_G[STATE_KEY] = _G[STATE_KEY] or { config = nil }
local state = _G[STATE_KEY]

--- 旧全局设置里的键 → 本文件里的键。表那个单独处理（要拆壳）。
---@type { from: string, to: string }[]
local LEGACY_KEYS = {
    { from = "cloud_server_object", to = "server" },
    { from = "cloud_download_dir", to = "cloud_download_dir" },
    { from = "cloud_provider_type", to = "cloud_provider_type" },
    { from = "cloud_book_dir", to = "book_cloud_dir" },
    { from = "cloudlibrary_device_id", to = "device_id" },
    { from = "cloudlibrary_update_source", to = "update_source" },
    { from = "cloudlibrary_skip_auto_download", to = "skip_auto_download" },
}

--- 以前整张插件设置表套在一个键里，迁移时拆到顶层。
--- 两个键名都出现过：老版本用 cloudlibrary，a6e3d3e 起改成 cloud_library_plugin。
--- 后者的优先级更高 —— 同一台设备上两个都有时，以新的为准。
local LEGACY_TABLE_KEYS = { "cloud_library_plugin", "cloudlibrary" }

--- 配置文件路径。
---@return string
function S.path()
    return DataStorage:getSettingsDir() .. "/cloudlibrary.lua"
end

--- 把表串成 Lua 字面量（键排序，稳定输出）。
---@param value any
---@param indent string
---@return string
local function serialize(value, indent)
    indent = indent or ""
    local t = type(value)
    if t == "string" then
        return string.format("%q", value)
    elseif t == "number" or t == "boolean" then
        return tostring(value)
    elseif t ~= "table" then
        return "nil"
    end
    local keys = {}
    for k in pairs(value) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local inner = indent .. "    "
    local parts = {}
    for _idx, k in ipairs(keys) do
        local key = type(k) == "number" and ("[" .. k .. "]") or ("[" .. string.format("%q", tostring(k)) .. "]")
        parts[#parts + 1] = inner .. key .. " = " .. serialize(value[k], inner)
    end
    if #parts == 0 then return "{}" end
    return "{\n" .. table.concat(parts, ",\n") .. ",\n" .. indent .. "}"
end

--- 读文件内容成表；读不到或格式坏掉就返回空表。
---@param path string
---@return table
local function readTable(path)
    local f = io.open(path, "r")
    if not f then return {} end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then return {} end
    content = content:gsub("^\239\187\191", "")
    local chunk = load(content)
    if not chunk then return {} end
    local ok, loaded = pcall(chunk)
    if ok and type(loaded) == "table" then return loaded end
    return {}
end

--- 从全局设置里把这些键搬过来。只在文件还没建出来时跑一次。
---@param cfg table 要填充的配置表
local function migrate(cfg)
    if not G_reader_settings then return end
    local moved, cleaned = false, false
    for _kidx, table_key in ipairs(LEGACY_TABLE_KEYS) do
        local legacy = G_reader_settings:readSetting(table_key)
        logger.info("cloudlibrary: migrate probe", table_key, type(legacy),
            type(legacy) == "table" and (#legacy .. " items") or "")
        if type(legacy) == "table" then
            -- 以前整张设置表套在这个键里，拆到顶层。
            -- 先放整体，再放 device_id 这类独立键，最后补默认值：
            -- 真·用户配置优先，缺的才用默认。
            for k, v in pairs(legacy) do
                if cfg[k] == nil then cfg[k] = v end
            end
            moved = true
        end
        -- 同样不删：留着当备份，新文件丢了还能再搬。
    end
    for _idx, entry in ipairs(LEGACY_KEYS) do
        local value = G_reader_settings:readSetting(entry.from)
        if value ~= nil then
            cfg[entry.to] = value
            moved = true
        end
    end
    -- 故意不删旧键：新文件万一被删掉 / 写坏了，下次还能从这里重新搬一次。
    -- 它们留在 settings.reader.lua 里只是占几行，不影响任何功能。
    if moved then
        logger.info("cloudlibrary: settings migrated to", S.path())
    end
    return moved
end

--- 落盘。
---@param cfg table
---@return boolean
local function write(cfg)
    local path = S.path()
    local f = io.open(path .. ".part", "w")
    if not f then
        logger.warn("cloudlibrary: cannot write settings", path)
        return false
    end
    local ok = f:write("return " .. serialize(cfg) .. "\n")
    local closed = f:close()
    if not ok or not closed then
        os.remove(path .. ".part")
        return false
    end
    if not os.rename(path .. ".part", path) then
        os.remove(path .. ".part")
        return false
    end
    return true
end

--- 读整个配置表（进程内缓存）。
--- 给了 defaults 就把缺的键补上——和原来 readSetting(key, defaults) 一个语义，
--- 初次安装没有配置文件时也能拿到一份完整的默认设置。
---@param defaults table|nil
---@return table
function S.table(defaults)
    if not state.config then
        local path = S.path()
        local existed = io.open(path, "r") ~= nil
        state.config = readTable(path)
        if not existed and migrate(state.config) then
            write(state.config)
        end
    end
    local config = state.config
    if defaults then
        for k, v in pairs(defaults) do
            if config[k] == nil then config[k] = v end
        end
    end
    return config
end

--- 读一个键。
---@param key string
---@param default any
---@return any
function S.get(key, default)
    local value = S.table()[key]
    if value == nil then return default end
    return value
end

--- 写一个键并落盘。
---@param key string
---@param value any
function S.set(key, value)
    local cfg = S.table()
    cfg[key] = value
    write(cfg)
end

--- 把整张表落盘。调用方就地改过 S.table() 返回的表之后用它。
---@param cfg table|nil
function S.save(cfg)
    write(cfg or S.table())
end

--- 删一个键并落盘。
---@param key string
function S.del(key)
    local cfg = S.table()
    cfg[key] = nil
    write(cfg)
end

return S
