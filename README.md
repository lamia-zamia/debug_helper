# Debug Helper

Crash reports, profiling and pixel-scene inspection for Noita on Windows.

## Requirements

- Enable `Unsafe mods` in the game's `Mods` menu.
- **GUI/display only:** [NoitaDearImGui](https://github.com/dextercd/Noita-Dear-ImGui/releases) and [Component Explorer](https://github.com/dextercd/Noita-Component-Explorer).

Crash recording and automatic profiler output work without either GUI dependency.

## Installation

1. [Download Debug Helper](https://github.com/lamia-zamia/debug_helper/archive/refs/heads/master.zip).
2. Extract it into Noita's `mods` folder and rename `debug_helper-master` to `debug_helper`.
3. Enable Debug Helper in the `Mods` menu. For display tools, also install and enable the two GUI mods above.

## Tools

Settings are under `Mods` > `Mod settings` > `Debug Helper`.

- **[Crash analyzer](readme/crash_analyzer.md):** enabled by default. Configure `Native crash recorder` and `Lua history in crash reports` in settings, then restart. After a crash, check `crashes/noita-native-*.log` and its matching `.dmp` in the game's folder.
- **[Profiler](readme/profiler.md):** enable `Profiler` in settings and restart. It writes `mods/debug_helper/profiler_report.txt` automatically. Open the window or overlay from `View` > `Debug Helper` > `Profiler` / `Profiler overlay`.
- **[Pixel scenes](readme/pixel_scenes.md):** open `View` > `Debug Helper` > `Pixel scenes` to inspect scenes on screen.
- **Full paths in Lua errors:** enabled by default. Lua errors in the game's log name every file in full instead of cutting long paths to `[string "mods/.../capt..."]`. Turn off `Full paths in Lua errors` in settings and restart to get the game's own text back.

The linked guides cover report interpretation, controls, exports and limitations.

## Disclaimer

- Assembler and engine disassembly were made by LLM. No water was consumed by author.
