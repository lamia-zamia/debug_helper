# Crash analyzer

[Back to README](../README.md)

## Settings

Configure the crash analyzer in `Mods` > `Mod settings` > `Debug Helper`:

- `Native crash recorder`: enabled by default on Windows.
- `Lua history in crash reports`: enabled by default; requires the recorder.

Restart the game after changing either setting. Crash recording works without NoitaDearImGui or Component Explorer.

## Reading a report

After a crash, open the matching `noita-native-*.log` in Noita's `crashes` folder and look for **Latest recorded native fault**. It includes the fault, which thread it was on, the entity the engine was updating, the faulting thread's registers, up to 24 native caller frames, and any saved Lua history. The header above it lists the game build and the active mods in load order.

Read the report top down:

- **Fault, thread and entity.** `Fault thread: main` means the game's main thread, which runs the game loop and the per-frame Lua callbacks. Mods themselves load on another thread, and engine workers are others again. `Entity being updated` is what `GetUpdatedEntityID` would have returned at that moment: the entity whose component an engine system was updating, or `none`. Some systems and worker threads update without setting it, so `none` does not rule an entity out. Lua calls whose first argument is that ID are marked `<- same id as the entity being updated`.
- **Registers and frame chain.** Frames are named from engine systems (`VerletPhysicsSystem::Update`), profiling labels, RTTI, Lua API bindings (`Lua API EntityKill`) or the one source file a function's assertions mention (`in god_game/deathmatch.cpp`). Failing those, a frame shows the longest text its code uses, such as `uses "wake_up_waiting_threads"`: a hint at what the function does, not its name. The retail game has fewer assertion files, so more of its frames get this. A frame in a DLL shows the nearest exported function before it and the distance from it, such as `nearest export BaseThreadInitThunk+0x19 | KERNEL32.DLL+0x00015d49`. DLLs also contain functions they don't export, so treat that name as a neighbour, not proof. Code in `lua51.dll` before its first export is LuaJIT's interpreter, so that frame stays a bare offset. With the profiler on, its hooks sit between the engine and every system update, so a `Debug Helper profiler hooks+0x...` frame replaces the engine frame that called the system. Any other address outside the modules loaded at startup is JIT-compiled Lua or a DLL loaded later.
- **LuaJIT closed the game.** Instead of a Windows fault, the report can start with this. LuaJIT ends the game itself (exit code 1) when a Lua error happens outside any protected call, usually because a Lua state's stack is full. The report then adds the exit code, the Lua error (`stack overflow`), and that Lua state's stack size. A size near 65,500 means values were left on its stack call after call until it filled up. One known cause is a `LuaComponent` with `enable_coroutines="1"` whose script never loads `data/scripts/lib/coroutines.lua`. Frame 1 is then the engine function that made the failing call, found by scanning the stack, because LuaJIT's code keeps no frame pointers. A mod calling `os.exit` shows up the same way, with its own exit code.
- **Lua stack.** When LuaJIT closed the game, or the fault happened inside `lua51.dll`, the report shows that Lua state's stack: how many slots are in use, its size, the ten newest values (text up to 160 characters, other values by type), then each distinct text among the newest 200 values with how often it appears, such as `"mods/x/files/script.lua:12: attempt to index a nil value" x183`. A stack filled with one error message repeated many times means something leaves that error on the stack every time the script fails, and the file and line in the message point at the failing script. After LuaJIT closed the game, the report reads the values the stack held before LuaJIT emptied it and says so.
- **Engine objects the fault thread was holding.** Objects found in the registers and on the stack, by class, such as `VerletPhysicsComponent`. For a crash no script asked for, this says what the engine was working on. Under each `LuaComponent` the report adds the `script` it runs. When the engine fails while running Lua components, that line names the culprit.
- **Lua call in progress.** Shown when the fault happened inside an engine call a script had not returned from. A crash inside a direct FFI call can show the last finished call here instead.
- **Removals requested by Lua**, then **Creations and changes requested by Lua.** The last 256 of each, newest first, with the script line, first string argument and up to three calling script lines. Identical consecutive calls collapse into one row with a count. A script that removed something the engine then tripped over is usually at the top of the first list. The tracked calls are listed in `files/scripts/crash_recorder/history_key_calls.lua`.
- **Recent Lua engine calls.** Everything else, oldest first.

Each Lua call row ends with `[main thread]` or the ID of the thread that made it, and `*` when that is the faulting thread.

Debug Helper uses system names, profiling labels and RTTI from the installed executable to name frames it recognizes. Other frames show module offsets or addresses. Optimized functions can omit frame pointers, so the chain may be incomplete. The log also keeps up to eight raw fault records. The matching `.dmp` contains the faulting thread's registers and a limited snapshot of its stack and code.

## Lua history

`Lua history in crash reports` is on by default. It keeps the last 2,048 recorded calls from Lua into the game executable in memory, plus the two lists of removals and changes above, which routine calls cannot push out, and saves them in the log and dump on a recorded fault. Common input polls, guarded metadata and settings queries, and local arithmetic calls are filtered out. The log includes the engine API name when known, the Lua file and line when available, integer values up to 32 bits in the first two argument slots, and the thread. Other numeric values print as `<in dump>`: the `.dmp` keeps them in a custom stream, which Debug Helper itself does not decode. This can show a script's request even if the engine fails later on a worker thread. Calls show what entered the engine.

In an isolated benchmark with Noita's LuaJIT, recording added about 0.1 µs per engine call. Actual frame cost depends on call volume. History leaves Lua's JIT enabled and does no disk I/O during normal calls. It uses LuaJIT's single C-call wrapper slot in each VM. If another mod needs that same slot, turn off the history setting and restart. Native fault capture can stay enabled.

## Missing reports and file retention

If the game closed but the log has no **Latest recorded native fault**, the process ended in a way the recorder cannot see: it was closed or killed, it froze and was ended, or it stopped through a fail-fast. Steam's `logs/gameprocess_log.txt` (in Steam's own folder) has the exit code of every run: `0` is a normal quit, `-1073741819` an access violation, `-1073740791` a fail-fast, `-1073741571` a stack overflow, `-1073741510` closing the developer console, and `1` needs context: it can also come from LuaJIT's own exit or a mod calling `os.exit`.

Windows reports these faults before it decides whether they are fatal, so a run can record a fault and keep going. The dump stays empty on runs without a recorded fault, and the next start deletes that run's log and dump, so the folder keeps only runs that recorded something. Recording begins when the mod loads and covers selected native Windows exceptions and LuaJIT's own exit.
