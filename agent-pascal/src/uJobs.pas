{$mode objfpc}{$H+}
{ Job plumbing: context (output streaming, cancel, deadline), outcome,
  thread-per-job dispatch with the exec concurrency cap, result reports.
  Mirrors agent-dotnet JobManager/JobContext semantics. }
unit uJobs;

interface

uses
  SysUtils, Classes, Windows, fpjson;

type
  TTextSend = procedure(const S: RawByteString) of object;

  TJobOutcome = record
    Ok: Boolean;
    ErrorText: String;
    HasExitCode: Boolean;
    ExitCode: Integer;
    Meta: TJSONObject; // owned by caller side; freed after result is sent
  end;

  TJobContext = class
  private
    FSeq: Integer;
    FLock: TRTLCriticalSection;
    FCancelEvent: THandle;
    FKillReason: String;
    FKillLock: TRTLCriticalSection;
  public
    JobId: String;
    TimeoutMs: Integer;
    StartTick: Int64;
    OnSend: TTextSend;
    CancelHook: TNotifyEvent; // set by exec runner
    constructor Create(const AJobId: String; ATimeoutMs: Integer; Send: TTextSend);
    destructor Destroy; override;
    function NextSeq: Integer;
    procedure Emit(const StreamName: String; Seq: Integer;
      const Data, Encoding: String);
    procedure Stdout(const Data: String; const Encoding: String = 'utf8');
    procedure Stderr(const Data: String; const Encoding: String = 'utf8');
    procedure StdoutJson(const Data: TJSONData);
    function IsCancelled: Boolean;
    function IsTimedOut: Boolean;
    function DeadlineTick: Int64;
    function ElapsedMs: Int64;
    procedure RequestCancel(const Reason: String);
    function KillReason: String;
    function WaitCancelled(Ms: Cardinal): Boolean;
  end;

  TJobHandler = procedure(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

  TJobManager = class
  private
    FHandlers: TStringList;   // name -> index into FProcs (stored as pointer string)
    FProcs: array of TJobHandler;
    FRunning: TStringList;    // jobId -> TJobContext
    FLock: TRTLCriticalSection;
    FExecRunning: Integer;
    FMaxExec: Integer;
    FOnSend: TTextSend;
    procedure SendResult(const JobId: String; const Outc: TJobOutcome;
      DurationMs: Int64);
    procedure JobDone(const JobId: String; IsExec: Boolean);
  public
    constructor Create(MaxExec: Integer; Send: TTextSend);
    destructor Destroy; override;
    procedure Register(const JobType: String; Handler: TJobHandler);
    procedure SetSend(Send: TTextSend);
    procedure HandleRequest(const JobId, JobType: String;
      Params: TJSONData; TimeoutMs: Integer);
    procedure HandleCancel(const JobId: String);
    procedure CancelAll;
    function RunningCount: Integer;
  end;

function OutcomeOk(Meta: TJSONObject): TJobOutcome;
function OutcomeFail(const Err: String; Meta: TJSONObject = nil): TJobOutcome;
function OutcomeFailCode(const Err: String; ExitCode: Integer;
  Meta: TJSONObject = nil): TJobOutcome;

implementation

uses
  uJx, uLog;

function OutcomeOk(Meta: TJSONObject): TJobOutcome;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Ok := True;
  Result.Meta := Meta;
end;

function OutcomeFail(const Err: String; Meta: TJSONObject): TJobOutcome;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Ok := False;
  Result.ErrorText := Err;
  Result.Meta := Meta;
end;

function OutcomeFailCode(const Err: String; ExitCode: Integer;
  Meta: TJSONObject): TJobOutcome;
begin
  Result := OutcomeFail(Err, Meta);
  Result.HasExitCode := True;
  Result.ExitCode := ExitCode;
end;

{ ---------------- context ---------------- }

constructor TJobContext.Create(const AJobId: String; ATimeoutMs: Integer;
  Send: TTextSend);
begin
  inherited Create;
  JobId := AJobId;
  TimeoutMs := ATimeoutMs;
  OnSend := Send;
  StartTick := Int64(GetTickCount64);
  InitializeCriticalSection(FLock);
  InitializeCriticalSection(FKillLock);
  FCancelEvent := CreateEvent(nil, True, False, nil);
end;

destructor TJobContext.Destroy;
begin
  CloseHandle(FCancelEvent);
  DeleteCriticalSection(FLock);
  DeleteCriticalSection(FKillLock);
  inherited Destroy;
end;

function TJobContext.NextSeq: Integer;
begin
  EnterCriticalSection(FLock);
  try
    Result := FSeq;
    Inc(FSeq);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TJobContext.Emit(const StreamName: String; Seq: Integer;
  const Data, Encoding: String);
var
  O: TJSONObject;
  S: RawByteString;
begin
  O := TJSONObject.Create;
  try
    O.Elements['type'] := TJSONString.Create('job.output');
    O.Elements['jobId'] := TJSONString.Create(JobId);
    O.Elements['stream'] := TJSONString.Create(StreamName);
    O.Elements['seq'] := TJSONInt64Number.Create(Seq);
    O.Elements['data'] := TJSONString.Create(Data);
    O.Elements['encoding'] := TJSONString.Create(Encoding);
    S := RawByteString(JsonSerialize(O));
  finally
    O.Free;
  end;
  if Assigned(OnSend) then OnSend(S);
end;

procedure TJobContext.Stdout(const Data: String; const Encoding: String);
begin
  Emit('stdout', NextSeq, Data, Encoding);
end;

procedure TJobContext.Stderr(const Data: String; const Encoding: String);
begin
  Emit('stderr', NextSeq, Data, Encoding);
end;

procedure TJobContext.StdoutJson(const Data: TJSONData);
begin
  Stdout(String(JsonSerialize(Data)));
end;

function TJobContext.IsCancelled: Boolean;
begin
  Result := WaitForSingleObject(FCancelEvent, 0) = WAIT_OBJECT_0;
end;

function TJobContext.ElapsedMs: Int64;
begin
  Result := Int64(GetTickCount64) - StartTick;
end;

function TJobContext.DeadlineTick: Int64;
begin
  Result := StartTick + TimeoutMs;
end;

function TJobContext.IsTimedOut: Boolean;
begin
  Result := (TimeoutMs > 0) and (ElapsedMs >= TimeoutMs);
end;

procedure TJobContext.RequestCancel(const Reason: String);
begin
  EnterCriticalSection(FKillLock);
  try
    if FKillReason = '' then FKillReason := Reason;
  finally
    LeaveCriticalSection(FKillLock);
  end;
  SetEvent(FCancelEvent);
  if Assigned(CancelHook) then CancelHook(Self);
end;

function TJobContext.KillReason: String;
begin
  EnterCriticalSection(FKillLock);
  try
    Result := FKillReason;
  finally
    LeaveCriticalSection(FKillLock);
  end;
end;

function TJobContext.WaitCancelled(Ms: Cardinal): Boolean;
begin
  Result := WaitForSingleObject(FCancelEvent, Ms) = WAIT_OBJECT_0;
end;

{ ---------------- job thread ---------------- }

type
  TJobThread = class(TThread)
  private
    FManager: TJobManager;
    FJobId: String;
    FJobType: String;
    FParams: TJSONData;
    FHandler: TJobHandler;
    FCtx: TJobContext;
    FIsExec: Boolean;
  public
    constructor Create(AManager: TJobManager; const AJobId, AJobType: String;
      AParams: TJSONData; AHandler: TJobHandler; ACtx: TJobContext;
      AIsExec: Boolean);
    procedure Execute; override;
  end;

constructor TJobThread.Create(AManager: TJobManager; const AJobId, AJobType: String;
  AParams: TJSONData; AHandler: TJobHandler; ACtx: TJobContext; AIsExec: Boolean);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FManager := AManager;
  FJobId := AJobId;
  FJobType := AJobType;
  FParams := AParams;
  FHandler := AHandler;
  FCtx := ACtx;
  FIsExec := AIsExec;
  Start;
end;

procedure TJobThread.Execute;
var
  Outc: TJobOutcome;
  Dur: Int64;
begin
  FillChar(Outc, SizeOf(Outc), 0);
  Outc.Ok := True;
  try
    try
      FHandler(FParams, FCtx, Outc);
    except
      on E: Exception do
      begin
        if Outc.Meta <> nil then begin Outc.Meta.Free; Outc.Meta := nil; end;
        Outc := OutcomeFail(E.Message);
      end;
    end;
  finally
    Dur := FCtx.ElapsedMs;
    FManager.SendResult(FJobId, Outc, Dur);
    if Outc.Meta <> nil then Outc.Meta.Free;
    if FParams <> nil then FParams.Free;
    FManager.JobDone(FJobId, FIsExec);
    FCtx.Free;
  end;
end;

{ ---------------- manager ---------------- }

constructor TJobManager.Create(MaxExec: Integer; Send: TTextSend);
begin
  inherited Create;
  if MaxExec <= 0 then MaxExec := 4;
  FMaxExec := MaxExec;
  FOnSend := Send;
  FHandlers := TStringList.Create;
  FHandlers.CaseSensitive := True;
  FRunning := TStringList.Create;
  InitializeCriticalSection(FLock);
end;

destructor TJobManager.Destroy;
begin
  FHandlers.Free;
  FRunning.Free;
  DeleteCriticalSection(FLock);
  inherited Destroy;
end;

procedure TJobManager.SetSend(Send: TTextSend);
begin
  FOnSend := Send;
end;

procedure TJobManager.Register(const JobType: String; Handler: TJobHandler);
begin
  SetLength(FProcs, Length(FProcs) + 1);
  FProcs[High(FProcs)] := Handler;
  FHandlers.Values[JobType] := IntToStr(High(FProcs));
end;

function TJobManager.RunningCount: Integer;
begin
  EnterCriticalSection(FLock);
  try
    Result := FRunning.Count;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TJobManager.SendResult(const JobId: String; const Outc: TJobOutcome;
  DurationMs: Int64);
var
  O: TJSONObject;
  S: RawByteString;
begin
  O := TJSONObject.Create;
  try
    O.Elements['type'] := TJSONString.Create('job.result');
    O.Elements['jobId'] := TJSONString.Create(JobId);
    O.Elements['ok'] := TJSONBoolean.Create(Outc.Ok);
    if Outc.HasExitCode then
      O.Elements['exitCode'] := TJSONInt64Number.Create(Outc.ExitCode);
    O.Elements['durationMs'] := TJSONInt64Number.Create(DurationMs);
    if (not Outc.Ok) and (Outc.ErrorText <> '') then
      O.Elements['error'] := TJSONString.Create(Outc.ErrorText);
    if Outc.Meta <> nil then
      O.Elements['meta'] := Outc.Meta.Clone;
    S := RawByteString(JsonSerialize(O));
  finally
    O.Free;
  end;
  if Assigned(FOnSend) then FOnSend(S);
end;

procedure TJobManager.JobDone(const JobId: String; IsExec: Boolean);
var I: Integer;
begin
  EnterCriticalSection(FLock);
  try
    I := FRunning.IndexOf(JobId);
    if I >= 0 then FRunning.Delete(I);
    if IsExec and (FExecRunning > 0) then Dec(FExecRunning);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TJobManager.HandleRequest(const JobId, JobType: String;
  Params: TJSONData; TimeoutMs: Integer);
var
  Idx: Integer;
  Handler: TJobHandler;
  Ctx: TJobContext;
  IsExec: Boolean;
  BusyMsg: String;
  FailOutc: TJobOutcome;
begin
  IsExec := JobType = 'exec';
  Handler := nil;
  Idx := -1;
  if FHandlers.IndexOfName(JobType) >= 0 then
    Idx := StrToIntDef(FHandlers.Values[JobType], -1);
  if Idx >= 0 then Handler := FProcs[Idx];

  if IsExec then
  begin
    EnterCriticalSection(FLock);
    try
      if FExecRunning >= FMaxExec then
      begin
        BusyMsg := Format('agent is busy (%d jobs running, max %d)',
          [FExecRunning, FMaxExec]);
        FailOutc := OutcomeFail(BusyMsg);
        SendResult(JobId, FailOutc, 0);
        if Params <> nil then Params.Free;
        Exit;
      end;
      Inc(FExecRunning);
    finally
      LeaveCriticalSection(FLock);
    end;
  end;

  if not Assigned(Handler) then
  begin
    if IsExec then JobDone(JobId, True);
    FailOutc := OutcomeFail(Format('unsupported job type ''%s''', [JobType]));
    SendResult(JobId, FailOutc, 0);
    if Params <> nil then Params.Free;
    Exit;
  end;

  Ctx := TJobContext.Create(JobId, TimeoutMs, FOnSend);
  EnterCriticalSection(FLock);
  try
    FRunning.AddObject(JobId, Ctx);
  finally
    LeaveCriticalSection(FLock);
  end;
  TJobThread.Create(Self, JobId, JobType, Params, Handler, Ctx, IsExec);
end;

procedure TJobManager.HandleCancel(const JobId: String);
var
  I: Integer;
  Ctx: TJobContext;
begin
  EnterCriticalSection(FLock);
  try
    I := FRunning.IndexOf(JobId);
    if I < 0 then Exit;
    Ctx := TJobContext(FRunning.Objects[I]);
  finally
    LeaveCriticalSection(FLock);
  end;
  Ctx.RequestCancel('cancelled');
end;

procedure TJobManager.CancelAll;
var
  I: Integer;
  List: array of TJobContext;
begin
  EnterCriticalSection(FLock);
  try
    SetLength(List, FRunning.Count);
    for I := 0 to FRunning.Count - 1 do List[I] := TJobContext(FRunning.Objects[I]);
  finally
    LeaveCriticalSection(FLock);
  end;
  for I := 0 to High(List) do List[I].RequestCancel('cancelled');
end;

end.
