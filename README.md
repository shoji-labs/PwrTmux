# PwrTmux

The PowerShell front end for [wmux](https://github.com/shoji-labs/wmux): `wmux run` returns
objects, not screen text, so a script or a coding agent gets a shell that remembers.

**Documentation:** [shoji-labs.github.io/docs/pwrtmux](https://shoji-labs.github.io/docs/pwrtmux/).
`Get-Help <command> -Online` opens a command's page.

## Install

```powershell
Install-PSResource PwrTmux
```

wmux itself comes from `irm https://shoji-labs.github.io/install.ps1 | iex`, or from
`Update-Wmux`, which installs the newest release when it is newer than the one you have.

## Use

```powershell
wmux new -d -s work                              # a detached session
Invoke-WmuxCommand -Session work { $big = dir -Recurse }   # the expensive work, once
Invoke-WmuxCommand -Session work { $big | Measure-Object Length -Sum }   # later: real objects
Get-WmuxSession                                  # running sessions, as objects
```

The `wmux` function wraps the executable, so `wmux run` output is deserialised into objects
rather than printed as CLIXML.

## Commands

| Command | What it does |
|---|---|
| [`Invoke-WmuxCommand`](https://shoji-labs.github.io/docs/pwrtmux/invoke-wmuxcommand) | Runs a command in a wmux session and returns its objects |
| [`Get-WmuxSession`](https://shoji-labs.github.io/docs/pwrtmux/get-wmuxsession) | Lists running wmux sessions as objects |
| [`Get-WmuxExecutable`](https://shoji-labs.github.io/docs/pwrtmux/get-wmuxexecutable) | Locates the wmux executable: the release `Update-Wmux` installed, else `PATH` |
| [`Update-Wmux`](https://shoji-labs.github.io/docs/pwrtmux/update-wmux) | Installs the newest released wmux, when it is newer than the one here |
| [`wmux`](https://shoji-labs.github.io/docs/pwrtmux/wmux) | Runs wmux, turning `wmux run` output into objects |

## License

MIT
