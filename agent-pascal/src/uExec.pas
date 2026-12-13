{$mode objfpc}{$H+}
{ exec job: cmd.exe / powershell with stdin/env/cwd, stdout+stderr streamed
  as job.output chunks; timeout/cancel kills the whole tree through a
  Job Object (kill-on-close) plus a taskkill fallback.
  Environment overrides are applied by prefixing the command (set / $env:)
  instead of a custom lpEnvironment block: CreateProcessW with a non-nil
  environment block returns ERROR_INVALID_PARAMETER (87) from this
  process on the test machines (also with the OS block verbatim), while
  nil-environment creation works. }
unit uExec;

interface

uses
  SysUtils, Classes, Windows, fpjson, uJobs;

procedure ExecJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
function TaskkillTree(Pid: Cardinal; WaitMs: Cardinal): Boolean;

implementation

uses
  uJx, uLog;

type
  TReaderThread = class(TThread)
  private
    FHandle: THandle;
    FCtx: TJobContext;
    FStreamName: String;
    FSeq: Integer;
  public
    constructor Create(AHandle: THandle; ACtx: TJobContext;
      const AStreamName: String);
    procedure Execute; override;
  end;

constructor TReaderThread.Create(AHandle: THandle; ACtx: TJobContext;
  const AStreamName: String);
begin
  inherited Create(True);
  FHandle := AHandle;
  FCtx := ACtx;
  FStreamName := AStreamName;
  Start;
end;

procedure TReaderThread.Execute;
var
  Buf: array[0..8191] of Byte;
  N: Cardinal;
  S: String;
begin
  while ReadFile(FHandle, Buf, SizeOf(Buf), N, nil) and (N > 0) do
  begin
    SetString(S, PAnsiChar(@Buf[0]), Integer(N));
    FCtx.Emit(FStreamName, FSeq, S, 'utf8');
    Inc(FSeq);
  end;
end;

type
  TStdinThread = class(TThread)
  private
    FHandle: THandle;
    FData: RawByteString;
  public
    constructor Create(AHandle: THandle; const AData: RawByteString);
    procedure Execute; override;
  end;

constructor TStdinThread.Create(AHandle: THandle; const AData: RawByteString);
begin
  inherited Create(True);
  FHandle := AHandle;
  FData := AData;
  Start;
end;

procedure TStdinThread.Execute;
var
  Written: Cardinal;
begin
  try
    if Length(FData) > 0 then
      WriteFile(FHandle, FData[1], Length(FData), Written, nil);
  except
  end;
  try CloseHandle(FHandle); except end;
end;

type
  TJobBasicLimit = record
    PerProcessUserTimeLimit: Int64;
    PerJobUserTimeLimit: Int64;
    LimitFlags: DWORD;
    _Pad1: DWORD;
    MinimumWorkingSetSize: PtrUInt;
    MaximumWorkingSetSize: PtrUInt;
    ActiveProcessLimit: DWORD;
    _Pad2: DWORD;
    Affinity: PtrUInt;
    PriorityClass: DWORD;
    SchedulingClass: DWORD;
  end;
  TIoCounters = record
    ReadOperationCount: UInt64;
    WriteOperationCount: UInt64;
    OtherOperationCount: UInt64;
    ReadTransferCount: UInt64;
    WriteTransferCount: UInt64;
    OtherTransferCount: UInt64;
  end;
  TJobExtLimit = record
    Basic: TJobBasicLimit;
    IoInfo: TIoCounters;
    ProcessMemoryLimit: PtrUInt;
    JobMemoryLimit: PtrUInt;
    PeakProcessMemoryUsed: PtrUInt;
    PeakJobMemoryUsed: PtrUInt;
  end;

function JCreateJobObject(lpAttr: Pointer; lpName: PWideChar): THandle; stdcall;
  external 'kernel32.dll' name 'CreateJobObjectW';
function JSetInfoJobObject(hJob: THandle; cls: Integer;
  Info: Pointer; Len: DWORD): BOOL; stdcall;
  external 'kernel32.dll' name 'SetInformationJobObject';
function JAssignProcessToJobObject(hJob, hProcess: THandle): BOOL; stdcall;
  external 'kernel32.dll' name 'AssignProcessToJobObject';
function K32GetProcessId(hProcess: THandle): DWORD; stdcall;
  external 'kernel32.dll' name 'GetProcessId';

function MakeKillOnCloseJob(ProcessHandle: THandle): THandle;
var
  Info: TJobExtLimit;
begin
  Result := JCreateJobObject(nil, nil);
  if Result = 0 then Exit;
  FillChar(Info, SizeOf(Info), 0);
  Info.Basic.LimitFlags := $2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
  if not JSetInfoJobObject(Result, 9, @Info, SizeOf(Info)) then
  begin
    CloseHandle(Result);
    Exit(0);
  end;
  if not JAssignProcessToJobObject(Result, ProcessHandle) then
  begin
    CloseHandle(Result);
    Exit(0);
  end;
end;

function TaskkillTree(Pid: Cardinal; WaitMs: Cardinal): Boolean;
var
  SI: TStartupInfoW;
  PI: TProcessInformation;
  Cmd: WideString;
  Res: DWORD;
begin
  Result := False;
  Cmd := 'taskkill /PID ' + WideString(IntToStr(Pid)) + ' /T /F';
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  if not CreateProcessW(nil, PwideChar(Cmd), nil, nil, False,
    CREATE_NO_WINDOW, nil, nil, SI, PI) then Exit;
  CloseHandle(PI.hThread);
  Res := WaitForSingleObject(PI.hProcess, WaitMs);
  Result := Res = WAIT_OBJECT_0;
  CloseHandle(PI.hProcess);
end;

procedure ExecJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Command, Shell, CwdStr, StdinStr: String;
  Found: Boolean;
  CmdLine: WideString;
  Encoded: String;
  WideBytes: RawByteString;
  I: Integer;
  SI: TStartupInfoW;
  PI: TProcessInformation;
  StdOutR, StdOutW: THandle;
  StdErrR, StdErrW: THandle;
  StdInR, StdInW: THandle;
  SecA: TSecurityAttributes;
  JobH: THandle;
  TOut, TErr: TReaderThread;
  TIn: TStdinThread;
  Caps: Integer;
  Res: DWORD;
  ExitCode: Integer;
  Reason: String;
  EnvObj: TJSONObject;
  EnvVal: TJSONData;
  Prefix: String;
  CleanVal: String;
  WSCommand: WideString;
  BatLines: String;
  BatPath: String;

  function PsQuote(const V: String): String;
  begin
    Result := '''' + StringReplace(V, '''', '''''', [rfReplaceAll]) + '''';
  end;

begin
  Command := JS_StrOrNil(Params, 'command', Found);
  if (not Found) or (Command = '') then
  begin
    Outc := OutcomeFail('invalid exec params: command: Required');
    Exit;
  end;
  Shell := JS_Str(Params, 'shell', 'native');
  CwdStr := JS_Str(Params, 'cwd', '');
  StdinStr := JS_Str(Params, 'stdin', '');

  if CwdStr = '' then
  begin
    CwdStr := GetCurrentDir;
    if Copy(CwdStr, 1, 2) = '\\' then
      CwdStr := SysUtils.GetEnvironmentVariable('SystemRoot');
    if CwdStr = '' then CwdStr := 'C:\Windows';
  end;

  EnvObj := JObj(JGet(Params, 'env'));
  BatLines := '';
  BatPath := '';
  if EnvObj <> nil then
  begin
    Prefix := '';
    for I := 0 to EnvObj.Count - 1 do
    begin
      EnvVal := EnvObj.Elements[EnvObj.Names[I]];
      if EnvVal.JSONType <> jtString then Continue;
      if Shell = 'powershell' then
        Prefix := Prefix + '$env:' + EnvObj.Names[I] + '=' +
          PsQuote(EnvVal.AsString) + '; '
      else
      begin
        CleanVal := StringReplace(EnvVal.AsString, '"', '', [rfReplaceAll]);
        BatLines := BatLines + 'set "' + EnvObj.Names[I] + '=' + CleanVal + '"' + #13#10;
      end;
    end;
    if Shell = 'powershell' then
      Command := Prefix + Command
    else if BatLines <> '' then
    begin
      BatPath := IncludeTrailingPathDelimiter(
        SysUtils.GetEnvironmentVariable('TEMP')) +
        'mrc-exec-' + IntToStr(GetCurrentProcessId) + '-' +
        IntToStr(Integer(GetTickCount64)) + '.bat';
      with TStringList.Create do
      try
        Text := '@echo off' + #13#10 + BatLines + Command;
        SaveToFile(BatPath);
      finally
        Free;
      end;
    end;
  end;

  if Shell = 'powershell' then
  begin
    WSCommand := AcpToWide(Command);
    SetLength(WideBytes, Length(WSCommand) * 2);
    if Length(WSCommand) > 0 then
      Move(WSCommand[1], WideBytes[1], Length(WSCommand) * 2);
    Encoded := B64Encode(WideBytes);
    CmdLine := 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + WideString(Encoded);
  end
  else if BatPath <> '' then
    CmdLine := 'cmd.exe /d /s /c "' + WideString(BatPath) + '"'
  else
    CmdLine := 'cmd.exe /d /s /c ' + WideString(Command);

  FillChar(SecA, SizeOf(SecA), 0);
  SecA.nLength := SizeOf(SecA);
  SecA.bInheritHandle := True;
  if not CreatePipe(StdOutR, StdOutW, @SecA, 0) then
  begin Outc := OutcomeFail('failed to start command: cannot create stdout pipe'); Exit; end;
  if not CreatePipe(StdErrR, StdErrW, @SecA, 0) then
  begin CloseHandle(StdOutR); CloseHandle(StdOutW); Outc := OutcomeFail('failed to start command: cannot create stderr pipe'); Exit; end;
  if not CreatePipe(StdInR, StdInW, @SecA, 0) then
  begin CloseHandle(StdOutR); CloseHandle(StdOutW); CloseHandle(StdErrR); CloseHandle(StdErrW);
    Outc := OutcomeFail('failed to start command: cannot create stdin pipe'); Exit; end;

  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESTDHANDLES;
  SI.hStdInput := StdInR;
  SI.hStdOutput := StdOutW;
  SI.hStdError := StdErrW;
  FillChar(PI, SizeOf(PI), 0);
  if not CreateProcessW(nil, PwideChar(CmdLine), nil, nil, True,
    CREATE_NO_WINDOW, nil, PwideChar(WideString(CwdStr)), SI, PI) then
  begin
    CloseHandle(StdOutR); CloseHandle(StdOutW);
    CloseHandle(StdErrR); CloseHandle(StdErrW);
    CloseHandle(StdInR); CloseHandle(StdInW);
    Outc := OutcomeFail(Format('failed to start command: %s', [SysErrorMessage(GetLastError)]));
    Exit;
  end;
  CloseHandle(StdOutW);
  CloseHandle(StdErrW);
  CloseHandle(StdInR);

  JobH := MakeKillOnCloseJob(PI.hProcess);
  Caps := Ctx.TimeoutMs;
  if Caps > 3600000 then Caps := 3600000;
  if Caps <= 0 then Caps := 3600000;

  TOut := TReaderThread.Create(StdOutR, Ctx, 'stdout');
  TErr := TReaderThread.Create(StdErrR, Ctx, 'stderr');
  TIn := nil;
  if JHas(Params, 'stdin') then
    TIn := TStdinThread.Create(StdInW, RawByteString(StdinStr))
  else
    CloseHandle(StdInW);

  while True do
  begin
    Res := WaitForSingleObject(PI.hProcess, 50);
    if Res = WAIT_OBJECT_0 then Break;
    if (Ctx.KillReason = '') and (Ctx.ElapsedMs >= Caps) then
      Ctx.RequestCancel(Format('timed out after %dms', [Caps]));
    if Ctx.IsCancelled then
    begin
      if JobH <> 0 then begin CloseHandle(JobH); JobH := 0; end;
      TaskkillTree(K32GetProcessId(PI.hProcess), 3000);
      WaitForSingleObject(PI.hProcess, 5000);
      Break;
    end;
  end;

  GetExitCodeProcess(PI.hProcess, Cardinal(ExitCode));
  CloseHandle(PI.hThread);
  CloseHandle(PI.hProcess);

  TOut.WaitFor;
  TErr.WaitFor;
  if TIn <> nil then TIn.WaitFor;
  CloseHandle(StdOutR);
  CloseHandle(StdErrR);
  TOut.Free;
  TErr.Free;
  if TIn <> nil then TIn.Free;
  if JobH <> 0 then CloseHandle(JobH);
  if BatPath <> '' then SysUtils.DeleteFile(BatPath);

  Reason := Ctx.KillReason;
  if Reason <> '' then
    Outc := OutcomeFailCode(Reason, ExitCode)
  else
  begin
    Outc := OutcomeOk(nil);
    Outc.Ok := ExitCode = 0;
    Outc.HasExitCode := True;
    Outc.ExitCode := ExitCode;
  end;
end;

end.
