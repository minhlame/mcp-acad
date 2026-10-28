<#
.SYNOPSIS
  Installs AutoCAD MCP from the portable package, for PCs where AutoCAD-MCP-Setup-<version>.exe
  can't run.

.DESCRIPTION
  Does what AutoCAD-MCP.iss does, with no EXE and no admin rights, for the current Windows account:

    %APPDATA%\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle\   .NET bridge add-in (full AutoCAD 2021-2027)
    %LOCALAPPDATA%\Programs\AutoCAD MCP\lisp-code\*.lsp           AutoLISP dispatcher
    %LOCALAPPDATA%\Programs\AutoCAD MCP\MCP-ACAD.mcpb             Claude Desktop extension (the MCP server)
    %LOCALAPPDATA%\Programs\AutoCAD MCP\INSTALL.txt               installation guide
    Start menu > AutoCAD MCP                                      guide and uninstall shortcuts

  then adds MCP-ACAD.mcpb to Claude Desktop with Install-ClaudeExtension.ps1. If Claude Desktop is
  open, it opens the .mcpb instead, so Claude shows its own install prompt (as Setup does).

  pack-portable.ps1 assembles the package as installer\dist\AutoCAD-MCP-<version>-Portable.zip:

    Install.cmd, Install-AutoCAD-MCP.ps1, Install-ClaudeExtension.ps1, version.txt, INSTALL.txt
    AcadMcpBridge.bundle\
    lisp-code\*.lsp
    MCP-ACAD.mcpb

  Keep this in step with AutoCAD-MCP.iss: the same files in the same places. The frozen server looks
  for the LISP files in %LOCALAPPDATA%\Programs\AutoCAD MCP (src/autocad_mcp/config.py).

.EXAMPLE
  .\Install-AutoCAD-MCP.ps1                 # install or update
  .\Install-AutoCAD-MCP.ps1 -SkipClaude     # files only; add MCP-ACAD.mcpb to Claude Desktop yourself
  .\Install-AutoCAD-MCP.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    # Remove AutoCAD MCP instead of installing it.
    [switch]$Uninstall,
    # Install the files but leave Claude Desktop alone.
    [switch]$SkipClaude,
    # Testing only: treat this folder as the user profile, and touch nothing outside it.
    [string]$ProfileDir
)

$ErrorActionPreference = 'Stop'
$Pkg = $PSScriptRoot

function Fail([string]$Message) {
    Write-Host ""
    Write-Host $Message -ForegroundColor Red
    exit 1
}

# A half-deleted add-in folder would leave a stale DLL next to the new one, so this stops the install.
function Remove-Strictly([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        try { Remove-Item -LiteralPath $Path -Recurse -Force }
        catch { Fail "Could not remove $Path - is AutoCAD (or an Explorer window) holding it open?`n$($_.Exception.Message)" }
    }
}

# --- Where --------------------------------------------------------------------------------------

$Testing = [bool]$ProfileDir
if ($Testing) {
    $ProfileDir = (New-Item -ItemType Directory -Force $ProfileDir).FullName.TrimEnd('\')
    $Roaming = Join-Path $ProfileDir 'AppData\Roaming'
    $Local = Join-Path $ProfileDir 'AppData\Local'
} else {
    # The environment, not <profile>\AppData: companies often redirect Roaming to a network share,
    # and AutoCAD and Claude Desktop follow %APPDATA% wherever it points.
    $Roaming = $env:APPDATA
    $Local = $env:LOCALAPPDATA
}

$BundleDir = Join-Path $Roaming 'Autodesk\ApplicationPlugins\AcadMcpBridge.bundle'
$App = Join-Path $Local 'Programs\AutoCAD MCP'
$StartMenu = Join-Path $Roaming 'Microsoft\Windows\Start Menu\Programs\AutoCAD MCP'

# Full AutoCAD holds the add-in DLL open; stop before anything is touched rather than half-way through.
# AutoCAD LT never loads the add-in, and LISP files are not locked.
if (-not $Testing -and (Get-Process -Name acad -ErrorAction SilentlyContinue)) {
    Fail "AutoCAD is running. Save your drawings, close every AutoCAD window, then run this again."
}

# --- Uninstall ----------------------------------------------------------------------------------

if ($Uninstall) {
    # The Start menu's uninstall shortcut runs this script from $App; step out so the folder can go.
    Set-Location -LiteralPath $Local
    [Environment]::CurrentDirectory = $Local

    $found = (Test-Path -LiteralPath $BundleDir) -or (Test-Path -LiteralPath $App) -or (Test-Path -LiteralPath $StartMenu)
    Remove-Strictly $BundleDir
    Remove-Strictly $App
    Remove-Strictly $StartMenu
    Write-Host ""
    if ($found) {
        Write-Host "AutoCAD MCP removed." -ForegroundColor Green
        Write-Host "Remove the extension in Claude Desktop too: Settings > Extensions > AutoCAD MCP > Uninstall."
        Write-Host "If you added mcp_dispatch.lsp to AutoCAD's Startup Suite, remove it there (APPLOAD > Contents...)."
    } else {
        Write-Host "AutoCAD MCP was not installed for this account."
    }
    exit 0
}

# --- What to install ----------------------------------------------------------------------------

$VersionFile = Join-Path $Pkg 'version.txt'
if (-not (Test-Path -LiteralPath $VersionFile)) { Fail "version.txt not found next to this script - run it from the extracted package folder." }
$Version = (Get-Content -LiteralPath $VersionFile -Raw).Trim()

foreach ($need in 'AcadMcpBridge.bundle\PackageContents.xml', 'lisp-code\mcp_dispatch.lsp', 'MCP-ACAD.mcpb',
                  'Install-ClaudeExtension.ps1', 'INSTALL.txt') {
    if (-not (Test-Path -LiteralPath (Join-Path $Pkg $need))) {
        Fail "$need not found next to this script. Extract the whole zip first (right-click > Extract All), then run Install.cmd from the extracted folder."
    }
}

Write-Host "AutoCAD MCP $Version" -ForegroundColor Cyan
Write-Host ""

# --- Install ------------------------------------------------------------------------------------

# Add-in: replaced whole, as [InstallDelete] does, so files of an older layout don't linger.
Remove-Strictly $BundleDir
New-Item -ItemType Directory -Force $BundleDir | Out-Null
Get-ChildItem -LiteralPath (Join-Path $Pkg 'AcadMcpBridge.bundle') | Copy-Item -Destination $BundleDir -Recurse -Force
Write-Host "  Add-in      $BundleDir" -ForegroundColor Green

# LISP, extension, guide - and the install scripts, for the uninstall shortcut and to redo the
# Claude Desktop step later.
New-Item -ItemType Directory -Force (Join-Path $App 'lisp-code') | Out-Null
Copy-Item -Path (Join-Path $Pkg 'lisp-code\*.lsp') -Destination (Join-Path $App 'lisp-code') -Force
foreach ($f in 'MCP-ACAD.mcpb', 'INSTALL.txt', 'version.txt', 'Install-AutoCAD-MCP.ps1', 'Install-ClaudeExtension.ps1') {
    Copy-Item -LiteralPath (Join-Path $Pkg $f) -Destination $App -Force
}
Write-Host "  LISP files  $App\lisp-code" -ForegroundColor Green

# Files that came out of a downloaded or e-mailed zip carry Mark-of-the-Web: AutoCAD refuses to load
# a .NET DLL marked as coming from the internet, and Windows may block the server program.
Get-ChildItem -LiteralPath $BundleDir -Recurse -File | Unblock-File
Get-ChildItem -LiteralPath $App -Recurse -File | Unblock-File

# Start menu, as [Icons] does, plus an uninstall shortcut (Setup's uninstaller lives in Windows
# Settings > Apps; a script install has no entry there).
try {
    New-Item -ItemType Directory -Force $StartMenu | Out-Null
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut((Join-Path $StartMenu 'AutoCAD MCP Installation Guide.lnk'))
    $lnk.TargetPath = Join-Path $App 'INSTALL.txt'
    $lnk.Save()
    $lnk = $shell.CreateShortcut((Join-Path $StartMenu 'Uninstall AutoCAD MCP.lnk'))
    $lnk.TargetPath = $env:ComSpec
    $lnk.Arguments = "/c powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$App\Install-AutoCAD-MCP.ps1`" -Uninstall & pause"
    $lnk.WorkingDirectory = $Local   # not $App, which the uninstall deletes
    $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,31"
    $lnk.Save()
    Write-Host "  Start menu  AutoCAD MCP > Installation Guide, Uninstall" -ForegroundColor Green
}
catch {
    Write-Host "  Start menu shortcuts not created ($($_.Exception.Message)). The guide is $App\INSTALL.txt." -ForegroundColor Yellow
}

# --- Claude Desktop extension -------------------------------------------------------------------

$AppMcpb = Join-Path $App 'MCP-ACAD.mcpb'

# What Setup's last page does: Claude Desktop handles .mcpb files and shows its install prompt.
function Open-Mcpb {
    if ($Testing) { Write-Host "  (testing: would open $AppMcpb)"; return }
    try {
        Start-Process -FilePath $AppMcpb
        Write-Host "  Claude Desktop is showing its install prompt for AutoCAD MCP: click Install." -ForegroundColor Yellow
    }
    catch {
        Write-Host "  Could not open the extension ($($_.Exception.Message))." -ForegroundColor Yellow
        Write-Host "  In Claude Desktop: Settings > Extensions > Advanced settings > Install Extension, and choose"
        Write-Host "    $AppMcpb"
    }
}

Write-Host ""
if ($SkipClaude) {
    Write-Host "Claude Desktop skipped. To add the extension later, open $AppMcpb"
} else {
    Write-Host "Claude Desktop extension"
    $ExtArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $App 'Install-ClaudeExtension.ps1'), '-Mcpb', $AppMcpb)
    if ($Testing) { $ExtArgs += @('-ProfileDir', $ProfileDir, '-SkipRunningCheck') }
    $out = & powershell.exe @ExtArgs 2>&1
    $out | Where-Object { "$_" -notlike 'Result=*' } | ForEach-Object { Write-Host "  $_" }
    $result = "$($out | Where-Object { "$_" -like 'Result=*' } | Select-Object -Last 1)"
    $code = if ($result -match '^Result=([^;]*)') { $Matches[1] } else { 'Failed' }

    switch ($code) {
        { $_ -in 'Installed', 'UpToDate', 'NewerInstalled' } { break }
        'ClaudeRunning' {
            Write-Host "  Claude Desktop is open, so it adds the extension through its own prompt instead."
            Open-Mcpb
        }
        'NoClaude' {
            Write-Host "  After signing in to Claude Desktop, open $AppMcpb (or run Install.cmd again)."
        }
        default { Open-Mcpb }
    }
}

# --- Next steps ---------------------------------------------------------------------------------

Write-Host ""
Write-Host "Done. Next:" -ForegroundColor Green
Write-Host "  1. Restart Claude Desktop if the AutoCAD tools do not appear (quit it from the tray icon)."
Write-Host "  2. Full AutoCAD 2021-2027: start AutoCAD and type MCPBRIDGE to check the C# bridge."
Write-Host "  3. AutoCAD LT (or the drawing tools in full AutoCAD): run APPLOAD and load"
Write-Host "       $App\lisp-code\mcp_dispatch.lsp"
Write-Host "     Add it to the Startup Suite to load it every time."
Write-Host "  Full guide: Start menu > AutoCAD MCP > AutoCAD MCP Installation Guide."
exit 0
