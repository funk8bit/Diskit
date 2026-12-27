param(
    [string]$ExpectedSwiftVersion = "6.3.3",
    [string]$ExpectedTarget = "x86_64-unknown-windows-msvc",
    # What the environment builds for. The tools themselves are the x64 ones either way.
    [ValidateSet("x64", "ARM64")]
    [string]$Architecture = "x64"
)

$previousErrorActionPreference = $ErrorActionPreference
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "SwiftTemporary.ps1")

try {
    $swiftCandidates = @()
    $pathSwift = Get-Command swift -CommandType Application -ErrorAction SilentlyContinue
    if ($pathSwift) {
        $swiftCandidates += $pathSwift.Source
    }
    if ($env:SWIFT_ROOT) {
        $swiftCandidates += Join-Path $env:SWIFT_ROOT "Toolchains\$ExpectedSwiftVersion+Asserts\usr\bin\swift.exe"
    }
    if ($env:LOCALAPPDATA) {
        $standardSwiftRoot = Join-Path $env:LOCALAPPDATA "Programs\Swift"
        $swiftCandidates += Join-Path $standardSwiftRoot "Toolchains\$ExpectedSwiftVersion+Asserts\usr\bin\swift.exe"
        if (Test-Path -LiteralPath (Join-Path $standardSwiftRoot "Toolchains")) {
            $swiftCandidates += Get-ChildItem -LiteralPath (Join-Path $standardSwiftRoot "Toolchains") -Directory |
                Where-Object { $_.Name -like "$ExpectedSwiftVersion*" } |
                ForEach-Object { Join-Path $_.FullName "usr\bin\swift.exe" }
        }
    }
    $swiftExe = $swiftCandidates |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        Select-Object -First 1
    if (-not $swiftExe) {
        throw "Swift $ExpectedSwiftVersion was not found on PATH, under SWIFT_ROOT, or under LOCALAPPDATA\Programs\Swift."
    }
    $swiftExe = (Resolve-Path -LiteralPath $swiftExe).Path
    $toolchainsMarker = "\Toolchains\"
    $markerIndex = $swiftExe.IndexOf($toolchainsMarker, [StringComparison]::OrdinalIgnoreCase)
    if ($markerIndex -lt 0) {
        throw "Cannot derive the Swift installation root from: $swiftExe"
    }
    $swiftRoot = $swiftExe.Substring(0, $markerIndex)
    $swiftBin = Split-Path -Parent $swiftExe
    $runtimeBin = Join-Path $swiftRoot "Runtimes\$ExpectedSwiftVersion\usr\bin"
    $sdkRoot = Join-Path $swiftRoot "Platforms\$ExpectedSwiftVersion\Windows.platform\Developer\SDKs\Windows.sdk"
    if (-not (Test-Path -LiteralPath $runtimeBin)) {
        throw "Missing Swift runtime directory: $runtimeBin"
    }
    if (-not (Test-Path -LiteralPath $sdkRoot)) {
        throw "Missing Swift Windows SDK: $sdkRoot"
    }

    $vsDevCandidates = @()
    if ($env:VSINSTALLDIR) {
        $vsDevCandidates += Join-Path $env:VSINSTALLDIR "Common7\Tools\VsDevCmd.bat"
    }
    $programFilesX86 = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFilesX86)
    $vswhere = if ($programFilesX86) {
        Join-Path $programFilesX86 "Microsoft Visual Studio\Installer\vswhere.exe"
    }
    if ($vswhere -and (Test-Path -LiteralPath $vswhere)) {
        $arm64Components = @(if ($Architecture -eq "ARM64") {
            "Microsoft.VisualStudio.Component.VC.Tools.ARM64"
            "Microsoft.VisualStudio.Component.VC.ATL.ARM64"
            "Microsoft.Net.Component.4.8.1.SDK"
        })
        $installationPath = & $vswhere -latest -products * `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
                Microsoft.VisualStudio.Component.WindowsAppSdkSupport.Cpp $arm64Components `
            -property installationPath
        if ($LASTEXITCODE -eq 0 -and $installationPath) {
            $vsDevCandidates += Join-Path ($installationPath | Select-Object -First 1) "Common7\Tools\VsDevCmd.bat"
        }
    }
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    if ($programFiles) {
        $vsRoot = Join-Path $programFiles "Microsoft Visual Studio"
        if (Test-Path -LiteralPath $vsRoot) {
            $vsDevCandidates += Get-ChildItem -LiteralPath $vsRoot -Directory |
                Sort-Object Name -Descending |
                ForEach-Object {
                    Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue |
                        ForEach-Object { Join-Path $_.FullName "Common7\Tools\VsDevCmd.bat" }
                }
        }
    }
    $vsDev = $vsDevCandidates |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        Select-Object -Unique |
        Select-Object -First 1
    if (-not $vsDev) {
        throw "Visual Studio with the x64 C++ and C++ Windows App SDK tools was not found through VSINSTALLDIR, vswhere, or Program Files."
    }
    $vsDev = (Resolve-Path -LiteralPath $vsDev).Path

    $developerEnvironment = & cmd.exe /d /s /c "`"$vsDev`" -arch=$($Architecture.ToLowerInvariant()) -host_arch=x64 >nul && set"
    if ($LASTEXITCODE -ne 0) {
        throw "VsDevCmd failed with exit $LASTEXITCODE`: $vsDev"
    }
    foreach ($line in $developerEnvironment) {
        $separator = $line.IndexOf("=")
        if ($separator -gt 0) {
            $name = $line.Substring(0, $separator)
            $value = $line.Substring($separator + 1)
            Set-Item -Path "Env:$name" -Value $value
        }
    }

    if ($Architecture -ne "x64") {
        # Swift links the package manifest for x64 and the product for ARM64. LIB names only
        # ARM64's libraries; without it the linker finds each one's. MSBuild sets its own.
        Remove-Item -Path Env:LIB
    }

    $env:SDKROOT = $sdkRoot
    $env:Path = "$swiftBin;$runtimeBin;$env:Path"

    # Each driver call runs with a private TEMP, removed afterwards.
    $versionOutput = (Invoke-DiskitSwiftWithPrivateTemp { & $swiftExe --version } | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "swift --version failed with exit $LASTEXITCODE"
    }
    if ($versionOutput -notmatch [regex]::Escape("Swift version $ExpectedSwiftVersion ")) {
        throw "Expected Swift $ExpectedSwiftVersion, received: $versionOutput"
    }
    $targetOutput = (Invoke-DiskitSwiftWithPrivateTemp { & $swiftExe -print-target-info } | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "swift -print-target-info failed with exit $LASTEXITCODE"
    }
    $targetInfo = $targetOutput | ConvertFrom-Json
    if ($targetInfo.target.triple -ne $ExpectedTarget) {
        throw "Expected target $ExpectedTarget, received: $($targetInfo.target.triple)"
    }

    [PSCustomObject]@{
        SwiftVersion = $ExpectedSwiftVersion
        Target = $targetInfo.target.triple
        SwiftRoot = $swiftRoot
        SwiftExecutable = $swiftExe
        RuntimeBin = $runtimeBin
        SDKROOT = $sdkRoot
        VsDevCmd = $vsDev
    }
} finally {
    $ErrorActionPreference = $previousErrorActionPreference
}
