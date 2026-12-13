{$mode objfpc}{$H+}
{ Settings: CLI > MRC_* env > MRC_BUILT_IN_* > agent.json > defaults.
  Mirrors agent-dotnet/src/Settings.cs (DPAPI token included). The Pascal
  build keeps its install/log dir separate (mrc-remote-control-pascal) so
  it can run next to the .NET agent during the migration test; the config
  file itself stays %APPDATA%\mcp-remote-control\agent.json by default. }
unit uSettings;

interface

uses
  SysUtils, Classes, fpjson;

type
  TCliArgs = class
  private
    FKeys: TStringList;   // name -> value ('' means bare flag)
  public
    constructor Create(const Argv: array of String);
    destructor Destroy; override;
    function Get(const Key: String): String;        // '' when absent/empty
    function Has(const Key: String): Boolean;
    function Flag(const Key: String; out Present: Boolean): Boolean;
    function FlagTrue(const Key: String): Boolean;
    function IntOr(const Key: String; Def: Integer): Integer;
  end;

  TAgentSettings = class
  public
    Name: String;
    ServerUrl: String;
    Token: String;
    Tags: TStringList;
    AgentId: String;
    HasAgentId: Boolean;
    Paused: Boolean;
    NoAutoUpdate: Boolean;
    LogFile: String;
    UsingDefaultToken: Boolean;
    ConfigPath: String;
    constructor Create;
    destructor Destroy; override;
  end;

var
  Settings: TAgentSettings;   // global current (mirror of Settings.Current)

function DataDir: String;
function LocalDir: String;
function DefaultLogFile: String;
procedure LoadSettings(const Args: TCliArgs);
procedure SettingsSaveConfig(const Cfg: TJSONObject);
function  SettingsReadConfig: TJSONObject;
procedure SettingsSetAgentId(const AgentId: String);
function  SettingsNeedsFirstRun(const Args: TCliArgs): Boolean;
function  SettingsCurrent: TAgentSettings;

{ DPAPI }
function DpapiProtectToB64(const Plain: String): String;
function DpapiUnprotectFromB64(const B64: String): String;

{ Autostart (Startup-folder shortcut; the legacy HKCU Run value is
  still read for migration and deleted once the shortcut exists) }
function AutostartIsEnabled: Boolean;
procedure AutostartSetEnabled(Enabled: Boolean);
function AutostartSetCommand(const Exe, Name_, Server, Token: String): Boolean;
function AutostartRunCommand: String;

function ExePath: String;
function ExeDir: String;
function MachineNameStr: String;
function UserNameStr: String;

implementation

uses
  Windows, Registry, uJx, jsonparser;

const
  DefaultServer = 'ws://127.0.0.1:8787';
  DevToken = 'dev-token';
  AutostartName = 'mcp-remote-control-pascal';
  RunKey = '\Software\Microsoft\Windows\CurrentVersion\Run';

{ ---------------- env helper (Windows unit shadows SysUtils') ---------------- }

function EnvGet(const N: String): String;
var
  Buf: array[0..4095] of WideChar;
  Len: DWORD;
begin
  Len := GetEnvironmentVariableW(PWideChar(WideString(N)), Buf, Length(Buf));
  if Len = 0 then Exit('');
  Result := WideToAcp(WideString(Copy(Buf, 0, Len)));
end;

{ ---------------- CLI ---------------- }

constructor TCliArgs.Create(const Argv: array of String);
var
  I: Integer;
  Tok, Key, Val: String;
  Eq: Integer;
begin
  inherited Create;
  FKeys := TStringList.Create;
  FKeys.CaseSensitive := False;
  I := Low(Argv);
  while I <= High(Argv) do
  begin
    Tok := Argv[I];
    if Copy(Tok, 1, 2) <> '--' then begin Inc(I); Continue; end;
    Key := Copy(Tok, 3, MaxInt);
    Val := '';
    Eq := Pos('=', Key);
    if Eq > 0 then
    begin
      Val := Copy(Key, Eq + 1, MaxInt);
      Key := Copy(Key, 1, Eq - 1);
    end
    else if (I + 1 <= High(Argv)) and (Copy(Argv[I + 1], 1, 2) <> '--') then
    begin
      Val := Argv[I + 1];
      Inc(I);
    end;
    FKeys.Values[Key] := Val;
    Inc(I);
  end;
end;

destructor TCliArgs.Destroy;
begin
  FKeys.Free;
  inherited Destroy;
end;

function TCliArgs.Get(const Key: String): String;
begin
  Result := FKeys.Values[Key];
end;

function TCliArgs.Has(const Key: String): Boolean;
begin
  Result := FKeys.IndexOfName(Key) >= 0;
end;

function TCliArgs.Flag(const Key: String; out Present: Boolean): Boolean;
var V: String;
begin
  Present := Has(Key);
  if not Present then Exit(False);
  V := LowerCase(Get(Key));
  Result := not ((V = 'false') or (V = '0') or (V = 'no'));
end;

function TCliArgs.FlagTrue(const Key: String): Boolean;
var P: Boolean;
begin
  Result := Flag(Key, P) and P;
end;

function TCliArgs.IntOr(const Key: String; Def: Integer): Integer;
var S: String;
begin
  S := Get(Key);
  if S = '' then Exit(Def);
  Result := StrToIntDef(S, Def);
end;

{ ---------------- paths ---------------- }

function SpecialDir(const EnvNames: array of String; const FallbackSub: String): String;
var
  I: Integer;
  V: String;
begin
  for I := Low(EnvNames) to High(EnvNames) do
  begin
    V := EnvGet(EnvNames[I]);
    if V <> '' then Exit(V);
  end;
  V := EnvGet('USERPROFILE');
  if V <> '' then Exit(V + FallbackSub);
  Result := '';
end;

function DataDir: String;
begin
  Result := IncludeTrailingPathDelimiter(
    SpecialDir(['APPDATA'], '\AppData\Roaming')) + 'mcp-remote-control';
end;

function LocalDir: String;
begin
  Result := IncludeTrailingPathDelimiter(
    SpecialDir(['LOCALAPPDATA'], '\AppData\Local')) + 'mrc-remote-control-pascal';
  try
    ForceDirectories(Result);
  except
  end;
end;

function DefaultLogFile: String;
begin
  Result := LocalDir + PathDelim + 'logs' + PathDelim + 'agent.log';
end;

function ExePath: String;
var Buf: array[0..1023] of WideChar;
    N: DWORD;
begin
  N := GetModuleFileNameW(0, Buf, Length(Buf));
  Result := WideToAcp(WideString(Copy(Buf, 0, N)));
end;

function ExeDir: String;
begin
  Result := ExtractFileDir(ExePath);
end;

function MachineNameStr: String;
var Buf: array[0..255] of WideChar;
    Len: DWORD;
begin
  Len := SizeOf(Buf);
  if GetComputerNameW(Buf, Len) then
    Result := WideToAcp(WideString(Copy(Buf, 0, Len)))
  else
    Result := EnvGet('COMPUTERNAME');
end;

function UserNameStr: String;
var Buf: array[0..255] of WideChar;
    Len: DWORD;
begin
  Len := SizeOf(Buf);
  if GetUserNameW(Buf, Len) then
    Result := WideToAcp(WideString(Copy(Buf, 0, Len - 1)))
  else
    Result := EnvGet('USERNAME');
end;

{ ---------------- DPAPI ---------------- }

type
  TDataBlob = record
    cbData: DWORD;
    pbData: PByte;
  end;

function CryptProtectData(pDataIn: POINTER; szDataDescr: PWideChar;
  pOptionalEntropy: POINTER; pvReserved: POINTER; pPromptStruct: POINTER;
  dwFlags: DWORD; pDataOut: POINTER): BOOL; stdcall; external 'crypt32.dll';
function CryptUnprotectData(pDataIn: POINTER; szDataDescr: PWideChar;
  pOptionalEntropy: POINTER; pvReserved: POINTER; pPromptStruct: POINTER;
  dwFlags: DWORD; pDataOut: POINTER): BOOL; stdcall; external 'crypt32.dll';
procedure LocalFreeStub(P: Pointer); stdcall; external 'kernel32.dll'
  name 'LocalFree';

function DpapiProtectToB64(const Plain: String): String;
var
  InBlob, OutBlob: TDataBlob;
  Raw: RawByteString;
  OutBytes: RawByteString;
begin
  Result := '';
  Raw := Plain;
  InBlob.cbData := Length(Raw);
  if Length(Raw) > 0 then InBlob.pbData := PByte(@Raw[1]) else InBlob.pbData := nil;
  OutBlob.cbData := 0;
  OutBlob.pbData := nil;
  if CryptProtectData(@InBlob, nil, nil, nil, nil, 1, @OutBlob) then
  begin
    SetString(OutBytes, PAnsiChar(OutBlob.pbData), OutBlob.cbData);
    Result := B64Encode(OutBytes);
    if OutBlob.pbData <> nil then LocalFreeStub(OutBlob.pbData);
  end;
end;

function DpapiUnprotectFromB64(const B64: String): String;
var
  InBlob, OutBlob: TDataBlob;
  Raw: RawByteString;
  s: String;
begin
  Result := '';
  Raw := B64Decode(B64);
  if Length(Raw) = 0 then Exit;
  InBlob.cbData := Length(Raw);
  InBlob.pbData := PByte(@Raw[1]);
  OutBlob.cbData := 0;
  OutBlob.pbData := nil;
  if CryptUnprotectData(@InBlob, nil, nil, nil, nil, 1, @OutBlob) then
  begin
    SetString(s, PAnsiChar(OutBlob.pbData), OutBlob.cbData);
    Result := Trim(s);
    if OutBlob.pbData <> nil then LocalFreeStub(OutBlob.pbData);
  end;
end;

{ ---------------- settings ---------------- }

constructor TAgentSettings.Create;
begin
  inherited Create;
  Tags := TStringList.Create;
end;

destructor TAgentSettings.Destroy;
begin
  Tags.Free;
  inherited Destroy;
end;

function SettingsCurrent: TAgentSettings;
begin
  Result := Settings;
end;

function FirstNonEmpty(const Vals: array of String): String;
var I: Integer;
begin
  for I := Low(Vals) to High(Vals) do
    if Trim(Vals[I]) <> '' then Exit(Vals[I]);
  Result := '';
end;

function ReadConfigObj(const Path: String): TJSONObject;
var
  SL: TStringList;
  Txt: String;
begin
  Result := nil;
  if not FileExists(Path) then Exit;
  SL := TStringList.Create;
  try
    SL.LoadFromFile(Path);
    Txt := SL.Text;
  finally
    SL.Free;
  end;
  try
    Result := TJSONObject(GetJSON(Txt));
  except
    Result := nil;
  end;
end;

procedure WriteConfigObj(const Path: String; Cfg: TJSONObject);
var
  Dir: String;
begin
  Dir := ExtractFileDir(Path);
  if Dir <> '' then ForceDirectories(Dir);
  with TStringList.Create do
  try
    Text := Cfg.AsJSON;
    SaveToFile(Path);
  finally
    Free;
  end;
end;

procedure SettingsSaveConfig(const Cfg: TJSONObject);
begin
  if Settings = nil then Exit;
  WriteConfigObj(Settings.ConfigPath, Cfg);
end;

function SettingsReadConfig: TJSONObject;
var O: TJSONObject;
begin
  O := ReadConfigObj(Settings.ConfigPath);
  if O = nil then Result := TJSONObject.Create else Result := O;
end;

procedure SettingsSetAgentId(const AgentId: String);
var
  Cfg: TJSONObject;
begin
  Cfg := SettingsReadConfig;
  try
    Cfg.Elements['name'] := TJSONString.Create(Settings.Name);
    Cfg.Elements['server'] := TJSONString.Create(Settings.ServerUrl);
    if Settings.Tags.Count > 0 then
    begin
      if JArr(Cfg, 'tags') = nil then
        Cfg.Elements['tags'] := TJSONArray.Create;
    end;
    Cfg.Elements['id'] := TJSONString.Create(AgentId);
    if not JHas(Cfg, 'tokenProtected') and not Settings.UsingDefaultToken then
    begin
      Cfg.Elements['tokenProtected'] :=
        TJSONString.Create(DpapiProtectToB64(Settings.Token));
      if Cfg.IndexOfName('token') >= 0 then Cfg.Delete(Cfg.IndexOfName('token'));
    end;
    SettingsSaveConfig(Cfg);
  finally
    Cfg.Free;
  end;
  Settings.AgentId := AgentId;
  Settings.HasAgentId := True;
end;

function SettingsNeedsFirstRun(const Args: TCliArgs): Boolean;
var Path: String;
begin
  if (Args.Get('name') <> '') or (Args.Get('server') <> '') or
     (Args.Get('token') <> '') then Exit(False);
  if EnvGet('MRC_NAME') <> '' then Exit(False);
  if EnvGet('MRC_SERVER') <> '' then Exit(False);
  if EnvGet('MRC_TOKEN') <> '' then Exit(False);
  Path := Args.Get('config');
  if Path = '' then Path := IncludeTrailingPathDelimiter(DataDir) + 'agent.json';
  Result := not FileExists(Path);
end;

procedure ParseTagsInto(const Raw: String; into: TStringList);
var
  SL: TStringList;
  I: Integer;
begin
  into.Clear;
  if Raw = '' then Exit;
  SL := TStringList.Create;
  try
    SL.CommaText := Raw;
    for I := 0 to SL.Count - 1 do
      if Trim(SL[I]) <> '' then into.Add(Trim(SL[I]));
  finally
    SL.Free;
  end;
  while into.Count > 16 do into.Delete(into.Count - 1);
end;

procedure LoadSettings(const Args: TCliArgs);
var
  Cfg: TJSONObject;
  CfgExisted: Boolean;
  Name_, Server_, Token_, TagsRaw: String;
  FileName, FileServer, FileId: String;
  FileTags: TStringList;
  TokProt, TokPlain: String;
  F: Boolean;
  Arr: TJSONArray;
  I: Integer;
begin
  if Settings = nil then Settings := TAgentSettings.Create;
  Settings.ConfigPath := Args.Get('config');
  if Settings.ConfigPath = '' then
    Settings.ConfigPath := IncludeTrailingPathDelimiter(DataDir) + 'agent.json';

  Cfg := ReadConfigObj(Settings.ConfigPath);
  CfgExisted := Cfg <> nil;

  FileName := ''; FileServer := ''; FileId := '';
  TokProt := ''; TokPlain := '';
  FileTags := TStringList.Create;
  if Cfg <> nil then
  try
    FileName := JS_Str(Cfg, 'name', '');
    FileServer := JS_Str(Cfg, 'server', '');
    FileId := JS_Str(Cfg, 'id', '');
    TokProt := JS_Str(Cfg, 'tokenProtected', '');
    TokPlain := JS_Str(Cfg, 'token', '');
    Arr := JArr(Cfg, 'tags');
    if Arr <> nil then
    begin
      for I := 0 to Arr.Count - 1 do
        if Arr[I].JSONType = jtString then FileTags.Add(Arr[I].AsString);
    end;
  finally
    Cfg.Free;
  end;

  Name_ := FirstNonEmpty([Args.Get('name'),
    EnvGet('MRC_NAME'),
    EnvGet('MRC_BUILT_IN_NAME'), FileName]);
  if Name_ = '' then Name_ := MachineNameStr;

  Server_ := FirstNonEmpty([Args.Get('server'),
    EnvGet('MRC_SERVER'),
    EnvGet('MRC_BUILT_IN_SERVER'), FileServer]);
  if Server_ = '' then Server_ := DefaultServer;

  TokPlain := DpapiUnprotectFromB64(TokProt);
  if TokPlain = '' then TokProt := '';
  Token_ := FirstNonEmpty([Args.Get('token'),
    EnvGet('MRC_TOKEN'),
    EnvGet('MRC_BUILT_IN_TOKEN'), TokPlain]);
  if Token_ = '' then Token_ := DevToken;

  TagsRaw := Args.Get('tags');
  if TagsRaw = '' then TagsRaw := EnvGet('MRC_TAGS');
  if TagsRaw = '' then TagsRaw := FileTags.CommaText;
  ParseTagsInto(TagsRaw, Settings.Tags);
  FileTags.Free;

  Settings.Name := Name_;
  Settings.ServerUrl := Server_;
  Settings.Token := Token_;
  Settings.AgentId := FirstNonEmpty([Args.Get('id'), FileId]);
  Settings.HasAgentId := Settings.AgentId <> '';
  Settings.NoAutoUpdate := Args.FlagTrue('no-auto-update');
  if LowerCase(EnvGet('MRC_NO_AUTO_UPDATE')) = '1' then
    Settings.NoAutoUpdate := True;
  Settings.Paused := Args.FlagTrue('paused');
  if not Args.Has('paused') then
  begin
    // config paused field
    Cfg := ReadConfigObj(Settings.ConfigPath);
    if Cfg <> nil then
    try
      Settings.Paused := JS_BoolTrue(Cfg, 'paused');
    finally
      Cfg.Free;
    end;
  end;
  Settings.UsingDefaultToken := Token_ = DevToken;

  { Log file: --config given means no file log in the C# agent; the Pascal
    build additionally accepts --log-file / MRC_LOG_FILE env. }
  Settings.LogFile := '';
  F := False;
  if Args.Has('log-file') then Settings.LogFile := Args.Get('log-file');
  if Settings.LogFile = '' then
    Settings.LogFile := EnvGet('MRC_LOG_FILE');
  if (Settings.LogFile = '') and not Args.Has('config') then
  begin
    Cfg := ReadConfigObj(Settings.ConfigPath);
    if Cfg <> nil then
    try
      Settings.LogFile := JS_Str(Cfg, 'logFile', '');
    finally
      Cfg.Free;
    end;
    if Settings.LogFile = '' then Settings.LogFile := DefaultLogFile;
  end;

  { First run with flags: persist so restarts work without arguments. }
  if (not CfgExisted) and ((Args.Get('name') <> '') or
     (Args.Get('server') <> '') or (Args.Get('token') <> '')) then
  begin
    Cfg := TJSONObject.Create;
    try
      Cfg.Elements['name'] := TJSONString.Create(Name_);
      Cfg.Elements['server'] := TJSONString.Create(Server_);
      if Settings.Tags.Count > 0 then
      begin
        Arr := TJSONArray.Create;
        for I := 0 to Settings.Tags.Count - 1 do
          Arr.Add(Settings.Tags[I]);
        Cfg.Elements['tags'] := Arr;
      end;
      if Token_ <> DevToken then
        Cfg.Elements['tokenProtected'] :=
          TJSONString.Create(DpapiProtectToB64(Token_));
      if Settings.HasAgentId then
        Cfg.Elements['id'] := TJSONString.Create(Settings.AgentId);
      SettingsSaveConfig(Cfg);
    finally
      Cfg.Free;
    end;
  end;
end;

{ ---------------- autostart (Startup shortcut) ---------------- }
{ The HKCU Run value with the full long command line (quoted exe +
  --name/--server/--token/--config/--log-file, >300 chars) silently
  never launches at logon on Windows 7 (verified with real reboots:
  the .NET agent with its short Run value came back, this one did
  not, and no log line was ever written). A .lnk in the user's
  Startup folder stores target/arguments separately and does launch
  (verified). The legacy Run value is still honored on read and is
  deleted whenever the shortcut is written. }

type
  TAutoGuidRec = record
    D1: Cardinal; D2: Word; D3: Word; D4: array[0..7] of Byte;
  end;
  PFnTableA = array[0..31] of Pointer;
  PFnTableAPtr = ^PFnTableA;
  TFnAutoUnknown = function(Self: Pointer): Cardinal; stdcall;
  TFnAutoSetW = function(Self: Pointer; S: PWideChar): LongInt; stdcall;
  TFnAutoGetPath = function(Self: Pointer; Buf: PWideChar; CchMax: Integer;
    Fd: Pointer): LongInt; stdcall;
  TFnAutoGetArgs = function(Self: Pointer; Buf: PWideChar;
    CchMax: Integer): LongInt; stdcall;
  TFnAutoSave = function(Self: Pointer; Path: PWideChar;
    Remember: LongBool): LongInt; stdcall;
  TFnAutoLoad = function(Self: Pointer; Path: PWideChar;
    Mode: DWORD): LongInt; stdcall;
  TFnAutoQI = function(Self: Pointer; Iid: Pointer;
    out PPV: Pointer): LongInt; stdcall;

const
  CLSID_ShellLinkA: TAutoGuidRec = (
    D1: $00021401; D2: $0000; D3: $0000;
    D4: ($C0, $00, $00, $00, $00, $00, $00, $46));
  IID_IShellLinkWA: TAutoGuidRec = (
    D1: $000214F9; D2: $0000; D3: $0000;
    D4: ($C0, $00, $00, $00, $00, $00, $00, $46));
  IID_IPersistFileA: TAutoGuidRec = (
    D1: $0000010B; D2: $0000; D3: $0000;
    D4: ($C0, $00, $00, $00, $00, $00, $00, $46));

function AutoCoCreate(clsid: Pointer; unkOuter: Pointer; clsCtx: DWORD;
  iid: Pointer; ppv: POINTER): LongInt; stdcall;
  external 'ole32.dll' name 'CoCreateInstance';
function AutoCoInit(pv: Pointer; coInit: DWORD): LongInt; stdcall;
  external 'ole32.dll' name 'CoInitializeEx';
procedure AutoCoUninit; stdcall;
  external 'ole32.dll' name 'CoUninitialize';

function AutoSlot(P: Pointer; Idx: Integer): Pointer;
var
  Vtbl: Pointer;
begin
  Vtbl := PPointer(P)^;
  Result := PFnTableAPtr(Vtbl)^[Idx];
end;

procedure AutoRelease(P: Pointer);
var
  Fn: TFnAutoUnknown;
begin
  if P = nil then Exit;
  Fn := TFnAutoUnknown(AutoSlot(P, 2));
  if Assigned(Fn) then Fn(P);
end;

function StartupLnkPath: String;
begin
  Result := SpecialDir(['APPDATA'], '\AppData\Roaming') +
    '\Microsoft\Windows\Start Menu\Programs\Startup\mrc-pascal.lnk';
end;

function LegacyRunExists: Boolean;
var R: TRegistry;
begin
  Result := False;
  R := TRegistry.Create;
  try
    R.RootKey := HKEY_CURRENT_USER;
    if R.OpenKeyReadOnly(RunKey) then
    try
      Result := R.ValueExists(AutostartName);
    finally
      R.CloseKey;
    end;
  finally
    R.Free;
  end;
end;

procedure LegacyRunDelete;
var R: TRegistry;
begin
  R := TRegistry.Create;
  try
    R.RootKey := HKEY_CURRENT_USER;
    if R.OpenKey(RunKey, True) then
    try
      if R.ValueExists(AutostartName) then R.DeleteValue(AutostartName);
    finally
      R.CloseKey;
    end;
  finally
    R.Free;
  end;
end;

function LegacyRunWrite(const Value: String): Boolean;
var R: TRegistry;
begin
  Result := False;
  R := TRegistry.Create;
  try
    R.RootKey := HKEY_CURRENT_USER;
    if not R.OpenKey(RunKey, True) then Exit;
    try
      R.WriteString(AutostartName, Value);
      Result := True;
    finally
      R.CloseKey;
    end;
  finally
    R.Free;
  end;
end;

function LegacyRunRead: String;
var R: TRegistry;
begin
  Result := '';
  R := TRegistry.Create;
  try
    R.RootKey := HKEY_CURRENT_USER;
    if R.OpenKeyReadOnly(RunKey) then
    try
      if R.ValueExists(AutostartName) then
        Result := R.ReadString(AutostartName);
    finally
      R.CloseKey;
    end;
  finally
    R.Free;
  end;
end;

function CreateStartupShortcut(const Exe, Args, WorkDir: String): Boolean;
var
  Link, Persist: Pointer;
  HR: LongInt;
  DidInit: Boolean;
  Clsid, Iid, PidIid: TAutoGuidRec;
  FnSetW: TFnAutoSetW;
  FnSave: TFnAutoSave;
  FnQI: TFnAutoQI;
  WPath: WideString;
begin
  Result := False;
  Link := nil;
  Persist := nil;
  DidInit := False;
  HR := AutoCoInit(nil, 2); // COINIT_APARTMENTTHREADED
  if (HR = 0) or (HR = 1) then DidInit := True; // S_OK/S_FALSE; changed-mode keeps the existing apartment
  Clsid := CLSID_ShellLinkA;
  Iid := IID_IShellLinkWA;
  if AutoCoCreate(@Clsid, nil, 1, @Iid, @Link) <> 0 then
  begin
    if DidInit then AutoCoUninit;
    Exit;
  end;
  try
    FnSetW := TFnAutoSetW(AutoSlot(Link, 20)); // SetPath
    if FnSetW(Link, PWideChar(WideString(Exe))) <> 0 then Exit;
    FnSetW := TFnAutoSetW(AutoSlot(Link, 11)); // SetArguments
    if FnSetW(Link, PWideChar(WideString(Args))) <> 0 then Exit;
    if WorkDir <> '' then
    begin
      FnSetW := TFnAutoSetW(AutoSlot(Link, 9)); // SetWorkingDirectory
      FnSetW(Link, PWideChar(WideString(WorkDir)));
    end;
    PidIid := IID_IPersistFileA;
    FnQI := TFnAutoQI(AutoSlot(Link, 0));
    if FnQI(Link, @PidIid, Persist) <> 0 then Exit;
    FnSave := TFnAutoSave(AutoSlot(Persist, 6)); // IPersistFile.Save
    WPath := WideString(StartupLnkPath);
    if FnSave(Persist, PWideChar(WPath), True) <> 0 then Exit;
    Result := True;
  finally
    AutoRelease(Persist);
    AutoRelease(Link);
    if DidInit then AutoCoUninit;
  end;
end;

function ReadStartupShortcut(out Target, Args: String): Boolean;
var
  Link, Persist: Pointer;
  HR: LongInt;
  DidInit: Boolean;
  Clsid, Iid, PidIid: TAutoGuidRec;
  FnLoad: TFnAutoLoad;
  FnQI: TFnAutoQI;
  FnGetPath: TFnAutoGetPath;
  FnGetArgs: TFnAutoGetArgs;
  Buf: array[0..2047] of WideChar;
  WPath: WideString;
begin
  Result := False;
  Target := '';
  Args := '';
  if not FileExists(StartupLnkPath) then Exit;
  Link := nil;
  Persist := nil;
  DidInit := False;
  HR := AutoCoInit(nil, 2);
  if (HR = 0) or (HR = 1) then DidInit := True;
  Clsid := CLSID_ShellLinkA;
  Iid := IID_IShellLinkWA;
  if AutoCoCreate(@Clsid, nil, 1, @Iid, @Link) <> 0 then
  begin
    if DidInit then AutoCoUninit;
    Exit;
  end;
  try
    PidIid := IID_IPersistFileA;
    FnQI := TFnAutoQI(AutoSlot(Link, 0));
    if FnQI(Link, @PidIid, Persist) <> 0 then Exit;
    FnLoad := TFnAutoLoad(AutoSlot(Persist, 5)); // IPersistFile.Load
    WPath := WideString(StartupLnkPath);
    if FnLoad(Persist, PWideChar(WPath), 0) <> 0 then Exit;
    FillChar(Buf, SizeOf(Buf), 0);
    FnGetPath := TFnAutoGetPath(AutoSlot(Link, 3)); // GetPath
    FnGetPath(Link, @Buf[0], Length(Buf), nil);
    Target := WideToAcp(WideString(PWideChar(@Buf[0])));
    FillChar(Buf, SizeOf(Buf), 0);
    FnGetArgs := TFnAutoGetArgs(AutoSlot(Link, 10)); // GetArguments
    FnGetArgs(Link, @Buf[0], Length(Buf));
    Args := WideToAcp(WideString(PWideChar(@Buf[0])));
    Result := Target <> '';
  finally
    AutoRelease(Persist);
    AutoRelease(Link);
    if DidInit then AutoCoUninit;
  end;
end;

function AutostartIsEnabled: Boolean;
begin
  Result := FileExists(StartupLnkPath) or LegacyRunExists;
end;

{ Arguments for a fresh autostart shortcut: identity + hub from the given
  values, plus the live --config/--log-file when this process has them,
  so a logon launch reconnects exactly like the current launch. }
function SettingsArgsForAutostart(const Name_, Server, Token: String): String;
begin
  Result := '--name ' + Name_ + ' --server ' + Server + ' --token ' + Token;
  if Settings <> nil then
  begin
    if Settings.ConfigPath <> '' then
      Result := Result + ' --config "' + Settings.ConfigPath + '"';
    if Settings.LogFile <> '' then
      Result := Result + ' --log-file "' + Settings.LogFile + '"';
  end;
end;

procedure AutostartSetEnabled(Enabled: Boolean);
var
  Cmd, Target, Rest: String;
  Q1, Q2: Integer;
  Args: String;
begin
  if Enabled then
  begin
    { Never clobber an existing shortcut's arguments: the settings job
      calls SetCommand (full args) right before SetEnabled(True), and a
      bare rewrite here would strip --name/--server/--token/--config
      and break the next logon launch (found live on OBSTETRICIA). }
    if FileExists(StartupLnkPath) then
    begin
      LegacyRunDelete;
      Exit;
    end;
    if LegacyRunExists then
    begin
      { Convert the legacy Run command (quoted exe + args) as-is. }
      Cmd := LegacyRunRead;
      Target := '';
      Rest := '';
      if (Length(Cmd) > 1) and (Cmd[1] = '"') then
      begin
        Q2 := Pos('"', Copy(Cmd, 2, MaxInt));
        if Q2 > 1 then
        begin
          Target := Copy(Cmd, 2, Q2 - 1);
          Rest := Trim(Copy(Cmd, Q2 + 2, MaxInt));
        end;
      end;
      if (Target <> '') and CreateStartupShortcut(Target, Rest,
        ExtractFileDir(Target)) then
        LegacyRunDelete;
      Exit;
    end;
    if Settings <> nil then
      Args := SettingsArgsForAutostart(Settings.Name, Settings.ServerUrl,
        Settings.Token)
    else
      Args := '';
    if CreateStartupShortcut(ExePath, Args, ExeDir) then
      LegacyRunDelete
    else if Args <> '' then
      LegacyRunWrite('"' + ExePath + '" ' + Args)
    else
      LegacyRunWrite('"' + ExePath + '"');
  end
  else
  begin
    try SysUtils.DeleteFile(StartupLnkPath); except end;
    LegacyRunDelete;
  end;
end;

function AutostartSetCommand(const Exe, Name_, Server, Token: String): Boolean;
var
  Args: String;
begin
  Args := SettingsArgsForAutostart(Name_, Server, Token);
  if CreateStartupShortcut(Exe, Args, ExtractFileDir(Exe)) then
  begin
    LegacyRunDelete;
    Exit(True);
  end;
  Result := LegacyRunWrite('"' + Exe + '" ' + Args);
end;

function AutostartRunCommand: String;
var
  Target, Args: String;
begin
  Result := '';
  if ReadStartupShortcut(Target, Args) then
  begin
    Result := '"' + Target + '"';
    if Args <> '' then Result := Result + ' ' + Args;
    Exit;
  end;
  Result := LegacyRunRead;
end;

initialization
  Settings := nil;
finalization
  Settings.Free;
end.
