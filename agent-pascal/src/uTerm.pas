{$mode objfpc}{$H+}
{ Interactive terminal sessions (terminal.open/write/read/close): a real
  shell process kept alive on pipes, unlike the one-shot exec job.
  Read is poll-based (PeekNamedPipe); output accumulates in a per-session
  buffer (capped, oldest dropped) and is consumed on read by default. }
unit uTerm;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure TermOpenJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure TermWriteJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure TermReadJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure TermCloseJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  Windows, uJx, uLog;

type
  TTermSession = class
  public
    Id: String;
    Shell: String;
    ProcHandle: THandle;
    Pid: Cardinal;
    StdinH: THandle;  // parent writes commands here
    StdoutH: THandle; // parent reads output here
    Buffer: String;   // raw bytes (ACP) not yet consumed
    destructor Destroy; override;
  end;

  TSecAttr = record
    nLength: DWORD;
    lpSecurityDescriptor: Pointer;
    bInheritHandle: LongBool;
  end;
  PSecAttr = ^TSecAttr;

  TStartupInfoW2 = record
    cb: DWORD;
    lpReserved: PWideChar;
    lpDesktop: PWideChar;
    lpTitle: PWideChar;
    dwX: DWORD;
    dwY: DWORD;
    dwXSize: DWORD;
    dwYSize: DWORD;
    dwXCountChars: DWORD;
    dwYCountChars: DWORD;
    dwFillAttribute: DWORD;
    dwFlags: DWORD;
    wShowWindow: Word;
    cbReserved2: Word;
    lpReserved2: PByte;
    hStdInput: THandle;
    hStdOutput: THandle;
    hStdError: THandle;
  end;

  TProcInfo = record
    hProcess: THandle;
    hThread: THandle;
    dwProcessId: DWORD;
    dwThreadId: DWORD;
  end;

const
  STARTF_USESTDHANDLES_ADM = $00000100;
  CREATE_NO_WINDOW_ADM = $08000000;
  TERM_BUFFER_CAP = 1048576;

var
  Sessions: TList;
  Sync: TRTLCriticalSection;

function CreatePipe2(out readH: THandle; out writeH: THandle; sa: PSecAttr;
  size: DWORD): BOOL; stdcall; external 'kernel32.dll' name 'CreatePipe';
function CreateProcessW2(app: PWideChar; cmd: PWideChar; procAttr: Pointer;
  threadAttr: Pointer; inheritHandles: LongBool; flags: DWORD; env: Pointer;
  cwd: PWideChar; var si: TStartupInfoW2; var pi: TProcInfo): BOOL;
  stdcall; external 'kernel32.dll' name 'CreateProcessW';
function PeekNamedPipe2(hRead: THandle; buf: Pointer; nBuf: DWORD;
  readPtr: LPDWORD; availPtr: LPDWORD; remainPtr: LPDWORD): BOOL;
  stdcall; external 'kernel32.dll' name 'PeekNamedPipe';

destructor TTermSession.Destroy;
begin
  if StdinH <> 0 then CloseHandle(StdinH);
  if StdoutH <> 0 then CloseHandle(StdoutH);
  if ProcHandle <> 0 then CloseHandle(ProcHandle);
  inherited Destroy;
end;

{ Caller must hold Sync (read or write). }
function FindSessionLocked(const Id: String): TTermSession;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to Sessions.Count - 1 do
    if TTermSession(Sessions[I]).Id = Id then
    begin
      Result := TTermSession(Sessions[I]);
      Break;
    end;
end;

function SessionAlive(S: TTermSession): Boolean;
begin
  Result := (S <> nil) and (S.ProcHandle <> 0) and
    (WaitForSingleObject(S.ProcHandle, 0) = WAIT_TIMEOUT);
end;

procedure Drain(S: TTermSession);
var
  Avail, NRead: DWORD;
  Chunk: array[0..8191] of Byte;
  Raw: RawByteString;
begin
  if S.StdoutH = 0 then Exit;
  while True do
  begin
    Avail := 0;
    if not PeekNamedPipe2(S.StdoutH, nil, 0, nil, @Avail, nil) then Break;
    if Avail = 0 then Break;
    if Avail > SizeOf(Chunk) then Avail := SizeOf(Chunk);
    NRead := 0;
    if not ReadFile(S.StdoutH, Chunk, Avail, NRead, nil) then Break;
    if NRead = 0 then Break;
    SetLength(Raw, NRead);
    Move(Chunk[0], Raw[1], NRead);
    S.Buffer := S.Buffer + String(Raw);
    if Length(S.Buffer) > TERM_BUFFER_CAP then
      Delete(S.Buffer, 1, Length(S.Buffer) - TERM_BUFFER_CAP);
  end;
end;

{ Caller must hold Sync write lock. }
function RemoveSession(const Id: String): Boolean;
var
  I: Integer;
  S: TTermSession;
begin
  Result := False;
  for I := 0 to Sessions.Count - 1 do
    if TTermSession(Sessions[I]).Id = Id then
    begin
      S := TTermSession(Sessions[I]);
      Sessions.Delete(I);
      if SessionAlive(S) then
      begin
        TerminateProcess(S.ProcHandle, 1);
        WaitForSingleObject(S.ProcHandle, 1000);
      end;
      S.Free;
      Result := True;
      Break;
    end;
end;

procedure TermOpenJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  ShellSel, CmdLine: String;
  OutRead, OutWrite, InRead, InWrite: THandle;
  Sa: TSecAttr;
  Si: TStartupInfoW2;
  Pi: TProcInfo;
  S: TTermSession;
  Root, Meta: TJSONObject;
  G: TGUID;
begin
  ShellSel := LowerCase(JS_Str(Params, 'shell', 'cmd'));
  if ShellSel = 'powershell' then CmdLine := 'powershell.exe -NoProfile -NoLogo'
  else if ShellSel = 'pwsh' then CmdLine := 'pwsh.exe -NoProfile -NoLogo'
  else
  begin
    ShellSel := 'cmd';
    CmdLine := 'cmd.exe /q';
  end;

  FillChar(Sa, SizeOf(Sa), 0);
  Sa.nLength := SizeOf(Sa);
  Sa.bInheritHandle := True;
  OutRead := 0; OutWrite := 0; InRead := 0; InWrite := 0;
  if not CreatePipe2(OutRead, OutWrite, @Sa, 0) then
  begin
    Outc := OutcomeFail('terminal.open: CreatePipe(stdout) failed: ' +
      SysErrorMessage(GetLastError));
    Exit;
  end;
  if not CreatePipe2(InRead, InWrite, @Sa, 0) then
  begin
    CloseHandle(OutRead);
    CloseHandle(OutWrite);
    Outc := OutcomeFail('terminal.open: CreatePipe(stdin) failed: ' +
      SysErrorMessage(GetLastError));
    Exit;
  end;
  FillChar(Si, SizeOf(Si), 0);
  Si.cb := SizeOf(Si);
  Si.dwFlags := STARTF_USESTDHANDLES_ADM;
  Si.hStdInput := InRead;
  Si.hStdOutput := OutWrite;
  Si.hStdError := OutWrite;
  FillChar(Pi, SizeOf(Pi), 0);
  if not CreateProcessW2(nil, PWideChar(WideString(CmdLine)), nil, nil, True,
    CREATE_NO_WINDOW_ADM, nil, nil, Si, Pi) then
  begin
    CloseHandle(OutRead);
    CloseHandle(OutWrite);
    CloseHandle(InRead);
    CloseHandle(InWrite);
    Outc := OutcomeFail('terminal.open: cannot start ' + ShellSel + ': ' +
      SysErrorMessage(GetLastError));
    Exit;
  end;
  CloseHandle(Pi.hThread);
  CloseHandle(OutWrite);
  CloseHandle(InRead);

  S := TTermSession.Create;
  CreateGUID(G);
  S.Id := 'term-' + GUIDToString(G);
  S.Shell := ShellSel;
  S.ProcHandle := Pi.hProcess;
  S.Pid := Pi.dwProcessId;
  S.StdinH := InWrite;
  S.StdoutH := OutRead;
  S.Buffer := '';
  EnterCriticalSection(Sync);
  try
    Sessions.Add(S);
  finally
    LeaveCriticalSection(Sync);
  end;

  Root := TJSONObject.Create;
  Root.Elements['sessionId'] := TJSONString.Create(S.Id);
  Root.Elements['shell'] := TJSONString.Create(ShellSel);
  Root.Elements['pid'] := TJSONInt64Number.Create(Int64(S.Pid));
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['sessionId'] := TJSONString.Create(S.Id);
  Meta.Elements['pid'] := TJSONInt64Number.Create(Int64(S.Pid));
  Outc := OutcomeOk(Meta);
end;

procedure TermWriteJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Id, Data: String;
  FoundP: Boolean;
  S: TTermSession;
  ToWrite: String;
  Written: DWORD;
  Meta: TJSONObject;
begin
  Id := JS_StrOrNil(Params, 'sessionId', FoundP);
  if (not FoundP) or (Id = '') then
  begin
    Outc := OutcomeFail('terminal.write: sessionId: Required');
    Exit;
  end;
  Data := JS_StrOrNil(Params, 'data', FoundP);
  if not FoundP then
  begin
    Outc := OutcomeFail('terminal.write: data: Required');
    Exit;
  end;
  ToWrite := Data;
  if JS_BoolOr(Params, 'newline', True) then ToWrite := ToWrite + #13#10;
  EnterCriticalSection(Sync);
  try
    S := FindSessionLocked(Id);
    if S = nil then
    begin
      Outc := OutcomeFail('terminal.write: unknown sessionId: ' + Id);
      Exit;
    end;
    if not SessionAlive(S) then
    begin
      Outc := OutcomeFail('terminal.write: session process has exited: ' + Id);
      Exit;
    end;
    Written := 0;
    if (Length(ToWrite) > 0) and
      (not WriteFile(S.StdinH, ToWrite[1], Length(ToWrite), Written, nil) or
       (Written <> DWORD(Length(ToWrite)))) then
    begin
      Outc := OutcomeFail('terminal.write: WriteFile failed: ' +
        SysErrorMessage(GetLastError));
      Exit;
    end;
  finally
    LeaveCriticalSection(Sync);
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['sessionId'] := TJSONString.Create(Id);
  Meta.Elements['bytesWritten'] := TJSONInt64Number.Create(Int64(Written));
  Outc := OutcomeOk(Meta);
end;

procedure TermReadJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Id: String;
  FoundP: Boolean;
  S: TTermSession;
  WaitMs, Elapsed: Integer;
  Consume: Boolean;
  Data: String;
  Root, Meta: TJSONObject;
begin
  Id := JS_StrOrNil(Params, 'sessionId', FoundP);
  if (not FoundP) or (Id = '') then
  begin
    Outc := OutcomeFail('terminal.read: sessionId: Required');
    Exit;
  end;
  WaitMs := Integer(JS_Int(Params, 'waitMs', 300));
  if WaitMs < 0 then WaitMs := 0;
  if WaitMs > 5000 then WaitMs := 5000;
  Consume := JS_BoolOr(Params, 'consume', True);

  EnterCriticalSection(Sync);
  try
    S := FindSessionLocked(Id);
    if S = nil then
    begin
      Outc := OutcomeFail('terminal.read: unknown sessionId: ' + Id);
      Exit;
    end;
    Elapsed := 0;
    Drain(S);
    while (S.Buffer = '') and (Elapsed < WaitMs) and SessionAlive(S) do
    begin
      Sleep(50);
      Inc(Elapsed, 50);
      Drain(S);
    end;
    Data := S.Buffer;
    if Consume then S.Buffer := '';
    Root := TJSONObject.Create;
    Root.Elements['sessionId'] := TJSONString.Create(Id);
    Root.Elements['data'] := TJSONString.Create(Data);
    Root.Elements['buffered'] := TJSONInt64Number.Create(Int64(Length(S.Buffer)));
    Root.Elements['alive'] := TJSONBoolean.Create(SessionAlive(S));
    Ctx.StdoutJson(Root);
    Root.Free;
    Meta := TJSONObject.Create;
    Meta.Elements['bytes'] := TJSONInt64Number.Create(Int64(Length(Data)));
    Meta.Elements['alive'] := TJSONBoolean.Create(SessionAlive(S));
    Outc := OutcomeOk(Meta);
  finally
    LeaveCriticalSection(Sync);
  end;
end;

procedure TermCloseJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Id: String;
  FoundP: Boolean;
  Closed: Boolean;
  Meta: TJSONObject;
begin
  Id := JS_StrOrNil(Params, 'sessionId', FoundP);
  if (not FoundP) or (Id = '') then
  begin
    Outc := OutcomeFail('terminal.close: sessionId: Required');
    Exit;
  end;
  EnterCriticalSection(Sync);
  try
    Closed := RemoveSession(Id);
  finally
    LeaveCriticalSection(Sync);
  end;
  if not Closed then
  begin
    Outc := OutcomeFail('terminal.close: unknown sessionId: ' + Id);
    Exit;
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['sessionId'] := TJSONString.Create(Id);
  Meta.Elements['closed'] := TJSONBoolean.Create(True);
  Outc := OutcomeOk(Meta);
end;

initialization
  Sessions := TList.Create;
  InitializeCriticalSection(Sync);

finalization
  EnterCriticalSection(Sync);
  try
    while Sessions.Count > 0 do RemoveSession(TTermSession(Sessions[0]).Id);
  finally
    LeaveCriticalSection(Sync);
  end;
  Sessions.Free;
  DeleteCriticalSection(Sync);

end.
