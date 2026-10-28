<#
.SYNOPSIS
  Installs the AutoCAD MCP Claude Desktop extension (MCP-ACAD.mcpb) without the drag and drop.

.DESCRIPTION
  Adapted from ArcheToolsBundle's Install-ClaudeExtension.ps1 (MCP-RVT). Does exactly what dropping
  the .mcpb onto Claude Desktop's Extensions page does, and nothing more:

    1. unzips it to   <Claude>\Claude Extensions\<id>\
    2. records it in  <Claude>\extensions-installations.json   (id, version, SHA-256 of the .mcpb,
                                                                 install time, manifest, "local")
    3. switches it on <Claude>\Claude Extensions Settings\<id>.json   {"isEnabled": true}
       - only if that file is missing, so an extension someone switched off stays off, and the
         settings someone chose (backend, timeout, ...) are kept. Without settings Claude uses the
         defaults from the bundle's manifest.

  That layout is Claude Desktop's own, not a published format. So this script checks the file has
  the shape it expects and writes nothing at all if it does not (Result=UnknownFormat); the user
  can still open the .mcpb or drag it in by hand. It also refuses while Claude Desktop is running
  (Result=ClaudeRunning): Claude keeps its own copy of that file and would write it back on exit.

  Used by Install-AutoCAD-MCP.ps1. Its last line is always

      Result=<code>;Installed=<version or empty>;Bundled=<version>;Id=<extension id>

  with <code> one of: Installed, UpToDate, NewerInstalled, NotInstalled, Outdated (-Check only),
  ClaudeRunning, NoClaude, UnknownFormat, NoBundle, Failed. Exit code 0 for the first five,
  2 for ClaudeRunning, 1 otherwise.

.EXAMPLE
  .\Install-ClaudeExtension.ps1                     # %LOCALAPPDATA%\Programs\AutoCAD MCP\MCP-ACAD.mcpb
  .\Install-ClaudeExtension.ps1 -Check              # report only
  .\Install-ClaudeExtension.ps1 -Mcpb .\MCP-ACAD.mcpb -Force
#>
[CmdletBinding()]
param(
    # The bundle. Default: %LOCALAPPDATA%\Programs\AutoCAD MCP\MCP-ACAD.mcpb, where the installers put it.
    [string]$Mcpb,
    # Testing only: a copy of a user profile to work on instead of this account's %APPDATA%.
    [string]$ProfileDir,
    # Report what would happen; change nothing.
    [switch]$Check,
    # Reinstall even when the same version is already installed.
    [switch]$Force,
    # Testing only, with -ProfileDir: skip the check that Claude Desktop is closed (the real one on
    # this PC has nothing to do with the copy).
    [switch]$SkipRunningCheck
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:Installed = ''
$script:Bundled = ''
$script:Id = ''
$script:Label = 'the extension'

function Finish([string]$Code, [string]$Message) {
    if ($Message) { Write-Host $Message }
    Write-Output ("Result={0};Installed={1};Bundled={2};Id={3}" -f $Code, $script:Installed, $script:Bundled, $script:Id)
    $ok = @('Installed', 'UpToDate', 'NewerInstalled', 'NotInstalled', 'Outdated')
    exit $(if ($ok -contains $Code) { 0 } elseif ($Code -eq 'ClaudeRunning') { 2 } else { 1 })
}

function Read-ZipText([string]$Zip, [string]$Entry) {
    $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $e = $archive.Entries | Where-Object { $_.FullName -eq $Entry } | Select-Object -First 1
        if (-not $e) { return $null }
        $reader = New-Object IO.StreamReader($e.Open(), [Text.Encoding]::UTF8)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    }
    finally { $archive.Dispose() }
}

# The id Claude Desktop gives a locally installed bundle: local.mcpb.<author>.<name>, each part
# lower-cased with every run of other characters turned into one hyphen (checked against the id
# Claude gave MCP-RVT: local.mcpb.archetype-vietnam-bim-team-2026.mcp-rvt). An entry already in the
# file for the same name and author wins over this, in case Claude's rule differs.
function Slug([string]$s) { (($s.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')) }

function Compare-Version([string]$a, [string]$b) {
    $va = $null; $vb = $null
    if ([version]::TryParse(($a -replace '[-+].*$', ''), [ref]$va) -and [version]::TryParse(($b -replace '[-+].*$', ''), [ref]$vb)) {
        return $va.CompareTo($vb)
    }
    return [string]::CompareOrdinal($a, $b)
}

# Write UTF-8 *without* a BOM (Claude reads these with JSON.parse, which rejects one) to a sibling
# temp file, then swap it in, so Claude never finds a half-written file.
function Write-JsonFile([string]$Path, [string]$Json) {
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($tmp, $Json, (New-Object Text.UTF8Encoding $false))
    if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
}

# Claude Desktop itself - not Claude Code, whose CLI is also claude.exe. The desktop app runs from
# its Store package (WindowsApps\Claude_...) or, from the classic installer, AnthropicClaude\.
function Test-ClaudeDesktopRunning {
    foreach ($p in Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'claude' }) {
        $path = $null
        try { $path = $p.Path } catch { }
        if ($path -and $path -match '\\WindowsApps\\Claude_|\\AnthropicClaude\\') { return $true }
    }
    return $false
}

# --- the bundle ---------------------------------------------------------------------------------

if ($ProfileDir) {
    $Roaming = Join-Path $ProfileDir 'AppData\Roaming'
    $Local = Join-Path $ProfileDir 'AppData\Local'
} else {
    $Roaming = $env:APPDATA
    $Local = $env:LOCALAPPDATA
}

if (-not $Mcpb) { $Mcpb = Join-Path $Local 'Programs\AutoCAD MCP\MCP-ACAD.mcpb' }
if (-not (Test-Path -LiteralPath $Mcpb)) { Finish 'NoBundle' "No extension bundle at $Mcpb." }
$Mcpb = (Resolve-Path -LiteralPath $Mcpb).ProviderPath

try {
    $manifestText = Read-ZipText $Mcpb 'manifest.json'
    if (-not $manifestText) { Finish 'Failed' "$Mcpb has no manifest.json - not an extension bundle." }
    $manifest = $manifestText | ConvertFrom-Json
}
catch { Finish 'Failed' "Could not read $Mcpb : $($_.Exception.Message)" }

$script:Bundled = [string]$manifest.version
$authorName = if ($manifest.author) { [string]$manifest.author.name } else { '' }
if (-not $manifest.name -or -not $script:Bundled) { Finish 'Failed' "The bundle's manifest has no name or version." }
$script:Label = if ($manifest.display_name) { [string]$manifest.display_name } else { [string]$manifest.name }
$script:Id = 'local.mcpb.{0}.{1}' -f (Slug $authorName), (Slug ([string]$manifest.name))

# --- Claude Desktop's folder --------------------------------------------------------------------

# A Store install may keep its data in the package's private copy of AppData instead; use that one
# when Claude has written there.
$ClaudeDir = Join-Path $Roaming 'Claude'
foreach ($pkg in @(Get-ChildItem (Join-Path $Local 'Packages') -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue)) {
    $virtual = Join-Path $pkg.FullName 'LocalCache\Roaming\Claude'
    if (Test-Path -LiteralPath (Join-Path $virtual 'config.json')) { $ClaudeDir = $virtual }
}
if (-not (Test-Path -LiteralPath (Join-Path $ClaudeDir 'config.json'))) {
    Finish 'NoClaude' "Claude Desktop has not been set up for this account yet (no $ClaudeDir\config.json). Open it and sign in once, then run this again."
}

$Registry = Join-Path $ClaudeDir 'extensions-installations.json'
$ExtRoot = Join-Path $ClaudeDir 'Claude Extensions'
$SettingsRoot = Join-Path $ClaudeDir 'Claude Extensions Settings'

# --- what is there now, and is it the shape we know ---------------------------------------------

if (Test-Path -LiteralPath $Registry) {
    try { $reg = [IO.File]::ReadAllText($Registry) | ConvertFrom-Json }
    catch { Finish 'UnknownFormat' "Claude's extension list is not readable JSON; nothing was changed." }
}
else {
    $reg = [pscustomobject]@{ extensions = [pscustomobject]@{} }
}

$names = @($reg.PSObject.Properties.Name)
if ($names.Count -ne 1 -or $names[0] -ne 'extensions' -or $reg.extensions -isnot [System.Management.Automation.PSCustomObject]) {
    Finish 'UnknownFormat' "Claude's extension list ($Registry) is not laid out as expected - Claude Desktop may have changed it. Nothing was changed."
}
foreach ($p in $reg.extensions.PSObject.Properties) {
    $e = $p.Value
    if ($e -isnot [System.Management.Automation.PSCustomObject] -or -not ($e.PSObject.Properties.Name -contains 'id') -or -not ($e.PSObject.Properties.Name -contains 'manifest')) {
        Finish 'UnknownFormat' "An entry in Claude's extension list ($($p.Name)) is not laid out as expected. Nothing was changed."
    }
    # Same extension under an id made by a different rule: keep Claude's id.
    $m = $e.manifest
    if ($m -and [string]$m.name -eq [string]$manifest.name -and $m.author -and [string]$m.author.name -eq $authorName) {
        $script:Id = $p.Name
    }
}

# Older copies of this extension under another id (e.g. after the author name changed): a local
# bundle with the same name would run next to this one with the same tools. The install removes it,
# and -Check reports Outdated while one is left.
$superseded = @($reg.extensions.PSObject.Properties | Where-Object {
        $_.Name -ne $script:Id -and $_.Name -like 'local.mcpb.*' -and $_.Value.manifest -and
        [string]$_.Value.manifest.name -eq [string]$manifest.name
    } | ForEach-Object { $_.Name })

$existing = $reg.extensions.PSObject.Properties[$script:Id]
$script:Installed = if ($existing) { [string]$existing.Value.version } else { '' }
$folderPresent = Test-Path -LiteralPath (Join-Path (Join-Path $ExtRoot $script:Id) 'manifest.json')
$hash = (Get-FileHash -LiteralPath $Mcpb -Algorithm SHA256).Hash.ToLowerInvariant()

$cmp = if ($script:Installed) { Compare-Version $script:Installed $script:Bundled } else { -1 }
$current = $existing -and $folderPresent -and $cmp -eq 0 -and [string]$existing.Value.hash -eq $hash -and $superseded.Count -eq 0

if ($Check) {
    if (-not $existing -or -not $folderPresent) { Finish 'NotInstalled' }
    if ($cmp -gt 0) { Finish 'NewerInstalled' }
    if ($current) { Finish 'UpToDate' }
    Finish 'Outdated'
}

if ($current -and -not $Force) { Finish 'UpToDate' "$script:Label $script:Bundled is already installed in Claude Desktop." }
if ($cmp -gt 0 -and $folderPresent -and -not $Force) {
    Finish 'NewerInstalled' "Claude Desktop already has $script:Label $script:Installed, newer than this bundle ($script:Bundled); left as it is."
}
if (-not $SkipRunningCheck -and (Test-ClaudeDesktopRunning)) {
    Finish 'ClaudeRunning' "Claude Desktop is open."
}

# --- install ------------------------------------------------------------------------------------

# Staging and retired folders get short names: Windows PowerShell 5.1 cannot write a path past 260
# characters.
$target = Join-Path $ExtRoot $script:Id
$staging = Join-Path $ExtRoot ('~n' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$retired = Join-Path $ExtRoot ('~o' + [guid]::NewGuid().ToString('N').Substring(0, 6))
try {
    New-Item -ItemType Directory -Force $ExtRoot | Out-Null
    [IO.Compression.ZipFile]::ExtractToDirectory($Mcpb, $staging)
    if (-not (Test-Path -LiteralPath (Join-Path $staging 'manifest.json'))) { throw "the unpacked bundle has no manifest.json" }

    # Swap the folder in whole: the old one is only removed once the new one is in place. A running
    # server holds its .exe open, which makes the first rename fail - and nothing is changed.
    if (Test-Path -LiteralPath $target) { Rename-Item -LiteralPath $target -NewName (Split-Path $retired -Leaf) }
    try { Rename-Item -LiteralPath $staging -NewName (Split-Path $target -Leaf) }
    catch {
        if (Test-Path -LiteralPath $retired) { Rename-Item -LiteralPath $retired -NewName (Split-Path $target -Leaf) }
        throw
    }

    # The entry, in the order Claude writes it. Fields Claude added to an existing entry are kept.
    $entry = if ($existing) { $existing.Value } else { [pscustomobject]@{} }
    $fields = [ordered]@{
        id            = $script:Id
        version       = $script:Bundled
        hash          = $hash
        installedAt   = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
        manifest      = $manifest
        signatureInfo = [pscustomobject]@{ status = 'unsigned' }
        source        = 'local'
    }
    foreach ($k in $fields.Keys) { $entry | Add-Member -NotePropertyName $k -NotePropertyValue $fields[$k] -Force }
    $reg.extensions | Add-Member -NotePropertyName $script:Id -NotePropertyValue $entry -Force
    foreach ($old in $superseded) { $reg.extensions.PSObject.Properties.Remove($old) }

    if (Test-Path -LiteralPath $Registry) { Copy-Item -LiteralPath $Registry "$Registry.mcp-acad-backup" -Force }
    Write-JsonFile $Registry ($reg | ConvertTo-Json -Depth 64)

    New-Item -ItemType Directory -Force $SettingsRoot | Out-Null
    $settings = Join-Path $SettingsRoot "$($script:Id).json"
    if (-not (Test-Path -LiteralPath $settings)) { Write-JsonFile $settings '{"isEnabled":true}' }

    if (Test-Path -LiteralPath $retired) { Remove-Item -LiteralPath $retired -Recurse -Force -ErrorAction SilentlyContinue }

    # The old copies' files go once the list no longer names them. A folder that will not delete
    # is harmless: Claude only loads what the list names.
    foreach ($old in $superseded) {
        $oldDir = Join-Path $ExtRoot $old
        if (Test-Path -LiteralPath $oldDir) {
            $gone = Join-Path $ExtRoot ('~o' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            try { Rename-Item -LiteralPath $oldDir -NewName (Split-Path $gone -Leaf); $oldDir = $gone } catch { }
            Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath (Join-Path $SettingsRoot "$old.json") -Force -ErrorAction SilentlyContinue
    }
}
catch {
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    $why = $_.Exception.Message
    if ($_.Exception.GetBaseException() -is [IO.PathTooLongException] -or $why -match 'Could not find a part of the path') {
        $why += " (A path inside the bundle may be longer than Windows allows under $ExtRoot.)"
    }
    Finish 'Failed' "Could not install $script:Label into Claude Desktop: $why"
}

$was = $script:Installed
$script:Installed = $script:Bundled
if ($superseded.Count -gt 0) { Write-Host "Removed the old copy of $script:Label`: $($superseded -join ', ')." }
Finish 'Installed' $(if ($was) { "$script:Label updated in Claude Desktop ($was -> $script:Bundled). Start Claude Desktop to use it." }
                     else { "$script:Label $script:Bundled installed in Claude Desktop. Start Claude Desktop to use it." })
