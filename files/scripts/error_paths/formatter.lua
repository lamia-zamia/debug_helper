-- Runs in the Lua state whose error the engine is logging, in place of the engine's traceback builder (a copy of
-- Lua 5.2's luaL_traceback). It writes the same text, except that chunks are named by their full path: the
-- builder prints LuaJIT's short_src, which cuts Noita's chunk names (bare paths, no "@") at 45 characters.
-- Ordinary mods have no debug library, so the stub passes in debug.getinfo's C function and the globals table.
-- Any error here makes the stub fall back to the engine's builder.
local message, getinfo, globals = ...

local HEAD_LEVELS, TAIL_LEVELS = 12, 10 -- deeper than 22 levels: the first ten, "...", then the last eleven
local GLOBAL_NAME_DEPTH = 2
local CUT_MARK = "..."

---getinfo for a level as the builder counts them, where 1 is the function that raised the error. Only call it
---from the chunk's top level: the offset counts the levels above the engine's, so a deeper caller shifts them.
---@param level integer
---@param options string
---@return debuginfo?
local function frame_info(level, options)
	-- getinfo, this function and the chunk sit above the engine function that logs, the builder's level 0.
	-- Returning the call directly would make it a tail call and drop this function's level.
	local info = getinfo(level + 3, options)
	return info
end

---Whether a chunk name is a file path, as the engine names the files it loads, rather than source text
---@param name string
---@return boolean
local function is_path(name)
	return name:find("^[^%c]*%.lua$") ~= nil
end

---The frame's chunk name: whole for files and "=" or "@" names, LuaJIT's short_src for source text
---@param info debuginfo
---@return string
local function source_name(info)
	local source = info.source
	local first = source:sub(1, 1)
	if first == "=" or first == "@" then return source:sub(2) end
	if is_path(source) then return source end
	return info.short_src
end

---Dotted name under which a table holds a value, looking into nested tables to the given depth
---@param container any
---@param target function
---@param depth integer
---@return string?
local function field_name(container, target, depth)
	if depth == 0 or type(container) ~= "table" then return nil end
	for key, value in next, container do
		if type(key) == "string" then
			if rawequal(value, target) then return key end
			local inner = field_name(value, target, depth - 1)
			if inner then return key .. "." .. inner end
		end
	end
	return nil
end

---How the builder names a frame's function
---@param info debuginfo
---@return string
local function function_name(info)
	if info.namewhat ~= "" then return "function '" .. info.name .. "'" end
	if info.what == "main" then return "main chunk" end
	if info.what ~= "C" then return "function <" .. source_name(info) .. ":" .. info.linedefined .. ">" end
	local name = field_name(globals, info.func, GLOBAL_NAME_DEPTH)
	if name then return "function '" .. name .. "'" end
	return "?"
end

---One traceback line
---@param info debuginfo
---@return string
local function frame_line(info)
	local line = "\n\t  " .. source_name(info) .. ":"
	if info.currentline > 0 then line = line .. info.currentline .. ":" end
	return line .. " in " .. function_name(info)
end

---Full path for a [string "..."] name in the message: the name itself when whole, otherwise the listed frame at
---that line whose path starts with the cut name. Files of one folder often share their first 45 characters, so
---the prefix alone does not decide.
---@param name string
---@param line integer
---@param frames debuginfo[]
---@return string?
local function full_path(name, line, frames)
	if name:sub(-#CUT_MARK) ~= CUT_MARK then
		if is_path(name) then return name end
		return nil
	end
	local prefix = name:sub(1, -#CUT_MARK - 1)
	for index = 1, #frames do
		local info = frames[index]
		if info.currentline == line and info.source:sub(1, #prefix) == prefix and is_path(info.source) then return info.source end
	end
	return nil
end

---The message with full paths in its [string "..."]:line: locations, which LuaJIT wrote with the cut name
---@param text string
---@param frames debuginfo[]
---@return string
local function expand_locations(text, frames)
	local expanded = text:gsub('%[string "(.-)"%]:(%d+):', function(name, line)
		local path = full_path(name, line + 0, frames)
		if path then return path .. ":" .. line .. ":" end
		return nil
	end)
	return expanded
end

-- The last level on the stack, found by doubling then bisecting as the builder does
local low, high = 1, 1
while frame_info(high, "l") do
	low = high
	high = high * 2
end
while low < high do
	local middle = (low + high - (low + high) % 2) / 2
	if frame_info(middle, "l") then
		low = middle + 1
	else
		high = middle
	end
end
local deepest = high - 1

local frames, lines = {}, ""
local skip_at = deepest > HEAD_LEVELS + TAIL_LEVELS and HEAD_LEVELS or 0
local level = 1
local info = frame_info(level, "Slnf")
while info do
	level = level + 1
	if level == skip_at then
		lines = lines .. "\n\t  ..."
		level = deepest - TAIL_LEVELS
	else
		frames[#frames + 1] = info
		lines = lines .. frame_line(info)
	end
	info = frame_info(level, "Slnf")
end
return expand_locations(message, frames) .. "\n  Stack traceback:" .. lines
