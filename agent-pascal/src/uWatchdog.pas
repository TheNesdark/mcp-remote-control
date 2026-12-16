{$mode objfpc}{$H+}
{ Watchdog: same exe with --watchdog watches the agent pid file and
  relaunches it. Port of Watchdog.cs (own mutex/dir so it can coexist
  with the .NET agent). }
unit uWatchdog;

interface

uses
  SysUtils, Classes, Windows;

function WatchdogIsRunning: Boolean;
procedure WatchdogStart;
procedure WatchdogAskStop;
{ Rewrite agent.args from the live Settings (called after a settings
  write): without this the watchdog would relaunch a crashed/restarted
  agent with the stale argv — and a stale --name there wins over the
  updated config at LoadSettings, resurrecting the old name. }
procedure WatchdogUpdateArgsFile;
function WatchdogRun: Integer;

implementation

uses
  uLog, uSettings, uProc;

const
  MutexName = 'Local\Mrc.Agent.WatchdogPascal';
  GraceMs = 8000;
  MaxQuickRestarts = 3;

function PidFilePath: String;
begin
  Result := IncludeTrailingPathDelimiter(LocalDir) + 'agent.pid';
end;

function ArgsFilePath: String;
begin
  Result := IncludeTrailingPathDelimiter(LocalDir) + 'agent.args';
end;

function StopFilePath: String;
begin
  Result := IncludeTrailingPathDelimiter(LocalDir) + 'watchdog.stop';
end;

type
  TFake = record end;

function K32QueryFullImage(hProcess: THandle; flags: DWORD;
  lpExeName: PWideChar; lpdwSize: POINTER): BOOL; stdcall;
  external 'kernel32.dll' name 'QueryFullProcessImageNameW';

function ProcessImageName(Pid: Integer): String;
var
  H: THandle;
  Buf: array[0..1023] of WideChar;
  Sz: DWORD;
begin
  Result := '';
  H := OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, DWORD(Pid));
  if H = 0 then Exit;
  try
    Sz := Length(Buf);
    if K32QueryFullImage(H, 0, Buf, @Sz) then
      Result := UTF8Encode(WideString(Copy(Buf, 0, Sz)));
  finally
    CloseHandle(H);
  end;
end;

function PidAlive(Pid: Integer): Boolean;
var
  H: THandle;
  Code: DWORD;
  Img: String;
  Base: String;
begin
  Result := False;
  if Pid <= 0 then Exit;
  H := OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, DWORD(Pid));
  if H = 0 then Exit;
  try
    if not GetExitCodeProcess(H, Code) then Exit;
    if Code <> 259 then Exit; // STILL_ACTIVE
  finally
    CloseHandle(H);
  end;
  Img := ProcessImageName(Pid);
  Base := LowerCase(ExtractFileName(Img));
  Result := Copy(Base, 1, 8) = 'rc-agent';
end;

function ReadPidFile: Integer;
var SL: TStringList;
begin
  Result := 0;
  if not FileExists(PidFilePath) then Exit;
  SL := TStringList.Create;
  try
    SL.LoadFromFile(PidFilePath);
    Result := StrToIntDef(Trim(SL.Text), 0);
  except
    Result := 0;
  end;
  SL.Free;
end;

procedure WriteTextFile(const Path, Content: String);
var SL: TStringList;
begin
  try
    ForceDirectories(ExtractFileDir(Path));
    SL := TStringList.Create;
    try
      SL.Text := Content;
      SL.SaveToFile(Path);
    finally
      SL.Free;
    end;
  except
  end;
end;

function IsValuedFlag(const Lower: String): Boolean;
begin
  Result := (Lower = 'name') or (Lower = 'server') or (Lower = 'config') or
    (Lower = 'log-level') or (Lower = 'log-file') or (Lower = 'tags') or
    (Lower = 'id') or (Lower = 'max-jobs');
end;

function IsBareFlag(const Lower: String): Boolean;
begin
  Result := (Lower = 'paused') or (Lower = 'no-tray') or (Lower = 'tray') or
    (Lower = 'no-auto-update') or (Lower = 'tls-insecure') or
    (Lower = 'console') or (Lower = 'no-watchdog');
end;

function BuildArgsLine(const PatchName, PatchServer, PatchConfig,
  PatchLog: String): String;
var
  I: Integer;
  Arg, Key, Val: String;
  Eq: Integer;
  Out: String;
begin
  Out := '';
  I := 1;
  while I <= ParamCount do
  begin
    Arg := ParamStr(I);
    if Copy(Arg, 1, 2) <> '--' then
    begin
      Inc(I);
      Continue;
    end;
    Key := Copy(Arg, 3, MaxInt);
    Eq := Pos('=', Key);
    Val := '';
    if Eq > 0 then
    begin
      Val := Copy(Key, Eq + 1, MaxInt);
      Key := Copy(Key, 1, Eq - 1);
    end
    else if IsValuedFlag(LowerCase(Key)) and (I + 1 <= ParamCount) and
      (Copy(ParamStr(I + 1), 1, 2) <> '--') then
    begin
      Val := ParamStr(I + 1);
      Inc(I);
    end;
    if (LowerCase(Key) = 'token') or (LowerCase(Key) = 'watchdog') then
    begin
      Inc(I);
      Continue;
    end;
    if IsValuedFlag(LowerCase(Key)) then
    begin
      if SameText(Key, 'name') and (PatchName <> '') then Val := PatchName
      else if SameText(Key, 'server') and (PatchServer <> '') then Val := PatchServer
      else if SameText(Key, 'config') and (PatchConfig <> '') then Val := PatchConfig
      else if SameText(Key, 'log-file') and (PatchLog <> '') then Val := PatchLog;
      if Out <> '' then Out := Out + ' ';
      Out := Out + '--' + Key;
      if Val <> '' then Out := Out + '=' + Val;
    end
    else if IsBareFlag(LowerCase(Key)) then
    begin
      if Out <> '' then Out := Out + ' ';
      Out := Out + '--' + Key;
      if Val <> '' then Out := Out + '=' + Val;
    end;
    Inc(I);
  end;
  Result := Out;
end;

procedure WriteArgsFile;
begin
  WriteTextFile(ArgsFilePath, BuildArgsLine('', '', '', ''));
end;

procedure WatchdogUpdateArgsFile;
begin
  if Settings = nil then Exit;
  WriteTextFile(ArgsFilePath, BuildArgsLine(Settings.Name, Settings.ServerUrl,
    Settings.ConfigPath, Settings.LogFile));
end;

function ReadArgsFile: String;
var SL: TStringList;
begin
  Result := '';
  if not FileExists(ArgsFilePath) then Exit;
  SL := TStringList.Create;
  try
    SL.LoadFromFile(ArgsFilePath);
    Result := Trim(SL.Text);
  except
    Result := '';
  end;
  SL.Free;
end;

function WatchdogIsRunning: Boolean;
var
  MutexH: THandle;
  Res: DWORD;
begin
  MutexH := CreateMutex(nil, False, PChar(MutexName));
  if MutexH = 0 then Exit(False);
  Res := WaitForSingleObject(MutexH, 0);
  if Res = WAIT_OBJECT_0 then
  begin
    ReleaseMutex(MutexH);
    CloseHandle(MutexH);
    Exit(False);
  end;
  CloseHandle(MutexH);
  if Res = WAIT_TIMEOUT then Exit(True);
  Result := False; // abandoned: nobody is watching
end;

procedure WatchdogAskStop;
begin
  try
    ForceDirectories(LocalDir);
    WriteTextFile(StopFilePath, FormatDateTime('yyyy"-"mm"-"dd"T"hh:nn:ss', SysUtils.Now));
  except
  end;
end;

procedure WatchdogStart;
var
  Cmd: WideString;
begin
  try
    ForceDirectories(LocalDir);
  except
  end;
  { Always publish our pid first: after a restart the new main must take
    over the pid file even when the old watchdog is still alive, or it
    would later relaunch a duplicate next to the restarted agent. }
  WriteTextFile(PidFilePath, IntToStr(GetCurrentProcessId));
  WriteArgsFile;
  if WatchdogIsRunning then Exit;
  Cmd := QuoteArg(ExePath) + ' --watchdog';
  if CreateDetached(Cmd) then
    LogInfo('watchdog started', '{"pid":' + IntToStr(GetCurrentProcessId) + '}')
  else
    LogWarn('the watchdog could not be started');
end;

function ConsumeStop: Boolean;
begin
  Result := False;
  if not FileExists(StopFilePath) then Exit;
  try SysUtils.DeleteFile(StopFilePath); except end;
  Result := True;
end;

function WatchdogRun: Integer;
var
  MutexH: THandle;
  Res: DWORD;
  QuickRestarts, Pid, I: Integer;
  Args: String;
  Cmd: WideString;
  Exe: String;
  SlowLogged, StopNow: Boolean;
begin
  Result := 0;
  MutexH := CreateMutex(nil, False, PChar(MutexName));
  if MutexH = 0 then Exit(0);
  Res := WaitForSingleObject(MutexH, 0);
  if Res = WAIT_ABANDONED then
    LogInfo('watchdog: the previous watchdog did not release the mutex, taking it over');
  if (Res <> WAIT_OBJECT_0) and (Res <> WAIT_ABANDONED) then
  begin
    LogInfo('watchdog: another one is already running');
    CloseHandle(MutexH);
    Exit(0);
  end;
  Exe := ExePath;
  LogInfo('watchdog: watching', '{"pid":' + IntToStr(GetCurrentProcessId) + '}');
  QuickRestarts := 0;
  SlowLogged := False;
  while True do
  begin
    Sleep(2000);
    if ConsumeStop then
    begin
      LogInfo('watchdog: the agent was stopped on purpose, going away');
      Break;
    end;
    Pid := ReadPidFile;
    if PidAlive(Pid) then
    begin
      QuickRestarts := 0;
      SlowLogged := False;
      Continue;
    end;
    Sleep(GraceMs);
    if ConsumeStop then Break;
    Pid := ReadPidFile;
    if PidAlive(Pid) then
    begin
      QuickRestarts := 0;
      SlowLogged := False;
      Continue;
    end;
    Inc(QuickRestarts);
    if QuickRestarts >= MaxQuickRestarts then
    begin
      { Never give up entirely: after the quick retries, keep trying once
        a minute forever (still honoring the stop file). A machine that
        crash-loops at 3 a.m. recovers on its own when the cause clears
        (network back, hub back) instead of staying agent-less until the
        next logon. }
      if not SlowLogged then
      begin
        LogWarn('watchdog: agent keeps dying right after starting; switching to slow retry (1/min)',
          '{"attempts":' + IntToStr(QuickRestarts) +
          ',"hint":"look at the last lines of the agent log"}');
        SlowLogged := True;
      end;
      StopNow := False;
      for I := 1 to 60 do
      begin
        Sleep(1000);
        if ConsumeStop then
        begin
          StopNow := True;
          Break;
        end;
      end;
      if StopNow then Break;
    end
    else
      LogWarn('watchdog: the agent is not running, starting it again',
        '{"attempt":' + IntToStr(QuickRestarts) + '}');
    Args := ReadArgsFile;
    Cmd := QuoteArg(Exe);
    if Args <> '' then Cmd := Cmd + ' ' + WideString(Args);
    if not CreateDetached(Cmd) then
      LogError('watchdog: could not restart the agent');
  end;
  ReleaseMutex(MutexH);
  CloseHandle(MutexH);
end;

end.
