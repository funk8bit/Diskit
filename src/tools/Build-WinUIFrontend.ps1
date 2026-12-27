param(
    [ValidateSet("Debug", "Release")]
    [string]$Configuration = "Debug",
    [ValidateSet("x64", "ARM64")]
    [string]$Architecture = "x64",
    [Parameter(Mandatory = $true)]
    [string]$BuildRoot,
    [string]$EvidencePath,
    # Separate opt-in workspace benchmark build: the shipping bridge plus
    # in-process timing of production routes. Never a review or test build.
    [switch]$WorkspaceBenchmark,
    # Separate opt-in MFT profiling build: accepts --profile-evidence
    # and the --mft-* tuning switches. Never a review or test build.
    [switch]$ProfileDiagnostics
)

$ErrorActionPreference = "Stop"
# The two diagnostic builds are mutually exclusive. Refuse a combination before
# any check or build work.
$diagnosticModes = @("WorkspaceBenchmark", "ProfileDiagnostics" |
    Where-Object { (Get-Variable -Name $_ -ValueOnly).IsPresent } | ForEach-Object { "-$_" })
if ($diagnosticModes.Count -gt 1) {
    throw "$($diagnosticModes -join ' and ') cannot be combined: the diagnostic builds are mutually exclusive, so build each in its own fresh BuildRoot"
}
$projectRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
# A stale generated catalog key file stops the build, as on Linux.
& python (Join-Path $PSScriptRoot "localization.py") --check-swift
if ($LASTEXITCODE -ne 0) {
    throw "Shared catalog check failed with status $LASTEXITCODE"
}
if (-not [IO.Path]::IsPathRooted($BuildRoot)) {
    $BuildRoot = Join-Path (Get-Location).Path $BuildRoot
}
$BuildRoot = [IO.Path]::GetFullPath($BuildRoot)
if (Test-Path -LiteralPath $BuildRoot) {
    throw "BuildRoot must be fresh: $BuildRoot"
}
$buildParent = Split-Path -Parent $BuildRoot
if ($buildParent) {
    [void](New-Item -ItemType Directory -Path $buildParent -Force)
}
[void](New-Item -ItemType Directory -Path $BuildRoot)
# The build's source and configuration. A tree that is not a checkout's root,
# such as a git archive copy under temp/, gets no source line, so a recipe's own
# build-identity.txt above it names the source instead of the enclosing checkout.
$identityLines = @("configuration $((@($Configuration) + $diagnosticModes) -join ' ')", "architecture $Architecture")
$checkoutRoot = & git -C $projectRoot rev-parse --show-toplevel 2>$null
if ($LASTEXITCODE -eq 0 -and [IO.Path]::GetFullPath($checkoutRoot) -eq [IO.Path]::GetFullPath($projectRoot)) {
    $head = & git -C $projectRoot rev-parse HEAD
    $changes = & git -C $projectRoot status --porcelain -- src
    if ($LASTEXITCODE -ne 0) { throw "git status of $projectRoot\src failed with status $LASTEXITCODE" }
    $identityLines = @("source HEAD $head$(if ($changes) { ' plus uncommitted changes' })") + $identityLines
} else {
    Write-Warning "$projectRoot is not a git checkout's root, so build-identity.txt names no source; record it beside the build"
}
Set-Content -LiteralPath (Join-Path $BuildRoot "build-identity.txt") -Value $identityLines -Encoding utf8
if ($EvidencePath) {
    [void](New-Item -ItemType Directory -Force -Path $EvidencePath)
}

$environment = & (Join-Path $PSScriptRoot "Enter-WindowsSwiftEnvironment.ps1") -Architecture $Architecture
$swiftRuntime = $environment.RuntimeBin
$swiftTriple = $environment.Target
if ($Architecture -eq "ARM64") {
    $swiftTriple = "aarch64-unknown-windows-msvc"
    # The x64 toolchain holds the ARM64 runtime only as an installer merge module: a cabinet,
    # and a table with its files' real names. Windows Installer takes only unwrapped values,
    # hence the casts.
    $runtimeModule = Join-Path $environment.SwiftRoot "Redistributables\$($environment.SwiftVersion)\rtl.arm64.msm"
    if (-not (Test-Path -LiteralPath $runtimeModule)) {
        throw "Swift's ARM64 runtime is missing: $runtimeModule. Install the toolchain's redistributables."
    }
    $swiftRuntime = Join-Path $BuildRoot "swift-runtime"
    [void](New-Item -ItemType Directory -Path $swiftRuntime)
    $call = { param($object, $kind, $member, $arguments) $object.GetType().InvokeMember($member, $kind, $null, $object, $arguments) }
    $module = & $call (New-Object -ComObject WindowsInstaller.Installer) InvokeMethod OpenDatabase @([string]$runtimeModule, 0)
    $view = & $call $module InvokeMethod OpenView @("SELECT ``Data`` FROM ``_Streams`` WHERE ``Name`` = 'MergeModule.CABinet'")
    [void](& $call $view InvokeMethod Execute)
    $record = & $call $view InvokeMethod Fetch
    # Read as one character for each byte (1, msiReadStreamBytes).
    $cabinetText = & $call $record InvokeMethod ReadStream @(1, [int](& $call $record GetProperty DataSize @(1)), 1)
    $cabinet = Join-Path $BuildRoot "swift-runtime.cab"
    [IO.File]::WriteAllBytes($cabinet, [Text.Encoding]::GetEncoding("iso-8859-1").GetBytes($cabinetText))
    $expanded = & (Join-Path ([Environment]::SystemDirectory) "expand.exe") $cabinet "-F:*" $swiftRuntime
    if ($LASTEXITCODE -ne 0) {
        throw "Unpacking $runtimeModule failed with status $LASTEXITCODE`: $($expanded | Select-Object -Last 1)"
    }
    $view = & $call $module InvokeMethod OpenView @("SELECT ``File``, ``FileName`` FROM ``File``")
    [void](& $call $view InvokeMethod Execute)
    while ($record = & $call $view InvokeMethod Fetch) {
        # FileName is "SHORT|long".
        Rename-Item -LiteralPath (Join-Path $swiftRuntime (& $call $record GetProperty StringData @(1))) `
            -NewName ((& $call $record GetProperty StringData @(2)) -split "\|")[-1]
    }
}
$swiftConfiguration = $Configuration.ToLowerInvariant()
$swiftScratch = Join-Path $BuildRoot "swift-$swiftConfiguration"
$swiftArguments = @(
    "build", "--package-path", (Join-Path $projectRoot "src\Packages\DiskitKit"),
    "--scratch-path", $swiftScratch, "-c", $swiftConfiguration,
    "--triple", $swiftTriple, "--product", "DiskitFrontendBridge", "-Xswiftc", "-warnings-as-errors"
)
if ($Configuration -eq "Release") {
    # Debug information goes to a PDB, named without its folder, so the library
    # does not carry the paths it was built at.
    $swiftArguments += "-debug-info-format", "codeview", "-Xlinker", "/PDBALTPATH:%_PDB%"
}
# The driver's temporary folders go to a private TEMP, removed afterwards.
. (Join-Path $PSScriptRoot "SwiftTemporary.ps1")
if ($EvidencePath) {
    $ErrorActionPreference = "Continue"
    Invoke-DiskitSwiftWithPrivateTemp { & swift @swiftArguments 2>&1 } |
        Tee-Object -FilePath (Join-Path $EvidencePath ("swift-" + $swiftConfiguration + "-build.txt"))
    $swiftStatus = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
} else {
    $ErrorActionPreference = "Continue"
    Invoke-DiskitSwiftWithPrivateTemp { & swift @swiftArguments }
    $swiftStatus = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
}
if ($swiftStatus -ne 0) {
    throw "Swift bridge build failed with status $swiftStatus"
}

$bridgeDirectory = Join-Path $swiftScratch "$swiftTriple\$swiftConfiguration"
$bridgeLibrary = Join-Path $bridgeDirectory "DiskitFrontendBridge.lib"
if (-not (Test-Path -LiteralPath $bridgeLibrary)) {
    throw "Swift bridge import library is missing: $bridgeLibrary"
}

$nativeRoot = Join-Path $BuildRoot "native"
$packageRoot = Join-Path ([Environment]::GetFolderPath("UserProfile")) ".nuget\packages"
$msbuildArguments = @(
    (Join-Path $projectRoot "src\DiskitWinApp\DiskitWinApp.vcxproj"), "/m", "/restore",
    "/p:Configuration=$Configuration", "/p:Platform=$Architecture",
    "/p:BaseIntermediateOutputPath=$(Join-Path $nativeRoot 'obj')\",
    "/p:BaseOutputPath=$(Join-Path $nativeRoot 'bin')\",
    "/p:RestorePackagesPath=$packageRoot",
    "/p:DiskitBridgeLibrary=$bridgeLibrary", "/warnaserror"
)
if ($WorkspaceBenchmark) {
    $msbuildArguments += "/p:DiskitWorkspaceBenchmark=true"
}
if ($ProfileDiagnostics) {
    $msbuildArguments += "/p:DiskitProfileDiagnostics=true"
}
if ($EvidencePath) {
    $ErrorActionPreference = "Continue"
    & msbuild.exe @msbuildArguments 2>&1 | Tee-Object -FilePath (Join-Path $EvidencePath ("winui-" + $swiftConfiguration + "-build.txt"))
    $msbuildStatus = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
} else {
    $ErrorActionPreference = "Continue"
    & msbuild.exe @msbuildArguments
    $msbuildStatus = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
}
if ($msbuildStatus -ne 0) {
    throw "WinUI build failed with status $msbuildStatus"
}

$executable = Join-Path $nativeRoot ("bin\$Architecture\$Configuration\DiskitWinApp.exe")
if (-not (Test-Path -LiteralPath $executable)) {
    throw "WinUI executable is missing: $executable"
}
$executableDirectory = Split-Path -Parent $executable
$bridgeDynamicLibrary = Join-Path $bridgeDirectory "DiskitFrontendBridge.dll"
if (-not (Test-Path -LiteralPath $bridgeDynamicLibrary)) {
    throw "Swift bridge dynamic library is missing: $bridgeDynamicLibrary"
}
Copy-Item -LiteralPath $bridgeDynamicLibrary -Destination $executableDirectory
if ($Configuration -eq "Release") {
    Copy-Item -LiteralPath ([IO.Path]::ChangeExtension($bridgeDynamicLibrary, ".pdb")) -Destination $executableDirectory
}
Get-ChildItem -LiteralPath $swiftRuntime -Filter "*.dll" |
    Copy-Item -Destination $executableDirectory
# The Visual C++ runtime must be at least as new as the compiler; Swift's copies are older.
$visualCppRuntime = Join-Path $env:VCToolsRedistDir "$Architecture\Microsoft.VC*.CRT\*.dll"
if (-not (Test-Path -Path $visualCppRuntime)) {
    throw "The Visual C++ runtime files are missing: $visualCppRuntime. Install Visual Studio's C++ Redistributable Update component."
}
Copy-Item -Path $visualCppRuntime -Destination $executableDirectory
# The Windows App SDK copies its bootstrapper, which finds an installed runtime, for every
# build; with the runtime beside the program nothing loads it.
Remove-Item -LiteralPath (Join-Path $executableDirectory "Microsoft.WindowsAppRuntime.Bootstrap.dll")
# Microsoft's terms and third-party notices, from the packages this build used. The Windows App
# SDK's parts share one licence text; stop if one of them comes with other terms.
$packages = @{}
(Get-Content -Raw -LiteralPath (Join-Path $nativeRoot "obj\project.assets.json") | ConvertFrom-Json).libraries.PSObject.Properties |
    ForEach-Object { $packages[($_.Name -split "/")[0]] = Join-Path $packageRoot $_.Value.path }
$sdkLicences = $packages.Keys | Where-Object { $_ -like "Microsoft.WindowsAppSDK.*" } |
    ForEach-Object { Get-FileHash -LiteralPath (Join-Path $packages[$_] "license.txt") }
if (@($sdkLicences.Hash | Select-Object -Unique).Count -ne 1) {
    throw "The Windows App SDK packages have different licence texts. Read them before distributing a build: $($sdkLicences.Path -join ', ')"
}
$notices = Join-Path $executableDirectory "notices"
[void](New-Item -ItemType Directory -Path $notices)
foreach ($text in @(
    @("Microsoft.WindowsAppSDK.Runtime", "license.txt", "windows-app-sdk-LICENSE.txt"),
    @("Microsoft.WindowsAppSDK.Runtime", "NOTICE.txt", "windows-app-sdk-NOTICE.txt"),
    @("Microsoft.WindowsAppSDK.WinUI", "NOTICE.txt", "winui-NOTICE.txt"),
    @("Microsoft.Web.WebView2", "LICENSE.txt", "webview2-LICENSE.txt"),
    @("Microsoft.Web.WebView2", "NOTICE.txt", "webview2-NOTICE.txt"),
    @("Microsoft.Windows.CppWinRT", "LICENSE", "cppwinrt-LICENSE.txt"))) {
    Copy-Item -LiteralPath (Join-Path $packages[$text[0]] $text[1]) -Destination (Join-Path $notices $text[2])
}
[PSCustomObject]@{
    Configuration = $Configuration
    Architecture = $Architecture
    WorkspaceBenchmark = [bool]$WorkspaceBenchmark
    ProfileDiagnostics = [bool]$ProfileDiagnostics
    BuildRoot = $BuildRoot
    BridgeDirectory = $bridgeDirectory
    BridgeLibrary = $bridgeLibrary
    Executable = $executable
    SwiftRuntime = $swiftRuntime
}
