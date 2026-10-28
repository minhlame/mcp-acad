<#
.SYNOPSIS
    Build installer\dist\AutoCAD-MCP-<version>-Portable.zip: the same install as
    AutoCAD-MCP-Setup-<version>.exe with no EXE, for PCs that block running programs or ask for
    admin rights. Users extract it and double-click Install.cmd.

.DESCRIPTION
    Packs what build.ps1 staged in installer\stage (the add-in bundle and MCP-ACAD.mcpb) with the
    LISP files and the install scripts. build.ps1 runs this at the end; run it on its own to
    re-package after editing Install-AutoCAD-MCP.ps1, Install-ClaudeExtension.ps1 or INSTALL.txt.

    Install-AutoCAD-MCP.ps1 reads this layout; keep the two in step.

.PARAMETER Version
    Defaults to the version in pyproject.toml. Must match the staged MCP-ACAD.mcpb.
#>
param([string]$Version)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression.FileSystem
$here  = Split-Path -Parent $MyInvocation.MyCommand.Path
$root  = Split-Path -Parent $here
$stage = Join-Path $here "stage"

if (-not $Version) {
    $Version = (Select-String -Path (Join-Path $root "pyproject.toml") -Pattern '^version\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
}

$bundle = Join-Path $stage "AcadMcpBridge.bundle"
$mcpb = Join-Path $stage "MCP-ACAD.mcpb"
foreach ($p in $bundle, $mcpb) {
    if (-not (Test-Path $p)) { throw "$p not found: run installer\build.ps1 first." }
}

# A stale stage would ship an old server under a new version number.
$zip = [IO.Compression.ZipFile]::OpenRead($mcpb)
try {
    $entry = $zip.Entries | Where-Object { $_.FullName -eq "manifest.json" } | Select-Object -First 1
    $reader = New-Object IO.StreamReader($entry.Open())
    try { $staged = ($reader.ReadToEnd() | ConvertFrom-Json).version } finally { $reader.Dispose() }
}
finally { $zip.Dispose() }
if ($staged -ne $Version) { throw "stage\MCP-ACAD.mcpb is version $staged, not ${Version}: run installer\build.ps1 again." }

$name = "AutoCAD-MCP-$Version-Portable"
$out = Join-Path $here "dist\$name"
$outZip = "$out.zip"
foreach ($p in $out, $outZip) { if (Test-Path $p) { Remove-Item $p -Recurse -Force } }
New-Item -ItemType Directory -Force (Join-Path $out "lisp-code") | Out-Null

foreach ($f in "Install.cmd", "Install-AutoCAD-MCP.ps1", "Install-ClaudeExtension.ps1", "INSTALL.txt") {
    Copy-Item (Join-Path $here $f) $out
}
[IO.File]::WriteAllText((Join-Path $out "version.txt"), "$Version`r`n", [Text.Encoding]::ASCII)
Copy-Item $bundle (Join-Path $out "AcadMcpBridge.bundle") -Recurse
Copy-Item $mcpb $out
Copy-Item (Join-Path $root "lisp-code\*.lsp") (Join-Path $out "lisp-code")

# includeBaseDirectory: extracting gives one AutoCAD-MCP-<version>-Portable folder, not loose files.
[IO.Compression.ZipFile]::CreateFromDirectory($out, $outZip, [IO.Compression.CompressionLevel]::Optimal, $true)
Write-Host ("Built {0} ({1:N0} MB)" -f $outZip, ((Get-Item $outZip).Length / 1MB)) -ForegroundColor Green
