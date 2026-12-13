{$mode objfpc}{$H+}
{ Java Access Bridge client (WindowsAccessBridge-64.dll): status dialog +
  hello broadcast + message pump on one dedicated thread, gated native
  calls, tree walk with adjacent-sibling dedupe. Port of
  JavaAccessBridge.cs. 64-bit only, like the original. }
unit uJab;

interface

uses
  SysUtils, Classes, Windows;

type
  TJabNode = record
    Role: String;
    Name: String;
    Description: String;
    X, Y, W, H: Integer;
    Depth: Integer;
    Index: Integer;
    Text: String;
    Path: String;
  end;
  TJabNodeArray = array of TJabNode;

function JabControlType(const Role: String): String;
function JabLoaded: Boolean;
function JabLibraryPath: String;
function JabDisabled: Boolean;
procedure JabSetDisabled(V: Boolean);
function JabIsAvailable(WHandle: Int64): Boolean;
function JabTargetAlive(WHandle: Int64): Boolean;
function JabDescribeFailure(WHandle: Int64): String;
procedure JabNoteHostile(WHandle: Int64);
function JabIsHostile(WHandle: Int64): Boolean;

function JabReadTree(WHandle: Int64; MaxDepth, MaxNodes, MaxMillis: Integer;
  out Nodes: TJabNodeArray): Boolean;
function JabFind(WHandle: Int64; const NameS, ClassName, ControlType: String;
  HasName, HasClass, HasCtrl: Boolean; Max: Integer;
  out Nodes: TJabNodeArray): Boolean;
function JabSetText(WHandle: Int64; const NameS, ClassName, Value: String;
  HasName, HasClass: Boolean): Boolean;
function JabSetTextByIndex(WHandle: Int64; Index: Integer;
  const Value: String): Boolean;
function JabInvoke(WHandle: Int64; const NameS, ClassName: String;
  HasName, HasClass: Boolean): Boolean;
function JabInvokeByIndex(WHandle: Int64; Index: Integer): Boolean;

const
  JabDefaultMaxNodes = 1500;
  JabDefaultMaxDepth = 16;
  JabDefaultMaxMillis = 4000;

implementation

uses
  uLog, uWin, uSettings, uJx;

const
  DllName = 'WindowsAccessBridge-64.dll';
  DialogTemplate = 'ACCESSBRIDGESTATUSWINDOW';
  InfoSize = 6188;
  OffName = 0;
  OffDescription = 2048;
  OffRole = 4096;
  OffRoleEn = 4608;
  OffStates = 5120;
  OffChildren = 6148;
  OffX = 6152;
  OffY = 6156;
  OffWidth = 6160;
  OffHeight = 6164;
  VisibleChildrenSize = 8 + 256 * 8;
  VisibleChildrenOffset = 8;
  MaxVisibleChildren = 256;
  MaxDirectChildren = 400;
  ProbeChildren = 24;
  HostileMs = 30 * 60 * 1000;
  { Handshake-failure backoff: a JVM whose bridge never answers (jabswitch
    not enabled) would otherwise burn the full broadcast attempt loop on
    every tree read/find. Remember it briefly and fail fast. }
  NoBridgeMs = 3 * 60 * 1000;

type
  TFnWindowsRun = procedure; stdcall;
  TFnIsJavaWindow = function(Wnd: HWND): LongBool; stdcall;
  TFnGetCtxFromHwnd = function(Wnd: HWND; out VmId: Int64; out Ctx: Int64): LongBool; stdcall;
  TFnGetCtxInfo = function(VmId, Ctx: Int64; Info: Pointer): LongBool; stdcall;
  TFnVisCount = function(VmId, Ctx: Int64): Integer; stdcall;
  TFnVisChildren = function(VmId, Ctx: Int64; Start: Integer; Vis: Pointer): LongBool; stdcall;
  TFnChildFromCtx = function(VmId, Ctx: Int64; Idx: Integer): Int64; stdcall;
  TFnSetText = function(VmId, Ctx: Int64; Text: PWideChar): LongBool; stdcall;
  TFnGetActions = function(VmId, Ctx: Int64; Actions: Pointer): LongBool; stdcall;
  TFnActionsCount = function(VmId, Ctx: Int64): Integer; stdcall;
  TFnActionName = function(VmId, Ctx: Int64; Idx: Integer): PWideChar; stdcall;
  TFnDoActions = function(VmId, Ctx: Int64; Actions: Pointer; out Failure: Integer): LongBool; stdcall;

function K32LoadLibraryW(Name: PWideChar): HMODULE; stdcall;
  external 'kernel32.dll' name 'LoadLibraryW';
function K32CreateDialogParam(hInst: HMODULE; Template: PWideChar;
  hWndParent: HWND; DlgProc: Pointer; Param: LPARAM): HWND; stdcall;
  external 'user32.dll' name 'CreateDialogParamW';
function K32PeekMessage(lpMsg: Pointer; hWnd: HWND; wMsgFilterMin: UINT;
  wMsgFilterMax: UINT; wRemoveMsg: UINT): BOOL; stdcall;
  external 'user32.dll' name 'PeekMessageW';
function K32DispatchMessage(lpMsg: Pointer): LPARAM; stdcall;
  external 'user32.dll' name 'DispatchMessageW';

var
  Gate: TRTLCriticalSection;
  FDll: HMODULE;
  FPreferredLibrary: String;
  FLibraryPath: String;
  FInfo: Pointer;
  FVisible: Pointer;
  FMessage: Pointer;
  FBusy: Integer;
  FAtRun: Boolean;
  FWantBroadcast: Integer;
  FDirectChildren: Boolean = True;
  FDisabled: Boolean = False;
  FHostile: TStringList; // process name -> tick until
  FNoBridge: TStringList; // process name -> tick until (handshake failed recently)

  FnWindowsRun: TFnWindowsRun;
  FnIsJavaWindow: TFnIsJavaWindow;
  FnGetCtxFromHwnd: TFnGetCtxFromHwnd;
  FnGetCtxInfo: TFnGetCtxInfo;
  FnVisCount: TFnVisCount;
  FnVisChildren: TFnVisChildren;
  FnChildFromCtx: TFnChildFromCtx;
  FnSetText: TFnSetText;
  FnGetActions: TFnGetActions;
  FnActionsCount: TFnActionsCount;
  FnActionName: TFnActionName;
  FnDoActions: TFnDoActions;
  FHasChildFromCtx: Boolean;
  FHasGetActions: Boolean;
  FHasActionsCount: Boolean;
  FHasActionName: Boolean;

function JabControlType(const Role: String): String;
begin
  if Role = 'push button' then Result := 'Button'
  else if (Role = 'text') or (Role = 'static text') then Result := 'Text'
  else if Role = 'password text' then Result := 'Edit'
  else if (Role = 'text field') or (Role = 'editable text') then Result := 'Edit'
  else if Role = 'combo box' then Result := 'ComboBox'
  else if Role = 'check box' then Result := 'CheckBox'
  else if Role = 'radio button' then Result := 'RadioButton'
  else if Role = 'label' then Result := 'Text'
  else if (Role = 'list') or (Role = 'list box') then Result := 'List'
  else if Role = 'table' then Result := 'Table'
  else if Role = 'tree' then Result := 'Tree'
  else if Role = 'panel' then Result := 'Pane'
  else if (Role = 'dialog') or (Role = 'frame') then Result := 'Window'
  else Result := Role;
end;

function JabLoaded: Boolean;
begin
  Result := FDll <> 0;
end;

function JabLibraryPath: String;
begin
  Result := FLibraryPath;
end;

function JabDisabled: Boolean;
begin
  Result := FDisabled;
end;

procedure JabSetDisabled(V: Boolean);
begin
  FDisabled := V;
end;

function GetProc(hModule: HMODULE; const Name: String): Pointer;
begin
  Result := GetProcAddress(hModule, PChar(Name));
end;

procedure LoadFunctionPointers;
begin
  FnWindowsRun := TFnWindowsRun(GetProc(FDll, 'Windows_run'));
  FnIsJavaWindow := TFnIsJavaWindow(GetProc(FDll, 'isJavaWindow'));
  FnGetCtxFromHwnd := TFnGetCtxFromHwnd(GetProc(FDll, 'getAccessibleContextFromHWND'));
  FnGetCtxInfo := TFnGetCtxInfo(GetProc(FDll, 'getAccessibleContextInfo'));
  FnVisCount := TFnVisCount(GetProc(FDll, 'getVisibleChildrenCount'));
  FnVisChildren := TFnVisChildren(GetProc(FDll, 'getVisibleChildren'));
  FnChildFromCtx := TFnChildFromCtx(GetProc(FDll, 'getAccessibleChildFromContext'));
  FHasChildFromCtx := Assigned(FnChildFromCtx);
  if not FHasChildFromCtx then FDirectChildren := False;
  FnSetText := TFnSetText(GetProc(FDll, 'setTextContents'));
  FnGetActions := TFnGetActions(GetProc(FDll, 'getAccessibleActions'));
  FHasGetActions := Assigned(FnGetActions);
  FnActionsCount := TFnActionsCount(GetProc(FDll, 'getAccessibleActionsCount'));
  FHasActionsCount := Assigned(FnActionsCount);
  FnActionName := TFnActionName(GetProc(FDll, 'getAccessibleActionName'));
  FHasActionName := Assigned(FnActionName);
  FnDoActions := TFnDoActions(GetProc(FDll, 'doAccessibleActions'));
end;

procedure JabNoteHostile(WHandle: Int64);
var
  Name: String;
begin
  Name := ProcessNameOfPid(PidOfWindow(WHandle));
  if Name = '' then Exit;
  EnterCriticalSection(Gate);
  try
    FHostile.Values[Name] := IntToStr(Int64(GetTickCount64) + HostileMs);
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function JabIsHostile(WHandle: Int64): Boolean;
var
  Name: String;
  UntilTick, NowTick: Int64;
begin
  Result := False;
  Name := ProcessNameOfPid(PidOfWindow(WHandle));
  if Name = '' then Exit;
  EnterCriticalSection(Gate);
  try
    if FHostile.IndexOfName(Name) < 0 then Exit;
    UntilTick := StrToInt64Def(FHostile.Values[Name], 0);
    NowTick := Int64(GetTickCount64);
    if NowTick > UntilTick then
    begin
      FHostile.Delete(FHostile.IndexOfName(Name));
      Exit;
    end;
    Result := True;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

procedure JabNoteNoBridge(WHandle: Int64);
var
  Name: String;
begin
  Name := ProcessNameOfPid(PidOfWindow(WHandle));
  if Name = '' then Exit;
  EnterCriticalSection(Gate);
  try
    FNoBridge.Values[Name] := IntToStr(Int64(GetTickCount64) + NoBridgeMs);
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function JabIsNoBridge(WHandle: Int64): Boolean;
var
  Name: String;
  UntilTick, NowTick: Int64;
begin
  Result := False;
  Name := ProcessNameOfPid(PidOfWindow(WHandle));
  if Name = '' then Exit;
  EnterCriticalSection(Gate);
  try
    if FNoBridge.IndexOfName(Name) < 0 then Exit;
    UntilTick := StrToInt64Def(FNoBridge.Values[Name], 0);
    NowTick := Int64(GetTickCount64);
    if NowTick > UntilTick then
    begin
      FNoBridge.Delete(FNoBridge.IndexOfName(Name));
      Exit;
    end;
    Result := True;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

procedure JabClearNoBridge(WHandle: Int64);
var
  Name: String;
  Idx: Integer;
begin
  Name := ProcessNameOfPid(PidOfWindow(WHandle));
  if Name = '' then Exit;
  EnterCriticalSection(Gate);
  try
    Idx := FNoBridge.IndexOfName(Name);
    if Idx >= 0 then FNoBridge.Delete(Idx);
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function JabTargetAlive(WHandle: Int64): Boolean;
begin
  Result := (WHandle <> 0) and IsWindowAlive(WHandle);
end;

function JabDescribeFailure(WHandle: Int64): String;
begin
  if JabTargetAlive(WHandle) then
    Result := 'the Java Access Bridge did not answer for that element'
  else
  begin
    JabNoteHostile(WHandle);
    Result := 'the Java application is no longer running (the JVM exited; look for hs_err_pid*.log next to the jar)';
  end;
end;

function QueryFullProcessImageNameWAnon(H: THandle; Buf: PWideChar;
  var Sz: DWORD): BOOL;
{ local declaration via dynlib to avoid a third copy }
type
  TFnQ = function(hProcess: THandle; flags: DWORD; lpExeName: PWideChar;
    lpdwSize: POINTER): BOOL; stdcall;
var
  Fn: TFnQ;
  Lib: HMODULE;
begin
  Lib := GetModuleHandle('kernel32.dll');
  Fn := TFnQ(GetProcAddress(Lib, 'QueryFullProcessImageNameW'));
  Result := Assigned(Fn) and Fn(H, 0, Buf, @Sz);
end;

function ImagePathOfPid(Pid: Integer): String;
var
  H: THandle;
  Buf: array[0..1023] of WideChar;
  Sz: DWORD;
  WSTmp: WideString;
begin
  Result := '';
  H := OpenProcess(PROCESS_QUERY_INFORMATION or PROCESS_VM_READ, False, DWORD(Pid));
  if H = 0 then Exit;
  try
    Sz := Length(Buf);
    if QueryFullProcessImageNameWAnon(H, Buf, Sz) then
      SetString(WSTmp, PWideChar(@Buf[0]), Integer(Sz));
    Result := WideToAcp(WSTmp);
  finally
    CloseHandle(H);
  end;
end;

function BridgeNextToProcess(WHandle: Int64): String;
var
  Pid: Integer;
  Exe: String;
  Cand: String;
begin
  Result := '';
  Pid := PidOfWindow(WHandle);
  if Pid <= 0 then Exit;
  Exe := ImagePathOfPid(Pid);
  if Exe = '' then Exit;
  Cand := IncludeTrailingPathDelimiter(ExtractFileDir(Exe)) + DllName;
  if FileExists(Cand) then Exit(Cand);
  LogWarn('jab: the JVM has no bridge next to it, falling back to the installed one',
    '{"exe":"' + JsonEscape(Exe) + '"}');
end;

procedure EnumJavaSubdirs(const Root: String; into: TStringList);
var
  SR: TSearchRec;
  JavaDir: String;
begin
  JavaDir := IncludeTrailingPathDelimiter(Root) + 'Java';
  if not DirectoryExists(JavaDir) then Exit;
  if FindFirst(JavaDir + '\*.*', faDirectory, SR) = 0 then
  begin
    repeat
      if (SR.Name <> '.') and (SR.Name <> '..') and
         ((SR.Attr and faDirectory) <> 0) then
        into.Add(IncludeTrailingPathDelimiter(JavaDir + '\' + SR.Name));
    until FindNext(SR) <> 0;
    SysUtils.FindClose(SR);
  end;
end;

function FindJabswitchFirst: String;
var
  Roots: TStringList;
  Dirs: TStringList;
  I, J: Integer;
  Cand: String;
begin
  Result := '';
  Roots := TStringList.Create;
  Dirs := TStringList.Create;
  try
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles'));
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles(x86)'));
    // simple scan all roots in order
    for I := 0 to Roots.Count - 1 do
    begin
      Dirs.Clear;
      if Roots[I] <> '' then EnumJavaSubdirs(Roots[I], Dirs);
      for J := 0 to Dirs.Count - 1 do
      begin
        Cand := Dirs[J] + 'bin\jabswitch.exe';
        if FileExists(Cand) then Exit(Cand);
      end;
    end;
  finally
    Roots.Free;
    Dirs.Free;
  end;
end;

procedure EnsureBridgeEnabled;
var
  PropsPath, Content: String;
  SwitchPath: String;
  SI: TStartupInfoW;
  PI: TProcessInformation;
  Cmd: WideString;
  SL: TStringList;
begin
  try
    PropsPath := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('USERPROFILE')) +
      '.accessibility.properties';
    if FileExists(PropsPath) then
    begin
      SL := TStringList.Create;
      try
        SL.LoadFromFile(PropsPath);
        Content := SL.Text;
      finally
        SL.Free;
      end;
      if Pos('com.sun.java.accessibility.AccessBridge', Content) > 0 then Exit;
    end;
    SwitchPath := FindJabswitchFirst;
    if SwitchPath = '' then Exit;
    Cmd := WideString(SwitchPath + ' -enable');
    FillChar(SI, SizeOf(SI), 0);
    SI.cb := SizeOf(SI);
    if CreateProcessW(nil, PwideChar(Cmd), nil, nil, False,
      CREATE_NO_WINDOW, nil, nil, SI, PI) then
    begin
      WaitForSingleObject(PI.hProcess, 5000);
      CloseHandle(PI.hThread);
      CloseHandle(PI.hProcess);
      LogInfo('jab: enabled the Java Access Bridge; restart the Java app to expose its tree',
        '{"jabswitch":"' + JsonEscape(SwitchPath) + '"}');
    end;
  except
    on E: Exception do LogDebug('jab: could not enable the bridge',
      '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
end;

function FindBridgeLibrary: String;
var
  Roots, Dirs: TStringList;
  I, J: Integer;
  Cand: String;
  PathEnv: String;
  Parts: TStringList;
begin
  Result := '';
  if (FPreferredLibrary <> '') and FileExists(FPreferredLibrary) then
    Exit(FPreferredLibrary);
  Roots := TStringList.Create;
  Dirs := TStringList.Create;
  Parts := TStringList.Create;
  try
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles'));
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles(x86)'));
    for I := 0 to Roots.Count - 1 do
    begin
      if Roots[I] = '' then Continue;
      Dirs.Clear;
      EnumJavaSubdirs(Roots[I], Dirs);
      for J := 0 to Dirs.Count - 1 do
      begin
        Cand := Dirs[J] + 'bin\' + DllName;
        if FileExists(Cand) then Exit(Cand);
      end;
    end;
    PathEnv := SysUtils.GetEnvironmentVariable('PATH');
    Parts.CommaText := StringReplace(PathEnv, ';', ',', [rfReplaceAll]);
    for I := 0 to Parts.Count - 1 do
    begin
      Cand := IncludeTrailingPathDelimiter(Trim(Parts[I])) + DllName;
      if FileExists(Cand) then Exit(Cand);
    end;
  finally
    Roots.Free;
    Dirs.Free;
    Parts.Free;
  end;
end;

function AtomicBusy: Integer;
begin
  Result := FBusy;
end;

type
  TAtThread = class(TThread)
  public
    procedure Execute; override;
  end;

procedure PumpFor(Ms: Integer);
var
  UntilTick: Int64;
begin
  UntilTick := Int64(GetTickCount64) + Ms;
  while Int64(GetTickCount64) < UntilTick do
  begin
    while K32PeekMessage(FMessage, 0, 0, 0, 1) do
      K32DispatchMessage(FMessage);
    Sleep(20);
  end;
end;

procedure TAtThread.Execute;
var
  Path: String;
  Dlg: HWND;
  W: WideString;
begin
  Path := FindBridgeLibrary;
  if Path = '' then
  begin
    EnsureBridgeEnabled;
    LogInfo('jab: the Java Access Bridge library was not found',
      '{"hint":"install a JRE with jabswitch and enable the bridge"}');
    Exit;
  end;
  W := Path;
  FDll := K32LoadLibraryW(PWideChar(W));
  if FDll = 0 then
  begin
    LogInfo('jab: the bridge library could not be loaded',
      '{"path":"' + JsonEscape(Path) + '"}');
    Exit;
  end;
  LoadFunctionPointers;
  W := DialogTemplate;
  Dlg := K32CreateDialogParam(FDll, PWideChar(W), 0, nil, 0);
  LogInfo('jab: bridge loaded', '{"path":"' + JsonEscape(Path) + '"}');
  while FAtRun do
  begin
    try
      if AtomicBusy = 0 then
      begin
        { Windows_run() leaks a Section handle per broadcast inside the
          JAB DLL, so only broadcast while JabConnect is trying to
          connect; once the JVM answers, the shared-memory link needs
          no rebroadcast (the pump below keeps messages flowing). }
        if (FWantBroadcast <> 0) and Assigned(FnWindowsRun) then
        begin
          FnWindowsRun;
          PumpFor(500);
        end
        else
          PumpFor(50);
      end
      else
        PumpFor(50);
    except
      on E: Exception do
      begin
        LogDebug('jab: the bridge thread hit an error',
          '{"error":"' + JsonEscape(E.Message) + '"}');
        Sleep(500);
      end;
    end;
  end;
end;

function EnsureLoaded(WHandle: Int64): Boolean;
var
  Th: TAtThread;
  I: Integer;
begin
  Result := False;
  EnterCriticalSection(Gate);
  try
    if FDll <> 0 then Exit(True);
    if (FPreferredLibrary = '') and (WHandle <> 0) then
      FPreferredLibrary := BridgeNextToProcess(WHandle);
    FLibraryPath := FindBridgeLibrary;
    if FLibraryPath = '' then
    begin
      EnsureBridgeEnabled;
      LogInfo('jab: the Java Access Bridge library was not found',
        '{"hint":"install a JRE with jabswitch and enable the bridge"}');
      Exit;
    end;
    GetMem(FInfo, InfoSize);
    GetMem(FVisible, VisibleChildrenSize);
    GetMem(FMessage, 64);
    FillChar(FMessage^, 64, 0);
    FAtRun := True;
    Th := TAtThread.Create(False);
    Th.FreeOnTerminate := False;
    for I := 0 to 49 do
    begin
      if FDll <> 0 then Break;
      Sleep(100);
    end;
    Result := FDll <> 0;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function IsWindowHandle2(WHandle: Int64): HWND;
begin
  Result := HWND(WHandle);
end;

function JabConnect(WHandle: Int64): Boolean;
var
  Attempt, WaitI: Integer;
begin
  Result := False;
  if WHandle = 0 then Exit;
  if FDisabled then Exit;
  if JabIsHostile(WHandle) then
  begin
    LogWarn('jab: the bridge is not used with this process after an accident',
      '{"hwnd":' + IntToStr(WHandle) + '}');
    Exit;
  end;
  if JabIsNoBridge(WHandle) then Exit; // recent handshake failure: fail fast, no broadcast burn
  if not EnsureLoaded(WHandle) then Exit;
  if (not Assigned(FnIsJavaWindow)) then Exit(False);
  if FnIsJavaWindow(HWND(WHandle)) then
  begin
    JabClearNoBridge(WHandle);
    Exit(True);
  end;
  InterlockedExchange(FWantBroadcast, 1);
  for Attempt := 0 to 7 do
  begin
    for WaitI := 0 to 4 do
    begin
      Sleep(100);
      if FnIsJavaWindow(IsWindowHandle2(WHandle)) then
      begin
        LogInfo('jab: connected to the Java application',
          '{"hwnd":' + IntToStr(WHandle) + '}');
        JabClearNoBridge(WHandle);
        InterlockedExchange(FWantBroadcast, 0);
        Exit(True);
      end;
    end;
  end;
  InterlockedExchange(FWantBroadcast, 0);
  JabNoteNoBridge(WHandle);
  LogInfo('jab: the Java application did not answer the bridge handshake',
    '{"hwnd":' + IntToStr(WHandle) + '}');
end;

procedure UseBridgeInc;
begin
  InterlockedIncrement(FBusy);
  EnterCriticalSection(Gate);
end;

procedure UseBridgeDec;
begin
  LeaveCriticalSection(Gate);
  InterlockedDecrement(FBusy);
end;

function ReadWideAt(Offset, Chars: Integer): String;
var
  P: PChar;
  W: PWideChar;
  I, EndI: Integer;
  WS: WideString;
begin
  Result := '';
  P := PChar(FInfo);
  Inc(P, Offset);
  W := PWideChar(P);
  EndI := 0;
  for I := 0 to Chars - 1 do
  begin
    if (P[I * 2] = #0) and (P[I * 2 + 1] = #0) then
    begin
      EndI := I;
      Break;
    end;
  end;
  if EndI = 0 then Exit;
  SetString(WS, W, EndI);
  Result := WideToAcp(WS);
end;

function ReadIntAt(Offset: Integer): Integer;
var P: PChar;
begin
  P := PChar(FInfo);
  Inc(P, Offset);
  Result := PInteger(P)^;
end;

function NodeRole: String;
begin
  Result := ReadWideAt(OffRoleEn, 256);
  if Result = '' then Result := ReadWideAt(OffRole, 256);
end;

function ContainsCI(const Hay, Needle: String): Boolean;
begin
  Result := (Hay <> '') and (Pos(LowerCase(Needle), LowerCase(Hay)) > 0);
end;

function VisibleChildren(VmId, Ctx: Int64; out List: array of Int64;
  out Count: Integer): Boolean;
var
  C: Integer;
  Returned, I: Integer;
  Child: Int64;
begin
  Count := 0;
  Result := False;
  C := FnVisCount(VmId, Ctx);
  if C <= 0 then Exit;
  if C > MaxVisibleChildren then
  begin
    LogWarn('jab: node with too many visible children, skipped',
      '{"count":' + IntToStr(C) + '}');
    Exit;
  end;
  if not FnVisChildren(VmId, Ctx, 0, FVisible) then Exit;
  Returned := PInteger(FVisible)^;
  for I := 0 to Returned - 1 do
  begin
    if I >= MaxVisibleChildren then Break;
    Child := PInt64(PChar(FVisible) + VisibleChildrenOffset + I * 8)^;
    if Child <> 0 then
    begin
      if Count < Length(List) then List[Count] := Child;
      Inc(Count);
    end;
  end;
  Result := True;
end;

function ChildrenOf(VmId, Ctx: Int64; out List: array of Int64;
  out Count: Integer): Boolean;
var
  C, Take, I, Misses, Before: Integer;
  Child: Int64;
  Wd, Ht: Integer;
  VisArr: array[0..255] of Int64;
  VisCount: Integer;
begin
  Count := 0;
  Result := True;
  if not FDirectChildren then
  begin
    VisibleChildren(VmId, Ctx, VisArr, VisCount);
    for I := 0 to VisCount - 1 do
    begin
      if Count < Length(List) then List[I] := VisArr[I];
      Inc(Count);
    end;
    Exit;
  end;
  FnGetCtxInfo(VmId, Ctx, FInfo);
  C := ReadIntAt(OffChildren);
  if C > 0 then
  begin
    Take := C;
    if Take > MaxDirectChildren then Take := MaxDirectChildren;
    for I := 0 to Take - 1 do
    begin
      Child := FnChildFromCtx(VmId, Ctx, I);
      if Child <> 0 then
      begin
        if Count < Length(List) then List[Count] := Child;
        Inc(Count);
      end;
    end;
    Exit;
  end;
  Wd := ReadIntAt(OffWidth);
  Ht := ReadIntAt(OffHeight);
  if (Wd < 100) or (Ht < 100) then Exit;
  Misses := 0;
  for I := 0 to ProbeChildren - 1 do
  begin
    if Misses >= 2 then Break;
    Before := Count;
    Child := FnChildFromCtx(VmId, Ctx, I);
    if Child <> 0 then
    begin
      if Count < Length(List) then List[Count] := Child;
      Inc(Count);
    end;
    if Count = Before then Inc(Misses) else Misses := 0;
  end;
end;

function SignatureOf(Role, NameS: String; X, Y, W, H: Integer): String;
begin
  Result := Role + #1 + NameS + #1 + IntToStr(X) + ',' + IntToStr(Y) + ',' +
    IntToStr(W) + ',' + IntToStr(H);
end;

procedure WalkNode(VmId, Ctx: Int64; Depth, MaxDepth, MaxNodes: Integer;
  Deadline: Int64; var Nodes: TJabNodeArray; const Path: String);
var
  Node: TJabNode;
  Children: array[0..399] of Int64;
  ChildCount: Integer;
  I, ChildIndex: Integer;
  Child: Int64;
  PrevSig: String;
  Sig: String;
  Role: String;
  ChildPath: String;
begin
  if (Depth > MaxDepth) or (Length(Nodes) >= MaxNodes) then Exit;
  if Int64(GetTickCount64) > Deadline then Exit;
  FnGetCtxInfo(VmId, Ctx, FInfo);
  Node.Role := NodeRole;
  Node.Name := ReadWideAt(OffName, 1024);
  Node.Description := ReadWideAt(OffDescription, 1024);
  Node.X := ReadIntAt(OffX);
  Node.Y := ReadIntAt(OffY);
  Node.W := ReadIntAt(OffWidth);
  Node.H := ReadIntAt(OffHeight);
  Node.Depth := Depth;
  Node.Index := Length(Nodes);
  Node.Text := Node.Description;
  Node.Path := Path;
  SetLength(Nodes, Length(Nodes) + 1);
  Nodes[High(Nodes)] := Node;

  ChildrenOf(VmId, Ctx, Children, ChildCount);
  PrevSig := '';
  ChildIndex := -1;
  for I := 0 to ChildCount - 1 do
  begin
    Child := Children[I];
    FnGetCtxInfo(VmId, Child, FInfo);
    Role := NodeRole;
    Sig := SignatureOf(Role, ReadWideAt(OffName, 1024),
      ReadIntAt(OffX), ReadIntAt(OffY), ReadIntAt(OffWidth), ReadIntAt(OffHeight));
    if Sig = PrevSig then Continue;
    PrevSig := Sig;
    Inc(ChildIndex);
    if Path = '' then
      ChildPath := IntToStr(ChildIndex)
    else
      ChildPath := Path + '/' + IntToStr(ChildIndex);
    WalkNode(VmId, Child, Depth + 1, MaxDepth, MaxNodes, Deadline, Nodes,
      ChildPath);
    if Length(Nodes) >= MaxNodes then Exit;
  end;
end;

procedure ScaleToPhysical(WHandle: Int64; var Nodes: TJabNodeArray);
var
  Scale: Double;
  PX, PY, PW, PH: Integer;
  OriginX, OriginY: Double;
  I: Integer;
  R0X, R0Y: Integer;
begin
  if Length(Nodes) = 0 then Exit;
  if (Nodes[0].W <= 0) or (Nodes[0].H <= 0) then Exit;
  Scale := ScaleOfWindow(WHandle, Nodes[0].W, Nodes[0].H);
  if Abs(Scale - 1.0) < 0.001 then Exit;
  if not WindowRectOf(WHandle, PX, PY, PW, PH) then Exit;
  R0X := Nodes[0].X;
  R0Y := Nodes[0].Y;
  OriginX := PX - (R0X - PX) * Scale;
  OriginY := PY - (R0Y - PY) * Scale;
  for I := 0 to High(Nodes) do
  begin
    Nodes[I].X := Round(OriginX + Nodes[I].X * Scale);
    Nodes[I].Y := Round(OriginY + Nodes[I].Y * Scale);
    Nodes[I].W := Round(Nodes[I].W * Scale);
    Nodes[I].H := Round(Nodes[I].H * Scale);
  end;
end;

function JabReadTree(WHandle: Int64; MaxDepth, MaxNodes, MaxMillis: Integer;
  out Nodes: TJabNodeArray): Boolean;
var
  VmId, Ctx: Int64;
  Deadline: Int64;
begin
  SetLength(Nodes, 0);
  Result := False;
  if not JabConnect(WHandle) then Exit;
  UseBridgeInc;
  try
    if not FnGetCtxFromHwnd(HWND(WHandle), VmId, Ctx) then Exit;
    if Ctx = 0 then Exit;
    Deadline := Int64(GetTickCount64) + MaxMillis;
    WalkNode(VmId, Ctx, 0, MaxDepth, MaxNodes, Deadline, Nodes, '');
    ScaleToPhysical(WHandle, Nodes);
    Result := True;
  finally
    UseBridgeDec;
  end;
end;

function JabFind(WHandle: Int64; const NameS, ClassName, ControlType: String;
  HasName, HasClass, HasCtrl: Boolean; Max: Integer;
  out Nodes: TJabNodeArray): Boolean;
var
  All: TJabNodeArray;
  I: Integer;
begin
  SetLength(Nodes, 0);
  Result := JabReadTree(WHandle, JabDefaultMaxDepth, JabDefaultMaxNodes,
    JabDefaultMaxMillis, All);
  if not Result then Exit;
  for I := 0 to High(All) do
  begin
    if Length(Nodes) >= Max then Break;
    if HasName and not ContainsCI(All[I].Name, NameS) then Continue;
    if HasClass and not ContainsCI(All[I].Role, ClassName) then Continue;
    if HasCtrl and not ContainsCI(JabControlType(All[I].Role), ControlType) then Continue;
    SetLength(Nodes, Length(Nodes) + 1);
    Nodes[High(Nodes)] := All[I];
  end;
end;

function IsTextRole(const Role: String): Boolean;
var R: String;
begin
  R := LowerCase(Role);
  Result := (Pos('text field', R) > 0) or (Pos('editable', R) > 0) or
    (Pos('password', R) > 0) or (Pos('text', R) > 0);
end;

function SetTextDeep(VmId, Ctx: Int64; const NameS, ClassName, Value: String;
  HasName, HasClass: Boolean; Depth: Integer): Boolean;
var
  Role: String;
  Children: array[0..399] of Int64;
  ChildCount, I: Integer;
  W: WideString;
begin
  Result := False;
  if Depth > 12 then Exit;
  FnGetCtxInfo(VmId, Ctx, FInfo);
  Role := NodeRole;
  if IsTextRole(Role) then
  begin
    if (not HasName or ContainsCI(ReadWideAt(OffName, 1024), NameS)) and
       (not HasClass or ContainsCI(Role, ClassName)) then
    begin
      W := AcpToWide(Value);
      if FnSetText(VmId, Ctx, PWideChar(W)) then Exit(True);
    end;
  end;
  ChildrenOf(VmId, Ctx, Children, ChildCount);
  for I := 0 to ChildCount - 1 do
    if SetTextDeep(VmId, Children[I], NameS, ClassName, Value, HasName,
      HasClass, Depth + 1) then Exit(True);
end;

function SetTextAt(VmId, Ctx: Int64; Target: Integer;
  const Value: String; var Counter: Integer): Boolean;
var
  Children: array[0..399] of Int64;
  ChildCount, I: Integer;
  Role: String;
  W: WideString;
  MyIndex: Integer;
  PrevSig: String;
begin
  Result := False;
  MyIndex := Counter;
  Inc(Counter);
  if MyIndex = Target then
  begin
    FnGetCtxInfo(VmId, Ctx, FInfo);
    Role := NodeRole;
    if IsTextRole(Role) then
    begin
      W := AcpToWide(Value);
      Exit(FnSetText(VmId, Ctx, PWideChar(W)));
    end;
    Exit(False);
  end;
  ChildrenOf(VmId, Ctx, Children, ChildCount);
  PrevSig := '';
  for I := 0 to ChildCount - 1 do
  begin
    FnGetCtxInfo(VmId, Children[I], FInfo);
    if SignatureOf(NodeRole, ReadWideAt(OffName, 1024), ReadIntAt(OffX),
      ReadIntAt(OffY), ReadIntAt(OffWidth), ReadIntAt(OffHeight)) = PrevSig then
      Continue;
    PrevSig := SignatureOf(NodeRole, ReadWideAt(OffName, 1024), ReadIntAt(OffX),
      ReadIntAt(OffY), ReadIntAt(OffWidth), ReadIntAt(OffHeight));
    if SetTextAt(VmId, Children[I], Target, Value, Counter) then Exit(True);
  end;
end;

function JabSetText(WHandle: Int64; const NameS, ClassName, Value: String;
  HasName, HasClass: Boolean): Boolean;
var VmId, Ctx: Int64;
begin
  Result := False;
  if not JabConnect(WHandle) then Exit;
  UseBridgeInc;
  try
    if not FnGetCtxFromHwnd(HWND(WHandle), VmId, Ctx) then Exit;
    Result := SetTextDeep(VmId, Ctx, NameS, ClassName, Value, HasName, HasClass, 0);
  finally
    UseBridgeDec;
  end;
end;

function JabSetTextByIndex(WHandle: Int64; Index: Integer;
  const Value: String): Boolean;
var VmId, Ctx: Int64; Counter: Integer;
begin
  Result := False;
  if not JabConnect(WHandle) then Exit;
  UseBridgeInc;
  try
    if not FnGetCtxFromHwnd(HWND(WHandle), VmId, Ctx) then Exit;
    Counter := 0;
    Result := SetTextAt(VmId, Ctx, Index, Value, Counter);
  finally
    UseBridgeDec;
  end;
end;

function ActionNames(VmId, Ctx: Int64; out ActList: TStringList): Boolean;
var
  Buf: Pointer;
  Count, I, PWIdx: Integer;
  PW: PWideChar;
  Entry: PChar;
  NamePtr: PChar;
  Len: Integer;
begin
  Result := False;
  ActList := TStringList.Create;
  if FHasGetActions then
  begin
    GetMem(Buf, 4 + 64 * 512);
    try
      FillChar(Buf^, 4 + 64 * 512, 0);
      if FnGetActions(VmId, Ctx, Buf) then
      begin
        Count := PInteger(Buf)^;
        if Count > 64 then Count := 64;
        if Count < 0 then Count := 0;
        for I := 0 to Count - 1 do
        begin
          Entry := PChar(Buf);
          Inc(Entry, 4 + I * 512);
          // name is char[256] ANSI in the struct
          Len := 0;
          while (Len < 256) and (Entry[Len] <> #0) do Inc(Len);
          if Len > 0 then ActList.Add(Copy(Entry, 1, Len));
        end;
        Result := True;
        Exit;
      end;
    finally
      FreeMem(Buf);
    end;
  end;
  if FHasActionsCount and FHasActionName then
  begin
    Count := FnActionsCount(VmId, Ctx);
    for I := 0 to Count - 1 do
    begin
      PW := FnActionName(VmId, Ctx, I);
      if PW <> nil then ActList.Add(WideToAcp(WideString(PW)));
    end;
    Result := True;
  end;
end;

function DoNamedAction(VmId, Ctx: Int64; const ActionName: String): Boolean;
var
  Buf: Pointer;
  Failure: Integer;
  I: Integer;
  P: PChar;
begin
  Result := False;
  if (not Assigned(FnDoActions)) or (ActionName = '') then Exit;
  GetMem(Buf, 4 + 256);
  try
    FillChar(Buf^, 4 + 256, 0);
    PInteger(Buf)^ := 1;
    P := PChar(Buf);
    Inc(P, 4);
    for I := 1 to Min(Length(ActionName), 255) do P[I - 1] := ActionName[I];
    Result := FnDoActions(VmId, Ctx, Buf, Failure);
  finally
    FreeMem(Buf);
  end;
end;

function IsActivatable(const ActionName: String): Boolean;
var S: String;
begin
  S := LowerCase(ActionName);
  Result := (Pos('press', S) > 0) or (Pos('click', S) > 0) or
    (Pos('expand', S) > 0) or (Pos('toggle', S) > 0) or
    (Pos('activate', S) > 0) or (Pos('push', S) > 0) or
    (Pos('open', S) > 0) or (Pos('select', S) > 0);
end;

function InvokeDeep(VmId, Ctx: Int64; const NameS, ClassName: String;
  HasName, HasClass: Boolean; Depth: Integer): Boolean;
var
  Role,effName: String;
  ActList: TStringList;
  Children: array[0..399] of Int64;
  ChildCount, I, J: Integer;
begin
  Result := False;
  if Depth > 12 then Exit;
  FnGetCtxInfo(VmId, Ctx, FInfo);
  Role := NodeRole;
  effName := ReadWideAt(OffName, 1024);
  if ((not HasName) or ContainsCI(effName, NameS)) and
     ((not HasClass) or ContainsCI(Role, ClassName)) then
  begin
    if ActionNames(VmId, Ctx, ActList) then
    try
      for J := 0 to ActList.Count - 1 do
        if IsActivatable(ActList[J]) and DoNamedAction(VmId, Ctx, ActList[J]) then
          Exit(True);
    finally
      ActList.Free;
    end
    else
      ActList.Free;
  end;
  ChildrenOf(VmId, Ctx, Children, ChildCount);
  for I := 0 to ChildCount - 1 do
    if InvokeDeep(VmId, Children[I], NameS, ClassName, HasName, HasClass,
      Depth + 1) then Exit(True);
end;

function InvokeAt(VmId, Ctx: Int64; Target: Integer;
  var Counter: Integer): Boolean;
var
  Children: array[0..399] of Int64;
  ChildCount, I: Integer;
  ActList: TStringList;
  J: Integer;
  MyIndex: Integer;
  PrevSig, Sig: String;
begin
  Result := False;
  MyIndex := Counter;
  Inc(Counter);
  if MyIndex = Target then
  begin
    if ActionNames(VmId, Ctx, ActList) then
    try
      for J := 0 to ActList.Count - 1 do
        if IsActivatable(ActList[J]) and DoNamedAction(VmId, Ctx, ActList[J]) then
          Exit(True);
    finally
      ActList.Free;
    end
    else
      ActList.Free;
    Exit(False);
  end;
  ChildrenOf(VmId, Ctx, Children, ChildCount);
  PrevSig := '';
  for I := 0 to ChildCount - 1 do
  begin
    FnGetCtxInfo(VmId, Children[I], FInfo);
    Sig := SignatureOf(NodeRole, ReadWideAt(OffName, 1024), ReadIntAt(OffX),
      ReadIntAt(OffY), ReadIntAt(OffWidth), ReadIntAt(OffHeight));
    if Sig = PrevSig then Continue;
    PrevSig := Sig;
    if InvokeAt(VmId, Children[I], Target, Counter) then Exit(True);
  end;
end;

function JabInvoke(WHandle: Int64; const NameS, ClassName: String;
  HasName, HasClass: Boolean): Boolean;
var VmId, Ctx: Int64;
begin
  Result := False;
  if not JabConnect(WHandle) then Exit;
  UseBridgeInc;
  try
    if not FnGetCtxFromHwnd(HWND(WHandle), VmId, Ctx) then Exit;
    Result := InvokeDeep(VmId, Ctx, NameS, ClassName, HasName, HasClass, 0);
  finally
    UseBridgeDec;
  end;
end;

function JabInvokeByIndex(WHandle: Int64; Index: Integer): Boolean;
var VmId, Ctx: Int64; Counter: Integer;
begin
  Result := False;
  if not JabConnect(WHandle) then Exit;
  UseBridgeInc;
  try
    if not FnGetCtxFromHwnd(HWND(WHandle), VmId, Ctx) then Exit;
    Counter := 0;
    Result := InvokeAt(VmId, Ctx, Index, Counter);
  finally
    UseBridgeDec;
  end;
end;

function JabIsAvailable(WHandle: Int64): Boolean;
begin
  Result := JabConnect(WHandle);
end;

initialization
  InitializeCriticalSection(Gate);
  FHostile := TStringList.Create;
  FHostile.CaseSensitive := False;
  FNoBridge := TStringList.Create;
  FNoBridge.CaseSensitive := False;
finalization
  FAtRun := False;
  FHostile.Free;
  FNoBridge.Free;
  DeleteCriticalSection(Gate);
end.
