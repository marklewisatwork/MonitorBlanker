# Monitor Blanker

A small Windows system-tray tool that blanks, or turns off, the monitors you aren't using.

A monitor counts as in use when the mouse pointer is on it or the active window is on it. After a set
time without use, it is covered with a black screen (or a dim clock that drifts, to protect OLED
panels), or disconnected from the desktop so it goes into standby and the GPU can idle.

## Running it

Put both files in the same folder and double-click `Start Monitor Blanker.cmd`.
It uses the Windows PowerShell 5.1 that ships with Windows; nothing to install.
Running `MonitorBlanker.ps1` directly is blocked by Windows' default script policy; the launcher
starts it with `-ExecutionPolicy Bypass` for that one run.

## Tray menu

- **Blank these monitors when not in use**: a checkbox per monitor
- **Turn off instead of blanking**: tick monitors (not the main one) to have them removed from the
  desktop, all together once every ticked monitor is idle, so they go into standby and the GPU can idle.
  Windows' full display layout is saved first and put back exactly, so monitor order never changes.
- **Turn monitors back on (Ctrl+Alt+M)**: also by double-clicking the tray icon, or pushing the
  mouse against the edge where a turned-off monitor sits
- **Blank after**: 30 seconds to 30 minutes
- **Style**: black screen or dim drifting clock
- **Don't blank while running**: apps that pause blanking and turn monitors back on while they run
- Blank other monitors now, Identify monitors, Open log, Pause, Start with Windows, Exit

## Files it writes

`%APPDATA%\MonitorBlanker\`

- `config.json`: settings
- `log.txt`: what was blanked, woken or turned off, and why
- `disconnected.json`: the saved layout while monitors are off, so it can be restored after a crash

If you are ever left with only one screen, press **Win+P, then Extend**.

## Source layout

- `MonitorBlanker.ps1`: the tool. The C# from `Native.cs` is embedded in it and compiled at start-up.
- `Native.cs`: the Windows API code (monitor names, overlay window, display disconnect, hotkey),
  kept separately so it can be compiled and checked on its own.
- `Start Monitor Blanker.cmd`: launcher.
