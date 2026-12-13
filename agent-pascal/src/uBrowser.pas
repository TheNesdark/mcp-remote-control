{$mode objfpc}{$H+}
{ Browser control over CDP: discovery (DevToolsActivePort / :9222 probe),
  one pooled WebSocket with flattened sessions, state/tabs/open/navigate/
  text/click/search/enable. Port of BrowserCdp.cs + CdpClient.cs. }
unit uBrowser;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure BrowserJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  Windows, jwatlhelp32, uJx, uWs, uLog, uProc, uSettings, jsonparser, Math;

function UrlStartsWithScheme(const Url: String): Boolean; forward;
function IfThenStrB(C: Boolean; const A, B: String): String; forward;

type
  TEndpoint = record
    BrowserName: String;
    UserDataDir: String;
    Port: Integer;
    WsPath: String;
    Found: Boolean;
  end;

  TTabInfo = record
    TargetId: String;
    Title: String;
    Url: String;
    Attached: Boolean;
  end;
  TTabArray = array of TTabInfo;

  TCdpWaiter = class
    Id: Integer;
    Event: THandle;
    Result: TJSONData;
    ErrorText: String;
    Done: Boolean;
  end;

  TCdpClient = class
  private
    FWs: TWsClient;
    FReader: TThread;
    FLock: TRTLCriticalSection;
    FWaiters: TStringList; // id -> TCdpWaiter
    FNextId: Integer;
    FClosed: Boolean;
    procedure ReaderLoop;
    procedure FailAll(const Msg: String);
  public
    constructor Create;
    destructor Destroy; override;
    procedure ConnectTo(Port: Integer; const WsPath: String);
    procedure Close;
    function IsOpen: Boolean;
    function Call(const Method: String; Params: TJSONData;
      const SessionId: String; TimeoutMs: Integer;
      out ResultData: TJSONData): Boolean;
  end;

  TCdpReaderThread = class(TThread)
  private
    FClient: TCdpClient;
  public
    constructor Create(C: TCdpClient);
    procedure Execute; override;
  end;

  TPool = class
    Endpoint: TEndpoint;
    Client: TCdpClient;
    Sessions: TStringList; // targetId -> sessionId
    LastUsedTick: Int64;
  end;

var
  PoolLock: TRTLCriticalSection;
  Pool: TPool;

function LocalAppDataDir: String;
begin
  Result := SysUtils.GetEnvironmentVariable('LOCALAPPDATA');
end;

function UserDataDirFor(const BrowserName: String): String;
begin
  if BrowserName = 'chrome' then
    Result := IncludeTrailingPathDelimiter(LocalAppDataDir) +
      'Google\Chrome\User Data'
  else
    Result := IncludeTrailingPathDelimiter(LocalAppDataDir) +
      'Microsoft\Edge\User Data';
end;

function BrowserExeRel(const BrowserName: String): String;
begin
  if BrowserName = 'chrome' then
    Result := 'Google\Chrome\Application\chrome.exe'
  else
    Result := 'Microsoft\Edge\Application\msedge.exe';
end;

function FindBrowserExe(const Order: TStringList; out ExePath, BrowserName: String): Boolean;
var
  Roots: TStringList;
  I, J: Integer;
  Cand: String;
begin
  Result := False;
  ExePath := '';
  BrowserName := '';
  Roots := TStringList.Create;
  try
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles'));
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles(x86)'));
    Roots.Add(LocalAppDataDir);
    for I := 0 to Order.Count - 1 do
    begin
      BrowserName := Order[I];
      for J := 0 to Roots.Count - 1 do
      begin
        if Roots[J] = '' then Continue;
        Cand := IncludeTrailingPathDelimiter(Roots[J]) + BrowserExeRel(BrowserName);
        if FileExists(Cand) then
        begin
          ExePath := Cand;
          Result := True;
          Exit;
        end;
      end;
    end;
  finally
    Roots.Free;
  end;
  BrowserName := '';
end;

function FileMajorVersion(const Path: String): Integer;
var
  Size: DWORD;
  Buf: Pointer;
  Fixed: Pointer;
  Len: UINT;
  FFI: TVSFixedFileInfo absolute Fixed;
begin
  Result := -1;
  Size := GetFileVersionInfoSizeW(PWideChar(WideString(Path)), nil);
  if Size = 0 then Exit;
  GetMem(Buf, Size);
  try
    if not GetFileVersionInfoW(PWideChar(WideString(Path)), 0, Size, Buf) then Exit;
    if not VerQueryValueW(Buf, PWideChar(WideString('\')), Fixed, Len) then Exit;
    Result := Integer(FFI.dwFileVersionMS shr 16);
  finally
    FreeMem(Buf);
  end;
end;

function FileVersionStr(const Path: String): String;
var
  Size: DWORD;
  Buf: Pointer;
  Fixed: Pointer;
  Len: UINT;
  FFI: TVSFixedFileInfo absolute Fixed;
begin
  Result := '';
  Size := GetFileVersionInfoSizeW(PWideChar(WideString(Path)), nil);
  if Size = 0 then Exit;
  GetMem(Buf, Size);
  try
    if not GetFileVersionInfoW(PWideChar(WideString(Path)), 0, Size, Buf) then Exit;
    if not VerQueryValueW(Buf, PWideChar(WideString('\')), Fixed, Len) then Exit;
    Result := Format('%d.%d.%d.%d', [FFI.dwFileVersionMS shr 16,
      FFI.dwFileVersionMS and $FFFF, FFI.dwFileVersionLS shr 16,
      FFI.dwFileVersionLS and $FFFF]);
  finally
    FreeMem(Buf);
  end;
end;

function WsPathFromActivePort(const Line1: String): String;
var S: String;
begin
  S := Trim(Line1);
  if S = '' then Exit('devtools/browser');
  if Copy(LowerCase(S), 1, 10) = 'devtools/' then Exit(S);
  if S[1] = '/' then
  begin
    while (Length(S) > 0) and (S[1] = '/') do Delete(S, 1, 1);
    Exit(S);
  end;
  Result := 'devtools/browser/' + S;
end;

function TryReadActivePort(const BrowserName: String;
  out Endpoint: TEndpoint): Boolean;
var
  UD, Path: String;
  Lines: TStringList;
  Port: Integer;
begin
  Result := False;
  UD := UserDataDirFor(BrowserName);
  if not DirectoryExists(UD) then Exit;
  Path := UD + '\DevToolsActivePort';
  if not FileExists(Path) then Exit;
  Lines := TStringList.Create;
  try
    try
      Lines.LoadFromFile(Path);
    except
      Exit;
    end;
    if Lines.Count = 0 then Exit;
    Port := StrToIntDef(Trim(Lines[0]), 0);
    if (Port < 1) or (Port > 65535) then Exit;
    Endpoint.BrowserName := BrowserName;
    Endpoint.UserDataDir := UD;
    Endpoint.Port := Port;
    if Lines.Count > 1 then
      Endpoint.WsPath := WsPathFromActivePort(Lines[1])
    else
      Endpoint.WsPath := 'devtools/browser';
    Endpoint.Found := True;
    Result := True;
  finally
    Lines.Free;
  end;
end;

function ProbePort(Port: Integer; out Endpoint: TEndpoint): Boolean;
var
  Body: String;
  Status: Integer;
  Root: TJSONData;
  WsUrl, PathOnly, BrowserProp: String;
  P: Integer;
begin
  Result := False;
  Endpoint.Found := False;
  Body := HttpGet('127.0.0.1', Port, '/json/version', 2000, Status);
  if (Status <> 200) or (Body = '') then Exit;
  try
    Root := ParseJSONText(RawByteString(Body));
  except
    Exit;
  end;
  try
    WsUrl := JS_Str(Root, 'webSocketDebuggerUrl', '');
    if WsUrl = '' then Exit;
    PathOnly := WsUrl;
    P := Pos('://', PathOnly);
    if P > 0 then
    begin
      PathOnly := Copy(PathOnly, P + 3, MaxInt);
      P := Pos('/', PathOnly);
      if P > 0 then PathOnly := Copy(PathOnly, P + 1, MaxInt) else PathOnly := '';
    end;
    while (Length(PathOnly) > 0) and (PathOnly[1] = '/') do Delete(PathOnly, 1, 1);
    BrowserProp := JS_Str(Root, 'Browser', '');
    if Copy(LowerCase(BrowserProp), 1, 3) = 'edg' then
      Endpoint.BrowserName := 'msedge'
    else
      Endpoint.BrowserName := 'chrome';
    Endpoint.UserDataDir := LocalAppDataDir;
    Endpoint.Port := Port;
    Endpoint.WsPath := PathOnly;
    Endpoint.Found := True;
    Result := True;
  finally
    Root.Free;
  end;
end;

function DiscoverEndpoint(const Order: TStringList;
  out Endpoint: TEndpoint): Boolean;
var
  I: Integer;
  Probe: TEndpoint;
begin
  Result := False;
  Endpoint.Found := False;
  for I := 0 to Order.Count - 1 do
    if TryReadActivePort(Order[I], Endpoint) then Exit(True);
  if ProbePort(9222, Probe) then
  begin
    Endpoint := Probe;
    if Order.IndexOf(Probe.BrowserName) < 0 then
      Endpoint.BrowserName := Order[0];
    Exit(True);
  end;
end;

function PreferredOrder(const Preferred: String): TStringList;
begin
  Result := TStringList.Create;
  if Preferred <> '' then
    Result.Add(Preferred)
  else
  begin
    Result.Add('chrome');
    Result.Add('msedge');
  end;
end;

function NotEnabledMessage(const Preferred: String;
  const Order: TStringList): String;
var
  ExePath, BrowserName: String;
  Major: Integer;
  Ver: String;
  Display: String;
begin
  if not FindBrowserExe(Order, ExePath, BrowserName) then
    Exit('no Chrome/Edge installation found (looked in Program Files and LocalAppData)');
  Major := FileMajorVersion(ExePath);
  Ver := FileVersionStr(ExePath);
  if Major >= 136 then
    Exit('remote debugging is not enabled on the default profile: open chrome://inspect/#remote-debugging in the browser, turn ''Allow remote debugging'' on, then retry');
  if BrowserName = 'chrome' then Display := 'Chrome' else Display := 'Edge';
  if Ver <> '' then Display := Display + ' ' + Ver;
  Result := 'remote debugging is not enabled on the default profile: run this tool with operation=enable (relaunches ' +
    Display + ' with --remote-debugging-port=9222); on Chrome 136+ enable it from chrome://inspect/#remote-debugging instead';
end;

{ ---------------- CDP client ---------------- }

constructor TCdpReaderThread.Create(C: TCdpClient);
begin
  inherited Create(True);
  { FreeOnTerminate stays False: TCdpClient.Destroy WaitFor+Free owns the
    thread lifetime (auto-free raced the destructor's WaitFor). }
  FClient := C;
  Start;
end;

procedure TCdpReaderThread.Execute;
begin
  FClient.ReaderLoop;
end;

constructor TCdpClient.Create;
begin
  inherited Create;
  FWs := TWsClient.Create;
  InitializeCriticalSection(FLock);
  FWaiters := TStringList.Create;
  FNextId := 1;
  FReader := TCdpReaderThread.Create(Self);
end;

destructor TCdpClient.Destroy;
begin
  Close;
  if FReader <> nil then
  begin
    try FReader.WaitFor; except end;
    FReader.Free;
    FReader := nil;
  end;
  DeleteCriticalSection(FLock);
  FWaiters.Free;
  FWs.Free;
  inherited Destroy;
end;

procedure TCdpClient.Close;
begin
  FClosed := True;
  try FWs.Close; except end;
end;

function TCdpClient.IsOpen: Boolean;
begin
  Result := FWs.IsOpen and not FClosed;
end;

procedure TCdpClient.ConnectTo(Port: Integer; const WsPath: String);
begin
  FWs.Connect('ws://127.0.0.1:' + IntToStr(Port) + '/' + WsPath);
end;

procedure TCdpClient.FailAll(const Msg: String);
var
  I: Integer;
  W: TCdpWaiter;
begin
  EnterCriticalSection(FLock);
  try
    for I := 0 to FWaiters.Count - 1 do
    begin
      W := TCdpWaiter(FWaiters.Objects[I]);
      if not W.Done then
      begin
        W.ErrorText := Msg;
        W.Done := True;
        SetEvent(W.Event);
      end;
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
end;


procedure TCdpClient.ReaderLoop;
var
  Msg: String;
  Root: TJSONData;
  Id: Int64;
  IdFound: Boolean;
  W: TCdpWaiter;
  I: Integer;
  ResData, ErrData: TJSONData;
begin
  { The reader thread starts in Create, before ConnectTo opens the socket.
    Wait for the connection (or destruction) instead of exiting at once. }
  while (not FClosed) and (not FWs.IsOpen) do
    Sleep(10);
  while FWs.IsOpen do
  begin
    if not FWs.ReceiveMessage(Msg) then Break;
    try
      Root := ParseJSONText(RawByteString(Msg));
    except
      Continue;
    end;
    try
      Id := JS_IntOrNil(Root, 'id', IdFound);
      if not IdFound then Continue;
      EnterCriticalSection(FLock);
      try
        W := nil;
        I := FWaiters.IndexOf(IntToStr(Id));
        if I < 0 then Continue;
        W := TCdpWaiter(FWaiters.Objects[I]);
        if W.Done then Continue;
        ErrData := JGet(Root, 'error');
        if ErrData <> nil then
        begin
          if ErrData is TJSONObject then
            W.ErrorText := 'CDP error: ' + JS_Str(ErrData, 'message', JsonSerialize(ErrData))
          else
            W.ErrorText := 'CDP error: ' + JsonSerialize(ErrData);
        end
        else
        begin
          ResData := JGet(Root, 'result');
          if ResData <> nil then
            W.Result := ResData.Clone
          else
            W.Result := TJSONObject.Create;
        end;
        W.Done := True;
        SetEvent(W.Event);
      finally
        LeaveCriticalSection(FLock);
      end;
    finally
      Root.Free;
    end;
  end;
  FailAll('CDP connection closed');
end;

function TCdpClient.Call(const Method: String; Params: TJSONData;
  const SessionId: String; TimeoutMs: Integer;
  out ResultData: TJSONData): Boolean;
var
  Req: TJSONObject;
  W: TCdpWaiter;
  Id: Integer;
  Res: DWORD;
  StartTick: Int64;
  Left: Integer;
begin
  ResultData := nil;
  Result := False;
  if not IsOpen then
    raise Exception.Create('CDP connection closed');
  EnterCriticalSection(FLock);
  try
    Id := FNextId;
    Inc(FNextId);
  finally
    LeaveCriticalSection(FLock);
  end;
  W := TCdpWaiter.Create;
  W.Id := Id;
  W.Event := CreateEvent(nil, True, False, nil);
  EnterCriticalSection(FLock);
  try
    FWaiters.AddObject(IntToStr(Id), W);
  finally
    LeaveCriticalSection(FLock);
  end;
  Req := TJSONObject.Create;
  try
    Req.Elements['id'] := TJSONInt64Number.Create(Id);
    Req.Elements['method'] := TJSONString.Create(Method);
    if Params <> nil then
      Req.Elements['params'] := Params.Clone
    else
      Req.Elements['params'] := TJSONObject.Create;
    if SessionId <> '' then
      Req.Elements['sessionId'] := TJSONString.Create(SessionId);
    FWs.SendText(JsonSerialize(Req));
  finally
    Req.Free;
  end;
  StartTick := Int64(GetTickCount64);
  repeat
    Res := WaitForSingleObject(W.Event, 100);
    if Res = WAIT_OBJECT_0 then Break;
    Left := TimeoutMs - Integer(Int64(GetTickCount64) - StartTick);
    if Left <= 0 then
    begin
      EnterCriticalSection(FLock);
      try
        FWaiters.Delete(FWaiters.IndexOf(IntToStr(Id)));
      finally
        LeaveCriticalSection(FLock);
      end;
      CloseHandle(W.Event);
      W.Free;
      if SessionId <> '' then
        raise Exception.Create('CDP ' + Method + ' timed out after ' +
          IntToStr(TimeoutMs) + 'ms (a pending ''Allow debugging?'' prompt blocks this tab)')
      else
        raise Exception.Create('CDP ' + Method + ' timed out after ' +
          IntToStr(TimeoutMs) + 'ms');
    end;
  until False;
  EnterCriticalSection(FLock);
  try
    FWaiters.Delete(FWaiters.IndexOf(IntToStr(Id)));
  finally
    LeaveCriticalSection(FLock);
  end;
  if W.ErrorText <> '' then
  begin
    CloseHandle(W.Event);
    W.Free;
    raise Exception.Create(W.ErrorText);
  end;
  ResultData := W.Result;
  W.Result := nil;
  CloseHandle(W.Event);
  W.Free;
  Result := True;
end;

procedure DisposePoolLocked;
begin
  if Pool = nil then Exit;
  Pool.Client.Free;
  Pool.Sessions.Free;
  Pool.Free;
  Pool := nil;
end;

function EndpointKey(const Ep: TEndpoint): String;
begin
  Result := Ep.WsPath + '|' + IntToStr(Ep.Port) + '|' + Ep.BrowserName;
end;

function GetPool(const Endpoint: TEndpoint): TPool;
var
  CandPaths: TStringList;
  I: Integer;
  Probe: TEndpoint;
  Client: TCdpClient;
  LastErr: String;
begin
  Result := nil;
  EnterCriticalSection(PoolLock);
  try
    if Pool <> nil then
    begin
      if (EndpointKey(Pool.Endpoint) = EndpointKey(Endpoint)) and
         Pool.Client.IsOpen and
         (Int64(GetTickCount64) - Pool.LastUsedTick < 30 * 60 * 1000) then
      begin
        Pool.LastUsedTick := Int64(GetTickCount64);
        Exit(Pool);
      end;
      DisposePoolLocked;
    end;
    CandPaths := TStringList.Create;
    try
      CandPaths.Add(Endpoint.WsPath);
      if ProbePort(Endpoint.Port, Probe) and (Probe.WsPath <> Endpoint.WsPath) then
        CandPaths.Add(Probe.WsPath);
      LastErr := '';
      for I := 0 to CandPaths.Count - 1 do
      begin
        Client := TCdpClient.Create;
        try
          Client.ConnectTo(Endpoint.Port, CandPaths[I]);
          Pool := TPool.Create;
          Pool.Endpoint := Endpoint;
          Pool.Endpoint.WsPath := CandPaths[I];
          Pool.Client := Client;
          Pool.Sessions := TStringList.Create;
          Pool.LastUsedTick := Int64(GetTickCount64);
          Exit(Pool);
        except
          on E: Exception do
          begin
            LastErr := E.Message;
            Client.Free;
          end;
        end;
      end;
      if LastErr <> '' then
        raise Exception.Create(LastErr);
      raise Exception.Create('could not connect to the browser DevTools endpoint');
    finally
      CandPaths.Free;
    end;
  finally
    LeaveCriticalSection(PoolLock);
  end;
end;

function GetTargets(P: TPool; out Tabs: TTabArray): Boolean;
var
  Res: TJSONData;
  Arr: TJSONArray;
  I: Integer;
  Item: TJSONData;
  Idx: Integer;
  AttachedV: TJSONData;
begin
  Result := False;
  SetLength(Tabs, 0);
  if not P.Client.Call('Target.getTargets', nil, '', 30000, Res) then Exit;
  try
    Arr := JArr(Res, 'targetInfos');
    if Arr = nil then Exit;
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr[I];
      if JS_Str(Item, 'type', '') <> 'page' then Continue;
      Idx := Length(Tabs);
      SetLength(Tabs, Idx + 1);
      Tabs[Idx].TargetId := JS_Str(Item, 'targetId', '');
      Tabs[Idx].Title := JS_Str(Item, 'title', '');
      Tabs[Idx].Url := JS_Str(Item, 'url', '');
      AttachedV := JGet(Item, 'attached');
      Tabs[Idx].Attached := (AttachedV <> nil) and
        (AttachedV.JSONType = jtBoolean) and AttachedV.AsBoolean;
    end;
    Result := True;
  finally
    Res.Free;
  end;
end;

function PickTarget(P: TPool; const TargetPrefix: String;
  out TargetId: String): Boolean;
var
  Tabs: TTabArray;
  I: Integer;
  Url: String;
begin
  Result := False;
  TargetId := '';
  if not GetTargets(P, Tabs) then Exit;
  if TargetPrefix <> '' then
  begin
    for I := 0 to High(Tabs) do
      if Copy(Tabs[I].TargetId, 1, Length(TargetPrefix)) = TargetPrefix then
      begin
        TargetId := Tabs[I].TargetId;
        Exit(True);
      end;
    raise Exception.Create('no page tab with target id ' + TargetPrefix + ' (see the tabs op)');
  end;
  for I := 0 to High(Tabs) do
  begin
    Url := Tabs[I].Url;
    if UrlStartsWithScheme(Url) then
    begin
      TargetId := Tabs[I].TargetId;
      Exit(True);
    end;
  end;
  if Length(Tabs) > 0 then
  begin
    TargetId := Tabs[0].TargetId;
    Exit(True);
  end;
  raise Exception.Create('the browser has no open tabs');
end;

function UrlStartsWithScheme(const Url: String): Boolean;
const
  Schemes: array[0..5] of String = ('http:', 'https:', 'file:', 'about:', 'chrome:', 'edge:');
  // devtools: also allowed in the C# regex; handled by extra check below
var
  I: Integer;
  L: String;
begin
  L := Url;
  for I := 0 to High(Schemes) do
    if Copy(L, 1, Length(Schemes[I])) = Schemes[I] then Exit(True);
  Result := Copy(L, 1, 10) = 'devtools:';
end;

function AttachTarget(P: TPool; const TargetId: String;
  AttachTimeoutMs: Integer): String;
var
  Params: TJSONObject;
  Res: TJSONData;
  SessionId: String;
begin
  EnterCriticalSection(PoolLock);
  try
    if P.Sessions.IndexOfName(TargetId) >= 0 then
      Exit(P.Sessions.Values[TargetId]);
  finally
    LeaveCriticalSection(PoolLock);
  end;
  Params := TJSONObject.Create;
  Params.Elements['targetId'] := TJSONString.Create(TargetId);
  Params.Elements['flatten'] := TJSONBoolean.Create(True);
  try
    if not P.Client.Call('Target.attachToTarget', Params, '', AttachTimeoutMs, Res) then
      raise Exception.Create('attach returned no sessionId');
  finally
    Params.Free;
  end;
  try
    SessionId := JS_Str(Res, 'sessionId', '');
    if SessionId = '' then
      raise Exception.Create('attach returned no sessionId');
  finally
    Res.Free;
  end;
  P.Client.Call('Page.enable', nil, SessionId, 30000, Res);
  Res.Free;
  P.Client.Call('Runtime.enable', nil, SessionId, 30000, Res);
  Res.Free;
  EnterCriticalSection(PoolLock);
  try
    P.Sessions.Values[TargetId] := SessionId;
  finally
    LeaveCriticalSection(PoolLock);
  end;
  Result := SessionId;
end;

function EvalJson(P: TPool; const SessionId, Expr: String;
  out Value: TJSONData): Boolean;
var
  Params: TJSONObject;
  Res, Inner, Exc: TJSONData;
  Desc, Txt: String;
begin
  Result := False;
  Value := nil;
  Params := TJSONObject.Create;
  Params.Elements['expression'] := TJSONString.Create(Expr);
  Params.Elements['returnByValue'] := TJSONBoolean.Create(True);
  Params.Elements['awaitPromise'] := TJSONBoolean.Create(True);
  try
    if not P.Client.Call('Runtime.evaluate', Params, SessionId, 30000, Res) then Exit;
  finally
    Params.Free;
  end;
  try
    Exc := JGet(Res, 'exceptionDetails');
    if Exc <> nil then
    begin
      Desc := JS_Str(Exc, 'text', '');
      Inner := JGet(Exc, 'exception');
      if Inner <> nil then
      begin
        Txt := JS_Str(Inner, 'description', '');
        if Txt <> '' then Desc := Txt;
      end;
      if Desc = '' then Desc := 'page eval failed';
      raise Exception.Create('page eval failed: ' + Desc);
    end;
    Inner := JGet(Res, 'result');
    if Inner <> nil then
    begin
      if JGet(Inner, 'value') <> nil then
        Value := JGet(Inner, 'value').Clone
      else
        Value := Inner.Clone;
    end
    else
      Value := Res.Clone;
    Result := True;
  finally
    Res.Free;
  end;
end;

function EvalString(P: TPool; const SessionId, Expr: String): String;
var
  V: TJSONData;
begin
  Result := '';
  if EvalJson(P, SessionId, Expr, V) then
  begin
    if V.JSONType = jtString then
      Result := V.AsString
    else
      Result := JsonSerialize(V);
    V.Free;
  end;
end;

function IsRetryableDrop(const Msg: String): Boolean;
var L: String;
begin
  L := LowerCase(Msg);
  Result := (Pos('connection closed', L) > 0) or
    (Pos('closed unexpectedly', L) > 0) or (Pos('ready state', L) > 0);
end;

function IsRetryableSession(const Msg: String): Boolean;
var L: String;
begin
  L := LowerCase(Msg);
  Result := (Pos('no session', L) > 0) or
    (Pos('session with given id', L) > 0) or
    (Pos('cannot find context', L) > 0) or
    (Pos('target closed', L) > 0) or
    (Pos('detached', L) > 0) or
    (Pos('no target with id', L) > 0);
end;


function DropPool: Boolean;
begin
  EnterCriticalSection(PoolLock);
  try
    DisposePoolLocked;
  finally
    LeaveCriticalSection(PoolLock);
  end;
  Result := True;
end;

procedure ClearSessions;
begin
  EnterCriticalSection(PoolLock);
  try
    if Pool <> nil then Pool.Sessions.Clear;
  finally
    LeaveCriticalSection(PoolLock);
  end;
end;

function Utf16LenB(const S: String): Integer;
var W: WideString;
begin
  W := AcpToWide(S);
  Result := Length(W);
end;

function TruncateUtf16(const S: String; MaxChars: Integer;
  out Truncated: Boolean): String;
var
  W: WideString;
begin
  W := AcpToWide(S);
  Truncated := Length(W) > MaxChars;
  if Truncated then
    Result := WideToAcp(Copy(W, 1, MaxChars))
  else
    Result := S;
end;

function ProcessExistsByImage(const ImageName: String): Boolean;
var
  Snap: THandle;
  PE: TProcessEntry32W;
  Found: Boolean;
begin
  Result := False;
  Snap := CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if Snap = INVALID_HANDLE_VALUE then Exit;
  Found := False;
  FillChar(PE, SizeOf(PE), 0);
  PE.dwSize := SizeOf(PE);
  if Process32FirstW(Snap, PE) then
  repeat
    if LowerCase(WideToAcp(WideString(PE.szExeFile))) = LowerCase(ImageName) then
    begin
      Found := True;
      Break;
    end;
  until not Process32NextW(Snap, PE);
  CloseHandle(Snap);
  Result := Found;
end;

function RunTaskkill(const ImageName: String; Force: Boolean): Boolean;
var
  ExitCode: Integer;
  Cmd: WideString;
begin
  Cmd := 'taskkill /IM ' + WideString(ImageName) + ' /T';
  if Force then Cmd := Cmd + ' /F';
  Result := SpawnWait(Cmd, 5000, ExitCode) and (ExitCode = 0);
end;

{ ---------------- operations ---------------- }

function OpState(const Endpoint: TEndpoint; const TargetPrefix: String;
  out Meta: TJSONObject): Boolean;
var
  P: TPool;
  TargetId, SessionId: String;
  Attempt: Integer;
  LastErr: String;
  V: TJSONData;
  Parsed: TJSONData;
  Ready: TJSONData;
begin
  Meta := nil;
  LastErr := '';
  for Attempt := 1 to 3 do
  begin
    try
      P := GetPool(Endpoint);
      if not PickTarget(P, TargetPrefix, TargetId) then
        raise Exception.Create('the browser has no open tabs');
      SessionId := AttachTarget(P, TargetId, 120000);
      V := nil;
      if not EvalJson(P, SessionId,
        '({url:location.href,page_title:document.title,ready:document.readyState,text_head:((document.body&&document.body.innerText)||'''').slice(0,600)})',
        V) then
        raise Exception.Create('page eval failed');
      try
        Parsed := GetJSON(V.AsString);
      finally
        V.Free;
      end;
      try
        Meta := TJSONObject.Create;
        Meta.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
        Meta.Elements['target_id'] := TJSONString.Create(TargetId);
        Meta.Elements['url'] := TJSONString.Create(JS_Str(Parsed, 'url', ''));
        Meta.Elements['page_title'] :=
          TJSONString.Create(JS_Str(Parsed, 'page_title', ''));
        Ready := JGet(Parsed, 'ready');
        if Ready <> nil then
          Meta.Elements['ready'] := Ready.Clone
        else
          Meta.Elements['ready'] := TJSONNull.Create;
        Meta.Elements['text_head'] :=
          TJSONString.Create(JS_Str(Parsed, 'text_head', ''));
        Exit(True);
      finally
        Parsed.Free;
      end;
    except
      on E: Exception do
      begin
        LastErr := E.Message;
        if IsRetryableDrop(E.Message) then DropPool
        else if IsRetryableSession(E.Message) then ClearSessions
        else raise;
      end;
    end;
  end;
  raise Exception.Create(IfThenStrB(LastErr <> '', LastErr, 'browser operation failed'));
end;

function IfThenStrB(C: Boolean; const A, B: String): String;
begin
  if C then Result := A else Result := B;
end;

{ ---------------- tab operations (plain function pointers) ---------------- }

type
  TTabFn = function(P: TPool; const SessionId, TargetId: String;
    out Meta: TJSONObject): Boolean;

var
  GBrowserLock: TRTLCriticalSection;
  GOpUrl: String;
  GOpMatch: String;
  GOpQuery: String;
  GOpNth: Integer;
  GOpMaxChars: Integer;
  GJobCtx: TJobContext;

procedure CheckCancelled;
begin
  if GJobCtx <> nil then
  begin
    if GJobCtx.IsCancelled then raise Exception.Create('cancelled');
    if GJobCtx.IsTimedOut then raise Exception.Create('cancelled');
  end;
end;

function RunWithTab(const Endpoint: TEndpoint; const TargetPrefix: String;
  Fn: TTabFn; out Meta: TJSONObject): Boolean;
var
  P: TPool;
  TargetId, SessionId, LastErr: String;
  Attempt: Integer;
begin
  Meta := nil;
  LastErr := '';
  for Attempt := 1 to 3 do
  begin
    try
      P := GetPool(Endpoint);
      if not PickTarget(P, TargetPrefix, TargetId) then
        raise Exception.Create('the browser has no open tabs');
      SessionId := AttachTarget(P, TargetId, 120000);
      if Fn(P, SessionId, TargetId, Meta) then Exit(True);
    except
      on E: Exception do
      begin
        LastErr := E.Message;
        if IsRetryableDrop(E.Message) then DropPool
        else if IsRetryableSession(E.Message) then ClearSessions
        else raise;
      end;
    end;
  end;
  raise Exception.Create(IfThenStrB(LastErr <> '', LastErr, 'browser operation failed'));
end;

function StateFn(P: TPool; const SessionId, TargetId: String;
  out Meta: TJSONObject): Boolean;
var
  V, Parsed, Ready: TJSONData;
begin
  Meta := nil;
  V := nil;
  if not EvalJson(P, SessionId,
    '({url:location.href,page_title:document.title,ready:document.readyState,text_head:((document.body&&document.body.innerText)||'''').slice(0,600)})',
    V) then
    raise Exception.Create('page eval failed');
  if V.JSONType = jtString then
  begin
    Parsed := GetJSON(V.AsString);
    V.Free;
  end
  else
    Parsed := V;
  try
    Meta := TJSONObject.Create;
    Meta.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
    Meta.Elements['target_id'] := TJSONString.Create(TargetId);
    Meta.Elements['url'] := TJSONString.Create(JS_Str(Parsed, 'url', ''));
    Meta.Elements['page_title'] :=
      TJSONString.Create(JS_Str(Parsed, 'page_title', ''));
    Ready := JGet(Parsed, 'ready');
    if Ready <> nil then
      Meta.Elements['ready'] := Ready.Clone
    else
      Meta.Elements['ready'] := TJSONNull.Create;
    Meta.Elements['text_head'] :=
      TJSONString.Create(JS_Str(Parsed, 'text_head', ''));
    Result := True;
  finally
    Parsed.Free;
  end;
end;

function NavigateFn(P: TPool; const SessionId, TargetId: String;
  out Meta: TJSONObject): Boolean;
var
  Params: TJSONObject;
  Res: TJSONData;
  ErrText, Href, LastHref: String;
  I: Integer;
begin
  Meta := nil;
  Params := TJSONObject.Create;
  Params.Elements['url'] := TJSONString.Create(GOpUrl);
  try
    if not P.Client.Call('Page.navigate', Params, SessionId, 30000, Res) then
      raise Exception.Create('navigate failed');
  finally
    Params.Free;
  end;
  try
    ErrText := JS_Str(Res, 'errorText', '');
    if ErrText <> '' then
      raise Exception.Create('navigate failed: ' + ErrText);
  finally
    Res.Free;
  end;
  LastHref := GOpUrl;
  for I := 1 to 24 do
  begin
    CheckCancelled;
    Href := EvalString(P, SessionId, 'location.href');
    if (Href <> '') and (Href <> 'about:blank') then
    begin
      LastHref := Href;
      if (I > 1) and ((Copy(LowerCase(Href), 1, 7) = 'http://') or
         (Copy(LowerCase(Href), 1, 8) = 'https://')) then Break;
    end;
    Sleep(500);
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
  Meta.Elements['target_id'] := TJSONString.Create(TargetId);
  Meta.Elements['navigated'] := TJSONBoolean.Create(True);
  Meta.Elements['url'] := TJSONString.Create(LastHref);
  Result := True;
end;

function TextFn(P: TPool; const SessionId, TargetId: String;
  out Meta: TJSONObject): Boolean;
var
  V, Parsed: TJSONData;
  FullText, TruncText: String;
  Truncated: Boolean;
begin
  Meta := nil;
  V := nil;
  if not EvalJson(P, SessionId,
    '({url:location.href,title:document.title,text:((document.body&&document.body.innerText)||'''')})',
    V) then
    raise Exception.Create('page eval failed');
  if V.JSONType = jtString then
  begin
    Parsed := GetJSON(V.AsString);
    V.Free;
  end
  else
    Parsed := V;
  try
    FullText := JS_Str(Parsed, 'text', '');
;
    TruncText := TruncateUtf16(FullText, GOpMaxChars, Truncated);
    Meta := TJSONObject.Create;
    Meta.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
    Meta.Elements['target_id'] := TJSONString.Create(TargetId);
    Meta.Elements['url'] := TJSONString.Create(JS_Str(Parsed, 'url', ''));
    Meta.Elements['title'] := TJSONString.Create(JS_Str(Parsed, 'title', ''));
    Meta.Elements['text'] := TJSONString.Create(TruncText);
    Meta.Elements['truncated'] := TJSONBoolean.Create(Truncated);
    Result := True;
  finally
    Parsed.Free;
  end;
end;

const
  ClickJsTemplate =
    '(() => {' + #10 +
    '  const match = %s.toLowerCase();' + #10 +
    '  const els = Array.from(document.querySelectorAll("a,button,[role=button],[onclick],input[type=button],input[type=submit],summary,label"));' + #10 +
    '  const norm = (s) => (s || "").replace(/\s+/g, " ").trim();' + #10 +
    '  const hits = els.filter(e => !e.disabled && (norm(e.innerText || e.textContent).toLowerCase().includes(match) || norm(e.getAttribute("aria-label")).toLowerCase().includes(match) || norm(e.getAttribute("title")).toLowerCase().includes(match)));' + #10 +
    '  if (hits.length === 0) return JSON.stringify({ error: "no enabled link or button contains " + JSON.stringify(match), total: els.length });' + #10 +
    '  const el = hits[%d];' + #10 +
    '  if (!el) return JSON.stringify({ error: "nth %d out of range (" + hits.length + " matches)" });' + #10 +
    '  el.scrollIntoView({ block: "center" });' + #10 +
    '  const r = el.getBoundingClientRect();' + #10 +
    '  el.click();' + #10 +
    '  return JSON.stringify({ clicked: { x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2), w: Math.round(r.width), h: Math.round(r.height) }, tag: el.tagName.toLowerCase(), text: norm(el.innerText || el.textContent).slice(0, 100), matches: hits.length });' + #10 +
    '})()';

function ClickFn(P: TPool; const SessionId, TargetId: String;
  out Meta: TJSONObject): Boolean;
var
  Expr, ResultStr: String;
  Parsed, Clicked: TJSONData;
  ErrS: String;
  CO: TJSONObject;
begin
  Meta := nil;
  Expr := SysUtils.Format(ClickJsTemplate,
    ['"' + JsonEscapeUtf8(GOpMatch) + '"', GOpNth, GOpNth]);
  ResultStr := EvalString(P, SessionId, Expr);
  try
    Parsed := GetJSON(ResultStr);
  except
    raise Exception.Create('page eval failed');
  end;
  try
    ErrS := JS_Str(Parsed, 'error', '');
    if ErrS <> '' then raise Exception.Create(ErrS);
    Clicked := JGet(Parsed, 'clicked');
    Meta := TJSONObject.Create;
    Meta.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
    Meta.Elements['target_id'] := TJSONString.Create(TargetId);
    if Clicked <> nil then
    begin
      CO := TJSONObject.Create;
      CO.Elements['x'] := TJSONInt64Number.Create(JS_Int(Clicked, 'x', 0));
      CO.Elements['y'] := TJSONInt64Number.Create(JS_Int(Clicked, 'y', 0));
      CO.Elements['w'] := TJSONInt64Number.Create(JS_Int(Clicked, 'w', 0));
      CO.Elements['h'] := TJSONInt64Number.Create(JS_Int(Clicked, 'h', 0));
      Meta.Elements['clicked'] := CO;
    end;
    Meta.Elements['tag'] := TJSONString.Create(JS_Str(Parsed, 'tag', ''));
    Meta.Elements['text'] := TJSONString.Create(JS_Str(Parsed, 'text', ''));
    Meta.Elements['matches'] :=
      TJSONInt64Number.Create(JS_Int(Parsed, 'matches', 0));
    Meta.Elements['via'] := TJSONString.Create('dom');
    Result := True;
  finally
    Parsed.Free;
  end;
end;

const
  SearchFindJs =
    '(() => {' + #10 +
    '  const cands = Array.from(document.querySelectorAll("input[type=search],input[name=q],input[name=search_query],input[type=text],input:not([type])"));' + #10 +
    '  const vis = cands.filter(e => e.offsetParent !== null && !e.disabled && !e.readOnly);' + #10 +
    '  const el = vis[0];' + #10 +
    '  if (!el) return JSON.stringify({ error: "no visible search input on this page" });' + #10 +
    '  el.scrollIntoView({ block: "center" });' + #10 +
    '  el.focus();' + #10 +
    '  if (el.select) el.select();' + #10 +
    '  const r = el.getBoundingClientRect();' + #10 +
    '  return JSON.stringify({ ok: true, name: el.name || "", x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2), w: Math.round(r.width), h: Math.round(r.height) });' + #10 +
    '})()';

const
  SearchSubmitJs =
    '(() => {' + #10 +
    '  const el = document.activeElement;' + #10 +
    '  if (!el) return "no-focus";' + #10 +
    '  for (const type of ["keydown","keypress","keyup"]) el.dispatchEvent(new KeyboardEvent(type, { key: "Enter", code: "Enter", keyCode: 13, which: 13, bubbles: true }));' + #10 +
    '  return "keydown";' + #10 +
    '})()';

function SearchFn(P: TPool; const SessionId, TargetId: String;
  out Meta: TJSONObject): Boolean;
var
  FindStr, ErrS, InputName, Submitted, Href, LastHref: String;
  Parsed: TJSONData;
  W: WideString;
  I: Integer;
  ChLit, Expr: String;
begin
  Meta := nil;
  FindStr := EvalString(P, SessionId, SearchFindJs);
  try
    Parsed := GetJSON(FindStr);
  except
    raise Exception.Create('page eval failed');
  end;
  try
    ErrS := JS_Str(Parsed, 'error', '');
    if ErrS <> '' then raise Exception.Create(ErrS);
    InputName := JS_Str(Parsed, 'name', '');
  finally
    Parsed.Free;
  end;
  W := AcpToWide(GOpQuery);
  for I := 1 to Length(W) do
  begin
    CheckCancelled;
    ChLit := '"' + JsonEscapeUtf8(WideToAcp(W[I])) + '"';
    Expr := '(() => { const el = document.activeElement; if (!el) return ''no-focus''; el.value += ' +
      ChLit + '; el.dispatchEvent(new Event(''input'', {bubbles:true})); return el.value; })()';
    EvalString(P, SessionId, Expr);
    Sleep(120);
  end;
  Submitted := EvalString(P, SessionId, SearchSubmitJs);
  LastHref := '';
  for I := 1 to 24 do
  begin
    CheckCancelled;
    Href := EvalString(P, SessionId, 'location.href');
    if Href <> '' then LastHref := Href;
    if Pos('search', LowerCase(Href)) > 0 then Break;
    Sleep(500);
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
  Meta.Elements['target_id'] := TJSONString.Create(TargetId);
  Meta.Elements['query'] := TJSONString.Create(GOpQuery);
  Meta.Elements['typed'] := TJSONInt64Number.Create(Utf16LenB(GOpQuery));
  Meta.Elements['submitted'] := TJSONString.Create(Submitted);
  Meta.Elements['input_name'] := TJSONString.Create(InputName);
  Meta.Elements['url'] := TJSONString.Create(LastHref);
  Result := True;
end;

function OpTabsFn(const Endpoint: TEndpoint): TJSONObject;
var
  P: TPool;
  Tabs: TTabArray;
  I: Integer;
  Arr: TJSONArray;
  E: TJSONObject;
begin
  Result := nil;
  P := GetPool(Endpoint);
  if not GetTargets(P, Tabs) then
    raise Exception.Create('CDP connection closed');
  Arr := TJSONArray.Create;
  for I := 0 to High(Tabs) do
  begin
    E := TJSONObject.Create;
    E.Elements['target_id'] := TJSONString.Create(Tabs[I].TargetId);
    if Tabs[I].Title <> '' then
      E.Elements['title'] := TJSONString.Create(Tabs[I].Title);
    if Tabs[I].Url <> '' then
      E.Elements['url'] := TJSONString.Create(Tabs[I].Url);
    E.Elements['attached'] := TJSONBoolean.Create(Tabs[I].Attached);
    Arr.Add(E);
  end;
  Result := TJSONObject.Create;
  Result.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
  Result.Elements['tab_count'] := TJSONInt64Number.Create(Length(Tabs));
  Result.Elements['tabs'] := Arr;
end;

function OpOpenFn(const Endpoint: TEndpoint; const Url: String): TJSONObject;
var
  P: TPool;
  Params: TJSONObject;
  Res: TJSONData;
  TargetId: String;
  Prompt: Boolean;
begin
  Result := nil;
  P := GetPool(Endpoint);
  Params := TJSONObject.Create;
  Params.Elements['url'] := TJSONString.Create(Url);
  try
    if not P.Client.Call('Target.createTarget', Params, '', 30000, Res) then
      raise Exception.Create('createTarget returned no targetId');
  finally
    Params.Free;
  end;
  try
    TargetId := JS_Str(Res, 'targetId', '');
  finally
    Res.Free;
  end;
  if TargetId = '' then
    raise Exception.Create('createTarget returned no targetId');
  Prompt := False;
  try
    AttachTarget(P, TargetId, 20000);
  except
    Prompt := True;
  end;
  Result := TJSONObject.Create;
  Result.Elements['browser'] := TJSONString.Create(P.Endpoint.BrowserName);
  Result.Elements['target_id'] := TJSONString.Create(TargetId);
  Result.Elements['url'] := TJSONString.Create(Url);
  Result.Elements['first_access_prompt'] := TJSONBoolean.Create(Prompt);
  if Prompt then
    Result.Elements['hint'] := TJSONString.Create(
      'Chrome is asking ''Allow debugging?'' on the new tab; accept it, then call again');
end;

procedure WaitProcessGone(const ImageName: String; MaxMs: Integer);
var
  StartTick: Int64;
begin
  StartTick := Int64(GetTickCount64);
  while Int64(GetTickCount64) - StartTick < MaxMs do
  begin
    if not ProcessExistsByImage(ImageName) then Exit;
    Sleep(250);
  end;
end;

function OpEnableFn(Params: TJSONData; const Preferred: String): TJSONObject;
var
  Order: TStringList;
  Port: Integer;
  Ep: TEndpoint;
  ExePath, BrowserName, ImageName, VerStr, Display: String;
  Major: Integer;
  Deadline: Int64;
begin
  Result := nil;
  if not JS_BoolTrue(Params, 'confirm') then
    raise Exception.Create('enable requires confirm=1 (it closes and relaunches the browser)');
  Port := Integer(JS_Int(Params, 'port', 9222));
  if (Port < 1024) or (Port > 65535) then
    raise Exception.Create('port must be between 1024 and 65535');
  Order := PreferredOrder(Preferred);
  try
    if DiscoverEndpoint(Order, Ep) then
    begin
      Result := TJSONObject.Create;
      Result.Elements['browser'] := TJSONString.Create(Ep.BrowserName);
      Result.Elements['status'] := TJSONString.Create('already-enabled');
      Result.Elements['port'] := TJSONInt64Number.Create(Ep.Port);
      Result.Elements['ws_path'] := TJSONString.Create(Ep.WsPath);
      Exit;
    end;
    if not FindBrowserExe(Order, ExePath, BrowserName) then
      raise Exception.Create('no Chrome/Edge installation found (looked in Program Files and LocalAppData)');
    Major := FileMajorVersion(ExePath);
    VerStr := FileVersionStr(ExePath);
    if Major >= 136 then
    begin
      if BrowserName = 'chrome' then Display := 'Chrome' else Display := 'Edge';
      raise Exception.Create(Display + ' ' + VerStr +
        ' ignores --remote-debugging-port on the default profile: open chrome://inspect/#remote-debugging in the browser, turn ''Allow remote debugging'' on, then retry');
    end;
    ImageName := ExtractFileName(ExePath);
    RunTaskkill(ImageName, False);
    WaitProcessGone(ImageName, 5000);
    Sleep(3000);
    if ProcessExistsByImage(ImageName) then
    begin
      RunTaskkill(ImageName, True);
      WaitProcessGone(ImageName, 5000);
      Sleep(1200);
    end;
    if not CreateDetached('"' + WideString(ExePath) +
        '" --remote-debugging-port=' + WideString(IntToStr(Port))) then
      raise Exception.Create('could not relaunch ' + ImageName + ': CreateProcess failed');
    Deadline := Int64(GetTickCount64) + 25000;
    while Int64(GetTickCount64) < Deadline do
    begin
      if DiscoverEndpoint(Order, Ep) then
      begin
        Result := TJSONObject.Create;
        Result.Elements['browser'] := TJSONString.Create(Ep.BrowserName);
        Result.Elements['status'] := TJSONString.Create('enabled');
        Result.Elements['port'] := TJSONInt64Number.Create(Ep.Port);
        Result.Elements['ws_path'] := TJSONString.Create(Ep.WsPath);
        if VerStr <> '' then
          Result.Elements['version'] := TJSONString.Create(VerStr);
        Result.Elements['note'] := TJSONString.Create(
          'the browser was relaunched with the DevTools port; tabs return with the session restore');
        Exit;
      end;
      if ProbePort(Port, Ep) then
      begin
        Ep.UserDataDir := UserDataDirFor(Ep.BrowserName);
        Result := TJSONObject.Create;
        Result.Elements['browser'] := TJSONString.Create(Ep.BrowserName);
        Result.Elements['status'] := TJSONString.Create('enabled');
        Result.Elements['port'] := TJSONInt64Number.Create(Ep.Port);
        Result.Elements['ws_path'] := TJSONString.Create(Ep.WsPath);
        if VerStr <> '' then
          Result.Elements['version'] := TJSONString.Create(VerStr);
        Result.Elements['note'] := TJSONString.Create(
          'the browser was relaunched with the DevTools port; tabs return with the session restore');
        Exit;
      end;
      Sleep(700);
    end;
    raise Exception.Create('the browser was relaunched but the DevTools port did not open within 25s (check for a dialog or an error on the machine; ' +
      ImageName + ' ' + VerStr + ')');
  finally
    Order.Free;
  end;
end;

procedure BrowserJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Operation, Preferred, TargetPrefix, Url: String;
  FoundOp: Boolean;
  Order: TStringList;
  Endpoint: TEndpoint;
  Meta: TJSONObject;
begin
  EnterCriticalSection(GBrowserLock);
  try
   try
    GJobCtx := Ctx;
    Operation := JS_StrOrNil(Params, 'operation', FoundOp);
    if not FoundOp then
    begin
      Outc := OutcomeFail('invalid browser params: operation: Required');
      Exit;
    end;
    Preferred := JS_Str(Params, 'browser', '');
    Order := PreferredOrder(Preferred);
    try
      TargetPrefix := JS_Str(Params, 'target_id', '');
      if Operation = 'enable' then
      begin
        Meta := OpEnableFn(Params, Preferred);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'tabs' then
      begin
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        Meta := OpTabsFn(Endpoint);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'open' then
      begin
        Url := JS_StrOrNil(Params, 'url', FoundOp);
        if not FoundOp then
          raise Exception.Create('open requires ''url''');
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        Meta := OpOpenFn(Endpoint, Url);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'state' then
      begin
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        RunWithTab(Endpoint, TargetPrefix, @StateFn, Meta);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'navigate' then
      begin
        GOpUrl := JS_StrOrNil(Params, 'url', FoundOp);
        if not FoundOp then
          raise Exception.Create('navigate requires ''url''');
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        RunWithTab(Endpoint, TargetPrefix, @NavigateFn, Meta);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'text' then
      begin
        GOpMaxChars := Integer(JS_Int(Params, 'max_chars', 8000));
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        RunWithTab(Endpoint, TargetPrefix, @TextFn, Meta);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'click' then
      begin
        GOpMatch := JS_StrOrNil(Params, 'match', FoundOp);
        if not FoundOp then
          raise Exception.Create('click requires ''match''');
        GOpNth := Integer(JS_Int(Params, 'nth', 0));
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        RunWithTab(Endpoint, TargetPrefix, @ClickFn, Meta);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      if Operation = 'search' then
      begin
        GOpQuery := JS_StrOrNil(Params, 'match', FoundOp);
        if not FoundOp then
          GOpQuery := JS_StrOrNil(Params, 'query', FoundOp);
        if not FoundOp then
          raise Exception.Create('search requires ''match''');
        if not DiscoverEndpoint(Order, Endpoint) then
          raise Exception.Create(NotEnabledMessage(Preferred, Order));
        RunWithTab(Endpoint, TargetPrefix, @SearchFn, Meta);
        Outc := OutcomeOk(Meta);
        Exit;
      end;
      raise Exception.Create('unknown browser operation: ' + Operation);
    finally
      Order.Free;
    end;
   except
    on E: Exception do
    begin
      Outc := OutcomeFail(E.Message);
    end;
   end;
  finally
    GJobCtx := nil;
    LeaveCriticalSection(GBrowserLock);
  end;
end;


initialization
  InitializeCriticalSection(PoolLock);
  InitializeCriticalSection(GBrowserLock);
finalization
  EnterCriticalSection(PoolLock);
  try
    DisposePoolLocked;
  finally
    LeaveCriticalSection(PoolLock);
  end;
  DeleteCriticalSection(PoolLock);
  DeleteCriticalSection(GBrowserLock);
end.
