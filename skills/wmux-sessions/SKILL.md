---
name: wmux-sessions
description: "Read when running commands in a persistent Windows terminal session via wmux, or when wmux output renders as a property dump, produces enormous CLIXML, or appears to hang. Covers why the module wraps wmux.exe in a function to deserialise CLIXML into objects, the run/-t session resolution, that deserialised objects keep properties but lose methods, the type re-tagging, the hard rule against raising -Depth on rich objects, and the Get-Command and Set-StrictMode gotchas."
---

# PwrTmux - persistent terminal sessions

PowerShell front end for [wmux](https://github.com/shoji-labs/wmux), the Windows
terminal session-persistence tool. Set `WMUX_SOURCE` to a wmux clone to fall
back to its build output when wmux is not installed.

## Why the module exists

`wmux.exe` is a native executable, and **a native process can only write text to
stdout** - PowerShell cannot receive objects from it however the exe is written.
So the module defines a `wmux` **function** that takes precedence over the exe:

- every subcommand except `run` passes straight through to the exe
- `run` asks wmux for CLIXML and deserialises it in-process with
  `[System.Management.Automation.PSSerializer]::Deserialize`, emitting objects

That is the only way `wmux run -t test dir` can behave like `dir`.

## Commands

| Command | Purpose |
|---|---|
| `wmux run [-t SESSION] <cmd>` | Run in a session, get **objects** back |
| `Invoke-WmuxCommand` (`iwmux`) | Same, with proper cmdlet syntax |
| `Get-WmuxSession` | Running sessions as objects |
| `Get-WmuxExecutable` | Resolve wmux.exe: the installed release first, then PATH |
| `Update-Wmux` | Install the latest GitHub release build and point the default terminal at it |
| `wmux <anything else>` | Passed through untouched |
| `tmux <tmux command>` | Alias of `wmux` where no real tmux is installed; wmux answers to tmux's command names (`new-session`, `send-keys`, `capture-pane`, `new-window`) |

```powershell
wmux new -d -s test
wmux run -t test dir | Where-Object Length -gt 10kb | Sort-Object Length -Descending

# A script block keeps PowerShell quoting intact - prefer it for anything
# with quotes, braces or semicolons.
wmux run -t test { Get-Process pwsh | Select-Object Id, WorkingSet64 }
```

`-t` is optional: it falls back to `$env:WMUX_SESSION`, then to the only running
session, and errors with the list when several are running.

## This machine runs the newest release

Importing the module starts `Update-Wmux` as a thread job, at most once an
hour. It installs the newest release, a prerelease included (wmux keeps a
release a prerelease until winget validates it, so GitHub's "latest" lags
behind). It installs the release build (never a build output of the source tree)
in `%LOCALAPPDATA%\Programs\wmux`, puts that directory first on the user PATH,
and re-registers the default terminal from it when wmux is the default
terminal. Running sessions keep the version they started with until they end.
Set `$env:PWRTMUX_NO_UPDATE_CHECK` to skip the check.

## Write `tmux`, not `wmux`, in cross-platform code

wmux installs a `tmux.exe` beside `wmux.exe` and answers to tmux's command
names and flags (`ls -F '#{session_name}:#{session_attached}'`, `attach -t`,
`new-session`, `has-session -t`, `split-window -h`). Code that must also run
on Linux or macOS - the profile, scripts, anything shared - calls `tmux` and
stays one code path. Use `wmux`-only commands (`run`, `send`, `capture`,
`default-host`) only in Windows-only code.

Inside a pane wmux sets `TMUX`, `TMUX_PANE` and `WMUX_SESSION`, so the usual
`$env:TMUX` test for "already inside tmux" works on every platform.
`wmux new` has no `-A`: to reuse a session, list with `ls -F` and `attach -t`,
else `new-session`.

## Starting every terminal tab in tmux

The profile (`Microsoft.PowerShell_profile.ps1`) carries a block that does what
`exec tmux new -A` in a `.bashrc` does: it reattaches the first session nobody
is viewing, else starts a new one, and closes the tab when tmux exits cleanly.
It sits after the profile's `IsInputRedirected`/`IsOutputRedirected` guard, so
a pwsh started by a program (Claude's MCP session, a script) never reaches it,
and it skips when `$env:TMUX` is set. `$env:PWR_NO_AUTO_TMUX = 1` turns it off.
It works but is **commented out for now** at the user's request; do not enable
it unasked.

A program already running in a terminal cannot be moved into a session later:
Windows has no `reptyr`, and a process's console is fixed at creation. Start
the program inside tmux, or resume it there (`claude --resume`).

## Behaviour worth knowing

**Objects are deserialised, not live.** `dir` yields `FileInfo`-shaped property
bags - `Length` is a real `Int64`, `LastWriteTime` a real `DateTime`, formatting
matches, pipeline operators work. **Methods do not survive**: there is no
`.Delete()`. This is the same boundary PowerShell remoting has and cannot be
avoided across processes.

**Type names are re-tagged.** Serialisation returns
`Deserialized.System.IO.FileInfo`, which the formatting engine does not
recognise, so output would render as a property dump. The module strips the
`Deserialized.` prefix so it renders as a directory listing. Pass `-Raw` to keep
the honest type name.

**Never raise `-Depth` on rich objects.** `FileInfo.Directory` leads to
`DirectoryInfo.Parent` and onward. `dir` at depth 8 produced **688 MB** of CLIXML
and looked like a hung session. The default is 2, matching `Export-Clixml`. Use
`Select-Object` to pick properties instead.

**Session state persists between calls.** That is the point: cache an expensive
result in the session once, then query it from later invocations so only the
answer crosses the process boundary.

**Errors become PowerShell errors.** A command that throws inside the session
surfaces via `Write-Error`, not as an envelope the caller must inspect.

## Gotchas

**`Get-Command wmux` finds the function, not the exe.** Always use
`Get-Command wmux.exe -CommandType Application`, or `Get-WmuxExecutable`
recurses into itself. Note that call can return more than one path when the exe
appears twice on `PATH`; take `Select-Object -First 1`.

**`Set-StrictMode -Version Latest` is on.** Reading an unassigned script variable
is an error, so module-scope caches must be initialised to `$null` up front.

**`wmux new` appears to hang from a test harness.** The detached session server
outlives the command, so a harness waiting on the whole process tree blocks until
timeout. Not a bug. Script it via
`Start-Process -PassThru -RedirectStandardOutput`.

## Related

For a persistent session that Claude's own tool calls run inside - rather than
one driven command-by-command through an exe - see the `pwsh-session-mcp` skill.
