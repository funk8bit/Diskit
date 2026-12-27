#Requires -Version 7.0
# Starts a built Windows client as a user does, with no option, sees its window
# open and closes it. It closes only the process it started,
# and keeps the app's saved settings in a folder of its own under temp/, so the
# user's stay as they are. Exits 0 only when the window opened and the app ended
# cleanly.
#   & ./src/tests/windows/launch-check.ps1 -Executable <path to DiskitWinApp.exe>
param([Parameter(Mandatory = $true)][string]$Executable)

$ErrorActionPreference = "Stop"
$limit = 30 # Seconds for the window to open, and again for the app to close.
$path = (Resolve-Path -LiteralPath $Executable).ProviderPath
$projectRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$settings = Join-Path $projectRoot "temp\launch-check-$([guid]::NewGuid().ToString('N'))"
[void](New-Item -ItemType Directory -Path $settings)
$start = [Diagnostics.ProcessStartInfo]::new($path)
$start.UseShellExecute = $false
$start.WorkingDirectory = Split-Path -Parent $path
$start.Environment["LOCALAPPDATA"] = $settings
$process = $null
try {
    $process = [Diagnostics.Process]::Start($start)
    $deadline = [DateTime]::UtcNow.AddSeconds($limit)
    while ($process.MainWindowHandle -eq [IntPtr]::Zero) {
        if ($process.HasExited) { throw ("the app ended with status 0x{0:X8} before its window opened" -f $process.ExitCode) }
        if ([DateTime]::UtcNow -ge $deadline) { throw "no window within $limit s" }
        Start-Sleep -Milliseconds 100
        $process.Refresh()
    }
    $title = $process.MainWindowTitle
    if ($process.HasExited) { throw ("the window '$title' opened, but the app ended by itself with status 0x{0:X8}" -f $process.ExitCode) }
    [void]$process.CloseMainWindow()
    if (-not $process.WaitForExit($limit * 1000)) { throw "the window '$title' opened, but the app did not close within $limit s" }
    if ($process.ExitCode -ne 0) { throw ("the window '$title' opened, but the app ended with status 0x{0:X8} when closed" -f $process.ExitCode) }
    "launch-check: process $($process.Id) opened its window '$title' and closed"
} catch {
    [Console]::Error.WriteLine("launch-check: $path`: $($_.Exception.Message)")
    exit 1
} finally {
    if ($process -and -not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
    Remove-Item -LiteralPath $settings -Recurse -Force -ErrorAction Continue
}
