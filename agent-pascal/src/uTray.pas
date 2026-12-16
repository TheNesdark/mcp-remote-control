{$mode objfpc}{$H+}
{ Tray icon (Shell_NotifyIcon) + raw-Win32 settings dialog. Port of
  Tray.cs / SettingsForm.cs without any widget framework. }
unit uTray;

interface

uses
  SysUtils, Classes, Windows, uConn;

type
  TNotifyProc = procedure;

  TTray = class
  private
    FConn: TAgentConnection;
    FWnd: HWND;
    FIcon: HICON;
    FAdded: Boolean;
  public
    OnRestartRequested: TNotifyProc;
    OnExitRequested: TNotifyProc;
    constructor Create(Conn: TAgentConnection);
    destructor Destroy; override;
    procedure Start;
    procedure UpdateStatus;
    procedure HandleCallback(MsgCode: Cardinal);
    procedure ShowContextMenu;
    procedure OpenSettings;
    procedure TogglePause;
    procedure ToggleAutostart;
    procedure OpenLogs;
  end;

function ShowSettingsDialog(FirstRun: Boolean;
  OnSavedRestart: TNotifyProc): Boolean;

var
  GTray: TTray;

implementation

uses
  uLog, uSettings, uJx, uMisc, uProc, uWatchdog, jsonparser, fpjson;

{$I uVersion.inc}

const
  WM_TRAYICON = $8001; // WM_USER + 1
  ID_TRAYICON = 1;
  IDM_PAUSE = 1001;
  IDM_RECONNECT = 1002;
  IDM_LOGS = 1003;
  IDM_SETTINGS = 1004;
  IDM_AUTOSTART = 1005;
  IDM_EXIT = 1006;

type
  TNotifyIconDataW = record
    cbSize: DWORD;
    hWnd: HWND;
    uID: UINT;
    uFlags: UINT;
    uCallbackMessage: UINT;
    hIcon: HICON;
    szTip: array[0..127] of WideChar;
    dwState: DWORD;
    dwStateMask: DWORD;
    szInfo: array[0..255] of WideChar;
    uVersion: UINT;
    szInfoTitle: array[0..63] of WideChar;
    dwInfoFlags: DWORD;
    guidItem: array[0..15] of Byte;
    hBalloonIcon: HICON;
  end;

function K32ShellNotifyIcon(dwMessage: DWORD; lpData: Pointer): BOOL; stdcall;
  external 'shell32.dll' name 'Shell_NotifyIconW';
function K32LoadIconW(hInstance: HMODULE; lpIconName: PWideChar): HICON; stdcall;
  external 'user32.dll' name 'LoadIconW';
function K32CreatePopupMenu: HMENU; stdcall;
  external 'user32.dll' name 'CreatePopupMenu';
function K32AppendMenuW(hMenu: HMENU; uFlags: UINT; uIDNewItem: PtrUInt;
  lpNewItem: PWideChar): BOOL; stdcall;
  external 'user32.dll' name 'AppendMenuW';
function K32TrackPopupMenu(hMenu: HMENU; uFlags: UINT; X, Y, nReserved: Integer;
  hWnd: HWND; prcRect: Pointer): BOOL; stdcall;
  external 'user32.dll' name 'TrackPopupMenu';
function K32DestroyMenu(hMenu: HMENU): BOOL; stdcall;
  external 'user32.dll' name 'DestroyMenu';
function K32CheckMenuItem(hMenu: HMENU; uIDCheckItem: UINT; uCheck: UINT): DWORD;
  stdcall; external 'user32.dll' name 'CheckMenuItem';

const
  NIM_ADD = 0;
  NIM_MODIFY = 1;
  NIM_DELETE = 2;
  NIF_MESSAGE = $0001;
  NIF_ICON = $0002;
  NIF_TIP = $0004;
  MF_STRING = $00000000;
  MF_SEPARATOR = $00000800;
  MF_CHECKED = $00000008;
  TPM_RIGHTBUTTON = $0002;

function TrayWndProc(Wnd: HWND; Msg: UINT; WParam: WPARAM;
  LParam: LPARAM): LRESULT; stdcall;
begin
  Result := 0;
  if GTray <> nil then
  begin
    if Msg = WM_TRAYICON then
    begin
      GTray.HandleCallback(UINT(LParam));
      Exit;
    end;
    if Msg = WM_COMMAND then
    begin
      case Word(WParam) of
        IDM_PAUSE: GTray.TogglePause;
        IDM_RECONNECT: GTray.FConn.ReconnectNow;
        IDM_LOGS: GTray.OpenLogs;
        IDM_SETTINGS: GTray.OpenSettings;
        IDM_AUTOSTART: GTray.ToggleAutostart;
        IDM_EXIT:
          if Assigned(GTray.OnExitRequested) then GTray.OnExitRequested;
      end;
      Exit;
    end;
    if Msg = WM_DESTROY then
    begin
      PostQuitMessage(0);
      Exit;
    end;
  end;
  Result := DefWindowProcW(Wnd, Msg, WParam, LParam);
end;

constructor TTray.Create(Conn: TAgentConnection);
begin
  inherited Create;
  FConn := Conn;
  GTray := Self;
end;

destructor TTray.Destroy;
var
  NID: TNotifyIconDataW;
begin
  if FAdded then
  begin
    FillChar(NID, SizeOf(NID), 0);
    NID.cbSize := SizeOf(NID);
    NID.hWnd := FWnd;
    NID.uID := ID_TRAYICON;
    K32ShellNotifyIcon(NIM_DELETE, @NID);
    FAdded := False;
  end;
  if FIcon <> 0 then DestroyIcon(FIcon);
  if FWnd <> 0 then DestroyWindow(FWnd);
  GTray := nil;
  inherited Destroy;
end;

procedure TTray.Start;
var
  WndClass: TWndClassW;
  ClsName: WideString;
  IconRes: PWideChar;
begin
  ClsName := 'MrcPascalTray';
  FillChar(WndClass, SizeOf(WndClass), 0);
  WndClass.style := 0;
  WndClass.lpfnWndProc := @TrayWndProc;
  WndClass.hInstance := HInstance;
  WndClass.lpszClassName := PWideChar(ClsName);
  RegisterClassW(WndClass);
  FWnd := CreateWindowExW(0, PWideChar(ClsName), PWideChar(ClsName),
    0, 0, 0, 0, 0, 0, 0, HInstance, nil);
  if FWnd = 0 then Exit;
  IconRes := PWideChar(PtrUInt(32512)); // IDI_APPLICATION
  FIcon := K32LoadIconW(0, IconRes);
  if FIcon = 0 then FIcon := LoadIcon(0, IDI_APPLICATION);
  UpdateStatus;
  FAdded := True;
end;

procedure TTray.UpdateStatus;
var
  NID: TNotifyIconDataW;
  Tip: WideString;
  State: String;
begin
  if FWnd = 0 then Exit;
  if FConn <> nil then
  begin
    if FConn.Connected then State := 'conectado' else State := 'desconectado';
  end
  else
    State := 'desconectado';
  Tip := WideString('rc-agent (pascal) ' + Char(183) + ' ' + Settings.Name +
    ' ' + Char(183) + ' ' + State);
  FillChar(NID, SizeOf(NID), 0);
  NID.cbSize := SizeOf(NID);
  NID.hWnd := FWnd;
  NID.uID := ID_TRAYICON;
  NID.uFlags := NIF_MESSAGE or NIF_ICON or NIF_TIP;
  NID.uCallbackMessage := WM_TRAYICON;
  NID.hIcon := FIcon;
  Move(Tip[1], NID.szTip, Min(Length(Tip), 127) * 2);
  if FAdded then
    K32ShellNotifyIcon(NIM_MODIFY, @NID)
  else if K32ShellNotifyIcon(NIM_ADD, @NID) then
    FAdded := True;
end;

procedure TTray.HandleCallback(MsgCode: Cardinal);
const
  WM_MOUSEMOVE = $0200;
  WM_LBUTTONDBLCLK = $0203;
  WM_RBUTTONUP = $0205;
begin
  if MsgCode = WM_MOUSEMOVE then
    UpdateStatus // hover: always show the live state, never a stale tip
  else if MsgCode = WM_LBUTTONDBLCLK then
    TogglePause
  else if MsgCode = WM_RBUTTONUP then
    ShowContextMenu;
end;

procedure TTray.ShowContextMenu;
var
  Menu: HMENU;
  Pt: TPoint;
  PauseText: WideString;
begin
  Menu := K32CreatePopupMenu;
  if Menu = 0 then Exit;
  if (FConn <> nil) and FConn.IsPaused then
    PauseText := 'Reanudar'
  else
    PauseText := 'Pausar';
  K32AppendMenuW(Menu, MF_STRING, IDM_PAUSE, PWideChar(PauseText));
  K32AppendMenuW(Menu, MF_STRING, IDM_RECONNECT, PWideChar(WideString('Reconectar')));
  K32AppendMenuW(Menu, MF_STRING, IDM_LOGS, PWideChar(WideString('Abrir logs')));
  K32AppendMenuW(Menu, MF_STRING, IDM_SETTINGS, PWideChar(WideString('Ajustes...')));
  K32AppendMenuW(Menu, MF_SEPARATOR, 0, nil);
  K32AppendMenuW(Menu, MF_STRING, IDM_AUTOSTART,
    PWideChar(WideString('Iniciar con Windows')));
  if AutostartIsEnabled then
    K32CheckMenuItem(Menu, IDM_AUTOSTART, MF_CHECKED);
  K32AppendMenuW(Menu, MF_SEPARATOR, 0, nil);
  K32AppendMenuW(Menu, MF_STRING, IDM_EXIT, PWideChar(WideString('Salir')));
  GetCursorPos(Pt);
  SetForegroundWindow(FWnd);
  K32TrackPopupMenu(Menu, TPM_RIGHTBUTTON, Pt.X, Pt.Y, 0, FWnd, nil);
  K32DestroyMenu(Menu);
end;

procedure TTray.TogglePause;
begin
  if FConn = nil then Exit;
  FConn.SetPaused(not FConn.IsPaused);
  UpdateStatus;
end;

procedure TTray.OpenLogs;
begin
  if (Settings.LogFile <> '') and FileExists(Settings.LogFile) then
    CreateDetached('notepad.exe ' + QuoteArg(Settings.LogFile))
  else
    MessageBoxW(0, PWideChar(WideString('Todav' + Char(237) + 'a no hay archivo de log.')),
      PWideChar(WideString('rc-agent')), MB_OK or MB_ICONINFORMATION);
end;

procedure TTray.ToggleAutostart;
begin
  try
    AutostartSetEnabled(not AutostartIsEnabled);
  except
    on E: Exception do
      MessageBoxW(0, PWideChar(WideString(E.Message)),
        PWideChar(WideString('rc-agent')), MB_OK or MB_ICONWARNING);
  end;
end;

procedure TTray.OpenSettings;
var
  Saved: Boolean;
begin
  Saved := ShowSettingsDialog(False, OnRestartRequested);
  Saved := Saved;
  UpdateStatus;
end;

{ ---------------- settings dialog ---------------- }

type
  TSettingsDialogState = class
    Wnd: HWND;
    EdName, EdServer, EdToken: HWND;
    Done: Boolean;
    Saved: Boolean;
    FirstRun: Boolean;
  end;

var
  GDlg: TSettingsDialogState;
  GSavedRestart: TNotifyProc;

function GetDlgText(H: HWND): String;
var
  Len: Integer;
  Buf: array[0..1023] of WideChar;
begin
  Len := GetWindowTextLengthW(H);
  if Len <= 0 then Exit('');
  if Len > 1023 then Len := 1023;
  GetWindowTextW(H, Buf, Len + 1);
  Result := UTF8Encode(WideString(Copy(Buf, 0, Len)));
end;

procedure SetDlgText(H: HWND; const S: String);
begin
  SetWindowTextW(H, PWideChar(WideString(S)));
end;

function CreateStaticLabel(Parent: HWND; const Text: String;
  X, Y, Wd: Integer): HWND;
begin
  Result := CreateWindowExW(0, 'STATIC', PWideChar(WideString(Text)),
    WS_CHILD or WS_VISIBLE, X, Y, Wd, 16, Parent, 0, HInstance, nil);
end;

function CreateEditBox(Parent: HWND; const Initial: String;
  X, Y, Wd: Integer; Password: Boolean): HWND;
var
  Style: DWORD;
begin
  Style := WS_CHILD or WS_VISIBLE or WS_BORDER or ES_LEFT;
  if Password then Style := Style or ES_PASSWORD;
  Result := CreateWindowExW(WS_EX_CLIENTEDGE, 'EDIT',
    PWideChar(WideString(Initial)), Style, X, Y, Wd, 23, Parent, 0,
    HInstance, nil);
end;

function CreateBtn(Parent: HWND; const Text: String; X, Y, Wd: Integer;
  Id: Integer): HWND;
begin
  Result := CreateWindowExW(0, 'BUTTON', PWideChar(WideString(Text)),
    WS_CHILD or WS_VISIBLE or BS_PUSHBUTTON, X, Y, Wd, 30, Parent,
    HMENU(Id), HInstance, nil);
end;

procedure DlgSave;
var
  NameS, ServerS, TokenS: String;
  Cfg: TJSONObject;
  Meta: TJSONObject;
begin
  NameS := Trim(GetDlgText(GDlg.EdName));
  ServerS := Trim(GetDlgText(GDlg.EdServer));
  TokenS := GetDlgText(GDlg.EdToken);
  if NameS = '' then
  begin
    MessageBoxW(GDlg.Wnd, PWideChar(WideString('El nombre no puede estar vac' + Char(237) + 'o.')),
      PWideChar(WideString('rc-agent')), MB_OK or MB_ICONWARNING);
    Exit;
  end;
  if (Copy(LowerCase(ServerS), 1, 5) <> 'ws://') and
     (Copy(LowerCase(ServerS), 1, 6) <> 'wss://') then
  begin
    MessageBoxW(GDlg.Wnd,
      PWideChar(WideString('El servidor debe empezar por ws:// o wss://')),
      PWideChar(WideString('rc-agent')), MB_OK or MB_ICONWARNING);
    Exit;
  end;
  Cfg := SettingsReadConfig;
  try
    Cfg.Elements['name'] := TJSONString.Create(NameS);
    Cfg.Elements['server'] := TJSONString.Create(ServerS);
    if TokenS <> '' then
    begin
      Cfg.Elements['tokenProtected'] :=
        TJSONString.Create(DpapiProtectToB64(TokenS));
      if Cfg.IndexOfName('token') >= 0 then Cfg.Delete(Cfg.IndexOfName('token'));
    end;
    SettingsSaveConfig(Cfg);
  finally
    Cfg.Free;
  end;
  { Reflect in memory right away (same fix as the settings job): without
    this the relaunch below re-reads the old name from argv/config. }
  Settings.Name := NameS;
  Settings.ServerUrl := ServerS;
  if TokenS <> '' then Settings.Token := TokenS;
  LogInfo('settings changed from the tray',
    '{"name":"' + JsonEscape(NameS) + '"}');
  if ExePath <> '' then
    AutostartSetCommand(ExePath, NameS, ServerS, Settings.Token);
  WatchdogUpdateArgsFile;
  GDlg.Saved := True;
  GDlg.Done := True;
  DestroyWindow(GDlg.Wnd);
  if not GDlg.FirstRun then
  begin
    MessageBoxW(0, PWideChar(WideString(
      'Ajustes guardados. El agente se reiniciar' + Char(225) + ' para aplicarlos.')),
      PWideChar(WideString('rc-agent')), MB_OK or MB_ICONINFORMATION);
  end;
  // restart is triggered by the caller when Saved (tray) — first run just reloads.
  // nil ArgsList: DoRestart reuses the current argv patched with the live
  // Settings (an empty list would relaunch bare and resurrect the old
  // name from the default Roaming config).
  if not GDlg.FirstRun then
  begin
    DoRestart('', nil, Meta);
    if Meta <> nil then Meta.Free;
  end;
end;

function SettingsDlgProc(Wnd: HWND; Msg: UINT; WParam: WPARAM;
  LParam: LPARAM): LRESULT; stdcall;
begin
  Result := 0;
  if Msg = WM_COMMAND then
  begin
    case Word(WParam) of
      1001: DlgSave; // Guardar
      1002:
      begin
        GDlg.Done := True;
        DestroyWindow(Wnd);
      end;
    end;
    Exit;
  end;
  if Msg = WM_CLOSE then
  begin
    GDlg.Done := True;
    DestroyWindow(Wnd);
    Exit;
  end;
  if Msg = WM_DESTROY then
  begin
    Exit;
  end;
  Result := DefWindowProcW(Wnd, Msg, WParam, LParam);
end;

function IfThenStrDLg(C: Boolean; const A, B: String): String; forward;

function ShowSettingsDialog(FirstRun: Boolean;
  OnSavedRestart: TNotifyProc): Boolean;
var
  WndClass: TWndClassW;
  ClsName: WideString;
  Wnd: HWND;
  Msg: TMsg;
  ScreenW, ScreenH, DlgW, DlgH: Integer;
  S: TSettingsDialogState;
begin
  Result := False;
  ClsName := 'MrcPascalSettings';
  FillChar(WndClass, SizeOf(WndClass), 0);
  WndClass.style := CS_HREDRAW or CS_VREDRAW;
  WndClass.lpfnWndProc := @SettingsDlgProc;
  WndClass.hInstance := HInstance;
  WndClass.hbrBackground := HBRUSH(COLOR_WINDOW + 1);
  WndClass.lpszClassName := PWideChar(ClsName);
  RegisterClassW(WndClass);

  S := TSettingsDialogState.Create;
  GDlg := S;
  S.FirstRun := FirstRun;
  GSavedRestart := OnSavedRestart;
  DlgW := 460;
  DlgH := 280;
  ScreenW := GetSystemMetrics(SM_CXSCREEN);
  ScreenH := GetSystemMetrics(SM_CYSCREEN);
  Wnd := CreateWindowExW(WS_EX_DLGMODALFRAME, PWideChar(ClsName),
    PWideChar(WideString(IfThenStrDLg(FirstRun,
      'rc-agent ' + Char(183) + ' Primer arranque',
      'rc-agent ' + Char(183) + ' Ajustes'))),
    WS_POPUP or WS_CAPTION or WS_SYSMENU,
    (ScreenW - DlgW) div 2, (ScreenH - DlgH) div 2, DlgW, DlgH,
    0, 0, HInstance, nil);
  S.Wnd := Wnd;
  if Wnd = 0 then
  begin
    GDlg := nil;
    S.Free;
    Exit;
  end;
  CreateStaticLabel(Wnd, 'Nombre del equipo', 16, 14, 300);
  S.EdName := CreateEditBox(Wnd, Settings.Name, 16, 36, 428, False);
  CreateStaticLabel(Wnd, 'Servidor del hub (ws://ip:puerto)', 16, 74, 300);
  S.EdServer := CreateEditBox(Wnd, Settings.ServerUrl, 16, 96, 428, False);
  CreateStaticLabel(Wnd, 'Token', 16, 134, 120);
  S.EdToken := CreateEditBox(Wnd, '', 16, 158, 428, True);
  CreateStaticLabel(Wnd,
    'Token: vacio = conservar el actual.',
    16, 192, 428);
  CreateBtn(Wnd, 'Guardar y reiniciar', 216, 222, 150, 1001);
  CreateBtn(Wnd, 'Cancelar', 372, 222, 72, 1002);
  ShowWindow(Wnd, SW_SHOW);
  UpdateWindow(Wnd);
  SetFocus(S.EdName);
  while not S.Done do
  begin
    if PeekMessageW(Msg, 0, 0, 0, PM_REMOVE) then
    begin
      if Msg.message = WM_QUIT then Break;
      if not IsDialogMessageW(Wnd, Msg) then
      begin
        TranslateMessage(Msg);
        DispatchMessageW(Msg);
      end;
    end
    else
      Sleep(10);
  end;
  Result := S.Saved;
  GDlg := nil;
  S.Free;
end;

function IfThenStrDLg(C: Boolean; const A, B: String): String;
begin
  if C then Result := A else Result := B;
end;

initialization
  GTray := nil;
finalization
  GTray := nil;
end.
