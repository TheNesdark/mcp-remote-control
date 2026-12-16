{$mode objfpc}{$H+}
{$APPTYPE GUI}
program rc_agent;

uses
  SysUtils, Classes, Windows, fpjson,
  uLog, uJx, uSettings, uJobs, uConn, uWs,
  uExec, uFs, uPs, uSysInfo, uShot,
  uCua, uBrowser, uMedia, uMisc, uWatchdog, uTray, uAutoUpdate, uAdmin, uTerm;

{$IFDEF EMBED_VERSION}
{$R 'version.res'}
{$ENDIF}

{$I uVersion.inc}

var
  GFatal: Boolean = False;
  GFatalReason: String = '';
  GExitRequested: Boolean = False;
  MainMutexName: String = 'Local\Mrc.Agent.MainPascal';

procedure OnFatalProc(const Reason: String);
begin
  GFatalReason := Reason;
  GFatal := True;
  LogError('fatal connection error', '{"reason":"' + JsonEscape(Reason) + '"}');
end;

procedure OnTrayExit;
begin
  GExitRequested := True;
  PostQuitMessage(0);
end;

procedure OnTrayRestart;
var
  Meta: TJSONObject;
begin
  DoRestart('', nil, Meta);
  if Meta <> nil then Meta.Free;
end;

procedure TrayPauseChanged(Sender: TObject);
begin
  if GTray <> nil then GTray.UpdateStatus;
end;

type
  TConnThread = class(TThread)
  private
    FConn: TAgentConnection;
  public
    constructor Create(Conn: TAgentConnection);
    procedure Execute; override;
  end;

constructor TConnThread.Create(Conn: TAgentConnection);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FConn := Conn;
  Start;
end;

procedure TConnThread.Execute;
begin
  try
    FConn.Run;
  except
    on E: Exception do
      LogError('connection thread died', '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
end;

function BuildArgsFromCmdLine: TCliArgs;
var
  Argv: array of String;
  I: Integer;
begin
  SetLength(Argv, ParamCount);
  for I := 1 to ParamCount do Argv[I - 1] := ParamStr(I);
  Result := TCliArgs.Create(Argv);
end;

function FirstNonEmptyStr(const Vals: array of String): String;
var I: Integer;
begin
  for I := Low(Vals) to High(Vals) do
    if Trim(Vals[I]) <> '' then Exit(Vals[I]);
  Result := '';
end;

var
  Args: TCliArgs;
  Jobs: TJobManager;
  Conn: TAgentConnection;
  Streams: TStreamManager;
  Tray: TTray;
  ConnThread: TConnThread;
  TrayWanted: Boolean;
  Msg: TMsg;
  Line: String;
  MainMutex: THandle;

procedure TrayConnectionChanged(Sender: TObject);
begin
  if Tray <> nil then Tray.UpdateStatus;
end;

begin
  { Internal strings are CP1252 by contract (see uJx): pin the FPC
    default codepage to 1252 so AnsiString conversions behave the same
    on machines with the UTF-8 system codepage enabled. }
  SetMultiByteConversionCodePage(1252);
  Args := BuildArgsFromCmdLine;

  LogSetLevel(FirstNonEmptyStr([Args.Get('log-level'),
    SysUtils.GetEnvironmentVariable('MRC_LOG_LEVEL'), 'info']));

  if Args.FlagTrue('console') then
  begin
    if not AttachConsole(DWORD(-1)) then AllocConsole;
  end;

  if Args.FlagTrue('watchdog') then
  begin
    LogSetFile(DefaultLogFile);
    Halt(WatchdogRun);
  end;

  { Single instance per logon session: a second bare launch (double-click
    while the installed agent already runs) used to spawn a duplicate
    process/identity. The mutex is held for the process lifetime (never
    closed on purpose); the watchdog child above does not take it. }
  MainMutex := CreateMutex(nil, False, PChar(MainMutexName));
  if (MainMutex <> 0) and (GetLastError = ERROR_ALREADY_EXISTS) then
  begin
    LogSetFile(DefaultLogFile);
    LogWarn('another instance is already running; exiting',
      '{"pid":' + IntToStr(GetCurrentProcessId) + '}');
    { Silent exit by policy: no window is ever shown to the end user except
      the first-run form on a genuine first install. A modal dialog here
      could sit unanswered on screen forever (e.g. racing a swap relaunch)
      with the agent unreachable and no watchdog running. }
    Halt(0);
  end;

  LoadSettings(Args);
  LogSetFile(Settings.LogFile);

  if SettingsNeedsFirstRun(Args) then
  begin
    try
      if ShowSettingsDialog(True, nil) then
      begin
        LoadSettings(Args);
        LogSetFile(Settings.LogFile);
      end;
    except
      on E: Exception do
        LogError('the first-run form could not be shown',
          '{"error":"' + JsonEscape(E.Message) + '"}');
    end;
  end;

  LogInfo('rc-agent (pascal) starting', '{"version":"' + PASCAL_VERSION +
    '","name":"' + JsonEscape(Settings.Name) + '","server":"' +
    JsonEscape(Settings.ServerUrl) + '"}');
  if Settings.UsingDefaultToken then
    LogWarn('using the default dev token; pass --token or set MRC_TOKEN');
  if not Args.FlagTrue('no-watchdog') then
    WatchdogStart;

  Jobs := TJobManager.Create(Args.IntOr('max-jobs', 4), nil);
  Conn := TAgentConnection.Create(Jobs, nil);
  Jobs.SetSend(@Conn.SendJsonString);
  Streams := TStreamManager.Create(@Conn.SendJsonString);
  Conn.SetStreams(Streams);
  Conn.OnFatal := @OnFatalProc;
  Conn.OnConnectionChanged := @TrayConnectionChanged;

  Jobs.Register('exec', @ExecJob);
  Jobs.Register('info', @InfoJob);
  Jobs.Register('fs.list', @FsListJob);
  Jobs.Register('fs.read', @FsReadJob);
  Jobs.Register('fs.write', @FsWriteJob);
  Jobs.Register('fs.hash', @FsHashJob);
  Jobs.Register('ps.list', @PsListJob);
  Jobs.Register('ps.kill', @PsKillJob);
  Jobs.Register('screenshot', @ScreenshotJob);
  Jobs.Register('camera', @CameraJob);
  Jobs.Register('message', @MessageJob);
  Jobs.Register('restart', @RestartJob);
  Jobs.Register('cua', @CuaJob);
  Jobs.Register('browser', @BrowserJob);
  Jobs.Register('record', @RecordJob);
  Jobs.Register('record.status', @RecordStatusJob);
  Jobs.Register('diagnose', @DiagnoseJob);
  Jobs.Register('settings', @SettingsJob);
  Jobs.Register('printers.list', @PrintersListJob);
  Jobs.Register('printers.jobs', @PrintersJobsJob);
  Jobs.Register('printers.pause', @PrintersPauseJob);
  Jobs.Register('printers.resume', @PrintersResumeJob);
  Jobs.Register('printers.cancelJob', @PrintersCancelJob);
  Jobs.Register('printers.setDefault', @PrintersSetDefaultJob);
  Jobs.Register('printers.testPage', @PrintersTestPageJob);
  Jobs.Register('software.list', @SoftwareListJob);
  Jobs.Register('devices.problems', @DevicesProblemsJob);
  Jobs.Register('health.windows', @HealthWindowsJob);
  Jobs.Register('printers.add', @PrintersAddJob);
  Jobs.Register('printers.remove', @PrintersRemoveJob);
  Jobs.Register('registry.get', @RegistryGetJob);
  Jobs.Register('registry.set', @RegistrySetJob);
  Jobs.Register('registry.delete', @RegistryDeleteJob);
  Jobs.Register('services.list', @ServicesListJob);
  Jobs.Register('services.start', @ServicesStartJob);
  Jobs.Register('services.stop', @ServicesStopJob);
  Jobs.Register('tasks.list', @TasksListJob);
  Jobs.Register('eventlog.query', @EventLogJob);
  Jobs.Register('disk.health', @DiskHealthJob);
  Jobs.Register('updates.pending', @UpdatesPendingJob);
  Jobs.Register('clipboard.get', @ClipboardGetJob);
  Jobs.Register('clipboard.set', @ClipboardSetJob);
  Jobs.Register('net.info', @NetInfoJob);
  Jobs.Register('terminal.open', @TermOpenJob);
  Jobs.Register('terminal.write', @TermWriteJob);
  Jobs.Register('terminal.read', @TermReadJob);
  Jobs.Register('terminal.close', @TermCloseJob);
  Jobs.Register('fs.stat', @FsStatJob);

  ConnThread := TConnThread.Create(Conn);

  TrayWanted := Args.FlagTrue('tray') or (not Args.FlagTrue('no-tray'));
  Tray := nil;
  if TrayWanted then
  begin
    Tray := TTray.Create(Conn);
    Tray.OnExitRequested := @OnTrayExit;
    Tray.OnRestartRequested := @OnTrayRestart;
    Conn.OnPausedChanged := @TrayPauseChanged;
    Tray.Start;
    Tray.UpdateStatus;
    while not GFatal and not GExitRequested do
    begin
      if not GetMessageW(Msg, 0, 0, 0) then Break;
      TranslateMessage(Msg);
      DispatchMessageW(Msg);
    end;
  end
  else if Args.FlagTrue('console') then
  begin
    while not GFatal do
    begin
      if EOF(Input) then
      begin
        Sleep(200);
        Continue;
      end;
      ReadLn(Line);
      Line := LowerCase(Trim(Line));
      if Line = 'pause' then Conn.SetPaused(True)
      else if Line = 'resume' then Conn.SetPaused(False)
      else if (Line = 'quit') or (Line = 'exit') then
      begin
        GExitRequested := True;
        Break;
      end;
    end;
  end
  else
  begin
    while not GFatal and not GExitRequested do
      Sleep(200);
  end;

  if GExitRequested then
  begin
    WatchdogAskStop;
    Jobs.CancelAll;
    Conn.Stop;
    Halt(0);
  end;
  if GFatal then
  begin
    Jobs.CancelAll;
    Conn.Stop;
    Halt(1);
  end;
  Halt(0);
end.
