<#
.SYNOPSIS
    Build AutoCAD-MCP-Setup-<version>.exe: the .NET bridge add-in, the frozen
    MCP server packed as MCP-ACAD.mcpb, and the AutoLISP files.

.DESCRIPTION
    Steps (all output stays under installer\):
      1. Tools   .NET 10 SDK in .tools\dotnet (downloaded once, per-user, no
                 admin), Inno Setup 6, Node.js (npx runs @anthropic-ai/mcpb).
      2. Add-in  builds net48 / net8.0-windows / net10.0-windows, runs
                 addin\tests\CompileCheck on each runtime, stages the
                 autoloader bundle in stage\AcadMcpBridge.bundle.
      3. Server  fresh venv in build\venv with only the declared dependencies
                 (no matplotlib), frozen by PyInstaller into build\dist.
      4. Bundle  build\mcpb\ = manifest.json + icon.png + server\, validated, packed
                 into stage\MCP-ACAD.mcpb and tested over stdio (tests\test_mcpb.py).
      5. Setup   Inno Setup compiles AutoCAD-MCP.iss into dist\ and copies
                 INSTALL.txt (the installation guide) beside it. Skipped, with a
                 warning, when Inno Setup is not installed.
      6. Portable  pack-portable.ps1 builds dist\AutoCAD-MCP-<version>-Portable.zip:
                 the same install with no EXE (Install.cmd runs
                 Install-AutoCAD-MCP.ps1), for PCs that block Setup.

    The version comes from pyproject.toml.

.PARAMETER SkipTests
    Skip the add-in compile check and the bundle test.
#>
param([switch]$SkipTests)

$ErrorActionPreference = "Stop"
$here  = Split-Path -Parent $MyInvocation.MyCommand.Path
$root  = Split-Path -Parent $here
$tools = Join-Path $here ".tools"
$build = Join-Path $here "build"
$stage = Join-Path $here "stage"

function Step($text) { Write-Host "`n=== $text ===" -ForegroundColor Cyan }
function Invoke-Checked([string]$what, [scriptblock]$block) {
    # Windows PowerShell turns a native tool's stderr into errors when output is
    # redirected; PyInstaller and npm log progress there, so judge by exit code.
    $saved = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { & $block 2>&1 | ForEach-Object { "$_" } }
    finally { $ErrorActionPreference = $saved }
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

$version = (Select-String -Path (Join-Path $root "pyproject.toml") -Pattern '^version\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
$pkgVersion = (Select-String -Path (Join-Path $root "src\autocad_mcp\__init__.py") -Pattern '^__version__\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
if ($pkgVersion -ne $version) {
    throw "Version mismatch: pyproject.toml says $version, src\autocad_mcp\__init__.py says $pkgVersion"
}
Write-Host "AutoCAD MCP $version"

# ── 1. Tools ────────────────────────────────────────────────────────────────
Step "Tools"
$dotnet = Join-Path $tools "dotnet\dotnet.exe"
$installScript = Join-Path $tools "dotnet-install.ps1"
function Get-DotnetInstaller {
    if (-not (Test-Path $installScript)) {
        New-Item -ItemType Directory -Force $tools | Out-Null
        Invoke-WebRequest -UseBasicParsing "https://dot.net/v1/dotnet-install.ps1" -OutFile $installScript
    }
    $installScript
}
# SDK 10 builds all three targets; the .NET 8 runtime runs the net8 compile check.
if (-not (Test-Path $dotnet) -or -not ((& $dotnet --list-sdks) -match '^10\.')) {
    & (Get-DotnetInstaller) -Channel 10.0 -InstallDir (Join-Path $tools "dotnet") -NoPath
}
if (-not ((& $dotnet --list-runtimes) -match '^Microsoft\.NETCore\.App 8\.')) {
    # Build-server processes from earlier builds keep dotnet.exe open for the extractor.
    & $dotnet build-server shutdown | Out-Null
    & (Get-DotnetInstaller) -Runtime dotnet -Channel 8.0 -InstallDir (Join-Path $tools "dotnet") -NoPath
}
$env:DOTNET_ROOT = Join-Path $tools "dotnet"   # lets the net10 compile check find its runtime
$iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
          "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
# The portable zip is a complete install on its own, so a missing Inno Setup only skips the EXE.
if (-not $iscc) { Write-Warning "Inno Setup 6 not found: the Setup EXE will not be built (install it from https://jrsoftware.org/isdl.php)" }
if (-not (Get-Command npx -ErrorAction SilentlyContinue)) { throw "Node.js (npx) not found: install it from https://nodejs.org" }
$python = (Get-Command python -ErrorAction Stop).Source
"dotnet  $dotnet`nISCC    $iscc`npython  $python"

if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force $stage | Out-Null

# ── 2. Add-in ───────────────────────────────────────────────────────────────
Step "AutoCAD bridge add-in"
$addin = Join-Path $root "addin"
Invoke-Checked "Add-in build" { & $dotnet build (Join-Path $addin "AcadMcpBridge.csproj") -c Release --nologo -v minimal }

if (-not $SkipTests) {
    Step "Compile check (net48, net8, net10)"
    $check = Join-Path $addin "tests\CompileCheck"
    Invoke-Checked "Compile check build" { & $dotnet build (Join-Path $check "CompileCheck.csproj") -c Release --nologo -v quiet }
    $env:AUTOCAD_MCP_CSC = Join-Path $addin "bin\Release\net48\roslyn\csc.exe"
    try {
        Invoke-Checked "Compile check net48" { & (Join-Path $check "bin\Release\net48\CompileCheck.exe") }
        Invoke-Checked "Compile check net8"  { & $dotnet (Join-Path $check "bin\Release\net8.0-windows\CompileCheck.dll") }
        Invoke-Checked "Compile check net10" { & $dotnet (Join-Path $check "bin\Release\net10.0-windows\CompileCheck.dll") }
    }
    finally { Remove-Item Env:\AUTOCAD_MCP_CSC }
}

& (Join-Path $addin "Install-Addin.ps1") -NoBuild -BundleDir (Join-Path $stage "AcadMcpBridge.bundle")

# ── 3. Server ───────────────────────────────────────────────────────────────
Step "Frozen MCP server"
$venv = Join-Path $build "venv"
if (Test-Path $venv) { Remove-Item -Recurse -Force $venv }
Invoke-Checked "venv" { & $python -m venv $venv }
$vpy = Join-Path $venv "Scripts\python.exe"
Invoke-Checked "pip" { & $vpy -m pip install --quiet --upgrade pip }
Invoke-Checked "pip install" { & $vpy -m pip install --quiet $root pyinstaller }

$dist = Join-Path $build "dist"
Invoke-Checked "PyInstaller" {
    & $vpy -m PyInstaller --noconfirm --clean --onedir --console --name autocad-mcp `
        --distpath $dist --workpath (Join-Path $build "work") --specpath $build `
        --exclude-module matplotlib --exclude-module tkinter `
        --hidden-import win32gui --hidden-import win32ui --hidden-import win32con `
        --collect-submodules autocad_mcp --collect-data ezdxf `
        (Join-Path $here "server_entry.py")
}

# ── 4. Claude Desktop bundle ────────────────────────────────────────────────
Step "MCP-ACAD.mcpb"
$mcpb = Join-Path $build "mcpb"
if (Test-Path $mcpb) { Remove-Item -Recurse -Force $mcpb }
New-Item -ItemType Directory -Force $mcpb | Out-Null
$manifest = Get-Content (Join-Path $here "mcpb\manifest.json") -Raw | ConvertFrom-Json
$manifest.version = $version
# No byte-order mark: Windows PowerShell's utf8 encoding adds one and mcpb rejects it.
[IO.File]::WriteAllText((Join-Path $mcpb "manifest.json"), ($manifest | ConvertTo-Json -Depth 10),
                        (New-Object Text.UTF8Encoding $false))
Copy-Item (Join-Path $here "mcpb\icon.png") $mcpb
Copy-Item (Join-Path $dist "autocad-mcp") (Join-Path $mcpb "server") -Recurse
Invoke-Checked "mcpb validate" { npx -y @anthropic-ai/mcpb validate (Join-Path $mcpb "manifest.json") }
Invoke-Checked "mcpb pack" { npx -y @anthropic-ai/mcpb pack $mcpb (Join-Path $stage "MCP-ACAD.mcpb") }
if (-not $SkipTests) {
    # Drives the packed bundle over stdio exactly as its manifest tells a host to start it.
    Invoke-Checked "Bundle test" { & $python (Join-Path $root "tests\test_mcpb.py") (Join-Path $stage "MCP-ACAD.mcpb") }
}

# ── 5. Setup ────────────────────────────────────────────────────────────────
Step "Installer"
New-Item -ItemType Directory -Force (Join-Path $stage "lisp-code") | Out-Null
Copy-Item (Join-Path $root "lisp-code\*.lsp") (Join-Path $stage "lisp-code")
New-Item -ItemType Directory -Force (Join-Path $here "dist") | Out-Null
# Ship the guide next to the Setup program too, so it can be read before running it.
Copy-Item (Join-Path $here "INSTALL.txt") (Join-Path $here "dist\INSTALL.txt") -Force
if ($iscc) {
    Push-Location $here
    try { Invoke-Checked "ISCC" { & $iscc /Q "/DAppVersion=$version" "AutoCAD-MCP.iss" } }
    finally { Pop-Location }
    $exe = Join-Path $here "dist\AutoCAD-MCP-Setup-$version.exe"
    Write-Host ("`nBuilt {0} ({1:N0} MB)" -f $exe, ((Get-Item $exe).Length / 1MB)) -ForegroundColor Green
}

# ── 6. Portable package ─────────────────────────────────────────────────────
Step "Portable package (no EXE)"
& (Join-Path $here "pack-portable.ps1") -Version $version
