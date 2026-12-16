{$mode objfpc}{$H+}
{ message / restart / settings jobs. Port of Message.cs, Restart.cs
  (simplified relaunch script) and SettingsJob.cs. }
unit uMisc;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure MessageJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure RestartJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure SettingsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
function DoRestart(const UpdatePath: String; ArgsList: TStringList;
  out Meta: TJSONObject): Boolean;
function SpawnDetachedScript(const ScriptPath: String): Boolean;

implementation

uses
  Windows, uJx, uLog, uSettings, uWatchdog, uProc;

{$I uVersion.inc}

type
  TMsgThread = class(TThread)
  private
    FText, FTitle: String;
    FFlags: Cardinal;
  public
    constructor Create(const AText, ATitle: String; AFlags: Cardinal);
    procedure Execute; override;
  end;

constructor TMsgThread.Create(const AText, ATitle: String; AFlags: Cardinal);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FText := AText;
  FTitle := ATitle;
  FFlags := AFlags;
  Start;
end;

procedure TMsgThread.Execute;
begin
  try
    MessageBoxW(0, PWideChar(WideString(FText)),
      PWideChar(WideString(FTItle)), FFlags);
  except
    on E: Exception do
      LogWarn('message: the box could not be shown',
        '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
end;

const
  MB_OK = $00000000;
  MB_OKCANCEL = $00000001;
  MB_YESNO = $00000004;
  MB_YESNOCANCEL = $00000003;
  MB_ICONERROR = $00000010;
  MB_ICONQUESTION = $00000020;
  MB_ICONWARNING = $00000030;
  MB_ICONINFORMATION = $00000040;

procedure MessageJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Txt, Title, Style, Buttons: String;
  Flags: Cardinal;
  Meta: TJSONObject;
begin
  Txt := Trim(JS_Str(Params, 'text', ''));
  if Txt = '' then
  begin
    Outc := OutcomeFail('text: Required');
    Exit;
  end;
  Title := Trim(JS_Str(Params, 'title', ''));
  if Title = '' then Title := 'Remote control';
  Style := JS_Str(Params, 'style', 'info');
  Buttons := JS_Str(Params, 'buttons', 'ok');
  Flags := MB_OK;
  if Buttons = 'okcancel' then Flags := MB_OKCANCEL
  else if Buttons = 'yesno' then Flags := MB_YESNO
  else if Buttons = 'yesnocancel' then Flags := MB_YESNOCANCEL;
  if Style = 'warning' then Flags := Flags or MB_ICONWARNING
  else if Style = 'error' then Flags := Flags or MB_ICONERROR
  else if Style = 'question' then Flags := Flags or MB_ICONQUESTION
  else Flags := Flags or MB_ICONINFORMATION;
  TMsgThread.Create(Txt, Title, Flags);
  LogInfo('message shown', '{"title":"' + JsonEscape(Title) +
    '","style":"' + JsonEscape(Style) + '"}');
  Meta := TJSONObject.Create;
  Meta.Elements['shown'] := TJSONBoolean.Create(True);
  Meta.Elements['title'] := TJSONString.Create(Title);
  Meta.Elements['style'] := TJSONString.Create(Style);
  Meta.Elements['buttons'] := TJSONString.Create(Buttons);
  Outc := OutcomeOk(Meta);
end;

{ ---------------- restart ---------------- }

type
  TExitThread = class(TThread)
    procedure Execute; override;
  end;

procedure TExitThread.Execute;
begin
  Sleep(1500);
  Halt(0);
end;

function SpawnDetachedScript(const ScriptPath: String): Boolean;
var
  TaskName: String;
  Cmd: WideString;
  ExitCode: Integer;
  Ok: Boolean;
begin
  Result := False;
  TaskName := 'mrc-restart-' + Copy(Format('%x%x', [Int64(GetTickCount64),
    LongWord(GetCurrentProcessId)]), 1, 8);
  Cmd := 'schtasks /create /tn ' + WideString(TaskName) +
    ' /tr "cmd.exe /c \"' + WideString(ScriptPath) + '\"" /sc once /st 00:00 /f';
  Ok := SpawnWait(Cmd, 5000, ExitCode) and (ExitCode = 0);
  if Ok then
  begin
    Cmd := 'schtasks /run /tn ' + WideString(TaskName);
    Ok := SpawnWait(Cmd, 5000, ExitCode) and (ExitCode = 0);
  end;
  if Ok then
  begin
    LogInfo('restart: relaunch task started', '{"task":"' + TaskName + '"}');
    Exit(True);
  end;
  LogWarn('restart: schtasks relaunch failed', '{"task":"' + TaskName + '"}');
  Cmd := 'cmd.exe /c start /b "" "' + WideString(ScriptPath) + '"';
  Result := CreateDetached(Cmd);
  if Result then
    LogInfo('restart: relaunch via cmd start')
  else
    LogError('detached relaunch failed');
end;

function BuildRestartScript(const ExecPath, UpdatePath: String;
  ArgsList: TStringList): String;
var
  LocalExe, Target, OldPath, ImageName, QuotedArgs: String;
  Lines: TStringList;
  I: Integer;
  SL: TStringList;
begin
  LocalExe := IncludeTrailingPathDelimiter(LocalDir) + ExtractFileName(ExecPath);
  if FileExists(LocalExe) or (LowerCase(LocalExe) = LowerCase(ExecPath)) then
    Target := LocalExe
  else
    Target := ExecPath;
  OldPath := Target + '.old';
  ImageName := ExtractFileName(Target);
  QuotedArgs := '';
  if ArgsList <> nil then
    for I := 0 to ArgsList.Count - 1 do
    begin
      if QuotedArgs <> '' then QuotedArgs := QuotedArgs + ' ';
      QuotedArgs := QuotedArgs + '"' + ArgsList[I] + '"';
    end;
  Lines := TStringList.Create;
  try
    Lines.Add('@echo off');
    if UpdatePath <> '' then
    begin
      Lines.Add('set OLD_PID=' + IntToStr(GetCurrentProcessId));
      Lines.Add('set RETRIES=0');
      Lines.Add(':waitpid');
      Lines.Add('tasklist /fi "PID eq %OLD_PID%" 2>nul | find /i "%OLD_PID%" >nul');
      Lines.Add('if errorlevel 1 goto unlocked');
      Lines.Add('set /a RETRIES+=1');
      Lines.Add('if %RETRIES% GEQ 40 goto busy');
      Lines.Add('ping -n 2 127.0.0.1 >nul');
      Lines.Add('goto waitpid');
      Lines.Add(':unlocked');
      { Kill loop: the watchdog can respawn the main process between the
        waitpid exit and the move, relocking the exe. Keep killing until
        no process with this image remains (bounded). }
      Lines.Add('set KILLRETRIES=0');
      Lines.Add(':killloop');
      Lines.Add('taskkill /f /im ' + ImageName + ' >nul 2>&1');
      Lines.Add('ping -n 2 127.0.0.1 >nul');
      Lines.Add('tasklist /fi "imagename eq ' + ImageName + '" 2>nul | find /i "' +
        ImageName + '" >nul');
      Lines.Add('if errorlevel 1 goto killed');
      Lines.Add('set /a KILLRETRIES+=1');
      Lines.Add('if %KILLRETRIES% LSS 30 goto killloop');
      Lines.Add(':killed');
      Lines.Add('set SWAPRETRIES=0');
      Lines.Add(':swapretry');
      Lines.Add('move /y "' + Target + '" "' + OldPath + '" >nul 2>&1');
      Lines.Add('if not errorlevel 1 goto swapped');
      Lines.Add('set /a SWAPRETRIES+=1');
      Lines.Add('if %SWAPRETRIES% GEQ 30 goto busy');
      Lines.Add('ping -n 2 127.0.0.1 >nul');
      Lines.Add('goto swapretry');
      Lines.Add(':swapped');
      Lines.Add('set INSTRETRIES=0');
      Lines.Add(':instretry');
      Lines.Add('move /y "' + UpdatePath + '" "' + Target + '" >nul 2>&1');
      Lines.Add('if exist "' + Target + '" goto relaunch');
      Lines.Add('set /a INSTRETRIES+=1');
      Lines.Add('if %INSTRETRIES% LSS 30 goto instretry');
      Lines.Add('move /y "' + OldPath + '" "' + Target + '" >nul 2>&1');
      Lines.Add('goto relaunch');
      Lines.Add(':busy');
      Lines.Add('move /y "' + UpdatePath + '" "' + Target + '.new" >nul 2>&1');
      Lines.Add('if not exist "' + Target + '" move /y "' + OldPath +
        '" "' + Target + '" >nul 2>&1');
      Lines.Add(':relaunch');
      { Never double-start: if an instance is already running (busy path
        where the old binary survived), leave it alone. }
      Lines.Add('tasklist /fi "imagename eq ' + ImageName + '" 2>nul | find /i "' +
        ImageName + '" >nul');
      Lines.Add('if not errorlevel 1 goto end');
    end;
    if QuotedArgs <> '' then
      Lines.Add('start "" "' + Target + '" ' + QuotedArgs)
    else
      Lines.Add('start "" "' + Target + '"');
    if UpdatePath <> '' then
    begin
      Lines.Add('timeout /t 3 /nobreak >nul');
      Lines.Add('del /f /q "' + OldPath + '" >nul 2>&1');
    end;
    Lines.Add(':end');
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
  SL := TStringList.Create;
  SL.Free;
end;

{ Patch argv values in place from the live Settings, so a relaunch after
  a settings write uses the new name/server/token instead of the values
  the process was originally launched with. Replace-only: flags that
  were not on the original command line stay absent (config/env apply). }
procedure ApplyCurrentSettingsToArgs(Args: TStringList);
  procedure SetArg(const Flag, Value: String);
  var
    I: Integer;
    Tok: String;
  begin
    if Value = '' then Exit;
    for I := 0 to Args.Count - 1 do
    begin
      Tok := Args[I];
      if SameText(Tok, Flag) then
      begin
        if I + 1 < Args.Count then Args[I + 1] := Value;
        Exit;
      end;
      { --flag=value form (how relaunched argv comes back on Windows) }
      if (Length(Tok) >= Length(Flag) + 1) and (Tok[Length(Flag) + 1] = '=') and
        SameText(Copy(Tok, 1, Length(Flag)), Flag) then
      begin
        Args[I] := Flag + '=' + Value;
        Exit;
      end;
    end;
  end;
begin
  if Settings = nil then Exit;
  SetArg('--name', Settings.Name);
  SetArg('--server', Settings.ServerUrl);
  SetArg('--token', Settings.Token);
  SetArg('--config', Settings.ConfigPath);
  SetArg('--log-file', Settings.LogFile);
end;

function DoRestart(const UpdatePath: String; ArgsList: TStringList;
  out Meta: TJSONObject): Boolean;
var
  ExecPath, Script: String;
  OwnArgs: TStringList;
  I: Integer;
  SL: TStringList;
  Spawned: Boolean;
begin
  Meta := nil;
  Result := False;
  ExecPath := ExePath;
  if ArgsList = nil then
  begin
    OwnArgs := TStringList.Create;
    for I := 1 to ParamCount do OwnArgs.Add(ParamStr(I));
    ApplyCurrentSettingsToArgs(OwnArgs);
  end
  else
    OwnArgs := ArgsList;
  if UpdatePath <> '' then OwnArgs.Add('--from-swap');
  Script := IncludeTrailingPathDelimiter(LocalDir) +
    'mrc-restart-' + IntToStr(NowUtcMs) + '.bat';
  try
    SL := TStringList.Create;
    try
      SL.Text := BuildRestartScript(ExecPath, UpdatePath, OwnArgs);
      ForceDirectories(ExtractFileDir(Script));
      SL.SaveToFile(Script);
    finally
      SL.Free;
    end;
  except
    on E: Exception do
    begin
      if OwnArgs <> ArgsList then OwnArgs.Free;
      Meta := TJSONObject.Create;
      Meta.Elements['ok'] := TJSONBoolean.Create(False);
      Meta.Elements['platform'] := TJSONString.Create('windows');
      Meta.Elements['execPath'] := TJSONString.Create(ExecPath);
      Meta.Elements['error'] :=
        TJSONString.Create('could not write the relaunch script: ' + E.Message);
      Meta.Elements['script'] := TJSONString.Create(Script);
      Exit;
    end;
  end;
  Spawned := SpawnDetachedScript(Script);
  if OwnArgs <> ArgsList then OwnArgs.Free;
  if not Spawned then
  begin
    Meta := TJSONObject.Create;
    Meta.Elements['ok'] := TJSONBoolean.Create(False);
    Meta.Elements['platform'] := TJSONString.Create('windows');
    Meta.Elements['execPath'] := TJSONString.Create(ExecPath);
    Meta.Elements['error'] := TJSONString.Create(
      'could not launch the detached relaunch script; restart the agent manually to apply changes');
    Meta.Elements['script'] := TJSONString.Create(Script);
    Exit;
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['ok'] := TJSONBoolean.Create(True);
  Meta.Elements['platform'] := TJSONString.Create('windows');
  Meta.Elements['execPath'] := TJSONString.Create(ExecPath);
  Meta.Elements['updating'] := TJSONBoolean.Create(UpdatePath <> '');
  Meta.Elements['relaunch'] := TJSONString.Create('direct');
  Meta.Elements['script'] := TJSONString.Create(Script);
  Meta.Elements['exiting'] := TJSONBoolean.Create(True);
  TExitThread.Create(False);
  Result := True;
end;

procedure RestartJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  UpdatePath: String;
  ArgsList: TStringList;
  Arr: TJSONArray;
  I: Integer;
  Meta: TJSONObject;
  Spawned: Boolean;
begin
  UpdatePath := JS_Str(Params, 'updatePath', '');
  ArgsList := nil;
  Arr := JArr(Params, 'args');
  if Arr <> nil then
  begin
    ArgsList := TStringList.Create;
    for I := 0 to Arr.Count - 1 do
      if Arr[I].JSONType = jtString then ArgsList.Add(Arr[I].AsString);
  end;
  Spawned := DoRestart(UpdatePath, ArgsList, Meta);
  if ArgsList <> nil then ArgsList.Free;
  // C#: both spawn success and spawn failure are successful jobs whose
  // meta carries ok true/false.
  Outc := OutcomeOk(Meta);
  Spawned := Spawned; // silence
end;

{ ---------------- settings job ---------------- }

function MaskToken(const Token: String): String;
var I: Integer;
begin
  if Token = '' then Exit('');
  if Length(Token) <= 8 then
  begin
    Result := '';
    for I := 1 to Length(Token) do Result := Result + '*';
    Exit;
  end;
  Result := Copy(Token, 1, 4);
  for I := 1 to Length(Token) - 8 do Result := Result + '*';
  Result := Result + Copy(Token, Length(Token) - 3, 4);
end;

function MaskIn(const Command, Token: String): String;
begin
  Result := Command;
  if (Command = '') or (Token = '') then Exit;
  Result := StringReplace(Result, Token, MaskToken(Token), [rfReplaceAll]);
end;

procedure SettingsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Operation: String;
  FoundOp: Boolean;
  Meta, Cfg: TJSONObject;
  NameS, ServerS, TokenS: String;
  HasToken: Boolean;
  Tags: TStringList;
  Changed, ChangedArr: TJSONArray;
  AutoStartReq: Boolean;
  Arr: TJSONArray;
  I: Integer;
  Exe: String;
  Base: String;
  EO: TJSONObject;
  RestartReq: Boolean;
  CV: String;
begin
  Operation := JS_StrOrNil(Params, 'operation', FoundOp);
  if not FoundOp then Operation := 'read';
  if (Operation <> 'read') and (Operation <> 'write') then
  begin
    Meta := TJSONObject.Create;
    Meta.Elements['ok'] := TJSONBoolean.Create(False);
    EO := TJSONObject.Create;
    EO.Elements['code'] := TJSONString.Create('invalid_args');
    EO.Elements['message'] :=
      TJSONString.Create('unknown operation ''' + Operation + ''' (read or write)');
    EO.Elements['hint'] := TJSONString.Create('');
    Meta.Elements['error'] := EO;
    Outc := OutcomeFail('unknown operation ''' + Operation + ''' (read or write)', Meta);
    Exit;
  end;

  if Operation = 'read' then
  begin
    Meta := TJSONObject.Create;
    Meta.Elements['ok'] := TJSONBoolean.Create(True);
    Meta.Elements['name'] := TJSONString.Create(Settings.Name);
    Meta.Elements['server'] := TJSONString.Create(Settings.ServerUrl);
    Meta.Elements['token'] := TJSONString.Create(MaskToken(Settings.Token));
    Arr := TJSONArray.Create;
    for I := 0 to Settings.Tags.Count - 1 do
      Arr.Add(TJSONString.Create(Settings.Tags[I]));
    Meta.Elements['tags'] := Arr;
    Meta.Elements['id'] := TJSONString.Create(Settings.AgentId);
    Meta.Elements['paused'] := TJSONBoolean.Create(Settings.Paused);
    Meta.Elements['autostart'] :=
      TJSONBoolean.Create(AutostartIsEnabled);
    Meta.Elements['autostart_command'] :=
      TJSONString.Create(MaskIn(AutostartRunCommand, Settings.Token));
    Meta.Elements['config_path'] :=
      TJSONString.Create(Settings.ConfigPath);
    Meta.Elements['version'] := TJSONString.Create(PASCAL_VERSION);
    Meta.Elements['watchdog'] := TJSONBoolean.Create(WatchdogIsRunning);
    Meta.Elements['pid'] :=
      TJSONInt64Number.Create(GetCurrentProcessId);
    Outc := OutcomeOk(Meta);
    Exit;
  end;

  // write
  NameS := JS_Str(Params, 'name', Settings.Name);
  if JS_Str(Params, 'name', '') = '' then NameS := Settings.Name;
  ServerS := JS_Str(Params, 'server', Settings.ServerUrl);
  if JS_Str(Params, 'server', '') = '' then ServerS := Settings.ServerUrl;
  TokenS := JS_StrOrNil(Params, 'token', HasToken);
  Tags := JS_StrList(Params, 'tags');
  AutoStartReq := JS_BoolTrue(Params, 'autostart');

  Changed := TJSONArray.Create;
  if NameS <> Settings.Name then Changed.Add(TJSONString.Create('name'));
  if ServerS <> Settings.ServerUrl then Changed.Add(TJSONString.Create('server'));
  if HasToken then Changed.Add(TJSONString.Create('token'));
  if JHas(Params, 'tags') then Changed.Add(TJSONString.Create('tags'));

  Cfg := SettingsReadConfig;
  try
    Cfg.Elements['name'] := TJSONString.Create(NameS);
    Cfg.Elements['server'] := TJSONString.Create(ServerS);
    if HasToken then
    begin
      Cfg.Elements['tokenProtected'] :=
        TJSONString.Create(DpapiProtectToB64(TokenS));
      if Cfg.IndexOfName('token') >= 0 then Cfg.Delete(Cfg.IndexOfName('token'));
    end;
    if JHas(Params, 'tags') then
    begin
      Arr := TJSONArray.Create;
      for I := 0 to Tags.Count - 1 do Arr.Add(TJSONString.Create(Tags[I]));
      Cfg.Elements['tags'] := Arr;
    end;
    SettingsSaveConfig(Cfg);
  finally
    Cfg.Free;
  end;

  { Reflect the write in memory right away: without this the running
    process keeps hello-ing (and relaunching) with the old name/server/
    token until a logon relaunch picks the config/shortcut up. }
  Settings.Name := NameS;
  Settings.ServerUrl := ServerS;
  if HasToken then Settings.Token := TokenS;
  if JHas(Params, 'tags') then
  begin
    Settings.Tags.Clear;
    for I := 0 to Tags.Count - 1 do Settings.Tags.Add(Tags[I]);
  end;

  Exe := ExePath;
  Base := LowerCase(ExtractFileName(Exe));
  if (Base <> 'dotnet.exe') and (Base <> 'bun.exe') and
     (Base <> 'dotnet') and (Base <> 'bun') and (Exe <> '') then
  begin
    if HasToken then
      AutostartSetCommand(Exe, NameS, ServerS, TokenS)
    else
      AutostartSetCommand(Exe, NameS, ServerS, Settings.Token);
  end;
  { Keep the watchdog's relaunch argv in sync with the just-written
    settings, or a watchdog relaunch would resurrect the old values
    (stale --name in agent.args wins over the updated config). }
  WatchdogUpdateArgsFile;

  if AutoStartReq then
  begin
    try
      AutostartSetEnabled(True);
      Changed.Add(TJSONString.Create('autostart'));
    except
      on E: Exception do
        LogWarn('the autostart could not be enabled',
          '{"error":"' + JsonEscape(E.Message) + '"}');
    end;
  end
  else if AutostartIsEnabled then
  begin
    AutostartSetEnabled(False);
    Changed.Add(TJSONString.Create('autostart'));
  end;
  Tags.Free;

  ChangedArr := TJSONArray.Create;
  for I := 0 to Changed.Count - 1 do ChangedArr.Add(Changed[I].Clone);
  Meta := TJSONObject.Create;
  Meta.Elements['ok'] := TJSONBoolean.Create(True);
  Meta.Elements['changed'] := ChangedArr;
  Meta.Elements['name'] := TJSONString.Create(NameS);
  Meta.Elements['server'] := TJSONString.Create(ServerS);
  Meta.Elements['autostart'] := TJSONBoolean.Create(AutostartIsEnabled);
  RestartReq := False;
  for I := 0 to Changed.Count - 1 do
  begin
    CV := Changed[I].AsString;
    if (CV = 'name') or (CV = 'server') or (CV = 'token') then RestartReq := True;
  end;
  Meta.Elements['restart_required'] := TJSONBoolean.Create(RestartReq);
  Changed.Free;
  Outc := OutcomeOk(Meta);
end;

end.
