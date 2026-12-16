{$mode objfpc}{$H+}
{ Hub connection: hello/welcome handshake, heartbeat, job + stream
  dispatch, reconnect with backoff. Mirrors AgentConnection.cs. The hello
  carries build:"pascal" so the hub answers with the pascal* OTA fields
  (handled by uAutoUpdate), never the .NET ones. }
unit uConn;

interface

uses
  SysUtils, Classes, Windows, fpjson, uWs, uJobs;

type
  TNotifyStringEvent = procedure(const S: String);
  TNotifySenderProc = procedure(Sender: TObject);

  TStreamMgr = class
  public
    procedure Start(const StreamId, Source: String; Fps, Quality, MaxWidth: Integer;
      const DeviceSel: String); virtual; abstract;
    procedure Stop(const StreamId: String); virtual; abstract;
    procedure StopAll; virtual; abstract;
  end;

  TAgentConnection = class;

  THeartbeatThread = class(TThread)
  private
    FConn: TAgentConnection;
    FInterval: Integer;
  public
    constructor Create(Conn: TAgentConnection; IntervalMs: Integer);
    procedure Execute; override;
  end;

  TAgentConnection = class
  private
    FJobs: TJobManager;
    FStreams: TStreamMgr;
    FWs: TWsClient;
    FStopping: Boolean;
    FReconnectRequested: Boolean;
    FPaused: Boolean;
    FAgentId: String;
    FHadWelcome: Boolean;
    FHeartbeatThread: TThread;
    FSendLock: TRTLCriticalSection;
    procedure SendObject(Obj: TJSONData);
    procedure HeartbeatOnce(Sender: TObject);
    procedure StartHeartbeat(IntervalMs: Integer);
    procedure StopHeartbeat;
    procedure Dispatch(const Raw: String);
    function ConnectOnce: Boolean;
  public
    OnWelcome: TNotifyStringEvent;
    OnFatal: TNotifyStringEvent;
    OnPausedChanged: TNotifySenderProc;
    { Fired on welcome and on disconnect so the tray tooltip can follow
      the real connection state instead of freezing at startup time. }
    OnConnectionChanged: TNotifySenderProc;
    constructor Create(Jobs: TJobManager; Streams: TStreamMgr);
    destructor Destroy; override;
    procedure Run;
    procedure Stop;
    procedure SetPaused(Value: Boolean);
    procedure SetStreams(S: TStreamMgr);
    procedure ReconnectNow;
    procedure SendJsonString(const S: RawByteString);
    function Connected: Boolean;
    function IsPaused: Boolean;
    function AgentId: String;
  end;

implementation

uses
  uLog, uSettings, uJx, jsonparser, uAutoUpdate, uAdmin;

{$I uVersion.inc}

constructor THeartbeatThread.Create(Conn: TAgentConnection; IntervalMs: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FConn := Conn;
  FInterval := IntervalMs;
  Start;
end;

procedure THeartbeatThread.Execute;
begin
  while not Terminated do
  begin
    Sleep(FInterval);
    if Terminated then Break;
    try
      FConn.HeartbeatOnce(Self);
    except
      on E: Exception do
        LogDebug('heartbeat send failed', '{"error":"' + JsonEscape(E.Message) + '"}');
    end;
  end;
end;

constructor TAgentConnection.Create(Jobs: TJobManager; Streams: TStreamMgr);
begin
  inherited Create;
  FJobs := Jobs;
  FStreams := Streams;
  FWs := TWsClient.Create;
  InitializeCriticalSection(FSendLock);
  FPaused := Settings.Paused;
  FAgentId := Settings.AgentId;
end;

destructor TAgentConnection.Destroy;
begin
  StopHeartbeat;
  FWs.Free;
  DeleteCriticalSection(FSendLock);
  inherited Destroy;
end;

function TAgentConnection.AgentId: String;
begin
  Result := FAgentId;
end;

function TAgentConnection.Connected: Boolean;
begin
  Result := FWs.IsOpen and FHadWelcome;
end;

function TAgentConnection.IsPaused: Boolean;
begin
  Result := FPaused;
end;

procedure TAgentConnection.SendJsonString(const S: RawByteString);
begin
  EnterCriticalSection(FSendLock);
  try
    if not FWs.IsOpen then Exit;
    try
      FWs.SendText(S);
    except
      on E: Exception do LogDebug('send failed', '{"error":"' + JsonEscape(E.Message) + '"}');
    end;
  finally
    LeaveCriticalSection(FSendLock);
  end;
end;

procedure TAgentConnection.SendObject(Obj: TJSONData);
var S: RawByteString;
begin
  S := JsonSerialize(Obj);
  SendJsonString(S);
end;

procedure TAgentConnection.HeartbeatOnce(Sender: TObject);
var O: TJSONObject;
begin
  O := TJSONObject.Create;
  try
    O.Elements['type'] := TJSONString.Create('heartbeat');
    O.Elements['ts'] := TJSONInt64Number.Create(NowUtcMs);
    SendObject(O);
  finally
    O.Free;
  end;
end;

procedure TAgentConnection.StartHeartbeat(IntervalMs: Integer);
begin
  StopHeartbeat;
  if IntervalMs <= 0 then IntervalMs := 10000;
  FHeartbeatThread := THeartbeatThread.Create(Self, IntervalMs);
end;

procedure TAgentConnection.StopHeartbeat;
begin
  if FHeartbeatThread <> nil then
  begin
    FHeartbeatThread.Terminate;
    FHeartbeatThread := nil;
  end;
end;

procedure TAgentConnection.SetStreams(S: TStreamMgr);
begin
  FStreams := S;
end;

procedure TAgentConnection.SetPaused(Value: Boolean);
var O: TJSONObject;
begin
  FPaused := Value;
  Settings.Paused := Value;
  O := TJSONObject.Create;
  try
    O.Elements['type'] := TJSONString.Create('presence');
    O.Elements['paused'] := TJSONBoolean.Create(Value);
    SendObject(O);
  finally
    O.Free;
  end;
  if Assigned(OnPausedChanged) then OnPausedChanged(Self);
  if Value then LogInfo('agent paused locally') else LogInfo('agent resumed locally');
end;

procedure TAgentConnection.ReconnectNow;
begin
  if not FWs.IsOpen then Exit;
  FReconnectRequested := True;
  FWs.Close;
end;

procedure TAgentConnection.Stop;
begin
  FStopping := True;
  StopHeartbeat;
  if FStreams <> nil then FStreams.StopAll;
  FWs.Close;
end;

procedure TAgentConnection.Dispatch(const Raw: String);
var
  Root: TJSONData;
  Typ: String;
  O: TJSONObject;
  ParamsClone: TJSONData;
  JobId, JobType: String;
  TimeoutMs: Int64;
  Interval: Integer;
  NewId: String;
begin
  try
    Root := ParseJSONText(RawByteString(Raw));
  except
    on E: Exception do
    begin
      LogWarn('invalid server message', '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  O := JObj(Root);
  if O = nil then begin Root.Free; Exit; end;
  Typ := JS_Str(Root, 'type', '');
  try
    if Typ = 'welcome' then
    begin
      FHadWelcome := True;
      NewId := JS_Str(Root, 'agentId', '');
      if NewId <> '' then
      begin
        FAgentId := NewId;
        if not Settings.HasAgentId then SettingsSetAgentId(NewId);
      end;
      Interval := Integer(JS_Int(Root, 'heartbeatIntervalMs', 10000));
      StartHeartbeat(Interval);
      LogInfo('welcomed', '{"agentId":"' + JsonEscape(NewId) + '"}');
      if Assigned(OnWelcome) then OnWelcome(NewId);
      if Assigned(OnConnectionChanged) then OnConnectionChanged(Self);
      AutoUpdateSchedule(
        JS_Str(Root, 'pascalLatestVersion', ''),
        JS_Str(Root, 'pascalBinaryUnc', ''),
        JS_Str(Root, 'pascalBinaryUrl', ''),
        JS_Str(Root, 'pascalBinarySha256', ''));
    end
    else if Typ = 'job.request' then
    begin
      JobId := JS_Str(Root, 'jobId', '');
      JobType := JS_Str(Root, 'jobType', '');
      TimeoutMs := JS_Int(Root, 'timeoutMs', 30000);
      ParamsClone := nil;
      if JGet(Root, 'params') <> nil then
        ParamsClone := GetJSON(JGet(Root, 'params').AsJSON)
      else
        ParamsClone := TJSONObject.Create;
      FJobs.HandleRequest(JobId, JobType, ParamsClone, Integer(TimeoutMs));
    end
    else if Typ = 'job.cancel' then
      FJobs.HandleCancel(JS_Str(Root, 'jobId', ''))
    else if Typ = 'stream.start' then
    begin
      if FStreams <> nil then
        FStreams.Start(
          JS_Str(Root, 'streamId', ''),
          JS_Str(Root, 'source', 'screen'),
          Integer(JS_Int(Root, 'fps', 10)),
          Integer(JS_Int(Root, 'quality', 60)),
          Integer(JS_Int(Root, 'maxWidth', 1600)),
          JS_Str(Root, 'device', ''));
    end
    else if Typ = 'stream.stop' then
    begin
      if FStreams <> nil then FStreams.Stop(JS_Str(Root, 'streamId', ''));
    end
    else if Typ = 'ping' then
      HeartbeatOnce(Self)
    else if Typ = 'error' then
      LogWarn('server error', '{"raw":"' + JsonEscape(Copy(Raw, 1, 200)) + '"}')
    else
      LogWarn('invalid server message', '{"raw":"' + JsonEscape(Copy(Raw, 1, 200)) + '"}');
  finally
    Root.Free;
  end;
end;

type
  TRtlOsVersion = record
    dwOSVersionInfoSize: DWORD;
    dwMajorVersion: DWORD;
    dwMinorVersion: DWORD;
    dwBuildNumber: DWORD;
    dwPlatformId: DWORD;
    szCSDVersion: array[0..127] of WideChar;
    wServicePackMajor: Word;
    wServicePackMinor: Word;
    wSuiteMask: Word;
    wProductType: Byte;
    wReserved: Byte;
  end;

function RtlGetVersion(Info: POINTER): LongInt; stdcall;
  external 'ntdll.dll' name 'RtlGetVersion';

function OsVersionString: String;
var
  Info: TRtlOsVersion;
begin
  FillChar(Info, SizeOf(Info), 0);
  Info.dwOSVersionInfoSize := SizeOf(Info);
  if RtlGetVersion(@Info) = 0 then
    Result := Format('%d.%d.%d', [Info.dwMajorVersion, Info.dwMinorVersion,
      Info.dwBuildNumber])
  else
    Result := '0.0.0';
end;

function BoolJson(B: Boolean): String;
begin
  if B then Result := 'true' else Result := 'false';
end;

function BackoffDelay(Attempt: Integer): Integer;
var
  Steps: Integer;
  RawMs: Integer;
  Jitter: Double;
begin
  Steps := Attempt;
  if Steps > 16 then Steps := 16;
  RawMs := 1000 * (1 shl Steps);
  if RawMs > 60000 then RawMs := 60000;
  Jitter := RawMs * 0.2 * (Random * 2 - 1);
  Result := Round(RawMs + Jitter);
  if Result < 250 then Result := 250;
end;

function TAgentConnection.ConnectOnce: Boolean;
var
  Hello: TJSONObject;
  Caps: TJSONArray;
  Tags: TJSONArray;
  Url: String;
  Msg: String;
  Code: Integer;
  Reason: String;
  I: Integer;
  OSVer: String;
  MacList: TStringList;
  MacArr: TJSONArray;
begin
  Result := False;
  Url := NormalizeAgentUrl(Settings.ServerUrl);
  LogInfo('connecting', '{"url":"' + JsonEscape(Url) + '","name":"' +
    JsonEscape(Settings.Name) + '"}');
  FWs.Connect(Url);

  Hello := TJSONObject.Create;
  try
    Hello.Elements['type'] := TJSONString.Create('hello');
    Hello.Elements['proto'] := TJSONInt64Number.Create(1);
    Hello.Elements['token'] := TJSONString.Create(Settings.Token);
    if Settings.HasAgentId then
      Hello.Elements['agentId'] := TJSONString.Create(Settings.AgentId);
    Hello.Elements['name'] := TJSONString.Create(Settings.Name);
    Hello.Elements['host'] := TJSONString.Create(MachineNameStr);
    OSVer := OsVersionString;
    Hello.Elements['os'] := TJSONString.Create('Windows_NT ' + OSVer);
    Hello.Elements['version'] := TJSONString.Create(PASCAL_VERSION);
    Hello.Elements['build'] := TJSONString.Create('pascal');
    Tags := TJSONArray.Create;
    for I := 0 to Settings.Tags.Count - 1 do Tags.Add(Settings.Tags[I]);
    Hello.Elements['tags'] := Tags;
    Caps := TJSONArray.Create;
    Caps.Add('exec'); Caps.Add('fs'); Caps.Add('info'); Caps.Add('ps');
    Caps.Add('screenshot'); Caps.Add('restart'); Caps.Add('stream');
    Hello.Elements['caps'] := Caps;
    Hello.Elements['paused'] := TJSONBoolean.Create(FPaused);
    { Adapter MACs so the hub can Wake-on-LAN this machine while offline. }
    MacList := AdapterMacList;
    try
      MacArr := TJSONArray.Create;
      for I := 0 to MacList.Count - 1 do MacArr.Add(MacList[I]);
      Hello.Elements['macs'] := MacArr;
    finally
      MacList.Free;
    end;
    FWs.SendText(RawByteString(JsonSerialize(Hello)));
  finally
    Hello.Free;
  end;

  while FWs.ReceiveMessage(Msg) do
    Dispatch(Msg);

  StopHeartbeat;
  Code := FWs.CloseCode;
  Reason := FWs.CloseReason;
  FHadWelcome := False;
  if Assigned(OnConnectionChanged) then OnConnectionChanged(Self);
  FJobs.CancelAll;
  if FStreams <> nil then FStreams.StopAll;
  Result := FReconnectRequested;
  FReconnectRequested := False;
  LogInfo('disconnected', '{"code":' + IntToStr(Code) + ',"reason":"' +
    JsonEscape(Reason) + '","wsa":"' + IntToStr(FWs.LastErrorCode) +
    '","requested":' + BoolJson(Result) + '}');

  if Code = 4001 then
  begin
    FStopping := True;
    if Assigned(OnFatal) then
      OnFatal('authentication failed: check the token (auth_failed)');
  end
  else if (Code = 4003) and (Reason <> 'heartbeat timeout') then
  begin
    FStopping := True;
    if Assigned(OnFatal) then
      OnFatal('server rejected this agent: ' + Reason);
  end;
end;

procedure TAgentConnection.Run;
var
  Attempt: Integer;
  Requested: Boolean;
  Delay: Integer;
begin
  Attempt := 0;
  while not FStopping do
  begin
    Requested := False;
    try
      Requested := ConnectOnce;
      Attempt := 0;
    except
      on E: Exception do
      begin
        if FStopping then Break;
        LogWarn('connection failed', '{"error":"' + JsonEscape(E.Message) +
          '","attempt":' + IntToStr(Attempt) + '}');
      end;
    end;
    if FStopping then Break;
    if FHadWelcome then Attempt := 1;
    if Requested then
      Delay := 0
    else
      Delay := BackoffDelay(Attempt);
    Inc(Attempt);
    LogInfo('reconnecting', '{"delayMs":' + IntToStr(Delay) + '}');
    if Delay > 0 then Sleep(Delay);
  end;
end;


end.
