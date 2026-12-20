<#
.SYNOPSIS
    PowerShell front end for wmux, so `wmux run` returns objects.

.DESCRIPTION
    wmux.exe is a native executable, and a native process can only write text
    to stdout. PowerShell therefore cannot receive objects from it directly, no
    matter what the exe does.

    This module defines a `wmux` *function*, which takes precedence over
    wmux.exe on the command line. Everything except `run` is passed straight
    through. `run` asks wmux for CLIXML, deserialises it in-process, and emits
    the resulting objects to the pipeline -- so `wmux run -t test dir` behaves
    like `dir`, not like a wall of text.
#>

Set-StrictMode -Version Latest

# Objects that cross a serialisation boundary come back with their type names
# prefixed. Stripping the prefix restores the formatting PowerShell already
# knows, so `dir` through wmux renders as a directory listing rather than a
# property dump.
$script:DeserializedPrefix = 'Deserialized.'

# Cached path to wmux.exe. Declared up front because StrictMode treats reading
# an unassigned script variable as an error.
$script:WmuxExe = $null

# The repository whose releases are installed, and how long a check of it is
# good for: GitHub allows 60 unauthenticated requests an hour.
$script:WmuxRepository = 'shoji-labs/wmux'
$script:WmuxCheckInterval = [timespan]::FromHours(1)

function Get-WmuxInstallDirectory {
    <#
    .SYNOPSIS
        The directory Update-Wmux keeps the released wmux.exe in.
    #>
    [CmdletBinding()]
    param()

    Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) (Join-Path 'Programs' 'wmux')
}

function Get-WmuxInstalledVersion {
    <#
    .SYNOPSIS
        The version of the wmux.exe at a path, or nothing when there is none.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return }
    # `wmux --version` prints "wmux 0.11.0", or for a build of the source
    # "wmux 1.0.0-11d37f-x64rel": that one counts as the release it was built
    # on, so a release as new does not replace it. A version that does not
    # parse would read as none installed, and have any release replace it.
    $words = "$(& $Path --version)" -split '\s+'
    if ($words[-1] -notmatch '^\d+(\.\d+){1,3}') {
        throw "'$Path --version' printed '$($words -join ' ')', which names no version."
    }
    [version]$Matches[0]
}

function Add-WmuxUserPath {
    <#
    .SYNOPSIS
        Puts a directory first on the user's PATH, and on this process's.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Directory)

    $separator = [IO.Path]::PathSeparator
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $entries = @($userPath -split $separator | Where-Object { $_ })
    if ($entries.Count -gt 0 -and $entries[0] -eq $Directory) { return }
    if ($PSCmdlet.ShouldProcess($Directory, 'Put first on the user PATH')) {
        $others = @($entries | Where-Object { $_ -ne $Directory })
        [Environment]::SetEnvironmentVariable('Path', (@($Directory) + $others) -join $separator, 'User')
        $env:PATH = (@($Directory) + @($env:PATH -split $separator | Where-Object { $_ -ne $Directory })) -join $separator
        Write-Verbose "Put '$Directory' first on the user PATH."
    }
}

function Update-WmuxDefaultTerminal {
    <#
    .SYNOPSIS
        Points the default-terminal registration at this wmux.exe, when wmux
        is the default terminal and is registered from somewhere else.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)

    $status = @(& $Path default-host status)
    if ($status.Count -eq 0 -or $status[0] -notmatch '^wmux is the default terminal \((?<mode>\w+)\)') {
        Write-Verbose 'wmux is not the default terminal; nothing to re-register.'
        return
    }
    $visible = $Matches.mode -eq 'visible'
    if ($status -match [regex]::Escape($Path)) {
        Write-Verbose 'The default terminal is already registered from this wmux.'
        return
    }
    if ($PSCmdlet.ShouldProcess($Path, 'Register as the default terminal')) {
        $enable = @('default-host', 'enable') + @(if ($visible) { '--visible' })
        & $Path @enable | Write-Verbose
    }
}

function Send-WmuxFileToRecycleBin {
    <#
    .SYNOPSIS
        Moves a file to the Recycle Bin, never showing a dialog; whether it went.

    .DESCRIPTION
        SHFileOperation with FOF_ALLOWUNDO sends the file to the Recycle Bin;
        FOF_NOERRORUI, FOF_SILENT and FOF_NOCONFIRMATION keep it from showing
        anything, so a file still in use is reported, not asked about (the
        shell's own move waits on a hidden "file in use" dialog).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)

    if (-not ('PwrWmux.RecycleBin' -as [type])) {
        Add-Type -Namespace PwrWmux -Name RecycleBin -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public struct FileOperation
{
    public System.IntPtr Window;
    public uint Function;
    public string From;
    public string To;
    public ushort Flags;
    public bool Aborted;
    public System.IntPtr NameMappings;
    public string ProgressTitle;
}

[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
private static extern int SHFileOperation(ref FileOperation operation);

public static bool Send(string path)
{
    const uint Delete = 3;
    const ushort Silent = 0x4, NoConfirmation = 0x10, AllowUndo = 0x40, NoErrorUi = 0x400;
    var operation = new FileOperation
    {
        Function = Delete,
        From = path + "\0",   // a list of paths, ended by an empty one
        Flags = Silent | NoConfirmation | AllowUndo | NoErrorUi,
    };
    return SHFileOperation(ref operation) == 0 && !operation.Aborted;
}
'@
    }

    [PwrWmux.RecycleBin]::Send($Path)
}

function Move-WmuxStaleCopyToRecycleBin {
    <#
    .SYNOPSIS
        Sends the files earlier installs renamed aside to the Recycle Bin.
        One a running wmux still has loaded is kept for the next run.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Directory)

    foreach ($stale in Get-ChildItem -LiteralPath $Directory -Filter 'wmux*.old.*' -ErrorAction Ignore) {
        if (-not $PSCmdlet.ShouldProcess($stale.FullName, 'Move to the Recycle Bin')) {
            continue
        }
        if (Send-WmuxFileToRecycleBin -Path $stale.FullName) {
            Write-Verbose "Moved $($stale.Name) to the Recycle Bin."
        }
        else {
            Write-Verbose "Kept $($stale.Name): in use."
        }
    }
}

function Install-WmuxBinary {
    <#
    .SYNOPSIS
        Puts one file of a wmux release in the install directory.

    .DESCRIPTION
        A file a running wmux has loaded cannot be overwritten, but it can be
        renamed: the sessions that run go on from the old file, which a later
        update sends to the Recycle Bin once nothing has it loaded.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Directory,
        # The version being replaced, for the old file's name.
        [string]$ReplacedVersion
    )

    $name = Split-Path $Source -Leaf
    $target = Join-Path $Directory $name
    if (Test-Path -LiteralPath $target) {
        $base = [IO.Path]::GetFileNameWithoutExtension($name)
        $extension = [IO.Path]::GetExtension($name)
        # An install without a version is named without one (wmux.4242.old.exe).
        $aside = (@($base, $ReplacedVersion, $PID, 'old') | Where-Object { $_ }) -join '.'
        Rename-Item -LiteralPath $target -NewName "$aside$extension"
    }
    Copy-Item -LiteralPath $Source -Destination $target
    Write-Verbose "Installed '$target'."
}

function Update-Wmux {
    <#
    .SYNOPSIS
        Installs the newest released wmux, when it is newer than the one here.

    .DESCRIPTION
        Downloads the release build for this machine from GitHub into
        Get-WmuxInstallDirectory, puts that directory first on the user PATH,
        and points the default-terminal registration at it when wmux is the
        default terminal. Sessions that are running keep the version they
        were started with until they end.

        The newest release counts even while it is a prerelease: wmux keeps a
        release a prerelease until winget validates its pull request, which
        says nothing about the build itself.

    .PARAMETER Force
        Install the latest release even when this one is as new.

    .EXAMPLE
        Update-Wmux -Verbose

    .LINK
        https://shoji-labs.github.io/docs/pwrtmux/update-wmux
    #>
    [CmdletBinding(SupportsShouldProcess, HelpUri = 'https://shoji-labs.github.io/docs/pwrtmux/update-wmux')]
    param([switch]$Force)

    $directory = Get-WmuxInstallDirectory
    $exe = Join-Path $directory 'wmux.exe'
    # Invoke-RestMethod writes a JSON array as one object; the parentheses enumerate it.
    $release = (Invoke-RestMethod -Uri "https://api.github.com/repos/$($script:WmuxRepository)/releases?per_page=30" -Verbose:$false) |
        Where-Object { -not $_.draft -and $null -ne (($_.tag_name -replace '^v') -as [version]) } |
        Sort-Object { [version]($_.tag_name -replace '^v') } -Descending |
        Select-Object -First 1
    if (-not $release) { throw "$($script:WmuxRepository) has no published release." }
    $latest = [version]($release.tag_name -replace '^v')
    $installed = Get-WmuxInstalledVersion -Path $exe
    Write-Verbose "Installed: $installed. Latest release: $latest."

    if ($Force -or -not $installed -or $installed -lt $latest) {
        $architecture = "$([Runtime.InteropServices.RuntimeInformation]::OSArchitecture)".ToLowerInvariant()
        $asset = $release.assets | Where-Object name -eq "wmux-$latest-$architecture.zip"
        if (-not $asset) { throw "Release $latest of $($script:WmuxRepository) has no build for $architecture." }
        if ($PSCmdlet.ShouldProcess($exe, "Install wmux $latest")) {
            $scratch = Join-Path ([IO.Path]::GetTempPath()) "wmux-$latest-$PID"
            $archive = "$scratch.zip"
            Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $archive -Verbose:$false
            Expand-Archive -LiteralPath $archive -DestinationPath $scratch -Force
            $null = New-Item -ItemType Directory -Force $directory
            Move-WmuxStaleCopyToRecycleBin -Directory $directory
            # wmux-panes.dll draws panes; releases before panes have none.
            foreach ($name in 'wmux.exe', 'wmux-panes.dll') {
                $built = Get-ChildItem -LiteralPath $scratch -Recurse -Filter $name | Select-Object -First 1
                if ($built) {
                    Install-WmuxBinary -Source $built.FullName -Directory $directory -ReplacedVersion "$installed"
                }
            }
            Remove-Item -LiteralPath $archive, $scratch -Recurse -Force
            $script:WmuxExe = $null
            Write-Verbose "Installed wmux $latest at '$exe'."
        }
    }

    if (Test-Path -LiteralPath $exe) {
        Add-WmuxUserPath -Directory $directory
        Update-WmuxDefaultTerminal -Path $exe
        [pscustomobject]@{
            Version = Get-WmuxInstalledVersion -Path $exe
            Latest  = $latest
            Path    = $exe
        }
    }
}

function Start-WmuxUpdateCheck {
    <#
    .SYNOPSIS
        Runs Update-Wmux in the background, at most once per check interval.
    #>
    [CmdletBinding()]
    param()

    $stamp = Join-Path (Get-WmuxInstallDirectory) 'last-check'
    if ((Test-Path -LiteralPath $stamp) -and
        ((Get-Date) - (Get-Item -LiteralPath $stamp).LastWriteTime) -lt $script:WmuxCheckInterval) {
        return
    }
    $null = New-Item -ItemType Directory -Force (Split-Path $stamp)
    Set-Content -LiteralPath $stamp -Value (Get-Date -Format o)
    $manifest = Join-Path $PSScriptRoot 'PwrTmux.psd1'
    $null = Start-ThreadJob -Name WmuxUpdate -ScriptBlock {
        $env:PWRTMUX_NO_UPDATE_CHECK = '1'
        Import-Module $using:manifest
        Update-Wmux
    }
}

function Get-WmuxExecutable {
    <#
    .SYNOPSIS
        Locates wmux.exe: the release Update-Wmux installed, else PATH.

    .LINK
        https://shoji-labs.github.io/docs/pwrtmux/get-wmuxexecutable
    #>
    [CmdletBinding(HelpUri = 'https://shoji-labs.github.io/docs/pwrtmux/get-wmuxexecutable')]
    param()

    if ($script:WmuxExe -and (Test-Path -LiteralPath $script:WmuxExe)) {
        return $script:WmuxExe
    }

    $installed = Join-Path (Get-WmuxInstallDirectory) 'wmux.exe'
    if (Test-Path -LiteralPath $installed) {
        Write-Verbose "Found the installed wmux at '$installed'."
        $script:WmuxExe = $installed
        return $script:WmuxExe
    }

    # -CommandType Application matters: without it this resolves to the `wmux`
    # function defined below and recurses.
    $cmd = Get-Command wmux.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd) {
        Write-Verbose "Found wmux at '$($cmd.Source)'."
        $script:WmuxExe = $cmd.Source
        return $script:WmuxExe
    }

    # WMUX_SOURCE names a wmux clone whose build output stands in for an install.
    $candidates = if ($env:WMUX_SOURCE) {
        'release', 'debug' | ForEach-Object { Join-Path $env:WMUX_SOURCE 'target' $_ 'wmux.exe' }
    }
    foreach ($candidate in @($candidates)) {
        if (Test-Path -LiteralPath $candidate) {
            Write-Verbose "Falling back to build output at '$candidate'."
            $script:WmuxExe = $candidate
            return $script:WmuxExe
        }
    }

    throw "wmux.exe was not found on PATH. Install it, or set `$env:PATH to include the build output."
}

function Get-WmuxSession {
    <#
    .SYNOPSIS
        Lists running wmux sessions as objects.

    .LINK
        https://shoji-labs.github.io/docs/pwrtmux/get-wmuxsession
    #>
    [CmdletBinding(HelpUri = 'https://shoji-labs.github.io/docs/pwrtmux/get-wmuxsession')]
    param()

    $exe = Get-WmuxExecutable
    Write-Verbose 'Listing sessions.'
    $lines = & $exe ls 2>$null
    if (-not $lines -or $lines -eq 'no sessions') { return }

    foreach ($line in $lines) {
        $parts = $line -split "`t"
        if ($parts.Count -lt 1 -or -not $parts[0]) { continue }
        [pscustomobject]@{
            PSTypeName = 'Wmux.Session'
            Name       = $parts[0]
            Size       = if ($parts.Count -gt 1) { $parts[1] } else { $null }
            State      = if ($parts.Count -gt 2) { $parts[2] } else { $null }
            Command    = if ($parts.Count -gt 3) { $parts[3] } else { $null }
        }
    }
}

function Resolve-WmuxSession {
    <#
    .SYNOPSIS
        Works out which session a command should target.
    .DESCRIPTION
        An explicit name wins, then the session this shell is running inside,
        then the only running session if there is exactly one.
    #>
    [CmdletBinding()]
    param([string]$Name)

    if ($Name) { return $Name }

    if ($env:WMUX_SESSION) {
        Write-Verbose "Using the ambient session '$env:WMUX_SESSION'."
        return $env:WMUX_SESSION
    }

    $sessions = @(Get-WmuxSession)
    if ($sessions.Count -eq 1) {
        Write-Verbose "Defaulting to the only running session '$($sessions[0].Name)'."
        return $sessions[0].Name
    }
    if ($sessions.Count -eq 0) {
        throw 'No wmux sessions are running. Start one with: wmux new -d -s test'
    }
    throw "Several sessions are running; name one with -t. Running: $($sessions.Name -join ', ')"
}

function ConvertFrom-WmuxClixml {
    <#
    .SYNOPSIS
        Turns wmux CLIXML into live objects, restoring their formatting.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Clixml,
        [switch]$Raw
    )

    if ([string]::IsNullOrWhiteSpace($Clixml)) {
        throw 'The session returned nothing. It may still be busy; check with: wmux capture'
    }

    try {
        $envelope = [System.Management.Automation.PSSerializer]::Deserialize($Clixml)
    } catch {
        throw "Could not deserialise the session's reply: $($_.Exception.Message)"
    }

    if (-not $envelope.Success) {
        # The command failed inside the session. Surface it as a real error
        # rather than returning an envelope the caller has to inspect.
        Write-Error -Message $envelope.Error -Category InvalidOperation
        return
    }

    foreach ($item in $envelope.Output) {
        if (-not $Raw -and $item -is [psobject] -and $item.PSObject.TypeNames.Count -gt 0) {
            $typeName = $item.PSObject.TypeNames[0]
            if ($typeName.StartsWith($script:DeserializedPrefix)) {
                # Re-tag so the formatting engine recognises it. The object is
                # still a property bag -- methods do not survive serialisation
                # -- but it renders and pipelines like the original.
                $item.PSObject.TypeNames.Insert(0, $typeName.Substring($script:DeserializedPrefix.Length))
            }
        }
        $item
    }
}

function Invoke-WmuxCommand {
    <#
    .SYNOPSIS
        Runs a command in a wmux session and returns its objects.

    .DESCRIPTION
        The session keeps its state between calls, so variables set by one
        invocation are still there for the next. Only the result you ask for
        crosses the process boundary.

    .PARAMETER Session
        Session name. Defaults to $env:WMUX_SESSION, then to the only running
        session.

    .PARAMETER Command
        The PowerShell command to run. A script block or a string.

    .PARAMETER Depth
        Serialisation depth. Defaults to 2, matching Export-Clixml. Raising it
        on rich objects such as files or processes can produce gigabytes.

    .PARAMETER Raw
        Return the deserialised objects without restoring their type names.

    .EXAMPLE
        Invoke-WmuxCommand -Session test { dir }

    .EXAMPLE
        wmux run -t test dir | Where-Object Length -gt 10kb

    .LINK
        https://shoji-labs.github.io/docs/pwrtmux/invoke-wmuxcommand
    #>
    [CmdletBinding(HelpUri = 'https://shoji-labs.github.io/docs/pwrtmux/invoke-wmuxcommand')]
    [Alias('iwmux')]
    param(
        [Alias('t')]
        [string]$Session,

        [Parameter(Mandatory, Position = 0, ValueFromRemainingArguments)]
        [object[]]$Command,

        [int]$Depth = 2,
        [int]$TimeoutSeconds = 120,
        [switch]$Raw
    )

    $exe = Get-WmuxExecutable
    $target = Resolve-WmuxSession -Name $Session

    # A script block keeps PowerShell quoting intact, which matters because the
    # command is delivered to the session as one line of keystrokes.
    $text = if ($Command.Count -eq 1 -and $Command[0] -is [scriptblock]) {
        $Command[0].ToString().Trim()
    } else {
        ($Command | ForEach-Object { [string]$_ }) -join ' '
    }

    if ([string]::IsNullOrWhiteSpace($text)) { throw 'Nothing to run.' }
    Write-Verbose "Running in '$target': $text"

    $clixml = & $exe run -t $target --format clixml --depth $Depth --timeout $TimeoutSeconds -- $text 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "wmux run failed: $($clixml -join ' ')"
    }

    ConvertFrom-WmuxClixml -Clixml ($clixml -join "`n") -Raw:$Raw
}

function wmux {
    <#
    .SYNOPSIS
        wmux with object output for `run`.

    .DESCRIPTION
        Shadows wmux.exe. `run` is handled in-process so it emits objects;
        every other subcommand is passed through unchanged.

    .EXAMPLE
        wmux new -d -s test
        wmux run -t test dir | Sort-Object Length -Descending

    .EXAMPLE
        wmux run -t test { Get-Process pwsh } | Select-Object Id, WorkingSet64

    .LINK
        https://shoji-labs.github.io/docs/pwrtmux/wmux
    #>
    [CmdletBinding(HelpUri = 'https://shoji-labs.github.io/docs/pwrtmux/wmux')]
    param([Parameter(ValueFromRemainingArguments)][object[]]$Arguments)

    if (-not $Arguments -or $Arguments.Count -eq 0) {
        & (Get-WmuxExecutable) --help
        return
    }

    if ([string]$Arguments[0] -ne 'run') {
        # Pass through verbatim; wmux.exe owns these.
        & (Get-WmuxExecutable) @Arguments
        return
    }

    # Pull the session and options out of the remaining arguments; whatever is
    # left is the command to run.
    $session = $null
    $depth = 2
    $timeout = 120
    $raw = $false
    $rest = [System.Collections.Generic.List[object]]::new()

    for ($i = 1; $i -lt $Arguments.Count; $i++) {
        $arg = $Arguments[$i]
        $text = if ($arg -is [string]) { $arg } else { $null }
        switch -Regex ($text) {
            '^(-t|--session|-Session)$' { $session = [string]$Arguments[++$i]; continue }
            '^(--depth|-Depth)$'        { $depth = [int]$Arguments[++$i]; continue }
            '^(--timeout|-TimeoutSeconds)$' { $timeout = [int]$Arguments[++$i]; continue }
            '^(--raw|-Raw)$'            { $raw = $true; continue }
            '^--$'                      { continue }
            default                     { $rest.Add($arg) }
        }
    }

    if ($rest.Count -eq 0) { throw 'Usage: wmux run [-t SESSION] <command>' }

    Invoke-WmuxCommand -Session $session -Command $rest.ToArray() `
        -Depth $depth -TimeoutSeconds $timeout -Raw:$raw
}

# On Windows, which has no native tmux, tmux is wmux: wmux answers to tmux's
# command names, so a program written for tmux runs through this alias. On
# macOS and Linux the real tmux is used, and nothing is aliased.
if ($IsWindows -and -not (Get-Command tmux -CommandType Application -ErrorAction Ignore)) {
    Set-Alias -Name tmux -Value wmux
}

Export-ModuleMember -Function wmux, Invoke-WmuxCommand, Get-WmuxSession, Get-WmuxExecutable, Update-Wmux -Alias iwmux, tmux

# Keep this machine on the latest release. The check is a thread job, so the
# import does not wait for the network.
if ($IsWindows -and -not $env:PWRTMUX_NO_UPDATE_CHECK) {
    Start-WmuxUpdateCheck
}
