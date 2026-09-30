<#
.SYNOPSIS
    Build the AutoCAD MCP Bridge add-in and install it for the current user.

.DESCRIPTION
    Builds AcadMcpBridge.dll for .NET Framework 4.8 (AutoCAD 2021-2024),
    .NET 8 (2025-2026) and .NET 10 (2027+), then lays out the autoloader bundle

        <BundleDir>\PackageContents.xml
        <BundleDir>\Contents\net48\ | net8\ | net10\   one build per generation
        <BundleDir>\Contents\roslyn\                   shared C# compiler

    BundleDir defaults to %APPDATA%\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle,
    which AutoCAD loads at every start-up. No admin rights needed.

    Building needs the .NET 10 SDK: installer\.tools\dotnet is used when present
    (installer\build.ps1 downloads it there), otherwise dotnet on PATH.

    AutoCAD locks the DLL while it is loaded, so close AutoCAD before
    re-installing an update.

.PARAMETER BundleDir
    Where to lay out the bundle. installer\build.ps1 stages into its own folder.

.PARAMETER NoBuild
    Lay out the bundle from the existing bin\Release output.

.PARAMETER Uninstall
    Remove the bundle instead of installing it.
#>
param(
    [string]$BundleDir = (Join-Path $env:APPDATA "Autodesk\ApplicationPlugins\AcadMcpBridge.bundle"),
    [switch]$NoBuild,
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

if ($Uninstall) {
    if (Test-Path $BundleDir) { Remove-Item -Recurse -Force $BundleDir; "Removed $BundleDir" }
    else { "Nothing to remove: $BundleDir does not exist" }
    return
}

foreach ($existing in Get-ChildItem (Join-Path $BundleDir "Contents") -Recurse -Filter AcadMcpBridge.dll -ErrorAction SilentlyContinue) {
    try { [IO.File]::Open($existing.FullName, 'Open', 'ReadWrite', 'None').Close() }
    catch { throw "AutoCAD has the add-in loaded ($($existing.FullName)). Close AutoCAD, then run this script again." }
}

$out = Join-Path $here "bin\Release"
if (-not $NoBuild) {
    $localDotnet = Join-Path $here "..\installer\.tools\dotnet\dotnet.exe"
    $dotnet = if (Test-Path $localDotnet) { (Resolve-Path $localDotnet).Path } else { "dotnet" }
    "Building with $dotnet ..."
    & $dotnet build (Join-Path $here "AcadMcpBridge.csproj") -c Release --nologo -v minimal
    if ($LASTEXITCODE -ne 0) { throw "Build failed. The .NET 10 SDK is required (run installer\build.ps1 once to fetch it)." }
}

$layout = [ordered]@{ "net48" = "net48"; "net8" = "net8.0-windows"; "net10" = "net10.0-windows" }
foreach ($tfm in $layout.Values) {
    if (-not (Test-Path (Join-Path $out "$tfm\AcadMcpBridge.dll"))) { throw "Missing build output: $out\$tfm" }
}

if (Test-Path $BundleDir) { Remove-Item -Recurse -Force $BundleDir }
$contents = Join-Path $BundleDir "Contents"
New-Item -ItemType Directory -Force $contents | Out-Null
Copy-Item (Join-Path $here "PackageContents.xml") $BundleDir

foreach ($entry in $layout.GetEnumerator()) {
    $target = New-Item -ItemType Directory -Force (Join-Path $contents $entry.Key)
    Get-ChildItem (Join-Path $out $entry.Value) -File | Copy-Item -Destination $target
}
Copy-Item (Join-Path $out "net48\roslyn") (Join-Path $contents "roslyn") -Recurse

""
"Installed to $BundleDir"
if ($BundleDir -like "$env:APPDATA*") {
    "Next: start (or restart) AutoCAD. Type MCPBRIDGE to check that the bridge is listening."
}
