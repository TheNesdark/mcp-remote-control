{$mode objfpc}{$H+}
{ Win32 windows, synthetic input (SendInput) and clipboard helpers. }
unit uWin;

interface

uses
  SysUtils, Classes, Windows;

type
  TWindowInfo = record
    Hwnd: Int64;
    Pid: Integer;
    Process: String;
    ClassName: String;
    Title: String;
    Visible: Boolean;
    X, Y, Width, Height: Integer;
  end;

  TWindowArray = array of TWindowInfo;

function EnumAllWindows: TWindowArray;
function BiggestWindowForPid(Pid: Integer; out Info: TWindowInfo): Boolean;
function ClassOfWindow(WHandle: Int64): String;
function PidOfWindow(WHandle: Int64): Integer;
function ProcessNameOfPid(Pid: Integer): String;
function IsJavaWindow(WHandle: Int64): Boolean;
function WindowRectOf(WHandle: Int64; out X, Y, W, H: Integer): Boolean;
function ScaleOfWindow(WHandle: Int64; LogicalW, LogicalH: Integer): Double;
function IsWindowAlive(WHandle: Int64): Boolean;

{ foreground + input }
procedure StealForeground(WHandle: Int64);
procedure MouseMoveTo(X, Y: Integer);
procedure MouseDownUp(Button: String; Down: Boolean);
procedure MouseClickAt(X, Y: Integer; const Button: String; DoubleClick: Boolean);
procedure MouseScrollAt(X, Y, Ticks: Integer);
procedure MouseDrag(X1, Y1, X2, Y2: Integer; const Button: String);
procedure KeyDown(VK: Word);
procedure KeyUp(VK: Word);
procedure TypeTextSend(const S: String);
function VirtualKeyOf(const KeyLower: String; out VK: Word): Boolean;
procedure SendChord(VKs: array of Word);

{ clipboard }
function ClipboardSetText(const S: String): Boolean;
function ClipboardGetText: String;
procedure ClipboardClearAll;
function ClipboardSetFiles(const Paths: TStringList): Boolean;
function ClipboardHasFormat(Fmt: Cardinal): Boolean;
function ClipboardGetBlock(Fmt: Cardinal; out Data: RawByteString): Boolean;
function ClipboardSetBlock(Fmt: Cardinal; const Data: RawByteString): Boolean;

implementation

uses
  Math, uLog, uJx;

function QueryFullProcessImageNameW(hProcess: THandle; flags: DWORD;
  lpExeName: PWideChar; lpdwSize: POINTER): BOOL; stdcall;
  external 'kernel32.dll' name 'QueryFullProcessImageNameW';

type
  TMouseInputRec = record
    dx: LONGINT;
    dy: LONGINT;
    mouseData: DWORD;
    dwFlags: DWORD;
    time: DWORD;
    _pad: DWORD;
    dwExtraInfo: PtrUInt;
  end;
  TKeybdInputRec = record
    wVk: Word;
    wScan: Word;
    dwFlags: DWORD;
    time: DWORD;
    _pad: DWORD;
    dwExtraInfo: PtrUInt;
  end;
  TInputRec = record
    dwType: DWORD;
    _pad: DWORD;
    case Integer of
      0: (mi: TMouseInputRec);
      1: (ki: TKeybdInputRec);
  end;

function K32SendInput(cInputs: UINT; pInputs: POINTER; cbSize: Integer): UINT;
  stdcall; external 'user32.dll' name 'SendInput';

const
  INPUT_MOUSE = 0;
  INPUT_KEYBOARD = 1;
  MOUSEEVENTF_MOVE = $0001;
  MOUSEEVENTF_LEFTDOWN = $0002;
  MOUSEEVENTF_LEFTUP = $0004;
  MOUSEEVENTF_RIGHTDOWN = $0008;
  MOUSEEVENTF_RIGHTUP = $0010;
  MOUSEEVENTF_MIDDLEDOWN = $0020;
  MOUSEEVENTF_MIDDLEUP = $0040;
  MOUSEEVENTF_WHEEL = $0800;
  MOUSEEVENTF_ABSOLUTE = $8000;
  MOUSEEVENTF_VIRTUALDESK = $4000;
  KEYEVENTF_KEYUP = $0002;
  KEYEVENTF_UNICODE = $0004;

procedure SendOne(var Inp: TInputRec);
begin
  K32SendInput(1, @Inp, SizeOf(Inp));
end;

procedure MouseMoveTo(X, Y: Integer);
var
  Inp: TInputRec;
  VX, VY, VW, VH: Integer;
begin
  VX := GetSystemMetrics(SM_XVIRTUALSCREEN);
  VY := GetSystemMetrics(SM_YVIRTUALSCREEN);
  VW := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  VH := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  FillChar(Inp, SizeOf(Inp), 0);
  Inp.dwType := INPUT_MOUSE;
  if VW > 1 then
    Inp.mi.dx := Round((X - VX) * 65535.0 / (VW - 1))
  else
    Inp.mi.dx := 0;
  if VH > 1 then
    Inp.mi.dy := Round((Y - VY) * 65535.0 / (VH - 1))
  else
    Inp.mi.dy := 0;
  Inp.mi.dwFlags := MOUSEEVENTF_MOVE or MOUSEEVENTF_ABSOLUTE or
    MOUSEEVENTF_VIRTUALDESK;
  SendOne(Inp);
end;

function ButtonFlags(const Button: String; Down: Boolean): DWORD;
begin
  if Button = 'right' then
  begin
    if Down then Result := MOUSEEVENTF_RIGHTDOWN else Result := MOUSEEVENTF_RIGHTUP;
  end
  else if Button = 'middle' then
  begin
    if Down then Result := MOUSEEVENTF_MIDDLEDOWN else Result := MOUSEEVENTF_MIDDLEUP;
  end
  else
  begin
    if Down then Result := MOUSEEVENTF_LEFTDOWN else Result := MOUSEEVENTF_LEFTUP;
  end;
end;

procedure MouseDownUp(Button: String; Down: Boolean);
var Inp: TInputRec;
begin
  FillChar(Inp, SizeOf(Inp), 0);
  Inp.dwType := INPUT_MOUSE;
  Inp.mi.dwFlags := ButtonFlags(Button, Down);
  SendOne(Inp);
end;

procedure MouseClickAt(X, Y: Integer; const Button: String; DoubleClick: Boolean);
begin
  MouseMoveTo(X, Y);
  if DoubleClick then
  begin
    Sleep(40);
    MouseDownUp(Button, True);
    Sleep(30);
    MouseDownUp(Button, False);
    Sleep(90);
    MouseDownUp(Button, True);
    Sleep(30);
    MouseDownUp(Button, False);
  end
  else
  begin
    MouseDownUp(Button, True);
    Sleep(30);
    MouseDownUp(Button, False);
  end;
end;

procedure MouseScrollAt(X, Y, Ticks: Integer);
var Inp: TInputRec;
begin
  MouseMoveTo(X, Y);
  FillChar(Inp, SizeOf(Inp), 0);
  Inp.dwType := INPUT_MOUSE;
  Inp.mi.mouseData := DWORD(Ticks * 120);
  Inp.mi.dwFlags := MOUSEEVENTF_WHEEL;
  SendOne(Inp);
end;

procedure MouseDrag(X1, Y1, X2, Y2: Integer; const Button: String);
var
  I: Integer;
  NX, NY: Integer;
begin
  MouseMoveTo(X1, Y1);
  Sleep(60);
  MouseDownUp(Button, True);
  for I := 1 to 8 do
  begin
    NX := X1 + (X2 - X1) * I div 8;
    NY := Y1 + (Y2 - Y1) * I div 8;
    MouseMoveTo(NX, NY);
    Sleep(30);
  end;
  MouseDownUp(Button, False);
end;

procedure KeyDown(VK: Word);
var Inp: TInputRec;
begin
  FillChar(Inp, SizeOf(Inp), 0);
  Inp.dwType := INPUT_KEYBOARD;
  Inp.ki.wVk := VK;
  SendOne(Inp);
end;

procedure KeyUp(VK: Word);
var Inp: TInputRec;
begin
  FillChar(Inp, SizeOf(Inp), 0);
  Inp.dwType := INPUT_KEYBOARD;
  Inp.ki.wVk := VK;
  Inp.ki.dwFlags := KEYEVENTF_KEYUP;
  SendOne(Inp);
end;

procedure TypeTextSend(const S: String);
var
  W: WideString;
  Inp: TInputRec;
  I: Integer;
begin
  W := AcpToWide(S);
  for I := 1 to Length(W) do
  begin
    FillChar(Inp, SizeOf(Inp), 0);
    Inp.dwType := INPUT_KEYBOARD;
    Inp.ki.wVk := 0;
    Inp.ki.wScan := Ord(W[I]);
    Inp.ki.dwFlags := KEYEVENTF_UNICODE;
    SendOne(Inp);
    FillChar(Inp, SizeOf(Inp), 0);
    Inp.dwType := INPUT_KEYBOARD;
    Inp.ki.wVk := 0;
    Inp.ki.wScan := Ord(W[I]);
    Inp.ki.dwFlags := KEYEVENTF_UNICODE or KEYEVENTF_KEYUP;
    SendOne(Inp);
  end;
end;

function VirtualKeyOf(const KeyLower: String; out VK: Word): Boolean;
begin
  VK := 0;
  Result := True;
  if KeyLower = 'enter' then VK := VK_RETURN
  else if KeyLower = 'return' then VK := VK_RETURN
  else if (KeyLower = 'escape') or (KeyLower = 'esc') then VK := VK_ESCAPE
  else if KeyLower = 'tab' then VK := VK_TAB
  else if KeyLower = 'backspace' then VK := VK_BACK
  else if KeyLower = 'space' then VK := VK_SPACE
  else if (KeyLower = 'del') or (KeyLower = 'delete') then VK := VK_DELETE
  else if KeyLower = 'home' then VK := VK_HOME
  else if KeyLower = 'end' then VK := VK_END
  else if KeyLower = 'pageup' then VK := VK_PRIOR
  else if KeyLower = 'pagedown' then VK := VK_NEXT
  else if KeyLower = 'up' then VK := VK_UP
  else if KeyLower = 'down' then VK := VK_DOWN
  else if KeyLower = 'left' then VK := VK_LEFT
  else if KeyLower = 'right' then VK := VK_RIGHT
  else if (Length(KeyLower) = 2) and (KeyLower[1] = 'f') and
    (KeyLower[2] in ['1'..'9']) then
    VK := VK_F1 + (Ord(KeyLower[2]) - Ord('1'))
  else if (Length(KeyLower) = 3) and (KeyLower[1] = 'f') and
    (KeyLower[2] = '1') and (KeyLower[3] in ['0'..'2']) then
    VK := VK_F1 + 9 + (Ord(KeyLower[3]) - Ord('0'))
  else
    Result := False;
end;

procedure SendChord(VKs: array of Word);
var
  I: Integer;
begin
  if Length(VKs) = 0 then Exit;
  for I := 0 to High(VKs) - 1 do KeyDown(VKs[I]);
  KeyDown(VKs[High(VKs)]);
  KeyUp(VKs[High(VKs)]);
  for I := High(VKs) - 1 downto 0 do KeyUp(VKs[I]);
end;

{ ---------------- windows ---------------- }

function QueryImageName(Pid: Integer): String;
var
  H: THandle;
  Buf: array[0..1023] of WideChar;
  Sz: DWORD;
  WS2: WideString;
begin
  Result := '';
  H := OpenProcess(PROCESS_QUERY_INFORMATION or PROCESS_VM_READ, False, DWORD(Pid));
  if H = 0 then Exit;
  try
    Sz := Length(Buf);
    if QueryFullProcessImageNameW(H, 0, Buf, @Sz) then
    begin
      SetString(WS2, PWideChar(@Buf[0]), Integer(Sz));
      Result := WideToAcp(WS2);
    end;
  finally
    CloseHandle(H);
  end;
end;

function ProcessNameOfPid(Pid: Integer): String;
var
  Full, Name: String;
  I: Integer;
begin
  Full := QueryImageName(Pid);
  Name := ExtractFileName(Full);
  if Name = '' then Exit('');
  I := Length(Name);
  // strip .exe
  if (I > 4) and (LowerCase(Copy(Name, I - 3, 4)) = '.exe') then
    Name := Copy(Name, 1, I - 4);
  Result := Name;
end;

function K32GetWindowTextA(Wnd: HWND; lpString: PAnsiChar; nMaxCount: Integer): Integer; stdcall;
  external 'user32.dll' name 'GetWindowTextA';
function K32GetClassNameA(Wnd: HWND; lpClassName: PAnsiChar; nMaxCount: Integer): Integer; stdcall;
  external 'user32.dll' name 'GetClassNameA';

function AcpToUtf8(const Raw: RawByteString): String;
begin
  // Internal strings are CP_ACP (the win64 fpjson units convert CP_ACP to
  // UTF-8 on serialization); window text already arrives in CP_ACP.
  Result := Raw;
end;

function GetTextW(HWND: HWND; MaxLen: Integer): String;
var
  Buf: array[0..1023] of AnsiChar;
  N: Integer;
  Raw: RawByteString;
begin
  MaxLen := Min(MaxLen, Length(Buf) - 1);
  N := K32GetWindowTextA(HWND, Buf, MaxLen);
  if N <= 0 then Exit('');
  SetString(Raw, PAnsiChar(@Buf[0]), N);
  Result := AcpToUtf8(Raw);
end;

function GetClassW(HWND: HWND; MaxLen: Integer): String;
var
  Buf: array[0..511] of AnsiChar;
  N: Integer;
  Raw: RawByteString;
begin
  MaxLen := Min(MaxLen, Length(Buf) - 1);
  N := K32GetClassNameA(HWND, Buf, MaxLen);
  if N <= 0 then Exit('');
  SetString(Raw, PAnsiChar(@Buf[0]), N);
  Result := AcpToUtf8(Raw);
end;

type
  TEnumCtx = class
    List: array of TWindowInfo;
  end;

function EnumProc(HWND: HWND; LParam: LPARAM): BOOL; stdcall;
var
  Ctx: TEnumCtx;
  R: TRect;
  Pid: DWORD;
  Idx: Integer;
begin
  Result := True;
  Ctx := TEnumCtx(LParam);
  if Ctx = nil then Exit;
  Idx := Length(Ctx.List);
  SetLength(Ctx.List, Idx + 1);
  GetWindowThreadProcessId(HWND, Pid);
  Ctx.List[Idx].Hwnd := Int64(HWND);
  Ctx.List[Idx].Pid := Integer(Pid);
  Ctx.List[Idx].Process := ProcessNameOfPid(Integer(Pid));
  Ctx.List[Idx].ClassName := GetClassW(HWND, 256);
  Ctx.List[Idx].Title := GetTextW(HWND, 512);
  Ctx.List[Idx].Visible := IsWindowVisible(HWND);
  if GetWindowRect(HWND, R) then
  begin
    Ctx.List[Idx].X := R.Left;
    Ctx.List[Idx].Y := R.Top;
    Ctx.List[Idx].Width := R.Right - R.Left;
    Ctx.List[Idx].Height := R.Bottom - R.Top;
  end;
end;

function EnumAllWindowsImpl: TEnumCtx;
begin
  Result := TEnumCtx.Create;
  EnumWindows(@EnumProc, LPARAM(Result));
end;

function EnumAllWindows: TWindowArray;
var
  Ctx: TEnumCtx;
begin
  Ctx := EnumAllWindowsImpl;
  Result := Ctx.List;
  Ctx.Free;
end;

function BiggestWindowForPid(Pid: Integer; out Info: TWindowInfo): Boolean;
var
  All: array of TWindowInfo;
  I: Integer;
  BestArea: Int64;
begin
  Result := False;
  All := EnumAllWindows;
  BestArea := -1;
  for I := 0 to High(All) do
  begin
    if (All[I].Pid <> Pid) or (not All[I].Visible) then Continue;
    if (All[I].Width < 1) or (All[I].Height < 1) then Continue;
    if Int64(All[I].Width) * All[I].Height > BestArea then
    begin
      BestArea := Int64(All[I].Width) * All[I].Height;
      Info := All[I];
      Result := True;
    end;
  end;
end;

function ClassOfWindow(WHandle: Int64): String;
begin
  if (WHandle = 0) or not IsWindow(HWND(WHandle)) then Exit('');
  Result := GetClassW(HWND(WHandle), 256);
end;

function PidOfWindow(WHandle: Int64): Integer;
var Pid: DWORD;
begin
  Result := 0;
  if WHandle = 0 then Exit;
  GetWindowThreadProcessId(HWND(WHandle), Pid);
  Result := Integer(Pid);
end;

function IsJavaWindow(WHandle: Int64): Boolean;
begin
  Result := Copy(LowerCase(ClassOfWindow(WHandle)), 1, 6) = 'sunawt';
end;

function WindowRectOf(WHandle: Int64; out X, Y, W, H: Integer): Boolean;
var R: TRect;
begin
  X := 0; Y := 0; W := 0; H := 0;
  Result := False;
  if (WHandle = 0) then Exit;
  if GetWindowRect(HWND(WHandle), R) then
  begin
    X := R.Left; Y := R.Top;
    W := R.Right - R.Left;
    H := R.Bottom - R.Top;
    Result := True;
  end;
end;

function ScaleOfWindow(WHandle: Int64; LogicalW, LogicalH: Integer): Double;
var
  PX, PY, PW, PH: Integer;
  ByW, ByH, Scale: Double;
begin
  Result := 1.0;
  if (LogicalW <= 0) or (LogicalH <= 0) then Exit;
  if not WindowRectOf(WHandle, PX, PY, PW, PH) then Exit;
  if (PW <= 0) or (PH <= 0) then Exit;
  ByW := PW / LogicalW;
  ByH := PH / LogicalH;
  if Abs(ByW - ByH) < 0.02 then Scale := ByW else Scale := ByW;
  if (Scale <= 0.1) or (Scale > 4.0) then Exit(1.0);
  Result := Round(Scale * 1000) / 1000.0;
end;

function IsWindowAlive(WHandle: Int64): Boolean;
begin
  Result := (WHandle <> 0) and IsWindow(HWND(WHandle));
end;

procedure StealForeground(WHandle: Int64);
begin
  if WHandle = 0 then Exit;
  try
    SetForegroundWindow(HWND(WHandle));
  except
  end;
end;

{ ---------------- clipboard ---------------- }

function ClipboardSetBlock(Fmt: Cardinal; const Data: RawByteString): Boolean;
var
  HG: HGLOBAL;
  P: Pointer;
begin
  Result := False;
  if not OpenClipboard(0) then Exit;
  try
    EmptyClipboard;
    HG := GlobalAlloc(GMEM_MOVEABLE, Length(Data));
    if HG = 0 then Exit;
    P := GlobalLock(HG);
    if P = nil then begin GlobalFree(HG); Exit; end;
    if Length(Data) > 0 then Move(Data[1], P^, Length(Data));
    GlobalUnlock(HG);
    if SetClipboardData(Fmt, HG) = 0 then
    begin
      GlobalFree(HG);
      Exit;
    end;
    Result := True;
  finally
    CloseClipboard;
  end;
end;

function ClipboardGetBlock(Fmt: Cardinal; out Data: RawByteString): Boolean;
var
  HG: HGLOBAL;
  P: Pointer;
  Sz: Cardinal;
begin
  Data := '';
  Result := False;
  if not OpenClipboard(0) then Exit;
  try
    HG := GetClipboardData(Fmt);
    if HG = 0 then Exit;
    Sz := GlobalSize(HG);
    P := GlobalLock(HG);
    if P = nil then Exit;
    SetString(Data, PAnsiChar(P), Integer(Sz));
    GlobalUnlock(HG);
    Result := True;
  finally
    CloseClipboard;
  end;
end;

function ClipboardHasFormat(Fmt: Cardinal): Boolean;
var R: Boolean;
begin
  R := False;
  if OpenClipboard(0) then
  begin
    R := IsClipboardFormatAvailable(Fmt);
    CloseClipboard;
  end;
  Result := R;
end;

procedure ClipboardClearAll;
begin
  if OpenClipboard(0) then
  begin
    EmptyClipboard;
    CloseClipboard;
  end;
end;

function ClipboardSetText(const S: String): Boolean;
var
  W: WideString;
  Data: RawByteString;
begin
  W := AcpToWide(S) + #0;
  SetString(Data, PWideChar(W), Length(W) * 2);
  Result := ClipboardSetBlock(CF_UNICODETEXT, Data);
end;

function ClipboardGetText: String;
var
  Data: RawByteString;
  W: WideString;
begin
  Result := '';
  if not ClipboardGetBlock(CF_UNICODETEXT, Data) then Exit;
  SetString(W, PWideChar(Data), Length(Data) div 2);
  // PwideChar adds terminator handling: trim at first #0 already included in lock size
  Result := WideToAcp(W);
  // strip trailing nulls
  while (Length(Result) > 0) and (Result[Length(Result)] = #0) do
    SetLength(Result, Length(Result) - 1);
end;

type
  TDropFilesHdr = record
    pFiles: DWORD;
    pt_x: Longint;
    pt_y: Longint;
    fNC: BOOL;
    fWide: BOOL;
  end;

function ClipboardSetFiles(const Paths: TStringList): Boolean;
var
  Data: RawByteString;
  Hdr: TDropFilesHdr;
  I: Integer;
  W: WideString;
begin
  FillChar(Hdr, SizeOf(Hdr), 0);
  Hdr.pFiles := SizeOf(Hdr);
  Hdr.fWide := True;
  SetString(Data, PAnsiChar(@Hdr), SizeOf(Hdr));
  for I := 0 to Paths.Count - 1 do
  begin
    W := AcpToWide(Paths[I]);
    Data := Data + RawByteString(W) + #0#0;
  end;
  Data := Data + #0#0;
  Result := ClipboardSetBlock(CF_HDROP, Data);
end;

end.
