---Installs before the profiler can patch the game
---@return string output_stem
local function start_crash_recorder()
	local recorder = dofile_once("mods/debug_helper/files/scripts/crash_recorder/recorder.lua") ---@type crash_recorder_module
	return recorder.install(ModSettingGet("debug_helper.CRASH_LUA_HISTORY_ENABLED") ~= false, ModGetActiveModIDs())
end

if ModSettingGet("debug_helper.CRASH_RECORDER_ENABLED") ~= false then
	local succeeded, result = pcall(start_crash_recorder)
	if succeeded then
		print("[crash recorder] Recording to " .. result)
	else
		print("[crash recorder] Installation failed: " .. tostring(result))
	end
end

---Points the engine's Lua error log at full chunk paths
---@return string outcome
local function start_error_paths()
	local error_paths = dofile_once("mods/debug_helper/files/scripts/error_paths/installer.lua") ---@type error_paths_module
	return error_paths.install()
end

if ModSettingGet("debug_helper.FULL_ERROR_PATHS_ENABLED") ~= false then
	local succeeded, result = pcall(start_error_paths)
	if succeeded then
		print("[error paths] " .. result)
	else
		print("[error paths] Installation failed: " .. tostring(result))
	end
end

local pixelscene_overlay = dofile_once("mods/debug_helper/files/scripts/pixelscenes/overlay.lua") ---@type pixelscene_overlay
local profiler = dofile_once("mods/debug_helper/files/scripts/profiler/profiler.lua") ---@type profiler
local profiler_viewer = dofile_once("mods/debug_helper/files/scripts/profiler/viewer/viewer.lua") ---@type profiler_viewer_module

ModLuaFileAppend("mods/component-explorer/menu_extensions.lua", "mods/debug_helper/files/scripts/component_explorer_menu.lua")

--- Hooking
function OnModPostInit()
	pixelscene_overlay:init()
	profiler.start(ModSettingGet("debug_helper.PROFILER_ENABLED") == true)
end

--- Looping go brr
function OnWorldPostUpdate()
	pixelscene_overlay:draw()
	profiler.tick()
	profiler_viewer.draw()
end

function OnPausePreUpdate()
	profiler.tick()
	profiler_viewer.draw()
end
