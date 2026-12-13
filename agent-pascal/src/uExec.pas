{$mode objfpc}{$H+}
{ exec job: cmd.exe / powershell with stdin/env/cwd, stdout+stderr streamed
  as job.output chunks; timeout/cancel kills the whole tree through a
  Job Object (kill-on-close) plus a taskkill fallback.
  Environment overrides go in a real Unicode lpEnvironment block
  (CREATE_UNICODE_ENVIRONMENT) built from GetEnvironmentStringsW plus the
  job overrides. (An ANSI block handed to CreateProcessW fails with
  ERROR_INVALID_PARAMETER 87 — that was the historical blocker.) If the
  block creation fails, fall back to prefixing (set / $env:) with a nil
  environment, the previous behavior. }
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

function PsGetEnvironmentStringsW: PWideChar; stdcall;
  external 'kernel32.dll' name 'GetEnvironmentStringsW';
function PsFreeEnvironmentStringsW(block: PWideChar): BOOL; stdcall;
  external 'kernel32.dll' name 'FreeEnvironmentStringsW';

{ Merged Unicode environment block (double-null terminated) for
  CreateProcessW with CREATE_UNICODE_ENVIRONMENT. Returns nil when
  there is nothing to override; caller frees with FreeMem. }
function BuildUnicodeEnvBlock(EnvObj: TJSONObject): PWideChar;
var
  Cur, P: PWideChar;
  OverNames: array of String;
  OverEntries: array of WideString;
  Entries: array of WideString;
  I, J, Total, EqPos: Integer;
  Entry: WideString;
  EnvVal: TJSONData;
  CurName: String;
  IsOver: Boolean;
  Block: PWideChar;
  Dst: PWideChar;
begin
  Result := nil;
  if (EnvObj = nil) or (EnvObj.Count = 0) then Exit;
  SetLength(OverNames, 0);
  SetLength(OverEntries, 0);
  for I := 0 to EnvObj.Count - 1 do
  begin
    EnvVal := EnvObj.Elements[EnvObj.Names[I]];
    if EnvVal.JSONType <> jtString then Continue;
    SetLength(OverNames, Length(OverNames) + 1);
    OverNames[High(OverNames)] := LowerCase(EnvObj.Names[I]);
    SetLength(OverEntries, Length(OverEntries) + 1);
    OverEntries[High(OverEntries)] :=
      AcpToWide(RawByteString(EnvObj.Names[I] + '=' + EnvVal.AsString));
  end;
  if Length(OverNames) = 0 then Exit;
  SetLength(Entries, 0);
  Cur := PsGetEnvironmentStringsW;
  if Cur <> nil then
  begin
    P := Cur;
    while P^ <> #0 do
    begin
      Entry := WideString(P);
      EqPos := 0;
      for J := 1 to Length(Entry) do
        if Entry[J] = '=' then begin EqPos := J; Break; end;
      IsOver := False;
      if EqPos > 1 then
      begin
        { "=X=..." pseudo-entries (per-drive current directory) pass through }
        CurName := LowerCase(WideToAcp(Copy(Entry, 1, EqPos - 1)));
        for I := 0 to High(OverNames) do
          if OverNames[I] = CurName then begin IsOver := True; Break; end;
      end;
      if not IsOver then
      begin
        SetLength(Entries, Length(Entries) + 1);
        Entries[High(Entries)] := Entry;
      end;
      Inc(P, Length(Entry) + 1);
    end;
    PsFreeEnvironmentStringsW(Cur);
  end;
  for I := 0 to High(OverEntries) do
  begin
    SetLength(Entries, Length(Entries) + 1);
    Entries[High(Entries)] := OverEntries[I];
  end;
  Total := 1;
  for I := 0 to High(Entries) do Inc(Total, Length(Entries[I]) + 1);
  GetMem(Block, Total * SizeOf(WideChar));
  Dst := Block;
  for I := 0 to High(Entries) do
  begin
    if Length(Entries[I]) > 0 then
      Move(Entries[I][1], Dst^, Length(Entries[I]) * SizeOf(WideChar));
    Inc(Dst, Length(Entries[I]));
    Dst^ := #0;
    Inc(Dst);
  end;
  Dst^ := #0;
  Result := Block;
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
  EnvBlock: PWideChar;
  SpawnOk: Boolean;

  function PsQuote(const V: String): String;
  begin
    Result := '''' + StringReplace(V, '''', '''''', [rfReplaceAll]) + '''';
  end;

  { Builds CmdLine (and the .bat for cmd-prefixed env). WithPrefix=False
    is used when the real Unicode env block will carry the overrides. }
  procedure MakeCmdLine(WithPrefix: Boolean);
  var
    WSCommand: WideString;
    WideBytes: RawByteString;
    Encoded: String;
  begin
    BatPath := '';
    if Shell = 'powershell' then
    begin
      if WithPrefix then
        WSCommand := AcpToWide(Prefix + Command)
      else
        WSCommand := AcpToWide(Command);
      SetLength(WideBytes, Length(WSCommand) * 2);
      if Length(WSCommand) > 0 then
        Move(WSCommand[1], WideBytes[1], Length(WSCommand) * 2);
      Encoded := B64Encode(WideBytes);
      CmdLine := 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + WideString(Encoded);
    end
    else if WithPrefix and (BatLines <> '') then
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
      CmdLine := 'cmd.exe /d /s /c "' + WideString(BatPath) + '"';
    end
    else
      CmdLine := 'cmd.exe /d /s /c ' + WideString(Command);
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
  Prefix := '';
  EnvBlock := nil;
  if EnvObj <> nil then
  begin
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
    EnvBlock := BuildUnicodeEnvBlock(EnvObj);
  end;
  MakeCmdLine(EnvBlock = nil);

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
  SpawnOk := False;
  if EnvBlock <> nil then
  begin
    { CREATE_UNICODE_ENVIRONMENT ($400) with a UTF-16 block }
    SpawnOk := CreateProcessW(nil, PwideChar(CmdLine), nil, nil, True,
      CREATE_NO_WINDOW or $400, EnvBlock, PwideChar(WideString(CwdStr)), SI, PI);
    FreeMem(EnvBlock);
    EnvBlock := nil;
    if not SpawnOk then MakeCmdLine(True); // fall back to prefix/.bat + nil env
  end;
  if not SpawnOk then
    SpawnOk := CreateProcessW(nil, PwideChar(CmdLine), nil, nil, True,
      CREATE_NO_WINDOW, nil, PwideChar(WideString(CwdStr)), SI, PI);
  if not SpawnOk then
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
