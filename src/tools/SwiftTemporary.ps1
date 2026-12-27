# Swift toolchain temporary folders; dot-source it. The Swift driver
# leaves an empty TemporaryDirectory.* folder in %TEMP% for every invocation
# (and builds can leave arguments-*.resp files). A command run through
# Invoke-DiskitSwiftWithPrivateTemp sees TEMP and TMP set to a private folder
# that is removed afterwards, so only what that command created is deleted.
# Nothing else in the calling script, such as test fixtures or the app under
# test, sees the change. If the folder cannot be removed, its path is reported:
# a command that succeeded then fails, and a failed command keeps its own error
# or exit status, with the leftover folder reported as a warning.

function Invoke-DiskitSwiftWithPrivateTemp([scriptblock]$Command) {
    $private = Join-Path ([IO.Path]::GetTempPath()) ("diskit-swift-" + [guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $private)
    $savedTemp = $env:TEMP
    $savedTmp = $env:TMP
    $completed = $false
    try {
        $env:TEMP = $private
        $env:TMP = $private
        & $Command
        $completed = $true
    } finally {
        $env:TEMP = $savedTemp
        $env:TMP = $savedTmp
        # Only the GUID folder is named; PowerShell 7 removes links inside it
        # without following them.
        Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable removeErrors
        if (Test-Path -LiteralPath $private) {
            $message = "Swift private temporary folder was not removed: $private ($($removeErrors | Select-Object -First 1)). Delete it once no process holds files in it."
            if ($completed -and $LASTEXITCODE -eq 0) {
                throw $message
            }
            Write-Warning $message
        }
    }
}
