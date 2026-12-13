{$mode objfpc}{$H+}
{ OTA auto-update for the Pascal build. Port of agent-dotnet AutoUpdate.cs,
  restricted to the pascal* welcome fields: the hub announces them only to
  hellos with build:"pascal", so this agent never competes with the .NET
  fleet's own channel.
    - UNC share preferred (copied with retries; SMB can be slow to wake),
      plain HTTP from the hub as fallback (relative URLs resolve against
      the ws:// server URL; https/wss is not supported by HttpGet).
    - A published sha256 must match when present.
    - The version stamped in the staged binary (VS_VERSIONINFO) must match
      the announced version; with no sha256 to check against, a missing
      file version is a rejection, not a pass.
    - One attempt per process, and at most 3 attempts per target version
      across restarts (LocalDir\auto-update-attempts.json), like the C#. }
unit uAutoUpdate;

interface

uses
  SysUtils, Classes;

{ Called from the welcome handler. No-op when --no-auto-update was given,
  when the announced version is not newer, or when already scheduled. }
procedure AutoUpdateSchedule(const Latest, Unc, Url, Sha256: String);

function CompareVersions(const A, B: String): Integer;

implementation

uses
  Windows, fpjson, jsonparser, uJx, uLog, uSettings, uWs, uMisc;

{$I uVersion.inc}

var
  GScheduled: Integer = 0;

{ ---------------- version compare ---------------- }

function VersionPart(const S: String; Index: Integer): Integer;
var
  I, PartIdx, Start: Integer;
  Ch: Char;
begin
  Result := 0;
  PartIdx := 0;
  Start := 1;
  for I := 1 to Length(S) do
  begin
    Ch := S[I];
    if (Ch = '.') or (Ch = '-') then
    begin
      if PartIdx = Index then
        Exit(StrToIntDef(Copy(S, Start, I - Start), 0));
      Inc(PartIdx);
      Start := I + 1;
      if Ch = '-' then Break;
    end;
  end;
  if PartIdx = Index then
    Result := StrToIntDef(Copy(S, Start, MaxInt), 0);
end;

function CompareVersions(const A, B: String): Integer;
var
  I, PA, PB, NA, NB: Integer;
begin
  NA := 0;
  for I := 1 to Length(A) do if A[I] = '.' then Inc(NA);
  NB := 0;
  for I := 1 to Length(B) do if B[I] = '.' then Inc(NB);
  if NA > NB then NB := NA else NA := NB;
  for I := 0 to NA do
  begin
    PA := VersionPart(A, I);
    PB := VersionPart(B, I);
    if PA < PB then Exit(-1);
    if PA > PB then Exit(1);
  end;
  Result := 0;
end;

{ ---------------- file version (VS_VERSIONINFO) ---------------- }

type
  TVSFixedFileInfo = record
    dwSignature: DWORD;
    dwStrucVersion: DWORD;
    dwFileVersionMS: DWORD;
    dwFileVersionLS: DWORD;
    dwProductVersionMS: DWORD;
    dwProductVersionLS: DWORD;
    dwFileFlagsMask: DWORD;
    dwFileFlags: DWORD;
    dwFileOS: DWORD;
    dwFileType: DWORD;
    dwFileSubtype: DWORD;
    dwFileDateMS: DWORD;
    dwFileDateLS: DWORD;
  end;

function GetFileVersionInfoSizeW2(Filename: PWideChar; Handle: LPDWORD): DWORD;
  stdcall; external 'version.dll' name 'GetFileVersionInfoSizeW';
function GetFileVersionInfoW2(Filename: PWideChar; Handle: DWORD;
  Len: DWORD; Buffer: Pointer): BOOL;
  stdcall; external 'version.dll' name 'GetFileVersionInfoW';
function VerQueryValueW2(Block: Pointer; SubBlock: PWideChar;
  Buffer: Pointer; Len: PUINT): BOOL;
  stdcall; external 'version.dll' name 'VerQueryValueW';

{ "1.0.89.0" -> "1.0.89"; '' when the file carries no version resource. }
function ReadFileVersion(const Path: String): String;
var
  WPath: WideString;
  Size, Dummy: DWORD;
  Info: Pointer;
  Fixed: ^TVSFixedFileInfo;
  Len: UINT;
begin
  Result := '';
  WPath := AcpToWide(RawByteString(Path));
  Size := GetFileVersionInfoSizeW2(PWideChar(WPath), @Dummy);
  if Size = 0 then Exit;
  GetMem(Info, Size);
  try
    if not GetFileVersionInfoW2(PWideChar(WPath), 0, Size, Info) then Exit;
    Fixed := nil;
    Len := 0;
    if not VerQueryValueW2(Info, PWideChar(WideString('\')), @Fixed, @Len) then Exit;
    if (Fixed = nil) or (Len < SizeOf(TVSFixedFileInfo)) then Exit;
    Result := Format('%d.%d.%d', [Fixed^.dwFileVersionMS shr 16,
      Fixed^.dwFileVersionMS and $FFFF, Fixed^.dwFileVersionLS shr 16]);
  finally
    FreeMem(Info);
  end;
end;

{ ---------------- attempts guard ---------------- }

function TooManyAttempts(const Target: String): Boolean;
var
  Path: String;
  SL: TStringList;
  Root: TJSONData;
  StateVersion: String;
  Count: Integer;
  O: TJSONObject;
begin
  Result := False;
  Path := IncludeTrailingPathDelimiter(LocalDir) + 'auto-update-attempts.json';
  StateVersion := '';
  Count := 0;
  try
    if FileExists(Path) then
    begin
      SL := TStringList.Create;
      try
        SL.LoadFromFile(Path);
        Root := ParseJSONText(RawByteString(SL.Text));
        try
          StateVersion := JS_Str(Root, 'Version', '');
          Count := Integer(JS_Int(Root, 'Count', 0));
        finally
          Root.Free;
        end;
      finally
        SL.Free;
      end;
    end;
    if StateVersion <> Target then Count := 0;
    if Count >= 3 then
    begin
      LogWarn('auto-update: giving up on this version after repeated failures',
        '{"version":"' + JsonEscape(Target) + '","attempts":' + IntToStr(Count) +
        ',"hint":"delete auto-update-attempts.json to retry"}');
      Exit(True);
    end;
    Inc(Count);
    O := TJSONObject.Create;
    try
      O.Elements['Version'] := TJSONString.Create(Target);
      O.Elements['Count'] := TJSONInt64Number.Create(Count);
      SL := TStringList.Create;
      try
        SL.Text := O.AsJSON;
        SL.SaveToFile(Path);
      finally
        SL.Free;
      end;
    finally
      O.Free;
    end;
  except
    on E: Exception do
      LogDebug('auto-update: attempt file unreadable',
        '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
end;

{ ---------------- download sources ---------------- }

procedure ClearZoneIdentifier(const Path: String);
begin
  try
    DeleteFile(PChar(Path + ':Zone.Identifier'));
  except
    on E: Exception do
      LogDebug('auto-update: could not clear Zone.Identifier',
        '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
end;

function CopyOne(const Unc, Dest: String): Boolean;
var
  Src, Dst: TFileStream;
begin
  Result := False;
  Src := TFileStream.Create(Unc, fmOpenRead or fmShareDenyNone);
  try
    Dst := TFileStream.Create(Dest, fmCreate);
    try
      Dst.CopyFrom(Src, 0);
    finally
      Dst.Free;
    end;
    Result := True;
  finally
    Src.Free;
  end;
end;

{ Copy the build off a share with retries (an idle SMB share may need a few
  seconds to wake; a partial file must never be treated as the build). }
function CopyFromShare(const Unc, Dest: String): Boolean;
var
  Attempt: Integer;
  LastError: String;
  Size: Int64;
  FS: TFileStream;
begin
  Result := False;
  LastError := '';
  for Attempt := 1 to 4 do
  begin
    try
      DeleteFile(PChar(Dest));
      if CopyOne(Unc, Dest) then
      begin
        FS := TFileStream.Create(Dest, fmOpenRead or fmShareDenyNone);
        try
          Size := FS.Size;
        finally
          FS.Free;
        end;
        if Size > 0 then Exit(True);
        LastError := 'the share returned an empty file';
      end
      else
        LastError := 'copy failed';
    except
      on E: Exception do LastError := E.Message;
    end;
    LogWarn('auto-update: share copy attempt failed',
      '{"attempt":' + IntToStr(Attempt) + ',"error":"' +
      JsonEscape(LastError) + '"}');
    Sleep(Attempt * 2000);
  end;
  LogError('auto-update: could not copy the build from the share',
    '{"error":"' + JsonEscape(LastError) + '"}');
end;

{ Resolve against the hub origin from the ws:// server URL. https/wss has no
  client here, so it reports failure instead of guessing. }
function ResolveHttp(const Url, ServerUrl: String;
  out Host: String; out Port: Integer; out Path_: String): Boolean;
var
  Rest, HostPort, SrvHost, SrvPath: String;
  Slash, Colon, SrvPort: Integer;
begin
  Result := False;
  Host := ''; Port := 0; Path_ := '';
  if Copy(LowerCase(Url), 1, 8) = 'https://' then
  begin
    LogWarn('auto-update: https binary URL not supported by the Pascal HTTP client',
      '{"url":"' + JsonEscape(Url) + '"}');
    Exit;
  end;
  if Copy(Url, 1, 7) = 'http://' then
  begin
    Rest := Copy(Url, 8, MaxInt);
    Slash := Pos('/', Rest);
    if Slash > 0 then
    begin
      HostPort := Copy(Rest, 1, Slash - 1);
      Path_ := Copy(Rest, Slash, MaxInt);
    end
    else
    begin
      HostPort := Rest;
      Path_ := '/';
    end;
    Colon := Pos(':', HostPort);
    if Colon > 0 then
    begin
      Host := Copy(HostPort, 1, Colon - 1);
      Port := StrToIntDef(Copy(HostPort, Colon + 1, MaxInt), 80);
    end
    else
    begin
      Host := HostPort;
      Port := 80;
    end;
    Exit(Host <> '');
  end;
  { Relative: resolve against the hub origin. }
  if Copy(LowerCase(ServerUrl), 1, 6) = 'wss://' then
  begin
    LogWarn('auto-update: binary URL is relative but the server is wss:// (no TLS client)',
      '{"server":"' + JsonEscape(ServerUrl) + '"}');
    Exit;
  end;
  if not WsParseUrl(ServerUrl, SrvHost, SrvPort, SrvPath) then Exit;
  Host := SrvHost;
  Port := SrvPort;
  if Url = '' then Exit;
  if Url[1] = '/' then Path_ := Url else Path_ := '/' + Url;
  Result := Host <> '';
end;

function DownloadHttp(const Url, ServerUrl, Dest: String): Boolean;
var
  Host, Path_: String;
  Port, Status: Integer;
  Body: String;
  Raw: RawByteString;
  FS: TFileStream;
begin
  Result := False;
  if not ResolveHttp(Url, ServerUrl, Host, Port, Path_) then Exit;
  LogInfo('auto-update: downloading',
    '{"url":"http://' + JsonEscape(Host) + ':' + IntToStr(Port) +
    JsonEscape(Path_) + '"}');
  Body := HttpGet(Host, Port, Path_, 60000, Status);
  if Status <> 200 then
  begin
    LogError('auto-update: download failed',
      '{"status":' + IntToStr(Status) + '}');
    Exit;
  end;
  Raw := RawByteString(Body);
  if Length(Raw) = 0 then
  begin
    LogError('auto-update: download failed', '{"error":"empty body"}');
    Exit;
  end;
  FS := TFileStream.Create(Dest, fmCreate);
  try
    FS.Write(Raw[1], Length(Raw));
  finally
    FS.Free;
  end;
  Result := True;
end;

function ShortHash(const S: String): String;
begin
  if Length(S) > 16 then Result := Copy(S, 1, 16) else Result := S;
end;

{ ---------------- the update thread ---------------- }

type
  TAutoUpdateThread = class(TThread)
  private
    FLatest: String;
    FUnc: String;
    FUrl: String;
    FSha: String;
    FServerUrl: String;
    procedure Run;
  public
    constructor Create(const Latest, Unc, Url, Sha256, ServerUrl: String);
    procedure Execute; override;
  end;

constructor TAutoUpdateThread.Create(const Latest, Unc, Url, Sha256,
  ServerUrl: String);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FLatest := Latest;
  FUnc := Unc;
  FUrl := Url;
  FSha := Sha256;
  FServerUrl := ServerUrl;
  Start;
end;

procedure TAutoUpdateThread.Execute;
begin
  try
    Run;
  except
    on E: Exception do
      LogError('auto-update failed', '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
end;

procedure TAutoUpdateThread.Run;
var
  ExecPath, ExeName, Staged, Scratch, ShaGot, GotVersion: String;
  HaveBytes: Boolean;
  Meta: TJSONObject;
  Spawned: Boolean;
begin
  if TooManyAttempts(FLatest) then Exit;
  ExecPath := ExePath;
  if ExecPath = '' then Exit;
  { Stage on the LOCAL disk, never next to a network-launched exe. }
  ExeName := ChangeFileExt(ExtractFileName(ExecPath), '');
  Staged := IncludeTrailingPathDelimiter(LocalDir) + ExeName + '.new.exe';
  Scratch := Staged + '.src';

  HaveBytes := False;
  if Trim(FUnc) <> '' then
  begin
    LogInfo('auto-update: copying from share',
      '{"unc":"' + JsonEscape(FUnc) + '","latest":"' +
      JsonEscape(FLatest) + '"}');
    HaveBytes := CopyFromShare(FUnc, Scratch);
  end;
  if (not HaveBytes) and (Trim(FUrl) <> '') then
    HaveBytes := DownloadHttp(FUrl, FServerUrl, Scratch);
  if not HaveBytes then
  begin
    LogError('auto-update failed',
      '{"error":"no source produced the build"}');
    Exit;
  end;

  ShaGot := Sha256HexOfFile(Scratch);
  if (FSha <> '') and (not SameText(ShaGot, Trim(FSha))) then
  begin
    try
      DeleteFile(PChar(Staged + '.bad'));
      RenameFile(Scratch, Staged + '.bad');
    except
    end;
    LogError('auto-update rejected: sha256 mismatch',
      '{"expected":"' + JsonEscape(ShortHash(FSha)) +
      '...","got":"' + JsonEscape(ShortHash(ShaGot)) + '..."}');
    Exit;
  end;

  { The version baked into the binary must match what the hub announced.
    This is the only check on the UNC route (no hash is published there),
    so a build without a stamped version cannot pass without a sha256. }
  GotVersion := ReadFileVersion(Scratch);
  if (GotVersion <> '') and (CompareVersions(GotVersion, FLatest) <> 0) then
  begin
    DeleteFile(PChar(Scratch));
    LogError('auto-update rejected: version mismatch',
      '{"build":"' + JsonEscape(GotVersion) + '","announced":"' +
      JsonEscape(FLatest) + '"}');
    Exit;
  end;
  if (GotVersion = '') and (FSha = '') then
  begin
    DeleteFile(PChar(Scratch));
    LogError('auto-update rejected: staged build has no file version and no sha256 was announced',
      '{"announced":"' + JsonEscape(FLatest) + '"}');
    Exit;
  end;

  DeleteFile(PChar(Staged));
  if not RenameFile(Scratch, Staged) then
  begin
    LogError('auto-update failed', '{"error":"could not stage the build"}');
    Exit;
  end;
  ClearZoneIdentifier(Staged);
  LogInfo('auto-update: staged',
    '{"staged":"' + JsonEscape(Staged) + '","sha256":"' +
    JsonEscape(ShaGot) + '","version":"' + JsonEscape(GotVersion) + '"}');

  Meta := nil;
  Spawned := DoRestart(Staged, nil, Meta);
  if Meta <> nil then
  begin
    LogInfo('auto-update: restart handed off',
      '{"ok":' + IfThenB(Spawned) + '}');
    Meta.Free;
  end;
  if not Spawned then
    LogError('auto-update: restart failed');
end;

procedure AutoUpdateSchedule(const Latest, Unc, Url, Sha256: String);
begin
  if (Settings = nil) or Settings.NoAutoUpdate then Exit;
  if Latest = '' then Exit;
  if CompareVersions(Latest, PASCAL_VERSION) <= 0 then
  begin
    LogDebug('auto-update: up to date',
      '{"current":"' + JsonEscape(PASCAL_VERSION) + '","latest":"' +
      JsonEscape(Latest) + '"}');
    Exit;
  end;
  if (Trim(Unc) = '') and (Trim(Url) = '') then
  begin
    LogWarn('auto-update: server advertises a newer version without a source',
      '{"latest":"' + JsonEscape(Latest) + '"}');
    Exit;
  end;
  if InterlockedExchange(GScheduled, 1) = 1 then Exit;
  TAutoUpdateThread.Create(Latest, Unc, Url, Sha256, Settings.ServerUrl);
end;

end.
