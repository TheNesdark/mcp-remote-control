{$mode objfpc}{$H+}
{ Small process helpers shared by ps.kill, the Java attach launcher and
  the browser enable path: capture output with a timeout, detached spawn. }
unit uProc;

interface

uses
  SysUtils, Classes, Windows;

function RunCapture(const CmdLine: WideString; TimeoutMs: Integer;
  out StdOutText, StdErrText: String; out ExitCode: Integer): Boolean;
function SpawnWait(const CmdLine: WideString; TimeoutMs: Integer;
  out ExitCode: Integer): Boolean;
function CreateDetached(const CmdLine: WideString): Boolean;
function QuoteArg(const S: String): WideString;

implementation

type
  TCollectThread = class(TThread)
  private
    FHandle: THandle;
    FData: RawByteString;
  public
    constructor Create(AHandle: THandle);
    procedure Execute; override;
    function Text: String;
  end;

constructor TCollectThread.Create(AHandle: THandle);
begin
  inherited Create(True);
  FHandle := AHandle;
  Start;
end;

procedure TCollectThread.Execute;
var
  Buf: array[0..8191] of Byte;
  N: Cardinal;
  Chunk: RawByteString;
begin
  while ReadFile(FHandle, Buf, SizeOf(Buf), N, nil) and (N > 0) do
  begin
    SetString(Chunk, PAnsiChar(@Buf[0]), Integer(N));
    FData := FData + Chunk;
  end;
end;

function TCollectThread.Text: String;
begin
  Result := String(FData);
end;

function QuoteArg(const S: String): WideString;
var
  I: Integer;
  W: WideString;
begin
  W := S;
  if (Pos(' ', W) = 0) and (Pos('"', W) = 0) and (W <> '') then
    Exit(W);
  Result := '"';
  for I := 1 to Length(W) do
  begin
    if W[I] = '"' then Result := Result + '\"'
    else Result := Result + W[I];
  end;
  Result := Result + '"';
end;

function StartWithPipes(const CmdLine: WideString;
  out PI: TProcessInformation; out OutR, ErrR: THandle;
  Capture: Boolean): Boolean;
var
  SI: TStartupInfoW;
  Sec: TSecurityAttributes;
  OutW, ErrW: THandle;
begin
  Result := False;
  OutR := 0; ErrR := 0;
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  FillChar(Sec, SizeOf(Sec), 0);
  Sec.nLength := SizeOf(Sec);
  Sec.bInheritHandle := True;
  if Capture then
  begin
    if not CreatePipe(OutR, OutW, @Sec, 0) then Exit;
    if not CreatePipe(ErrR, ErrW, @Sec, 0) then
    begin CloseHandle(OutR); CloseHandle(OutW); Exit; end;
    SI.dwFlags := STARTF_USESTDHANDLES;
    SI.hStdInput := GetStdHandle(STD_INPUT_HANDLE);
    SI.hStdOutput := OutW;
    SI.hStdError := ErrW;
  end
  else
  begin
    OutW := 0;
    ErrW := 0;
  end;
  FillChar(PI, SizeOf(PI), 0);
  if CreateProcessW(nil, PwideChar(CmdLine), nil, nil, Capture,
    CREATE_NO_WINDOW, nil, nil, SI, PI) then
  begin
    if Capture then
    begin
      CloseHandle(OutW);
      CloseHandle(ErrW);
    end;
    Result := True;
  end
  else if Capture then
  begin
    CloseHandle(OutR);
    CloseHandle(OutW);
    CloseHandle(ErrR);
    CloseHandle(ErrW);
  end;
end;

function RunCapture(const CmdLine: WideString; TimeoutMs: Integer;
  out StdOutText, StdErrText: String; out ExitCode: Integer): Boolean;
var
  PI: TProcessInformation;
  OutR, ErrR: THandle;
  T1, T2: TCollectThread;
  Res: DWORD;
  StartTick: Int64;
begin
  StdOutText := '';
  StdErrText := '';
  ExitCode := -1;
  Result := False;
  if not StartWithPipes(CmdLine, PI, OutR, ErrR, True) then Exit;
  T1 := TCollectThread.Create(OutR);
  T2 := TCollectThread.Create(ErrR);
  StartTick := Int64(GetTickCount64);
  repeat
    Res := WaitForSingleObject(PI.hProcess, 50);
  until (Res = WAIT_OBJECT_0) or (Int64(GetTickCount64) - StartTick > TimeoutMs);
  if Res <> WAIT_OBJECT_0 then
  begin
    TerminateProcess(PI.hProcess, 1);
    WaitForSingleObject(PI.hProcess, 2000);
  end;
  GetExitCodeProcess(PI.hProcess, Cardinal(ExitCode));
  T1.WaitFor;
  T2.WaitFor;
  StdOutText := T1.Text;
  StdErrText := T2.Text;
  CloseHandle(OutR);
  CloseHandle(ErrR);
  CloseHandle(PI.hThread);
  CloseHandle(PI.hProcess);
  T1.Free;
  T2.Free;
  Result := True;
end;

function SpawnWait(const CmdLine: WideString; TimeoutMs: Integer;
  out ExitCode: Integer): Boolean;
var
  PI: TProcessInformation;
  OutR, ErrR: THandle;
  StartTick: Int64;
  Res: DWORD;
begin
  ExitCode := -1;
  Result := False;
  if not StartWithPipes(CmdLine, PI, OutR, ErrR, False) then Exit;
  StartTick := Int64(GetTickCount64);
  repeat
    Res := WaitForSingleObject(PI.hProcess, 50);
  until (Res = WAIT_OBJECT_0) or (Int64(GetTickCount64) - StartTick > TimeoutMs);
  if Res <> WAIT_OBJECT_0 then
  begin
    TerminateProcess(PI.hProcess, 1);
    WaitForSingleObject(PI.hProcess, 2000);
  end;
  GetExitCodeProcess(PI.hProcess, Cardinal(ExitCode));
  CloseHandle(PI.hThread);
  CloseHandle(PI.hProcess);
  Result := True;
end;

function CreateDetached(const CmdLine: WideString): Boolean;
var
  SI: TStartupInfoW;
  PI: TProcessInformation;
begin
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  Result := CreateProcessW(nil, PwideChar(CmdLine), nil, nil, False,
    CREATE_NO_WINDOW or DETACHED_PROCESS, nil, nil, SI, PI);
  if Result then
  begin
    CloseHandle(PI.hThread);
    CloseHandle(PI.hProcess);
  end;
end;

end.
