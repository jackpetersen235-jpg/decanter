# DirectX 12 games (Red Dead Redemption 2)

Decanter's own engine has no DirectX 12. Red Dead Redemption 2 runs on a second, free engine with
Apple's D3DMetal, set up by hand on Jack's Mac on 1 January 2027. Played for 50 minutes that night:
1280x720, low preset with Ultra textures, GPU at 68-81%, no crash.

**Apple's licence doesn't allow passing D3DMetal on.** Nothing in `WineDX12/` may go into a Decanter
download or this repository. Decanter's code for it does nothing unless that folder exists.

## What is where

| Path in `~/Library/Application Support/Decanter/` | What |
|---|---|
| `WineDX12/Libraries/Wine` | `WS12WineSikarugir10.0_8` (Wine 10 + msync), from Sikarugir-App/Engines on GitHub |
| `WineDX12/Libraries/Frameworks`, `renderer/` | `Template-1.0.31` from Sikarugir-App/Wrapper: D3DMetal 4.0b4 and DXMT 0.81 |
| `Bottles/Red Dead Redemption 2` | Its own Windows setup, with its own Steam and Rockstar launcher |

The bottle's entry needs `engineProfile: directX12`, `graphics: d3dmetal`, and the Steam arguments
`-silent -no-cef-sandbox -skipinitialbootstrap -applaunch 1174180 -sgadriver=d3d12`.

## What Decanter does

- `DirectX12Engine` adds the environment this Wine needs and keeps the game on Wine's own DirectX
  DLLs. DXMT's, which every other bottle gets, crash it.
- A bottle can't be moved onto or off this engine, and the engine can't be "reset": it is a different
  Wine, not a copy of the tuned one.
- **One Steam at a time.** This bottle has its own Steam and an account can be signed in once, so Play
  quits the other Steam first, in both directions (`makeWayForSteam`). Not while a game is open, and
  not before a game that just closed has had time to upload its saves.
- `RockstarLauncher.repairBrowser` runs before each launch (see below).

## What had to be fixed in the Windows setup

All of it is saved in the bottle. Needed again only for a new one.

1. **Rockstar's launcher fails to start on D3DMetal** ("failed to initialize!", in a window Wine never
   shows). It works on DXMT. DXMT's x64 DLLs, without Wine's builtin marker, go in `system32`, with
   overrides `native,builtin` for `Launcher.exe` and `SocialClubHelper.exe`, and `builtin` globally and
   for `RDR2.exe` and `PlayRDR2.exe` (d3d11, dxgi, d3d10core, d3d12, d3d12core).
2. **The launcher's browser needs `IsWindowArranged`**, which Wine 10's user32 doesn't have. The import
   in `Social Club/libcef.dll` is pointed at `IsMenu`, which answers "no" for a window. Decanter redoes
   this when a launcher update brings the original back.
3. **Rockstar's installer hangs** at "Preparing to Install" after installing everything. Setting
   `HKLM\Software\Wow6432Node\Rockstar Games\Steam\Launcher`, `101113202` = 1 stops Steam running it again.
4. **A hidden "Minimum Recommended Hardware Check Failure"** stopped every start: D3DMetal says the
   GPU is an AMD card, and the game asks AMD's driver for its version. `Helpers/RadeonVersion` is a
   stand-in that answers. Build it and put it in the bottle's `system32`:

   ```bash
   x86_64-w64-mingw32-gcc -Os -s -shared -o atiadlxx.dll Helpers/RadeonVersion/atiadlxx.c
   ```

## If it stops working

- `Documents/Rockstar Games/Launcher/launcher.log` in the bottle says how far the launcher got.
- Wine doesn't always show a program's error window. List all windows, hidden ones too, before
  concluding that a program does nothing.
- Saves are in `Documents/Rockstar Games/Red Dead Redemption 2/Profiles`, with a copy from the first
  session in `Backups/rdr2-saves-20270101-0231`, and in Rockstar's cloud.
