; =============================================================================
;  AutoCAD MCP Setup: Inno Setup script (built by build.ps1, which stages
;  everything under installer\stage\ and passes /DAppVersion=...)
; =============================================================================
;  Installs, per user and without admin rights:
;    {userappdata}\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle
;        .NET bridge add-in, autoloaded by full AutoCAD 2021-2027
;    {app}\lisp-code\*.lsp        AutoLISP dispatcher for AutoCAD / AutoCAD LT
;    {app}\MCP-ACAD.mcpb          Claude Desktop extension (the MCP server)
;    {app}\INSTALL.txt           installation guide (also shown before installing)
;  and offers to open the .mcpb so Claude Desktop shows its install prompt.
;
;  {app} is fixed at {localappdata}\Programs\AutoCAD MCP: the frozen server
;  looks for the LISP files there (src/autocad_mcp/config.py).
; =============================================================================

#ifndef AppVersion
  #error Pass /DAppVersion=x.y.z (build.ps1 does this)
#endif
#define StageDir "stage"

[Setup]
AppId={{B4D3E2A1-7C6F-4E58-9A0B-1D2C3E4F5A6B}
AppName=AutoCAD MCP
AppVersion={#AppVersion}
AppVerName=AutoCAD MCP {#AppVersion}
AppPublisher=Archetype Vietnam BIM Team 2026
DefaultDirName={localappdata}\Programs\AutoCAD MCP
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=dist
OutputBaseFilename=AutoCAD-MCP-Setup-{#AppVersion}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName=AutoCAD MCP {#AppVersion}
; The add-in DLL is locked while AutoCAD runs; InitializeSetup asks to close it
; instead, so the Restart Manager must not try to shut AutoCAD down itself.
CloseApplications=no
InfoBeforeFile=INSTALL.txt

[Files]
Source: "{#StageDir}\AcadMcpBridge.bundle\*"; DestDir: "{userappdata}\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#StageDir}\lisp-code\*.lsp"; DestDir: "{app}\lisp-code"; Flags: ignoreversion
Source: "{#StageDir}\MCP-ACAD.mcpb"; DestDir: "{app}"; Flags: ignoreversion
Source: "INSTALL.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\AutoCAD MCP\AutoCAD MCP Installation Guide"; Filename: "{app}\INSTALL.txt"

[InstallDelete]
; Files of an older bridge layout (one flat Contents folder) would otherwise linger.
Type: filesandordirs; Name: "{userappdata}\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle"

[UninstallDelete]
Type: filesandordirs; Name: "{userappdata}\Autodesk\ApplicationPlugins\AcadMcpBridge.bundle"

[Run]
Filename: "{app}\MCP-ACAD.mcpb"; Description: "Install the AutoCAD MCP extension in Claude Desktop"; Flags: shellexec postinstall skipifsilent nowait
Filename: "{app}\INSTALL.txt"; Description: "Open the installation guide"; Flags: shellexec postinstall skipifsilent nowait unchecked

[Code]
function IsProcessRunning(const ExeName: String): Boolean;
var
  Locator, Service, Found: Variant;
begin
  Result := False;
  try
    Locator := CreateOleObject('WbemScripting.SWbemLocator');
    Service := Locator.ConnectServer('.', 'root\CIMV2');
    Found := Service.ExecQuery(Format('SELECT ProcessId FROM Win32_Process WHERE Name = ''%s''', [ExeName]));
    Result := Found.Count > 0;
  except
    { WMI unavailable: carry on; a locked file makes Setup report it anyway. }
  end;
end;

{ Full AutoCAD keeps the add-in DLL open; AutoCAD LT never loads it. }
function WaitForAutoCADToClose(const Action: String): Boolean;
begin
  Result := True;
  while IsProcessRunning('acad.exe') do
  begin
    if MsgBox('AutoCAD is running. Save your drawings and close AutoCAD, then click Retry to ' + Action + '.',
              mbError, MB_RETRYCANCEL) = IDCANCEL then
    begin
      Result := False;
      Exit;
    end;
  end;
end;

function InitializeSetup(): Boolean;
begin
  Result := WaitForAutoCADToClose('continue installing');
end;

function InitializeUninstall(): Boolean;
begin
  Result := WaitForAutoCADToClose('continue uninstalling');
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if CurPageID = wpFinished then
    WizardForm.FinishedLabel.Caption :=
      'AutoCAD MCP is installed.' + #13#10#13#10 +
      '1. Claude Desktop: keep the box below ticked and confirm the install prompt. ' +
      'If no prompt appears, open Claude Desktop > Settings > Extensions > Advanced settings > ' +
      'Install Extension and choose:' + #13#10 +
      '   ' + ExpandConstant('{app}\MCP-ACAD.mcpb') + #13#10#13#10 +
      '2. Full AutoCAD 2021-2027: start AutoCAD and type MCPBRIDGE to check the C# bridge.' + #13#10#13#10 +
      '3. AutoCAD LT (or the drawing tools in full AutoCAD): run APPLOAD and load' + #13#10 +
      '   ' + ExpandConstant('{app}\lisp-code\mcp_dispatch.lsp') + #13#10 +
      '   Add it to the Startup Suite to load it every time.' + #13#10#13#10 +
      'Full guide: Start menu > AutoCAD MCP > AutoCAD MCP Installation Guide.';
end;
