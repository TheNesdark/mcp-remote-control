{$mode objfpc}{$H+}
{ CUA engine: all agent_cua_* tools on one STA thread (the thread owns the
  COM automation object), UIA via uUIA, Java via JAB + AWT helper + UIA.
  Port of Cua.cs; result/meta field names match the original exactly. }
unit uCua;

interface

uses
  SysUtils, Classes, Windows, fpjson, uJobs;

procedure CuaJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  uJx, uLog, uWin, uUIA, uJab, uAwt, uShot, jsonparser, Math,
  fpimage, fpreadpng, fpreadjpeg, fpreadbmp;

type
  ECuaError = class(Exception)
  public
    Code: String;
    Hint: String;
    constructor Create(const ACode, Msg, AHInt: String);
  end;

constructor ECuaError.Create(const ACode, Msg, AHInt: String);
begin
  inherited Create(Msg);
  Code := ACode;
  Hint := AHInt;
end;

function IfThenStr(C: Boolean; const A, B: String): String; forward;
function IsBlankStr(const S: String): Boolean; forward;
function AwtTierOf(const N: TAwtNode): Integer; forward;
function DuplicatesJab(const Node: TAwtNode; const Jab: TJabNodeArray): Boolean; forward;
function DuplicatesAwt(const Node: TJabNode; const Awt: TAwtNodeArray): Boolean; forward;
function TempShotPath(const Ext: String): String; forward;
function Utf16Len(const S: String): Integer; forward;
procedure SplitPlusComma(const Raw: String; into: TStringList); forward;
function ValidB64Check(const S: String): Boolean; forward;
function PointObj(X, Y: Integer): TJSONObject; forward;
function JabNodeToResult(const Node: TJabNode): TJSONObject; forward;

const
  WM_CLOSE = $0010;
  SW_MINIMIZE = 6;
  SW_MAXIMIZE = 3;
  SW_RESTORE = 9;

function K32PostMessageW(hWnd: HWND; Msg: UINT; wParam, lParam: LPARAM): BOOL;
  stdcall; external 'user32.dll' name 'PostMessageW';
function K32ShowWindow(hWnd: HWND; nCmdShow: Integer): BOOL; stdcall;
  external 'user32.dll' name 'ShowWindow';
function K32MoveWindow(hWnd: HWND; X, Y, Wd, Ht: Integer; bRepaint: BOOL): BOOL;
  stdcall; external 'user32.dll' name 'MoveWindow';

var
  GArgs: TJSONData;
  GCtx: TJobContext;
  GSteps: TStringList;

procedure AddStep(const S: String);
begin
  if GSteps <> nil then GSteps.Add(S);
end;

{ ---------------- small helpers ---------------- }

function AStr(const Name, Def: String): String;
begin
  Result := JS_Str(GArgs, Name, Def);
end;

function AStrOrNil(const Name: String; out Found: Boolean): String;
begin
  Result := JS_StrOrNil(GArgs, Name, Found);
end;

function AIntOrNil(const Name: String; out Found: Boolean): Int64;
begin
  Result := JS_IntOrNil(GArgs, Name, Found);
end;

function AInt(const Name: String; Def: Int64): Int64;
begin
  Result := JS_Int(GArgs, Name, Def);
end;

function ABool(const Name: String): Boolean;
begin
  Result := JS_BoolTrue(GArgs, Name);
end;

procedure RequireConfirm(const Tool: String);
begin
  if not ABool('confirm') then
    raise Exception.Create(Tool + ' requires confirm=1');
end;

function BoundsObj(X, Y, W, H: Integer): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['x'] := TJSONInt64Number.Create(X);
  Result.Elements['y'] := TJSONString.Create(''); // placeholder replaced below
  Result.Free;
  Result := TJSONObject.Create;
  Result.Elements['x'] := TJSONInt64Number.Create(X);
  Result.Elements['y'] := TJSONInt64Number.Create(Y);
  Result.Elements['width'] := TJSONInt64Number.Create(W);
  Result.Elements['height'] := TJSONInt64Number.Create(H);
end;

function ContainsCI(const Value, Needle: String): Boolean;
begin
  if Needle = '' then Exit(Value <> '');
  // C#: value.Contains(needle, OrdinalIgnoreCase), null value never matches
  Result := Pos(LowerCase(Needle), LowerCase(Value)) > 0;
end;

function IsActionableRole(const Role: String): Boolean;
var R: String;
begin
  R := LowerCase(Role);
  Result := (Pos('button', R) > 0) or (Pos('link', R) > 0) or
    (Pos('check box', R) > 0) or (Pos('menu item', R) > 0) or
    (Pos('combo box', R) > 0) or (Pos('tree item', R) > 0);
end;

function Spaces(N: Integer): String;
begin
  Result := StringOfChar(' ', N);
end;

{ ---------------- UIA targeting ---------------- }

type
  TElArray = array of Pointer;

procedure ReleaseEls(const Els: TElArray);
var I: Integer;
begin
  for I := 0 to High(Els) do UIRelease(Els[I]);
end;

function RectOfEl(El: Pointer; out X, Y, W, H: Integer): Boolean;
begin
  X := 0; Y := 0; W := 0; H := 0;
  Result := (El <> nil) and ElBounds(El, X, Y, W, H);
end;

function DescribeEl(El: Pointer; X, Y, W, H: Integer): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['name'] := TJSONString.Create(ElName(El));
  Result.Elements['automation_id'] := TJSONString.Create(ElAutomationId(El));
  Result.Elements['class_name'] := TJSONString.Create(ElClassName(El));
  Result.Elements['control_type'] := TJSONString.Create(ElControlTypeName(El));
  Result.Elements['enabled'] := TJSONBoolean.Create(ElIsEnabled(El));
  Result.Elements['offscreen'] := TJSONBoolean.Create(ElIsOffscreen(El));
  Result.Elements['pid'] := TJSONInt64Number.Create(ElProcessId(El));
  Result.Elements['bounds'] := BoundsObj(X, Y, W, H);
end;

procedure StealFgEl(El: Pointer);
var H: Int64;
begin
  try
    H := ElNativeHandle(El);
    if H <> 0 then SetForegroundWindow(HWND(H));
    ElSetFocus(El);
  except
  end;
end;

function IsJavaWindowEl(El: Pointer): Boolean;
var C: String;
begin
  C := ElClassName(El);
  Result := Copy(LowerCase(C), 1, 6) = 'sunawt';
end;

procedure WalkCollect(Walker, El: Pointer; const NameS, AutoId, ClassS, CtrlS: String;
  HasName, HasAuto, HasClass, HasCtrl: Boolean; Max: Integer;
  out Found: TElArray; out Count: Integer);
var
  Child, Next: Pointer;
  procedure Visit(Node: Pointer);
  var
    Kid: Pointer;
  begin
    if Count >= Max then Exit;
    Kid := WalkerFirstChild(Walker, Node);
    while Kid <> nil do
    begin
      if Count < Max then
      begin
        // test Kid
        if ((not HasName) or ContainsCI(ElName(Kid), NameS)) and
           ((not HasAuto) or ContainsCI(ElAutomationId(Kid), AutoId)) and
           ((not HasClass) or ContainsCI(ElClassName(Kid), ClassS)) and
           ((not HasCtrl) or (LowerCase(ElControlTypeName(Kid)) = LowerCase(CtrlS))) then
        begin
          UIAddRef(Kid);
          if Count >= Length(Found) then SetLength(Found, Count + 16);
          Found[Count] := Kid;
          Inc(Count);
        end;
      end;
      Visit(Kid);
      Next := WalkerNextSibling(Walker, Kid);
      UIRelease(Kid);
      Kid := Next;
      if Count >= Max then Exit;
    end;
  end;
begin
  Found := nil;
  Count := 0;
  SetLength(Found, 16);
  Visit(El);
  SetLength(Found, Count);
end;

function FindAllEls(Root: Pointer; const NameS, AutoId, ClassS, CtrlS: String;
  HasName, HasAuto, HasClass, HasCtrl: Boolean; Max: Integer;
  out Found: TElArray): Integer;
var
  Walker: Pointer;
begin
  Walker := UIAControlViewWalker;
  if Walker = nil then
    raise Exception.Create('element enumeration failed: UIAutomationException: no control view walker');
  try
    WalkCollect(Walker, Root, NameS, AutoId, ClassS, CtrlS,
      HasName, HasAuto, HasClass, HasCtrl, Max, Found, Result);
  finally
    UIRelease(Walker);
  end;
end;

function ResolveWindowEl(out El: Pointer): Boolean;
var
  FoundId: Boolean;
  Hid: Int64;
  PidV: Int64;
  Root, Child, Next, Walker, Best: Pointer;
  BX, BY, BW, BH, X, Y, Wd, Ht: Integer;
  BestArea: Int64;
begin
  El := nil;
  Result := False;
  Hid := AIntOrNil('window_id', FoundId);
  if FoundId then
  begin
    El := UIAElementFromHandle(HWND(Hid));
    if El = nil then
      raise Exception.Create('no window with hwnd ' + IntToStr(Hid));
    Exit(True);
  end;
  PidV := AIntOrNil('pid', FoundId);
  if FoundId then
  begin
    Root := UIARootElement;
    if Root = nil then
      raise Exception.Create('no on-screen window for pid ' + IntToStr(PidV));
    Walker := UIAControlViewWalker;
    Best := nil;
    BestArea := -1;
    Child := WalkerFirstChild(Walker, Root);
    while Child <> nil do
    begin
      Next := WalkerNextSibling(Walker, Child);
      if ElProcessId(Child) = PidV then
      begin
        if RectOfEl(Child, X, Y, Wd, Ht) then
        begin
          if Int64(Wd) * Ht > BestArea then
          begin
            BestArea := Int64(Wd) * Ht;
            if Best <> nil then UIRelease(Best);
            UIAddRef(Child);
            Best := Child;
          end;
        end;
      end;
      UIRelease(Child);
      Child := Next;
    end;
    UIRelease(Walker);
    UIRelease(Root);
    if Best = nil then
      raise Exception.Create('no on-screen window for pid ' + IntToStr(PidV));
    El := Best;
    Exit(True);
  end;
  raise Exception.Create('provide window_id (from agent_cua_list_windows) or pid');
end;

procedure ResolveHwnd(out WHandle: Int64);
var
  FoundId: Boolean;
  Hid, Pv: Int64;
  Info: TWindowInfo;
begin
  Hid := AIntOrNil('window_id', FoundId);
  if FoundId then
  begin
    WHandle := Hid;
    Exit;
  end;
  Pv := AIntOrNil('pid', FoundId);
  if FoundId and BiggestWindowForPid(Integer(Pv), Info) then
  begin
    WHandle := Info.Hwnd;
    Exit;
  end;
  raise ECuaError.Create('invalid_args',
    'provide window_id (from agent_cua_list_windows) or pid',
    'call list_windows first, then pass the hwnd (window_id) of the window to drive');
end;

function ResolveElementEl(out El: Pointer): Boolean;
var
  NameS, AutoId, ClassS, CtrlS: String;
  HN, HA, HC, HT: Boolean;
  Root: Pointer;
  OwnRoot: Boolean;
  Found: TElArray;
  Count: Integer;
  Nth: Int64;
  I: Integer;
begin
  Result := False;
  NameS := AStrOrNil('name', HN);
  AutoId := AStrOrNil('automation_id', HA);
  ClassS := AStrOrNil('class_name', HC);
  CtrlS := AStrOrNil('control_type', HT);
  if (not HN) and (not HA) and (not HC) and (not HT) then
    raise Exception.Create('provide at least one of name, automation_id, class_name, control_type (or use click with x/y)');
  Root := nil;
  OwnRoot := False;
  if ABool('whole_desktop') then
  begin
    Root := UIARootElement;
    OwnRoot := True;
  end
  else
  begin
    ResolveWindowEl(Root);
    OwnRoot := True;
  end;
  try
    Count := FindAllEls(Root, NameS, AutoId, ClassS, CtrlS, HN, HA, HC, HT, 50, Found);
    if Count = 0 then
      raise Exception.Create('no element matched the given criteria');
    Nth := AInt('nth', 0);
    if (Nth < 0) or (Nth >= Count) then
    begin
      ReleaseEls(Found);
      raise Exception.Create(Format('nth %d out of range (%d matches)', [Nth, Count]));
    end;
    for I := 0 to Count - 1 do
      if I <> Nth then UIRelease(Found[I]);
    El := Found[Nth];
    Result := True;
  finally
    if OwnRoot then UIRelease(Root);
  end;
end;

{ ---------------- tools ---------------- }

function ToolVersion: TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['version'] := TJSONString.Create('1.0');
  Result.Elements['engine'] := TJSONString.Create('uia3-com/free-pascal');
  Result.Elements['platform'] := TJSONString.Create('windows');
end;

function ToolListWindows: TJSONObject;
var
  All: TWindowArray;
  I: Integer;
  Arr: TJSONArray;
  E, B: TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Arr := TJSONArray.Create;
  All := EnumAllWindows;
  for I := 0 to High(All) do
  begin
    if not All[I].Visible then Continue;
    if (All[I].Width < 1) or (All[I].Height < 1) then Continue;
    E := TJSONObject.Create;
    E.Elements['hwnd'] := TJSONInt64Number.Create(All[I].Hwnd);
    E.Elements['pid'] := TJSONInt64Number.Create(All[I].Pid);
    E.Elements['process'] := TJSONString.Create(All[I].Process);
    E.Elements['class'] := TJSONString.Create(All[I].ClassName);
    E.Elements['title'] := TJSONString.Create(All[I].Title);
    E.Elements['visible'] := TJSONBoolean.Create(All[I].Visible);
    B := BoundsObj(All[I].X, All[I].Y, All[I].Width, All[I].Height);
    E.Elements['bounds'] := B;
    Arr.Add(E);
  end;
  Result.Elements['windows'] := Arr;
end;

procedure EmitTreeLine(Lines: TStringList; const S: String);
begin
  Lines.Add(S);
end;

function ToolGetWindowState: TJSONObject;
var
  MaxElements: Integer;
  WinEl: Pointer;
  Lines: TStringList;
  Count: Integer;
  UiaError: String;
  Walker: Pointer;
  procedure Walk(El: Pointer; Depth: Integer);
  var
    StageLogged: Boolean;
  var
    Kid, Next: Pointer;
    X, Y, Wd, Ht: Integer;
    Line: String;
  begin
    if Count >= MaxElements then Exit;
    if not RectOfEl(El, X, Y, Wd, Ht) then begin X := 0; Y := 0; Wd := 0; Ht := 0; end;
    Line := Spaces(Depth * 2) + '- [' + ElControlTypeName(El) + '] ' +
      ElName(El) + ' id=' + ElAutomationId(El) + ' pid=' +
      IntToStr(ElProcessId(El)) + ' screen(' + IntToStr(X) + ',' +
      IntToStr(Y) + ' ' + IntToStr(Wd) + 'x' + IntToStr(Ht) + ')';
    Lines.Add(Line);
    Inc(Count);
    Kid := WalkerFirstChild(Walker, El);
    if (Kid = nil) and (UiaError = '') then
      UiaError := 'no children readable (provider may not support the walker)';
    while Kid <> nil do
    begin
      Next := WalkerNextSibling(Walker, Kid);
      if Count >= MaxElements then
      begin
        UIRelease(Kid);
        Break;
      end;
      Walk(Kid, Depth + 1);
      UIRelease(Kid);
      Kid := Next;
    end;
  end;
var
  HW: Int64;
  JabNodes: TJabNodeArray;
  AwtNodes: TAwtNodeArray;
  AwtErr, Filter: String;
  IsJava: Boolean;
  I, J, TierI, TierJ: Integer;
  OrderedIdx: array of Integer;
  TmpIdx: Integer;
  Disp: String;
  Filtered: TStringList;
  TreeText: String;
  ShotPath: String;
  Pix: TPixBuf;
begin
  MaxElements := Integer(AInt('max_elements', 80));
  ResolveWindowEl(WinEl);
  Lines := TStringList.Create;
  Count := 0;
  UiaError := '';
  Walker := UIAControlViewWalker;
  try
    if Walker <> nil then
      Walk(WinEl, 0)
    else
      UiaError := 'UIAutomationException: no control view walker';
  finally
    if Walker <> nil then UIRelease(Walker);
  end;

  HW := ElNativeHandle(WinEl);
  IsJava := IsJavaWindowEl(WinEl);
  SetLength(JabNodes, 0);
  SetLength(AwtNodes, 0);
  AwtErr := '';
  if IsJava then
  begin
    JabReadTree(HW, JabDefaultMaxDepth, JabDefaultMaxNodes,
      JabDefaultMaxMillis, JabNodes);
    AwtReadTree(HW, ElProcessId(WinEl), AwtNodes, AwtErr);
  end;

  if Length(AwtNodes) > 0 then
  begin
    SetLength(OrderedIdx, Length(AwtNodes));
    for I := 0 to High(AwtNodes) do OrderedIdx[I] := I;
    // stable insertion sort by (tier, index)
    for I := 1 to High(OrderedIdx) do
    begin
      TmpIdx := OrderedIdx[I];
      J := I - 1;
      while J >= 0 do
      begin
        TierI := AwtTierOf(AwtNodes[OrderedIdx[J]]);
        TierJ := AwtTierOf(AwtNodes[TmpIdx]);
        if (TierI < TierJ) or ((TierI = TierJ) and (OrderedIdx[J] < TmpIdx)) then Break;
        OrderedIdx[J + 1] := OrderedIdx[J];
        Dec(J);
      end;
      OrderedIdx[J + 1] := TmpIdx;
    end;
    for I := 0 to High(OrderedIdx) do
    begin
      if Lines.Count >= MaxElements then Break;
      Disp := AwtNodeDisplayName(AwtNodes[OrderedIdx[I]]);
      if IsBlankStr(Disp) and not IsActionableRole(AwtNodes[OrderedIdx[I]].AccRole) then Continue;
      if DuplicatesJab(AwtNodes[OrderedIdx[I]], JabNodes) then Continue;
      EmitTreeLine(Lines,
        Spaces(Min(AwtNodes[OrderedIdx[I]].Depth, 20) * 2) + '- [' +
        AwtNodeControlType(AwtNodes[OrderedIdx[I]]) + '] ' + Disp +
        ' awt=' + AwtNodes[OrderedIdx[I]].AccRole + ' screen(' +
        IntToStr(AwtNodes[OrderedIdx[I]].X) + ',' +
        IntToStr(AwtNodes[OrderedIdx[I]].Y) + ' ' +
        IntToStr(AwtNodes[OrderedIdx[I]].Width) + 'x' +
        IntToStr(AwtNodes[OrderedIdx[I]].Height) + ')');
      Inc(Count);
    end;
  end;

  if Length(JabNodes) > 0 then
  begin
    for I := 0 to High(JabNodes) do
    begin
      if Lines.Count >= MaxElements then Break;
      if DuplicatesAwt(JabNodes[I], AwtNodes) then Continue;
      EmitTreeLine(Lines,
        Spaces(JabNodes[I].Depth * 2) + '- [' +
        JabControlType(JabNodes[I].Role) + '] ' + JabNodes[I].Name +
        ' jab=' + JabNodes[I].Role + ' screen(' + IntToStr(JabNodes[I].X) +
        ',' + IntToStr(JabNodes[I].Y) + ' ' + IntToStr(JabNodes[I].W) +
        'x' + IntToStr(JabNodes[I].H) + ')');
      Inc(Count);
    end;
  end;

  Filter := AStr('filter', '');
  if Filter <> '' then
  begin
    Filtered := TStringList.Create;
    for I := 0 to Lines.Count - 1 do
      if ContainsCI(Lines[I], Filter) then Filtered.Add(Lines[I]);
    Lines.Free;
    Lines := Filtered;
    Count := Lines.Count;
  end;

  TreeText := '';
  for I := 0 to Lines.Count - 1 do
  begin
    if I > 0 then TreeText := TreeText + #10;
    TreeText := TreeText + Lines[I];
  end;
  Lines.Free;

  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['hwnd'] := TJSONInt64Number.Create(HW);
  Result.Elements['pid'] := TJSONInt64Number.Create(ElProcessId(WinEl));
  Result.Elements['title'] := TJSONString.Create(ElName(WinEl));
  Result.Elements['class'] := TJSONString.Create(ElClassName(WinEl));
  Result.Elements['element_count'] := TJSONInt64Number.Create(Count);
  Result.Elements['tree'] := TJSONString.Create(TreeText);
  if (Length(AwtNodes) > 0) and (Length(JabNodes) > 0) then
    Result.Elements['engine'] := TJSONString.Create('uia+awt+jab')
  else if Length(AwtNodes) > 0 then
    Result.Elements['engine'] := TJSONString.Create('uia+awt')
  else if Length(JabNodes) > 0 then
    Result.Elements['engine'] := TJSONString.Create('uia+jab')
  else
    Result.Elements['engine'] := TJSONString.Create('uia');
  Result.Elements['awt_count'] := TJSONInt64Number.Create(Length(AwtNodes));
  if Filter <> '' then
    Result.Elements['filter'] := TJSONString.Create(Filter);
  if UiaError <> '' then
    Result.Elements['uia_error'] := TJSONString.Create(UiaError);
  if AwtErr <> '' then
    Result.Elements['awt_error'] := TJSONString.Create(AwtErr);

  if (Count = 0) and (Length(JabNodes) = 0) and (Length(AwtNodes) = 0) then
  begin
    UIRelease(WinEl);
    raise ECuaError.Create('internal',
      'UIA could not read the window: ' + IfThenStr(UiaError <> '', UiaError, 'it returned no elements'),
      'check that the agent runs on the interactive desktop and that the window is still there');
  end;

  if ABool('include_screenshot') then
  begin
    ShotPath := TempShotPath('png');
    Pix := CaptureWindowPix(HWND(HW));
    SavePixFile(Pix, ShotPath, 'png', 80);
    Result.Elements['path'] := TJSONString.Create(ShotPath);
  end;
  UIRelease(WinEl);
end;

function IfThenStr(C: Boolean; const A, B: String): String;
begin
  if C then Result := A else Result := B;
end;

function IsBlankStr(const S: String): Boolean;
begin
  Result := Trim(S) = '';
end;

function AwtTierOf(const N: TAwtNode): Integer;
begin
  if IsBlankStr(AwtNodeDisplayName(N)) then Result := 3
  else if N.Showing then Result := 0
  else if IsActionableRole(N.AccRole) then Result := 1
  else Result := 2;
end;

function RectsOverlap51(AX, AY, AW, AH, BX, BY, BW, BH: Integer): Boolean;
var
  IX, IY: Integer;
  Inter, Smaller: Int64;
begin
  IX := Min(AX + AW, BX + BW) - Max(AX, BX);
  IY := Min(AY + AH, BY + BH) - Max(AY, BY);
  if (IX <= 0) or (IY <= 0) then Exit(False);
  Inter := Int64(IX) * IY;
  Smaller := Min(Int64(AW) * AH, Int64(BW) * BH);
  Result := (Smaller > 0) and (Inter * 2 >= Smaller);
end;

function DuplicatesJab(const Node: TAwtNode; const Jab: TJabNodeArray): Boolean;
var
  Folded: String;
  I: Integer;
begin
  Result := False;
  Folded := AwtFold(AwtNodeDisplayName(Node));
  if Folded = '' then Exit;
  for I := 0 to High(Jab) do
    if (AwtFold(Jab[I].Name) = Folded) and
       RectsOverlap51(Node.X, Node.Y, Node.Width, Node.Height,
         Jab[I].X, Jab[I].Y, Jab[I].W, Jab[I].H) then Exit(True);
end;

function DuplicatesAwt(const Node: TJabNode; const Awt: TAwtNodeArray): Boolean;
var
  Folded: String;
  I: Integer;
begin
  Result := False;
  Folded := AwtFold(Node.Name);
  if Folded = '' then Exit;
  for I := 0 to High(Awt) do
    if (AwtFold(AwtNodeDisplayName(Awt[I])) = Folded) and
       RectsOverlap51(Node.X, Node.Y, Node.W, Node.H,
         Awt[I].X, Awt[I].Y, Awt[I].Width, Awt[I].Height) then Exit(True);
end;

function TempShotPath(const Ext: String): String;
begin
  Result := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
    'mrc-cua-shot-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.' + Ext;
end;

{ --- input tools --- }

function ToolClick: TJSONObject;
var
  XFound, YFound: Boolean;
  X, Y: Int64;
  WinEl: Pointer;
  Btn: String;
  Dbl: Boolean;
  C: TJSONObject;
begin
  RequireConfirm('click');
  X := AIntOrNil('x', XFound);
  Y := AIntOrNil('y', YFound);
  if (not XFound) or (not YFound) then
    raise Exception.Create('click requires x and y');
  ResolveWindowEl(WinEl);
  StealFgEl(WinEl);
  UIRelease(WinEl);
  Btn := AStr('button', 'left');
  Dbl := ABool('double_click');
  MouseClickAt(Integer(X), Integer(Y), Btn, Dbl);
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  C := TJSONObject.Create;
  C.Elements['x'] := TJSONInt64Number.Create(X);
  C.Elements['y'] := TJSONInt64Number.Create(Y);
  C.Elements['button'] := TJSONString.Create(Btn);
  C.Elements['double'] := TJSONBoolean.Create(Dbl);
  Result.Elements['clicked'] := C;
end;

function ToolTypeText: TJSONObject;
var
  Txt: String;
  WinEl: Pointer;
begin
  RequireConfirm('type_text');
  Txt := AStr('text', '');
  ResolveWindowEl(WinEl);
  StealFgEl(WinEl);
  UIRelease(WinEl);
  TypeTextSend(Txt);
  AddStep('type ' + IntToStr(Utf16Len(Txt)) + ' chars');
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['typed_chars'] := TJSONInt64Number.Create(Utf16Len(Txt));
end;

function Utf16Len(const S: String): Integer;
var W: WideString;
begin
  W := AcpToWide(S);
  Result := Length(W);
end;

procedure ParseModifiers(const Raw: String; out Mods: array of Word; out Count: Integer);
var
  Parts: TStringList;
  I: Integer;
  P: String;
begin
  Count := 0;
  Parts := TStringList.Create;
  try
    Parts.CommaText := StringReplace(StringReplace(Raw, '+', ',', [rfReplaceAll]), ',', ',', [rfReplaceAll]);
    // fallthrough: use manual split below instead (CommaText quotes issues)
    Parts.Clear;
    SplitPlusComma(Raw, Parts);
    for I := 0 to Parts.Count - 1 do
    begin
      P := LowerCase(Trim(Parts[I]));
      if (P = 'ctrl') or (P = 'control') then
      begin
        if Count < Length(Mods) then begin Mods[Count] := VK_CONTROL; Inc(Count); end;
      end
      else if P = 'shift' then
      begin
        if Count < Length(Mods) then begin Mods[Count] := VK_SHIFT; Inc(Count); end;
      end
      else if P = 'alt' then
      begin
        if Count < Length(Mods) then begin Mods[Count] := VK_MENU; Inc(Count); end;
      end
      else if P = 'win' then
      begin
        if Count < Length(Mods) then begin Mods[Count] := VK_LWIN; Inc(Count); end;
      end;
    end;
  finally
    Parts.Free;
  end;
end;

procedure SplitPlusComma(const Raw: String; into: TStringList);
var
  I: Integer;
  Cur: String;
begin
  Cur := '';
  into.Clear;
  for I := 1 to Length(Raw) do
  begin
    if Raw[I] in [',', '+'] then
    begin
      if Trim(Cur) <> '' then into.Add(Cur);
      Cur := '';
    end
    else
      Cur := Cur + Raw[I];
  end;
  if Trim(Cur) <> '' then into.Add(Cur);
end;

function VkName(VK: Word): String;
begin
  case VK of
    VK_RETURN: Result := 'RETURN';
    VK_ESCAPE: Result := 'ESCAPE';
    VK_TAB: Result := 'TAB';
    VK_BACK: Result := 'BACK';
    VK_SPACE: Result := 'SPACE';
    VK_DELETE: Result := 'DELETE';
    VK_HOME: Result := 'HOME';
    VK_END: Result := 'END';
    VK_PRIOR: Result := 'PRIOR';
    VK_NEXT: Result := 'NEXT';
    VK_LEFT: Result := 'LEFT';
    VK_RIGHT: Result := 'RIGHT';
    VK_UP: Result := 'UP';
    VK_DOWN: Result := 'DOWN';
    VK_CONTROL: Result := 'CONTROL';
    VK_SHIFT: Result := 'SHIFT';
    VK_MENU: Result := 'ALT';
    VK_LWIN: Result := 'LWIN';
  else
    if (VK >= VK_F1) and (VK <= VK_F12) then
      Result := 'F' + IntToStr(VK - VK_F1 + 1)
    else
      Result := IntToStr(VK);
  end;
end;

function ToolPressKey: TJSONObject;
var
  Key: String;
  WinEl: Pointer;
  VK: Word;
  HasVK: Boolean;
  Mods: array[0..7] of Word;
  ModCount, I: Integer;
  StepText: String;
begin
  RequireConfirm('press_key');
  Key := LowerCase(AStr('key', ''));
  if Key = '' then
    raise Exception.Create('press_key requires ''key''');
  ResolveWindowEl(WinEl);
  StealFgEl(WinEl);
  UIRelease(WinEl);
  HasVK := VirtualKeyOf(Key, VK);
  ParseModifiers(AStr('modifiers', ''), Mods, ModCount);
  for I := 0 to ModCount - 1 do KeyDown(Mods[I]);
  if HasVK then
    KeyDown(VK)
  else if Length(Key) = 1 then
    TypeTextSend(Key)
  else
    raise Exception.Create('unknown key ''' + Key + '''');
  StepText := '';
  for I := 0 to ModCount - 1 do
  begin
    if I > 0 then StepText := StepText + '+';
    StepText := StepText + VkName(Mods[I]);
  end;
  if HasVK then StepText := StepText + VkName(VK) else StepText := StepText + Key;
  AddStep('press ' + StepText);
  if HasVK then KeyUp(VK);
  for I := ModCount - 1 downto 0 do KeyUp(Mods[I]);
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['key'] := TJSONString.Create(Key);
end;

function ToolScroll: TJSONObject;
var
  XFound, YFound: Boolean;
  X, Y, Ticks: Int64;
  WinEl: Pointer;
  S: TJSONObject;
begin
  RequireConfirm('scroll');
  X := AIntOrNil('x', XFound);
  Y := AIntOrNil('y', YFound);
  if (not XFound) or (not YFound) then
    raise Exception.Create('scroll requires x and y');
  Ticks := AInt('ticks', 0);
  ResolveWindowEl(WinEl);
  StealFgEl(WinEl);
  UIRelease(WinEl);
  MouseScrollAt(Integer(X), Integer(Y), Integer(Ticks));
  AddStep('scroll ' + IntToStr(Ticks) + ' at ' + IntToStr(X) + ',' + IntToStr(Y));
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  S := TJSONObject.Create;
  S.Elements['x'] := TJSONInt64Number.Create(X);
  S.Elements['y'] := TJSONInt64Number.Create(Y);
  S.Elements['delta'] := TJSONInt64Number.Create(Ticks);
  Result.Elements['scrolled'] := S;
end;

function ToolFocus: TJSONObject;
var
  WinEl: Pointer;
begin
  ResolveWindowEl(WinEl);
  StealFgEl(WinEl);
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['focused_hwnd'] :=
    TJSONInt64Number.Create(ElNativeHandle(WinEl));
  UIRelease(WinEl);
end;

function ToolScreenshot: TJSONObject;
var
  Format: String;
  Quality: Integer;
  Path: String;
  WidFound: Boolean;
  Wid: Int64;
  Pix: TPixBuf;
  FS: TFileStream;
  Size: Int64;
begin
  Format := LowerCase(AStr('format', 'png'));
  Quality := Integer(AInt('quality', 80));
  if Quality < 1 then Quality := 1;
  if Quality > 100 then Quality := 100;
  if Format = 'jpeg' then Path := TempShotPath('jpg') else Path := TempShotPath('png');
  Wid := AIntOrNil('window_id', WidFound);
  if WidFound then
  begin
    Pix := CaptureWindowPix(HWND(Wid));
    if (Pix.W > 0) then SavePixFile(Pix, Path, Format, 75);
  end
  else
  begin
    Pix := CaptureVirtualScreen;
    SavePixFile(Pix, Path, Format, Quality);
  end;
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Size := FS.Size;
  finally
    FS.Free;
  end;
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['path'] := TJSONString.Create(Path);
  Result.Elements['bytes'] := TJSONInt64Number.Create(Size);
  Result.Elements['format'] := TJSONString.Create(Format);
end;

{ --- find / invoke / set_value / wait --- }

function AwtNodeToResult(const Node: TAwtNode; via: String;
  IncludePath: Boolean): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['name'] := TJSONString.Create(AwtNodeDisplayName(Node));
  Result.Elements['class_name'] := TJSONString.Create(Node.ClassName);
  Result.Elements['control_type'] := TJSONString.Create(AwtNodeControlType(Node));
  Result.Elements['description'] := TJSONString.Create(Node.AccName);
  Result.Elements['bounds'] :=
    BoundsObj(Node.X, Node.Y, Node.Width, Node.Height);
end;

function ToolFindElement: TJSONObject;
var
  NameS, AutoId, ClassS, CtrlS: String;
  HN, HA, HC, HT: Boolean;
  NearXFound, NearYFound: Boolean;
  NearX, NearY: Int64;
  Root, El: Pointer;
  Found: TElArray;
  Count, I, J: Integer;
  Nth: Int64;
  BX, BY, BWd, BHt: Integer;
  DX, DY, D1, D2, DX2, DY2: Int64;
  TmpEl: Pointer;
  MaxR: Integer;
  HW: Int64;
  AwtMatches: TAwtNodeArray;
  JabMatches: TJabNodeArray;
  Node: TAwtNode;
  JabNode: TJabNode;
  ErrText: String;
begin
  NameS := AStrOrNil('name', HN);
  AutoId := AStrOrNil('automation_id', HA);
  ClassS := AStrOrNil('class_name', HC);
  CtrlS := AStrOrNil('control_type', HT);
  NearX := AIntOrNil('near_x', NearXFound);
  NearY := AIntOrNil('near_y', NearYFound);
  if (not HN) and (not HA) and (not HC) and (not HT) and (not NearXFound) then
    raise Exception.Create('find_element needs at least one of name, automation_id, class_name, control_type, near_x');
  MaxR := Integer(AInt('max_results', 20));

  Root := nil;
  if ABool('whole_desktop') then
    Root := UIARootElement
  else
    ResolveWindowEl(Root);

  Count := FindAllEls(Root, NameS, AutoId, ClassS, CtrlS, HN, HA, HC, HT, MaxR, Found);
  if Count = 0 then
  begin
    if (not ABool('whole_desktop')) and IsJavaWindowEl(Root) then
    begin
      HW := ElNativeHandle(Root);
      if HW <> 0 then
      begin
        if AwtFind(HW, ElProcessId(Root), NameS, ClassS, CtrlS, HN, HC, HT,
            MaxR, NearXFound and NearYFound, Integer(NearX), Integer(NearY),
            AwtMatches) and (Length(AwtMatches) > 0) then
        begin
          Nth := AInt('nth', 0);
          if (Nth < 0) or (Nth >= Length(AwtMatches)) then
            raise Exception.Create(Format('nth %d out of range (%d matches)',
              [Nth, Length(AwtMatches)]));
          Node := AwtMatches[Nth];
          Result := TJSONObject.Create;
          Result.Elements['ok'] := TJSONBoolean.Create(True);
          Result.Elements['matches'] := TJSONInt64Number.Create(Length(AwtMatches));
          Result.Elements['via'] := TJSONString.Create('awt');
          Result.Elements['element'] := AwtNodeToResult(Node, 'awt', False);
          Result.Elements['click_point'] := PointObj(Node.X + Node.Width div 2,
            Node.Y + Node.Height div 2);
          Result.Elements['index'] := TJSONInt64Number.Create(Node.Index);
          Result.Elements['awt_index'] := TJSONInt64Number.Create(Node.Index);
          Result.Elements['actionable'] :=
            TJSONBoolean.Create(IsActionableRole(Node.AccRole));
          Result.Elements['showing'] := TJSONBoolean.Create(Node.Showing);
          UIRelease(Root);
          ReleaseEls(Found);
          Exit;
        end;
        if JabFind(HW, NameS, ClassS, CtrlS, HN, HC, HT, MaxR, JabMatches) and
           (Length(JabMatches) > 0) then
        begin
          Nth := AInt('nth', 0);
          if (Nth < 0) or (Nth >= Length(JabMatches)) then
            raise Exception.Create(Format('nth %d out of range (%d matches)',
              [Nth, Length(JabMatches)]));
          JabNode := JabMatches[Nth];
          Result := TJSONObject.Create;
          Result.Elements['ok'] := TJSONBoolean.Create(True);
          Result.Elements['matches'] := TJSONInt64Number.Create(Length(JabMatches));
          Result.Elements['via'] := TJSONString.Create('jab');
          Result.Elements['element'] := JabNodeToResult(JabNode);
          Result.Elements['click_point'] := PointObj(
            JabNode.X + JabNode.W div 2, JabNode.Y + JabNode.H div 2);
          Result.Elements['index'] := TJSONInt64Number.Create(JabNode.Index);
          Result.Elements['path'] := TJSONString.Create(JabNode.Path);
          Result.Elements['actionable'] :=
            TJSONBoolean.Create(IsActionableRole(JabNode.Role));
          Result.Elements['text'] := TJSONString.Create(JabNode.Text);
          UIRelease(Root);
          ReleaseEls(Found);
          Exit;
        end;
      end;
    end;
    UIRelease(Root);
    ReleaseEls(Found);
    raise Exception.Create('no element matched the given criteria');
  end;

  if NearXFound and NearYFound then
  begin
    for I := 1 to Count - 1 do
    begin
      TmpEl := Found[I];
      J := I - 1;
      while J >= 0 do
      begin
        RectOfEl(Found[J], BX, BY, BWd, BHt);
        DX := (BX + BWd div 2) - NearX;
        DY := (BY + BHt div 2) - NearY;
        D1 := DX * DX + DY * DY;
        RectOfEl(TmpEl, BX, BY, BWd, BHt);
        DX2 := (BX + BWd div 2) - NearX;
        DY2 := (BY + BHt div 2) - NearY;
        D2 := DX2 * DX2 + DY2 * DY2;
        if D1 <= D2 then Break;
        Found[J + 1] := Found[J];
        Dec(J);
      end;
      Found[J + 1] := TmpEl;
    end;
  end;

  Nth := AInt('nth', 0);
  if (Nth < 0) or (Nth >= Count) then
  begin
    ReleaseEls(Found);
    if Root <> nil then UIRelease(Root);
    raise Exception.Create(Format('nth %d out of range (%d matches)', [Nth, Count]));
  end;
  El := Found[Nth];
  for I := 0 to Count - 1 do
    if I <> Nth then UIRelease(Found[I]);
  RectOfEl(El, BX, BY, BWd, BHt);
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['matches'] := TJSONInt64Number.Create(Count);
  Result.Elements['element'] := DescribeEl(El, BX, BY, BWd, BHt);
  Result.Elements['click_point'] := PointObj(BX + BWd div 2, BY + BHt div 2);
  UIRelease(El);
  UIRelease(Root);
end;

function PointObj(X, Y: Integer): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['x'] := TJSONInt64Number.Create(X);
  Result.Elements['y'] := TJSONInt64Number.Create(Y);
end;

function JabNodeToResult(const Node: TJabNode): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['name'] := TJSONString.Create(Node.Name);
  Result.Elements['class_name'] := TJSONString.Create(Node.Role);
  Result.Elements['control_type'] :=
    TJSONString.Create(JabControlType(Node.Role));
  Result.Elements['description'] := TJSONString.Create(Node.Description);
  Result.Elements['bounds'] := BoundsObj(Node.X, Node.Y, Node.W, Node.H);
end;

function ToolInvoke: TJSONObject;
var
  AwtIdxFound, JabIdxFound: Boolean;
  AwtIdx, JabIdx: Int64;
  HW: Int64;
  Pid: Integer;
  AwtNodes: TAwtNodeArray;
  AwtErr: String;
  Node: TAwtNode;
  El: Pointer;
  Pattern: Pointer;
  ViaStr: String;
  X, Y, Wd, Ht: Integer;
  JabName, JabClass: String;
  HasJN, HasJC: Boolean;
  ElInfo: TJSONObject;
begin
  RequireConfirm('invoke');
  AwtIdx := AIntOrNil('awt_index', AwtIdxFound);
  if AwtIdxFound then
  begin
    ResolveHwnd(HW);
    Pid := PidOfWindow(HW);
    if not AwtReadTree(HW, Pid, AwtNodes, AwtErr) then
      raise Exception.Create(Format('awt_index %d out of range (0 AWT nodes; %s)',
        [AwtIdx, IfThenStr(AwtErr <> '', AwtErr, 're-run get_window_state')]));
    if (AwtIdx < 0) or (AwtIdx >= Length(AwtNodes)) then
      raise Exception.Create(Format('awt_index %d out of range (%d AWT nodes; %s)',
        [AwtIdx, Length(AwtNodes),
         IfThenStr(AwtErr <> '', AwtErr, 're-run get_window_state')]));
    Node := AwtNodes[AwtIdx];
    if not AwtInvoke(HW, Pid, Node, AwtErr) then
      raise Exception.Create(IfThenStr(AwtErr <> '', AwtErr, 'AWT invoke failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    ElInfo := TJSONObject.Create;
    ElInfo.Elements['name'] := TJSONString.Create(AwtNodeDisplayName(Node));
    ElInfo.Elements['class_name'] := TJSONString.Create(Node.ClassName);
    ElInfo.Elements['control_type'] := TJSONString.Create(AwtNodeControlType(Node));
    Result.Elements['element'] := ElInfo;
    Exit;
  end;

  JabIdx := AIntOrNil('jab_index', JabIdxFound);
  if JabIdxFound then
  begin
    ResolveHwnd(HW);
    if IsJavaWindow(HW) then
    begin
      if JabInvokeByIndex(HW, Integer(JabIdx)) then
      begin
        Result := TJSONObject.Create;
        Result.Elements['ok'] := TJSONBoolean.Create(True);
        Result.Elements['via'] := TJSONString.Create('jab');
        ElInfo := TJSONObject.Create;
        ElInfo.Elements['name'] := TJSONString.Create(AStr('name', ''));
        Result.Elements['element'] := ElInfo;
        Exit;
      end;
      raise Exception.Create(JabDescribeFailure(HW));
    end;
  end;

  ResolveElementEl(El);
  StealFgEl(El);
  HW := ElNativeHandle(El);
  if (HW <> 0) and IsJavaWindow(HW) and JabIsAvailable(HW) then
  begin
    JabName := AStrOrNil('name', HasJN);
    JabClass := AStrOrNil('class_name', HasJC);
    if JabIdxFound then
    begin
      if JabInvokeByIndex(HW, Integer(JabIdx)) then
      begin
        Result := TJSONObject.Create;
        Result.Elements['ok'] := TJSONBoolean.Create(True);
        Result.Elements['via'] := TJSONString.Create('jab');
        ElInfo := TJSONObject.Create;
        ElInfo.Elements['name'] := TJSONString.Create(IfThenStr(HasJN, JabName, ''));
        ElInfo.Elements['class_name'] := TJSONString.Create(IfThenStr(HasJC, JabClass, ''));
        ElInfo.Elements['control_type'] := TJSONString.Create('Button');
        Result.Elements['element'] := ElInfo;
        UIRelease(El);
        Exit;
      end;
    end
    else if JabInvoke(HW, JabName, JabClass, HasJN, HasJC) then
    begin
      Result := TJSONObject.Create;
      Result.Elements['ok'] := TJSONBoolean.Create(True);
      Result.Elements['via'] := TJSONString.Create('jab');
      ElInfo := TJSONObject.Create;
      ElInfo.Elements['name'] := TJSONString.Create(IfThenStr(HasJN, JabName, ''));
      ElInfo.Elements['class_name'] := TJSONString.Create(IfThenStr(HasJC, JabClass, ''));
      ElInfo.Elements['control_type'] := TJSONString.Create('Button');
      Result.Elements['element'] := ElInfo;
      UIRelease(El);
      Exit;
    end;
    if not JabTargetAlive(HW) then
    begin
      UIRelease(El);
      raise Exception.Create(JabDescribeFailure(HW));
    end;
  end;

  ViaStr := 'invoke';
  Pattern := ElCurrentPattern(El, UIA_PATTERN_INVOKE);
  if (Pattern <> nil) and PatternInvoke(Pattern) then
  begin
    UIRelease(Pattern);
  end
  else
  begin
    if Pattern <> nil then UIRelease(Pattern);
    if not RectOfEl(El, X, Y, Wd, Ht) or (Wd < 1) or (Ht < 1) then
    begin
      Result := nil;
      UIRelease(El);
      raise Exception.Create('the element exposes no InvokePattern and has no on-screen rect');
    end;
    MouseClickAt(X + Wd div 2, Y + Ht div 2, 'left', False);
    ViaStr := 'mouse';
  end;
  RectOfEl(El, X, Y, Wd, Ht);
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['via'] := TJSONString.Create(ViaStr);
  Result.Elements['element'] := DescribeEl(El, X, Y, Wd, Ht);
  UIRelease(El);
end;

function ToolSetValue: TJSONObject;
var
  ValFound: Boolean;
  Value: String;
  AwtIdxFound, JabIdxFound: Boolean;
  AwtIdx, JabIdx: Int64;
  HW: Int64;
  Pid: Integer;
  AwtNodes: TAwtNodeArray;
  AwtErr: String;
  Node: TAwtNode;
  El: Pointer;
  Pattern: Pointer;
  CtrlType: String;
begin
  RequireConfirm('set_value');
  Value := AStrOrNil('value', ValFound);
  if not ValFound then
    raise Exception.Create('set_value requires ''value''');

  AwtIdx := AIntOrNil('awt_index', AwtIdxFound);
  if AwtIdxFound then
  begin
    ResolveHwnd(HW);
    Pid := PidOfWindow(HW);
    if not AwtReadTree(HW, Pid, AwtNodes, AwtErr) then
      raise Exception.Create(Format('awt_index %d out of range (0 AWT nodes; %s)',
        [AwtIdx, IfThenStr(AwtErr <> '', AwtErr, 're-run get_window_state')]));
    if (AwtIdx < 0) or (AwtIdx >= Length(AwtNodes)) then
      raise Exception.Create(Format('awt_index %d out of range (%d AWT nodes; %s)',
        [AwtIdx, Length(AwtNodes),
         IfThenStr(AwtErr <> '', AwtErr, 're-run get_window_state')]));
    Node := AwtNodes[AwtIdx];
    if not AwtSetText(HW, Pid, Node, Value, AwtErr) then
      raise Exception.Create(IfThenStr(AwtErr <> '', AwtErr, 'AWT set_text failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['chars'] :=
      TJSONInt64Number.Create(Utf16Len(Value));
    Exit;
  end;

  JabIdx := AIntOrNil('jab_index', JabIdxFound);
  if JabIdxFound then
  begin
    ResolveHwnd(HW);
    if IsJavaWindow(HW) then
    begin
      if JabSetTextByIndex(HW, Integer(JabIdx), Value) then
      begin
        Result := TJSONObject.Create;
        Result.Elements['ok'] := TJSONBoolean.Create(True);
        Result.Elements['via'] := TJSONString.Create('jab');
        Result.Elements['chars'] :=
          TJSONInt64Number.Create(Utf16Len(Value));
        Exit;
      end;
      raise Exception.Create(JabDescribeFailure(HW));
    end;
  end;

  ResolveElementEl(El);
  Pattern := ElCurrentPattern(El, UIA_PATTERN_VALUE);
  if Pattern <> nil then
  begin
    CtrlType := ElControlTypeName(El);
    if PatternValueSet(Pattern, Value) then
    begin
      UIRelease(Pattern);
      UIRelease(El);
      Result := TJSONObject.Create;
      Result.Elements['ok'] := TJSONBoolean.Create(True);
      if CtrlType = 'Edit' then
        Result.Elements['via'] := TJSONString.Create('textbox')
      else
        Result.Elements['via'] := TJSONString.Create('value-pattern');
      Result.Elements['chars'] :=
        TJSONInt64Number.Create(Utf16Len(Value));
      Exit;
    end;
    UIRelease(Pattern);
  end;

  HW := ElNativeHandle(El);
  if HW <> 0 then
  begin
    if JabIdxFound then
    begin
      if JabSetTextByIndex(HW, Integer(JabIdx), Value) then
      begin
        UIRelease(El);
        Result := TJSONObject.Create;
        Result.Elements['ok'] := TJSONBoolean.Create(True);
        Result.Elements['via'] := TJSONString.Create('jab');
        Result.Elements['chars'] :=
          TJSONInt64Number.Create(Utf16Len(Value));
        Exit;
      end;
    end
    else if JabSetText(HW, AStr('name', ''), AStr('class_name', ''), Value,
       JHas(GArgs, 'name'), JHas(GArgs, 'class_name')) then
    begin
      UIRelease(El);
      Result := TJSONObject.Create;
      Result.Elements['ok'] := TJSONBoolean.Create(True);
      Result.Elements['via'] := TJSONString.Create('jab');
      Result.Elements['chars'] :=
        TJSONInt64Number.Create(Utf16Len(Value));
      Exit;
    end;
  end;
  UIRelease(El);
  raise Exception.Create('the element does not accept a value (no TextBox or ValuePattern)');
end;

function ToolWaitFor: TJSONObject;
var
  NameS, AutoId, ClassS, CtrlS: String;
  HN, HA, HC, HT: Boolean;
  TimeoutMs, PollMs: Integer;
  WantGone: Boolean;
  Root: Pointer;
  Found: TElArray;
  Count: Integer;
  Deadline, NowTick: Int64;
  Present: Boolean;
  El: Pointer;
  BX, BY, BWd, BHt: Integer;
begin
  NameS := AStrOrNil('name', HN);
  AutoId := AStrOrNil('automation_id', HA);
  ClassS := AStrOrNil('class_name', HC);
  CtrlS := AStrOrNil('control_type', HT);
  if (not HN) and (not HA) and (not HC) and (not HT) then
    raise Exception.Create('wait_for needs at least one of name, automation_id, class_name, control_type');
  TimeoutMs := Integer(AInt('timeout_ms', 15000));
  if TimeoutMs < 200 then TimeoutMs := 200;
  if TimeoutMs > 120000 then TimeoutMs := 120000;
  PollMs := Integer(AInt('poll_ms', 250));
  if PollMs < 50 then PollMs := 50;
  if PollMs > 5000 then PollMs := 5000;
  WantGone := ABool('until_gone');
  if ABool('whole_desktop') then
    Root := UIARootElement
  else
    ResolveWindowEl(Root);
  Deadline := Int64(GetTickCount64) + TimeoutMs;
  try
    while Int64(GetTickCount64) < Deadline do
    begin
      if (GCtx <> nil) and (GCtx.IsCancelled or GCtx.IsTimedOut) then
        raise Exception.Create('cancelled');
      Count := FindAllEls(Root, NameS, AutoId, ClassS, CtrlS, HN, HA, HC, HT, 1, Found);
      Present := Count > 0;
      if Present <> WantGone then
      begin
        Result := TJSONObject.Create;
        Result.Elements['ok'] := TJSONBoolean.Create(True);
        Result.Elements['present'] := TJSONBoolean.Create(Present);
        Result.Elements['waited_ms'] :=
          TJSONInt64Number.Create(TimeoutMs - Integer(Deadline - Int64(GetTickCount64)));
        if Present then
        begin
          El := Found[0];
          RectOfEl(El, BX, BY, BWd, BHt);
          Result.Elements['element'] := DescribeEl(El, BX, BY, BWd, BHt);
          UIRelease(El);
        end;
        ReleaseEls(Found);
        Exit;
      end;
      ReleaseEls(Found);
      if GCtx <> nil then GCtx.WaitCancelled(Cardinal(PollMs)) else Sleep(PollMs);
    end;
  finally
    UIRelease(Root);
  end;
  raise Exception.Create(IfThenStr(WantGone,
    Format('the element was still present after %dms', [TimeoutMs]),
    Format('the element did not appear within %dms', [TimeoutMs])));
end;

function ToolJabWaitFor: TJSONObject;
var
  HW: Int64;
  NameS: String;
  HasName: Boolean;
  TimeoutMs, PollMs: Integer;
  WantGone: Boolean;
  Deadline: Int64;
  Nodes: TJabNodeArray;
  HitIdx: Integer;
  I: Integer;
  AwtNodes: TAwtNodeArray;
  AwtErr: String;
  Present: Boolean;
  ElObj: TJSONObject;
  Waited: Integer;
  LastAwtProbeTick: Int64;
begin
  ResolveHwnd(HW);
  NameS := AStrOrNil('name', HasName);
  TimeoutMs := Integer(AInt('timeout_ms', 15000));
  if TimeoutMs < 200 then TimeoutMs := 200;
  if TimeoutMs > 120000 then TimeoutMs := 120000;
  PollMs := Integer(AInt('poll_ms', 400));
  if PollMs < 100 then PollMs := 100;
  if PollMs > 5000 then PollMs := 5000;
  WantGone := ABool('until_gone');
  Deadline := Int64(GetTickCount64) + TimeoutMs;
  LastAwtProbeTick := 0;
  while True do
  begin
    HitIdx := -1;
    SetLength(Nodes, 0);
    if JabTargetAlive(HW) then
      JabReadTree(HW, 8, 400, 2000, Nodes);
    for I := 0 to High(Nodes) do
    begin
      if ((not HasName) or ContainsCI(Nodes[I].Name, NameS)) and
         (Nodes[I].W > 0) and (Nodes[I].H > 0) then
      begin
        HitIdx := I;
        Break;
      end;
    end;
    Present := HitIdx >= 0;
    // AWT probe when JAB missed (only when a name was given, as in C#),
    // throttled: each probe spawns an attach process, so at most one
    // every 2 s instead of every poll tick.
    if (not Present) and HasName and
       (Int64(GetTickCount64) - LastAwtProbeTick >= 2000) then
    begin
      LastAwtProbeTick := Int64(GetTickCount64);
      try
        if AwtFind(HW, PidOfWindow(HW), NameS, '', '', True, False, False,
            1, False, 0, 0, AwtNodes) and (Length(AwtNodes) > 0) then
        begin
          // first-node-with-size check happens via Present below using AwtNodes
          for I := 0 to High(AwtNodes) do
            if (AwtNodes[I].Width > 0) and (AwtNodes[I].Height > 0) then
            begin
              Present := True;
              HitIdx := -2; // marker: AWT hit at index I
              // store index in a separate pass below via loop var reuse:
              // we re-find it by keeping I in HitIdx encoded:
              HitIdx := -1000 - I;
              Break;
            end;
        end;
      except
      end;
    end;
    if Present <> WantGone then
    begin
      Waited := TimeoutMs - Integer(Deadline - Int64(GetTickCount64));
      Result := TJSONObject.Create;
      Result.Elements['ok'] := TJSONBoolean.Create(True);
      Result.Elements['present'] := TJSONBoolean.Create(Present);
      Result.Elements['waited_ms'] := TJSONInt64Number.Create(Waited);
      if HitIdx >= 0 then
      begin
        ElObj := TJSONObject.Create;
        ElObj.Elements['name'] := TJSONString.Create(Nodes[HitIdx].Name);
        ElObj.Elements['role'] := TJSONString.Create(Nodes[HitIdx].Role);
        ElObj.Elements['index'] := TJSONInt64Number.Create(Nodes[HitIdx].Index);
        ElObj.Elements['path'] := TJSONString.Create(Nodes[HitIdx].Path);
        ElObj.Elements['via'] := TJSONString.Create('jab');
        ElObj.Elements['bounds'] := BoundsObj(Nodes[HitIdx].X, Nodes[HitIdx].Y,
          Nodes[HitIdx].W, Nodes[HitIdx].H);
        Result.Elements['element'] := ElObj;
      end
      else if HitIdx <= -1000 then
      begin
        I := -1000 - HitIdx;
        ElObj := TJSONObject.Create;
        ElObj.Elements['name'] :=
          TJSONString.Create(AwtNodeDisplayName(AwtNodes[I]));
        ElObj.Elements['role'] := TJSONString.Create(AwtNodes[I].AccRole);
        ElObj.Elements['index'] :=
          TJSONInt64Number.Create(AwtNodes[I].Index);
        ElObj.Elements['awt_index'] :=
          TJSONInt64Number.Create(AwtNodes[I].Index);
        ElObj.Elements['path'] := TJSONString.Create(AwtNodes[I].Path);
        ElObj.Elements['via'] := TJSONString.Create('awt');
        ElObj.Elements['bounds'] := BoundsObj(AwtNodes[I].X, AwtNodes[I].Y,
          AwtNodes[I].Width, AwtNodes[I].Height);
        Result.Elements['element'] := ElObj;
      end
      else
        Result.Elements['element'] := TJSONNull.Create;
      Exit;
    end;
    if Int64(GetTickCount64) >= Deadline then
      raise ECuaError.Create('timeout',
        'the element ' + IfThenStr(WantGone, 'is still there', 'did not appear') +
        ' after ' + IntToStr(TimeoutMs) + ' ms',
        'raise timeout_ms, or check that the application is in the expected state');
    Sleep(Min(PollMs, Max(50, Integer(Deadline - Int64(GetTickCount64)))));
  end;
end;

{ --- table_read --- }

function ToolTableRead: TJSONObject;
var
  MaxRows, MaxCells: Integer;
  Root: Pointer;
  Pattern: Pointer;
  RowCount, ColCount, R, C, I, J: Integer;
  RowsArr: TJSONArray;
  RowArr: TJSONArray;
  El: Pointer;
  Truncated: Boolean;
  HW: Int64;
  Table: TAwtTable;
  AwtNode: TAwtNode;
  ErrText: String;
  ColsArr: TJSONArray;
  Found: TElArray;
  Count: Integer;
  Kid, Next: Pointer;
  Walker: Pointer;
  Cells: TStringList;
  CellEl: Pointer;
begin
  MaxRows := Integer(AInt('max_rows', 200));
  if MaxRows < 1 then MaxRows := 1;
  if MaxRows > 5000 then MaxRows := 5000;
  MaxCells := Integer(AInt('max_cells', 5000));
  if MaxCells < 1 then MaxCells := 1;
  if MaxCells > 50000 then MaxCells := 50000;
  try
    ResolveElementEl(Root);
  except
    ResolveWindowEl(Root);
  end;

  Pattern := ElCurrentPattern(Root, UIA_PATTERN_GRID);
  if Pattern <> nil then
  begin
    GridRowCount(Pattern, RowCount);
    GridColumnCount(Pattern, ColCount);
    RowsArr := TJSONArray.Create;
    R := 0;
    while (R < Min(RowCount, MaxRows)) and
          (RowsArr.Count * Max(1, ColCount) < MaxCells) do
    begin
      RowArr := TJSONArray.Create;
      for C := 0 to ColCount - 1 do
      begin
        if RowsArr.Count * Max(1, ColCount) + RowArr.Count >= MaxCells then Break;
        El := GridGetItem(Pattern, R, C);
        if El <> nil then
        begin
          RowArr.Add(TJSONString.Create(ElName(El)));
          UIRelease(El);
        end
        else
          RowArr.Add(TJSONString.Create(''));
      end;
      RowsArr.Add(RowArr);
      Inc(R);
    end;
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('grid-pattern');
    Result.Elements['row_count'] := TJSONInt64Number.Create(RowCount);
    Result.Elements['column_count'] := TJSONInt64Number.Create(ColCount);
    Result.Elements['returned_rows'] := TJSONInt64Number.Create(RowsArr.Count);
    Result.Elements['truncated'] := TJSONBoolean.Create(RowCount > MaxRows);
    Result.Elements['rows'] := RowsArr;
    UIRelease(Pattern);
    UIRelease(Root);
    Exit;
  end;

  // row-children fallback: descendants with DataItem/ListItem control types
  Count := FindAllEls(Root, '', '', '', 'DataItem', False, False, False, True,
    MaxRows, Found);
  // merge is not needed again here; ListItem handled by second query below if empty
  if Count = 0 then
  begin
    ReleaseEls(Found);
    Count := FindAllEls(Root, '', '', '', 'ListItem', False, False, False, True,
      MaxRows, Found);
  end;
  if Count > 0 then
  begin
    RowsArr := TJSONArray.Create;
    Walker := UIAControlViewWalker;
    for I := 0 to Count - 1 do
    begin
      RowArr := TJSONArray.Create;
      Cells := TStringList.Create;
      Kid := WalkerFirstChild(Walker, Found[I]);
      while Kid <> nil do
      begin
        Next := WalkerNextSibling(Walker, Kid);
        if ElControlTypeName(Kid) <> 'ScrollBar' then
          Cells.Add(ElName(Kid));
        UIRelease(Kid);
        Kid := Next;
      end;
      if Cells.Count = 0 then Cells.Add(ElName(Found[I]));
      for J := 0 to Cells.Count - 1 do
        RowArr.Add(TJSONString.Create(Cells[J]));
      Cells.Free;
      RowsArr.Add(RowArr);
    end;
    if Walker <> nil then UIRelease(Walker);
    ReleaseEls(Found);
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('row-children');
    Result.Elements['row_count'] := TJSONInt64Number.Create(Count);
    Result.Elements['returned_rows'] := TJSONInt64Number.Create(RowsArr.Count);
    Result.Elements['truncated'] := TJSONBoolean.Create(Count >= MaxRows);
    Result.Elements['rows'] := RowsArr;
    UIRelease(Root);
    Exit;
  end;
  ReleaseEls(Found);

  HW := ElNativeHandle(Root);
  if (HW <> 0) and IsJavaWindowEl(Root) then
  begin
    if AwtFindFirstTable(HW, ElProcessId(Root), AwtNode) then
    begin
      if AwtReadTable(HW, ElProcessId(Root), AwtNode, MaxRows, Table, ErrText) then
      begin
        RowsArr := TJSONArray.Create;
        ColsArr := TJSONArray.Create;
        for I := 0 to Table.Columns.Count - 1 do
          ColsArr.Add(TJSONString.Create(Table.Columns[I]));
        for I := 0 to Table.Rows.Count - 1 do
        begin
          if RowsArr.Count * Max(1, Table.Columns.Count) >= MaxCells then Break;
          RowArr := TJSONArray.Create;
          for J := 0 to TStringList(Table.Rows[I]).Count - 1 do
          begin
            if RowArr.Count >= MaxCells then Break;
            RowArr.Add(TJSONString.Create(TStringList(Table.Rows[I])[J]));
          end;
          RowsArr.Add(RowArr);
        end;
        Result := TJSONObject.Create;
        Result.Elements['ok'] := TJSONBoolean.Create(True);
        Result.Elements['via'] := TJSONString.Create('awt-table');
        Result.Elements['columns'] := ColsArr;
        Result.Elements['row_count'] := TJSONInt64Number.Create(Table.RowCount);
        Result.Elements['returned_rows'] := TJSONInt64Number.Create(RowsArr.Count);
        Result.Elements['truncated'] := TJSONBoolean.Create(
          Table.Truncated or (RowsArr.Count < Table.Rows.Count));
        Result.Elements['rows'] := RowsArr;
        Table.Free;
        UIRelease(Root);
        Exit;
      end;
    end;
  end;
  UIRelease(Root);
  raise Exception.Create('the element exposes neither a GridPattern nor row-like children; try get_window_state');
end;

{ --- clipboard tools --- }

function PixFromImageBytes(const Bytes: RawByteString): TPixBuf;
begin
  Result := uShot.PixFromImageBytes(Bytes);
end;

function PixFromDib(const Data: RawByteString): TPixBuf;
var
  Wd, Ht, BitCount, Compression: Integer;
  TopDown: Boolean;
  HdrSize: Integer;
  RowStride: Integer;
  X, Y: Integer;
  SrcRow: Integer;
  SrcOfs, DstOfs: Integer;
  Bpp: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  if Length(Data) < 40 then Exit;
  HdrSize := PInteger(@Data[1])^;
  Wd := PInteger(@Data[5])^;
  Ht := PInteger(@Data[9])^;
  BitCount := PWord(@Data[15])^;
  Compression := PInteger(@Data[17])^;
  if Compression <> 0 then Exit;
  TopDown := Ht < 0;
  if Ht < 0 then Ht := -Ht;
  if (Wd <= 0) or (Ht <= 0) then Exit;
  Result.W := Wd;
  Result.H := Ht;
  SetLength(Result.RGB, Wd * Ht * 3);
  Bpp := BitCount div 8;
  if Bpp < 3 then Exit;
  RowStride := ((Wd * Bpp + 3) div 4) * 4;
  for Y := 0 to Ht - 1 do
  begin
    if TopDown then SrcRow := Y else SrcRow := Ht - 1 - Y;
    SrcOfs := HdrSize + SrcRow * RowStride + 1;
    DstOfs := Y * Wd * 3 + 1;
    for X := 0 to Wd - 1 do
    begin
      if SrcOfs + 2 > Length(Data) then Break;
      Result.RGB[DstOfs] := Data[SrcOfs + 2];
      Result.RGB[DstOfs + 1] := Data[SrcOfs + 1];
      Result.RGB[DstOfs + 2] := Data[SrcOfs];
      Inc(SrcOfs, Bpp);
      Inc(DstOfs, 3);
    end;
  end;
end;

function PixToDibBytes(const Pix: TPixBuf): RawByteString;
var
  Bmp: RawByteString;
begin
  Bmp := PixToBmp(Pix);
  Result := Copy(Bmp, 15, MaxInt); // strip 14-byte file header
end;

function ToolClipboardSet: TJSONObject;
var
  Txt: String;
  Attempt: Integer;
  Done: Boolean;
begin
  RequireConfirm('clipboard_set');
  Txt := AStr('text', '');
  if not JHas(GArgs, 'text') then
    raise Exception.Create('clipboard_set requires ''text''');
  Done := False;
  for Attempt := 1 to 5 do
  begin
    if ClipboardSetText(Txt) then
    begin
      Done := True;
      Break;
    end;
    Sleep(120);
  end;
  if not Done then
    raise Exception.Create('the clipboard is busy');
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['chars'] :=
    TJSONInt64Number.Create(Utf16Len(Txt));
end;

function ToolClipboardGet: TJSONObject;
var
  Txt: String;
  HasImg: Boolean;
  ImgB64: String;
  Data: RawByteString;
  Pix: TPixBuf;
  PngBytes: RawByteString;
begin
  Txt := ClipboardGetText;
  HasImg := ClipboardHasFormat(CF_DIB);
  ImgB64 := '';
  if HasImg and ABool('include_image') then
  begin
    if ClipboardGetBlock(CF_DIB, Data) then
    begin
      Pix := PixFromDib(Data);
      if Pix.W > 0 then
      begin
        PngBytes := EncodePix(Pix, 'png', 80);
        ImgB64 := B64Encode(PngBytes);
      end;
    end;
  end;
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['has_text'] := TJSONBoolean.Create(Txt <> '');
  Result.Elements['chars'] := TJSONInt64Number.Create(Utf16Len(Txt));
  Result.Elements['has_image'] := TJSONBoolean.Create(HasImg);
  Result.Elements['image_base64'] := TJSONString.Create(ImgB64);
  Result.Elements['image_chars'] :=
    TJSONInt64Number.Create(Length(ImgB64));
  Result.Elements['text'] := TJSONString.Create(Txt);
end;

function ToolClipboardSetImage: TJSONObject;
var
  B64S: String;
  FoundB: Boolean;
  Bytes: RawByteString;
  Pix: TPixBuf;
begin
  RequireConfirm('clipboard_set_image');
  B64S := AStrOrNil('image_base64', FoundB);
  if not FoundB then
    raise ECuaError.Create('invalid_args', 'clipboard_set_image requires image_base64', '');
  if not ValidB64Check(B64S) then
    raise ECuaError.Create('invalid_args',
      'image_base64 is not base64: invalid base64 payload', '');
  Bytes := B64Decode(B64S);
  try
    Pix := PixFromImageBytes(Bytes);
  except
    on E: Exception do
      raise ECuaError.Create('internal',
        'the image could not be put in the clipboard: ' + E.Message, '');
  end;
  if Pix.W <= 0 then
    raise ECuaError.Create('internal',
      'the image could not be put in the clipboard: empty image', '');
  if not ClipboardSetBlock(CF_DIB, PixToDibBytes(Pix)) then
    raise ECuaError.Create('internal',
      'the image could not be put in the clipboard: clipboard busy', '');
  AddStep('clipboard image (' + IntToStr(Length(Bytes)) + ' bytes)');
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['bytes'] := TJSONInt64Number.Create(Length(Bytes));
end;

function ValidB64Check(const S: String): Boolean;
var
  I: Integer;
  C: Char;
  Pad: Integer;
begin
  Result := False;
  if Length(S) mod 4 <> 0 then Exit;
  Pad := 0;
  for I := Length(S) downto 1 do
  begin
    if S[I] = '=' then Inc(Pad) else Break;
  end;
  if Pad > 2 then Exit;
  for I := 1 to Length(S) - Pad do
  begin
    C := S[I];
    if not (C in ['A'..'Z', 'a'..'z', '0'..'9', '+', '/']) then Exit;
  end;
  Result := True;
end;

function ToolClipboardSetFiles: TJSONObject;
var
  Paths: TStringList;
  I: Integer;
  Arr: TJSONArray;
begin
  RequireConfirm('clipboard_set_files');
  Paths := JS_StrList(GArgs, 'paths');
  try
    if Paths.Count = 0 then
      raise ECuaError.Create('invalid_args',
        'clipboard_set_files requires paths', '');
    for I := 0 to Paths.Count - 1 do
      if not FileExists(Paths[I]) then
        raise ECuaError.Create('invalid_args',
          'the file does not exist: ' + Paths[I], '');
    if not ClipboardSetFiles(Paths) then
      raise ECuaError.Create('internal',
        'the files could not be put in the clipboard: clipboard busy', '');
    AddStep('clipboard files (' + IntToStr(Paths.Count) + ')');
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Arr := TJSONArray.Create;
    for I := 0 to Paths.Count - 1 do Arr.Add(TJSONString.Create(Paths[I]));
    Result.Elements['files'] := Arr;
  finally
    Paths.Free;
  end;
end;

{ --- window / hotkey / drag / element screenshot / read_value --- }

function ToolWindowControl: TJSONObject;
var
  Action: String;
  WidFound: Boolean;
  Wid: Int64;
  Xv, Yv, Wv, Hv: Integer;
begin
  Action := LowerCase(AStr('action', ''));
  if Action = '' then
    raise Exception.Create('window requires ''action'' (close, minimize, maximize, restore, move)');
  RequireConfirm('window');
  Wid := AIntOrNil('window_id', WidFound);
  if not WidFound then
    raise Exception.Create('window requires window_id (from agent_cua_list_windows)');
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['action'] := TJSONString.Create(Action);
  Result.Elements['hwnd'] := TJSONInt64Number.Create(Wid);
  if Action = 'close' then
  begin
    if not K32PostMessageW(HWND(Wid), WM_CLOSE, 0, 0) then
      raise Exception.Create('WM_CLOSE failed for hwnd ' + IntToStr(Wid));
  end
  else if Action = 'minimize' then
    K32ShowWindow(HWND(Wid), SW_MINIMIZE)
  else if Action = 'maximize' then
    K32ShowWindow(HWND(Wid), SW_MAXIMIZE)
  else if Action = 'restore' then
    K32ShowWindow(HWND(Wid), SW_RESTORE)
  else if Action = 'move' then
  begin
    Xv := Integer(AInt('x', 0));
    Yv := Integer(AInt('y', 0));
    if (not JHas(GArgs, 'x')) or (not JHas(GArgs, 'y')) then
      raise Exception.Create('window move requires x and y');
    Wv := Integer(AInt('width', 0));
    Hv := Integer(AInt('height', 0));
    if (Wv <= 0) or (Hv <= 0) then
    begin
      if not WindowRectOf(Wid, Xv, Yv, Wv, Hv) then
        raise Exception.Create('could not read the current bounds of hwnd ' + IntToStr(Wid));
      // WindowRectOf overwrote Xv/Yv with current pos when width/height <=0;
      // re-read requested x/y:
      Xv := Integer(AInt('x', 0));
      Yv := Integer(AInt('y', 0));
      if Integer(AInt('width', 0)) > 0 then Wv := Integer(AInt('width', 0));
      if Integer(AInt('height', 0)) > 0 then Hv := Integer(AInt('height', 0));
    end;
    if not K32MoveWindow(HWND(Wid), Xv, Yv, Wv, Hv, True) then
      raise Exception.Create('MoveWindow failed for hwnd ' + IntToStr(Wid));
    Result.Elements['bounds'] := BoundsObj(Xv, Yv, Wv, Hv);
  end
  else
  begin
    Result.Free;
    raise Exception.Create('unknown window action ''' + Action +
      ''' (close, minimize, maximize, restore, move)');
  end;
end;

function ToolSendHotkey: TJSONObject;
var
  Combo: String;
  Parts: TStringList;
  I: Integer;
  Part, PL: String;
  Mods: array[0..7] of Word;
  ModCount: Integer;
  FinalVK: Word;
  HasFinal: Boolean;
  WinEl: Pointer;
  StepText: String;
  Fnd: Boolean;
begin
  RequireConfirm('send_hotkey');
  Combo := AStrOrNil('keys', Fnd);
  if not Fnd then
    raise Exception.Create('send_hotkey requires ''keys'' (e.g. "ctrl+s")');
  Parts := TStringList.Create;
  try
    SplitPlusComma(Combo, Parts);
    // SplitPlusComma also splits on commas; send_hotkey splits on '+' only,
    // but keys never contain commas in practice.
    if Parts.Count = 0 then
      raise Exception.Create('send_hotkey requires at least one key');
    if JHas(GArgs, 'window_id') or JHas(GArgs, 'pid') then
    begin
      ResolveWindowEl(WinEl);
      StealFgEl(WinEl);
      UIRelease(WinEl);
    end;
    ModCount := 0;
    HasFinal := False;
    FinalVK := 0;
    for I := 0 to Parts.Count - 1 do
    begin
      Part := Trim(Parts[I]);
      PL := LowerCase(Part);
      if (PL = 'ctrl') or (PL = 'control') then
      begin
        if ModCount < 8 then begin Mods[ModCount] := VK_CONTROL; Inc(ModCount); end;
      end
      else if PL = 'shift' then
      begin
        if ModCount < 8 then begin Mods[ModCount] := VK_SHIFT; Inc(ModCount); end;
      end
      else if PL = 'alt' then
      begin
        if ModCount < 8 then begin Mods[ModCount] := VK_MENU; Inc(ModCount); end;
      end
      else if PL = 'win' then
      begin
        if ModCount < 8 then begin Mods[ModCount] := VK_LWIN; Inc(ModCount); end;
      end
      else
      begin
        if VirtualKeyOf(PL, FinalVK) then
          HasFinal := True
        else if Length(Part) = 1 then
        begin
          FinalVK := Word(Ord(UpperCase(Part)[1]));
          HasFinal := True;
        end
        else
          raise Exception.Create('unknown key ''' + Part + ''' in ''' + Combo + '''');
      end;
    end;
    if not HasFinal then
      raise Exception.Create('''' + Combo + ''' has no final key (only modifiers)');
    for I := 0 to ModCount - 1 do KeyDown(Mods[I]);
    KeyDown(FinalVK);
    StepText := '';
    for I := 0 to ModCount - 1 do
    begin
      if I > 0 then StepText := StepText + '+';
      StepText := StepText + VkName(Mods[I]);
    end;
    StepText := StepText + VkName(FinalVK);
    AddStep('hotkey ' + StepText);
    KeyUp(FinalVK);
    for I := ModCount - 1 downto 0 do KeyUp(Mods[I]);
  finally
    Parts.Free;
  end;
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['keys'] := TJSONString.Create(Combo);
end;

procedure ResolveDragPoint(const Prefix: String; out X, Y: Integer);
var
  XF, YF: Boolean;
  XV, YV: Int64;
  NameS, AutoId: String;
  HN, HA: Boolean;
  Root, El: Pointer;
  Found: TElArray;
  Count: Integer;
  RX, RY, RW, RH: Integer;
begin
  XV := AIntOrNil(Prefix + '_x', XF);
  YV := AIntOrNil(Prefix + '_y', YF);
  if XF and YF then
  begin
    X := Integer(XV);
    Y := Integer(YV);
    Exit;
  end;
  NameS := AStrOrNil(Prefix + '_name', HN);
  AutoId := AStrOrNil(Prefix + '_automation_id', HA);
  if (not HN) and (not HA) then
    raise Exception.Create('drag requires ' + Prefix + '_x/' + Prefix + '_y or ' +
      Prefix + '_name/' + Prefix + '_automation_id');
  if ABool('whole_desktop') then
    Root := UIARootElement
  else
    ResolveWindowEl(Root);
  Count := FindAllEls(Root, NameS, AutoId, '', '', HN, HA, False, False, 1, Found);
  if Count = 0 then
  begin
    UIRelease(Root);
    raise Exception.Create('no element matched the ' + Prefix + ' criteria');
  end;
  El := Found[0];
  RectOfEl(El, RX, RY, RW, RH);
  X := RX + RW div 2;
  Y := RY + RH div 2;
  UIRelease(El);
  UIRelease(Root);
end;

function ToolDrag: TJSONObject;
var
  FX, FY, TX, TY: Integer;
  Btn: String;
  WinEl: Pointer;
  FromObj, ToObj: TJSONObject;
begin
  RequireConfirm('drag');
  ResolveDragPoint('from', FX, FY);
  ResolveDragPoint('to', TX, TY);
  Btn := LowerCase(AStr('button', 'left'));
  if JHas(GArgs, 'window_id') or JHas(GArgs, 'pid') then
  begin
    ResolveWindowEl(WinEl);
    StealFgEl(WinEl);
    UIRelease(WinEl);
  end;
  MouseDrag(FX, FY, TX, TY, Btn);
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  FromObj := PointObj(FX, FY);
  ToObj := PointObj(TX, TY);
  Result.Elements['from'] := FromObj;
  Result.Elements['to'] := ToObj;
  Result.Elements['button'] := TJSONString.Create(Btn);
end;

function ToolElementScreenshot: TJSONObject;
var
  El: Pointer;
  X, Y, Wd, Ht: Integer;
  Format: String;
  Path: String;
  Pix: TPixBuf;
  FS: TFileStream;
  Size: Int64;
begin
  ResolveElementEl(El);
  RectOfEl(El, X, Y, Wd, Ht);
  if (Wd < 1) or (Ht < 1) then
  begin
    UIRelease(El);
    raise Exception.Create('the element has no on-screen rect (hidden or scrolled away)');
  end;
  Format := LowerCase(AStr('format', 'png'));
  if Format = 'jpeg' then
    Path := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
      'mrc-cua-elem-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.jpg'
  else
    Path := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
      'mrc-cua-elem-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.png';
  Pix := CaptureRectPix(X, Y, Wd, Ht);
  SavePixFile(Pix, Path, Format, 85);
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Size := FS.Size;
  finally
    FS.Free;
  end;
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['path'] := TJSONString.Create(Path);
  Result.Elements['bytes'] := TJSONInt64Number.Create(Size);
  Result.Elements['format'] := TJSONString.Create(Format);
  Result.Elements['bounds'] := BoundsObj(X, Y, Wd, Ht);
  Result.Elements['name'] := TJSONString.Create(ElName(El));
  Result.Elements['control_type'] := TJSONString.Create(ElControlTypeName(El));
  UIRelease(El);
end;

function ToolReadValue: TJSONObject;
var
  XF, YF: Boolean;
  XV, YV: Int64;
  El: Pointer;
  X, Y, Wd, Ht: Integer;
  PrevText, Txt: String;
  Attempt: Integer;
begin
  RequireConfirm('read_value');
  XV := AIntOrNil('x', XF);
  YV := AIntOrNil('y', YF);
  if (not XF) or (not YF) then
  begin
    ResolveElementEl(El);
    RectOfEl(El, X, Y, Wd, Ht);
    if (Wd < 1) or (Ht < 1) then
    begin
      UIRelease(El);
      raise ECuaError.Create('element_not_found',
        'the element has no on-screen rect', '');
    end;
    StealFgEl(El);
    UIRelease(El);
    X := X + Wd div 2;
    Y := Y + Ht div 2;
  end
  else
  begin
    ResolveWindowEl(El);
    StealFgEl(El);
    UIRelease(El);
    X := Integer(XV);
    Y := Integer(YV);
  end;
  PrevText := ClipboardGetText;
  try
    MouseClickAt(X, Y, 'left', False);
    SendChord([VK_CONTROL, Ord('A')]);
    SendChord([VK_CONTROL, Ord('C')]);
    Txt := '';
    for Attempt := 1 to 12 do
    begin
      Sleep(60);
      Txt := ClipboardGetText;
      if Txt <> '' then Break;
    end;
    AddStep('read value (' + IntToStr(Utf16Len(Txt)) + ' chars)');
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('clipboard');
    Result.Elements['value'] := TJSONString.Create(Txt);
    Result.Elements['chars'] := TJSONInt64Number.Create(Utf16Len(Txt));
    Result.Elements['restored_clipboard'] :=
      TJSONBoolean.Create(PrevText <> '');
  finally
    if PrevText <> '' then ClipboardSetText(PrevText);
  end;
end;

{ --- panel --- }

function CompFromEl(El: TJSONData): TPanelSpec;
var
  Act: TJSONData;
  Kind: String;
begin
  Result.Typ := JS_Str(El, 'type', '');
  if Result.Typ = '' then Result.Typ := 'button';
  Result.Name_ := JS_Str(El, 'name', '');
  Result.Text := JS_Str(El, 'text', '');
  Result.ActionKind := 'none';
  Result.ActionArg := '';
  Act := JGet(El, 'action');
  if Act <> nil then
  begin
    Kind := JS_Str(Act, 'kind', '');
    if Kind <> '' then Result.ActionKind := Kind;
    Result.ActionArg := JS_Str(Act, 'arg', '');
  end;
end;

procedure NodeAt(AwtIdx: Int64; const What: String;
  HW: Int64; Pid: Integer; out Node: TAwtNode);
var
  Nodes: TAwtNodeArray;
  AwtErr: String;
begin
  if not AwtReadTree(HW, Pid, Nodes, AwtErr) then
    raise Exception.Create(Format('%s %d out of range (0 AWT nodes; %s)',
      [What, AwtIdx, IfThenStr(AwtErr <> '', AwtErr, 're-run get_window_state')]));
  if (AwtIdx < 0) or (AwtIdx >= Length(Nodes)) then
    raise Exception.Create(Format('%s %d out of range (%d AWT nodes; %s)',
      [What, AwtIdx, Length(Nodes),
       IfThenStr(AwtErr <> '', AwtErr, 're-run get_window_state')]));
  Node := Nodes[AwtIdx];
end;

function ToolPanel: TJSONObject;
var
  Op: String;
  HW: Int64;
  Pid: Integer;
  ErrText: String;
  FoundOp: Boolean;
  SpecObj: TJSONData;
  Host: String;
  Comps: array of TPanelSpec;
  CompCount: Integer;
  Arr: TJSONArray;
  I: Integer;
  HostOut: String;
  Node: TAwtNode;
  IdxFound: Boolean;
  Idx: Int64;
  NewIndex, ActualW, ActualH: Integer;
  Patches, ClassName, MethodName, MethodDesc, DelegateClass,
    DelegateMethod, BackupPath, Spec: String;
  SnippetSource: String;
  HasSnippet: Boolean;
  Backup: String;
  ProbeRaw: String;
  Applied, Failed: Integer;
begin
  RequireConfirm('panel');
  Op := LowerCase(AStr('operation', 'show'));
  ResolveHwnd(HW);
  Pid := PidOfWindow(HW);

  if Op = 'hide' then
  begin
    if not AwtHidePanel(HW, Pid, ErrText) then
      raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'panel hide failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('hide');
    Exit;
  end;

  if Op = 'show' then
  begin
    Host := 'suministro';
    CompCount := 0;
    SetLength(Comps, 0);
    SpecObj := JGet(GArgs, 'spec');
    if SpecObj <> nil then
    begin
      if JS_Str(SpecObj, 'host', '') <> '' then Host := JS_Str(SpecObj, 'host', '');
      Arr := JArr(SpecObj, 'components');
      if Arr <> nil then
      begin
        SetLength(Comps, Arr.Count);
        for I := 0 to Arr.Count - 1 do Comps[I] := CompFromEl(Arr[I]);
        CompCount := Arr.Count;
      end;
    end;
    if not AwtShowPanel(HW, Pid, Host, Comps, CompCount, HostOut, ErrText) then
      raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'panel show failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('show');
    Result.Elements['host'] := TJSONString.Create(HostOut);
    Exit;
  end;

  if Op = 'add' then
  begin
    Idx := AIntOrNil('parent_awt_index', IdxFound);
    if not IdxFound then
      raise Exception.Create('panel add requires parent_awt_index');
    if JGet(GArgs, 'component') = nil then
      raise Exception.Create('panel add requires component {type,name,text,action{kind,arg}}');
    NodeAt(Idx, 'parent_awt_index', HW, Pid, Node);
    if not AwtAddComponent(HW, Pid, Node, CompFromEl(JGet(GArgs, 'component')),
        NewIndex, ErrText) then
      raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'add component failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('add');
    Result.Elements['index'] := TJSONInt64Number.Create(NewIndex);
    Result.Elements['awt_index'] := TJSONInt64Number.Create(NewIndex);
    Exit;
  end;

  if Op = 'remove' then
  begin
    Idx := AIntOrNil('awt_index', IdxFound);
    if not IdxFound then
      raise Exception.Create('panel remove requires awt_index');
    NodeAt(Idx, 'awt_index', HW, Pid, Node);
    if not AwtRemoveComponent(HW, Pid, Node, ErrText) then
      raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'remove component failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('remove');
    Exit;
  end;

  if Op = 'setprop' then
  begin
    Idx := AIntOrNil('awt_index', IdxFound);
    if not IdxFound then
      raise Exception.Create('panel setProp requires awt_index');
    if AStr('property', '') = '' then
      raise Exception.Create('panel setProp requires property (text|visible|enabled|width|height|size|x|y)');
    NodeAt(Idx, 'awt_index', HW, Pid, Node);
    if not AwtSetProp(HW, Pid, Node, AStr('property', ''), AStr('value', ''),
        ActualW, ActualH, ErrText) then
      raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'setProp failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('setProp');
    Result.Elements['width'] := TJSONInt64Number.Create(ActualW);
    Result.Elements['height'] := TJSONInt64Number.Create(ActualH);
    Exit;
  end;

  if Op = 'hotpatch' then
  begin
    Patches := AStr('patches', '');
    ClassName := AStr('class_name', '');
    MethodName := AStr('method_name', '');
    MethodDesc := AStr('method_desc', '()V');
    if MethodDesc = '' then MethodDesc := '()V';
    DelegateClass := AStr('delegate_class', '');
    DelegateMethod := AStr('delegate_method', '');
    if (Patches = '') and ((ClassName = '') or (MethodName = '') or
       (DelegateClass = '') or (DelegateMethod = '')) then
      raise Exception.Create('hotpatch requires class_name, method_name, ' +
        'delegate_class and delegate_method (or patches)');
    BackupPath := AStr('path', '');
    if BackupPath = '' then
      BackupPath := IncludeTrailingPathDelimiter(
        SysUtils.GetEnvironmentVariable('TEMP')) + 'mrc-hotpatch-backups';
    if Patches <> '' then
      Spec := Patches
    else
      Spec := ClassName + '|' + MethodName + '|' + MethodDesc + '|' +
        DelegateClass + '|' + DelegateMethod;
    SnippetSource := AStrOrNil('snippet_source', HasSnippet);
    if AwtPatchDelegate(Pid, Spec, BackupPath, SnippetSource, HasSnippet,
        Backup, ErrText) then
    begin
      Result := TJSONObject.Create;
      Result.Elements['ok'] := TJSONBoolean.Create(True);
      Result.Elements['via'] := TJSONString.Create('awt');
      Result.Elements['operation'] := TJSONString.Create('hotpatch');
      Result.Elements['class'] := TJSONString.Create(ClassName);
      Result.Elements['method'] := TJSONString.Create(MethodName);
      Result.Elements['backup'] := TJSONString.Create(Backup);
      Exit;
    end;
    raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'hotpatch failed'));
  end;

  if Op = 'probeclass' then
  begin
    if not AwtProbeClass(Pid, IfThenStr(AStr('class_name', '') <> '',
        AStr('class_name', ''), 'McpAwtAgent'), AStr('delegate_class', ''),
        ProbeRaw) then
      ProbeRaw := '';
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('probeClass');
    Result.Elements['raw'] := TJSONString.Create(ProbeRaw);
    Exit;
  end;

  if Op = 'hotpatchrestore' then
  begin
    BackupPath := AStrOrNil('path', FoundOp);
    if not FoundOp then
      raise Exception.Create('hotpatchRestore requires path (the backup path returned by hotpatch)');
    if not AwtPatchRestore(Pid, BackupPath, ErrText) then
      raise Exception.Create(IfThenStr(ErrText <> '', ErrText, 'hotpatch restore failed'));
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(True);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('hotpatchRestore');
    Result.Elements['backup'] := TJSONString.Create(BackupPath);
    Exit;
  end;

  if Op = 'hotpatchreapply' then
  begin
    if not AwtPatchReapply(Pid, Applied, Failed, ErrText) then
    begin
      if (Applied = 0) and (Failed = 0) then
        raise Exception.Create(IfThenStr(ErrText <> '', ErrText,
          'no recorded hotpatches to reapply'));
    end;
    Result := TJSONObject.Create;
    Result.Elements['ok'] := TJSONBoolean.Create(Failed = 0);
    Result.Elements['via'] := TJSONString.Create('awt');
    Result.Elements['operation'] := TJSONString.Create('hotpatchReapply');
    Result.Elements['applied'] := TJSONInt64Number.Create(Applied);
    Result.Elements['failed'] := TJSONInt64Number.Create(Failed);
    Result.Elements['error'] := TJSONString.Create(ErrText);
    Exit;
  end;

  raise Exception.Create('panel requires operation show|hide|add|remove|setProp|hotpatch|hotpatchRestore|hotpatchReapply');
end;

{ ---------------- dispatch + STA thread ---------------- }

function DispatchTool(const Tool: String): TJSONObject;
begin
  if Tool = 'version' then Result := ToolVersion
  else if Tool = 'list_windows' then Result := ToolListWindows
  else if Tool = 'get_window_state' then Result := ToolGetWindowState
  else if Tool = 'click' then Result := ToolClick
  else if Tool = 'type_text' then Result := ToolTypeText
  else if Tool = 'press_key' then Result := ToolPressKey
  else if Tool = 'scroll' then Result := ToolScroll
  else if Tool = 'screenshot' then Result := ToolScreenshot
  else if Tool = 'focus' then Result := ToolFocus
  else if Tool = 'find_element' then Result := ToolFindElement
  else if Tool = 'invoke' then Result := ToolInvoke
  else if Tool = 'set_value' then Result := ToolSetValue
  else if Tool = 'wait_for' then Result := ToolWaitFor
  else if Tool = 'jab_wait_for' then Result := ToolJabWaitFor
  else if Tool = 'table_read' then Result := ToolTableRead
  else if Tool = 'clipboard_set' then Result := ToolClipboardSet
  else if Tool = 'clipboard_get' then Result := ToolClipboardGet
  else if Tool = 'clipboard_set_image' then Result := ToolClipboardSetImage
  else if Tool = 'clipboard_set_files' then Result := ToolClipboardSetFiles
  else if Tool = 'window' then Result := ToolWindowControl
  else if Tool = 'panel' then Result := ToolPanel
  else if Tool = 'send_hotkey' then Result := ToolSendHotkey
  else if Tool = 'drag' then Result := ToolDrag
  else if Tool = 'element_screenshot' then Result := ToolElementScreenshot
  else if Tool = 'read_value' then Result := ToolReadValue
  else
    raise Exception.Create('unknown tool ''' + Tool + '''');
end;

function ErrorMeta(const Code, Msg, Hint: String): TJSONObject;
var
  E: TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(False);
  E := TJSONObject.Create;
  E.Elements['code'] := TJSONString.Create(Code);
  E.Elements['message'] := TJSONString.Create(Msg);
  E.Elements['hint'] := TJSONString.Create(Hint);
  Result.Elements['error'] := E;
end;

function RunToolJob(Params: TJSONData; Ctx: TJobContext): TJobOutcome;
var
  Tool: String;
  FoundTool: Boolean;
  Unwrapped: TJSONData;
  Bag: TJSONData;
  Meta: TJSONObject;
  StepsArr: TJSONArray;
  I: Integer;
  StepsText: String;
begin
  FillChar(Result, SizeOf(Result), 0);
  Tool := JS_StrOrNil(Params, 'tool', FoundTool);
  if (not FoundTool) or (Tool = '') then
  begin
    Result := OutcomeFail('invalid cua params: tool: Required');
    Exit;
  end;
  Bag := JGet(Params, 'args');
  if (Bag <> nil) and (Bag is TJSONObject) then
    Unwrapped := Bag
  else
    Unwrapped := Params;
  GArgs := Unwrapped;
  GCtx := Ctx;
  GSteps := TStringList.Create;
  JabSetDisabled(LowerCase(JS_Str(Unwrapped, 'bridge', '')) = 'off');
  try
    Meta := DispatchTool(Tool);
    if GSteps.Count > 0 then
    begin
      StepsArr := TJSONArray.Create;
      StepsText := '';
      for I := 0 to GSteps.Count - 1 do
      begin
        StepsArr.Add(TJSONString.Create(GSteps[I]));
        if I > 0 then StepsText := StepsText + #10;
        StepsText := StepsText + 'step: ' + GSteps[I];
      end;
      Meta.Elements['steps'] := StepsArr;
      Ctx.Stdout(StepsText + #10);
    end;
    Result := OutcomeOk(Meta);
  except
    on E: ECuaError do
    begin
      Meta := ErrorMeta(E.Code, E.Message, E.Hint);
      if GSteps.Count > 0 then
      begin
        StepsArr := TJSONArray.Create;
        for I := 0 to GSteps.Count - 1 do
          StepsArr.Add(TJSONString.Create(GSteps[I]));
        Meta.Elements['steps'] := StepsArr;
      end;
      Result := OutcomeFail(E.Message, Meta);
    end;
    on E: Exception do
    begin
      Meta := ErrorMeta('internal', E.Message, '');
      if GSteps.Count > 0 then
      begin
        StepsArr := TJSONArray.Create;
        for I := 0 to GSteps.Count - 1 do
          StepsArr.Add(TJSONString.Create(GSteps[I]));
        Meta.Elements['steps'] := StepsArr;
      end;
      Result := OutcomeFail(E.Message, Meta);
    end;
  end;
  JabSetDisabled(False);
  GSteps.Free;
  GSteps := nil;
  GArgs := nil;
  GCtx := nil;
end;

type
  TCuaItem = class
    Params: TJSONData;
    Ctx: TJobContext;
    Done: THandle;
    Outcome: TJobOutcome;
    HasOutcome: Boolean;
    Abandoned: Boolean;
  end;

var
  QueueLock: TRTLCriticalSection;
  QueueEvent: THandle;
  QueueItems: array of TCuaItem;
  QueueCount: Integer;
  CuaThreadStarted: Boolean;

function CoInitializeEx(pvReserved: Pointer; dwCoInit: DWORD): LongInt; stdcall;
  external 'ole32.dll' name 'CoInitializeEx';
procedure CoUninitialize; stdcall;
  external 'ole32.dll' name 'CoUninitialize';

type
  TCuaThread = class(TThread)
    procedure Execute; override;
  end;

procedure DequeueItem(out Item: TCuaItem);
var I: Integer;
begin
  Item := QueueItems[0];
  for I := 1 to QueueCount - 1 do QueueItems[I - 1] := QueueItems[I];
  Dec(QueueCount);
end;

procedure TCuaThread.Execute;
var
  Item: TCuaItem;
  Outc: TJobOutcome;
  HR: LongInt;
begin
  HR := CoInitializeEx(nil, 2);
  try
    while True do
    begin
      WaitForSingleObject(QueueEvent, INFINITE);
      while True do
      begin
        EnterCriticalSection(QueueLock);
        try
          if QueueCount = 0 then Break;
          DequeueItem(Item);
        finally
          LeaveCriticalSection(QueueLock);
        end;
        Outc := RunToolJob(Item.Params, Item.Ctx);
        if Item.Params <> nil then Item.Params.Free;
        EnterCriticalSection(QueueLock);
        try
          if Item.Abandoned then
          begin
            if Outc.Meta <> nil then Outc.Meta.Free;
          end
          else
          begin
            Item.Outcome := Outc;
            Item.HasOutcome := True;
            SetEvent(Item.Done);
          end;
        finally
          LeaveCriticalSection(QueueLock);
        end;
        if Item.Abandoned then
        begin
          CloseHandle(Item.Done);
          Item.Free;
        end;
      end;
    end;
  finally
    CoUninitialize;
  end;
end;

procedure EnsureCuaThread;
begin
  if CuaThreadStarted then Exit;
  CuaThreadStarted := True;
  TCuaThread.Create(False);
end;

procedure CuaJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Item: TCuaItem;
  Res: DWORD;
begin
  EnsureCuaThread;
  Item := TCuaItem.Create;
  Item.Params := Params;
  Item.Ctx := Ctx;
  Item.Done := CreateEvent(nil, True, False, nil);
  FillChar(Item.Outcome, SizeOf(Item.Outcome), 0);
  EnterCriticalSection(QueueLock);
  try
    if QueueCount >= Length(QueueItems) then
      SetLength(QueueItems, Length(QueueItems) + 16);
    QueueItems[QueueCount] := Item;
    Inc(QueueCount);
  finally
    LeaveCriticalSection(QueueLock);
  end;
  SetEvent(QueueEvent);
  while True do
  begin
    Res := WaitForSingleObject(Item.Done, 100);
    if Res = WAIT_OBJECT_0 then Break;
    if Ctx.IsTimedOut or Ctx.IsCancelled then
    begin
      EnterCriticalSection(QueueLock);
      try
        Item.Abandoned := True;
      finally
        LeaveCriticalSection(QueueLock);
      end;
      Outc := OutcomeFail(Format('job timed out after %dms', [Ctx.TimeoutMs]));
      Exit; // worker frees the item + params
    end;
  end;
  Outc := Item.Outcome;
  CloseHandle(Item.Done);
  Item.Free;
end;

initialization
  InitializeCriticalSection(QueueLock);
  QueueEvent := CreateEvent(nil, False, False, nil);
finalization
  DeleteCriticalSection(QueueLock);
end.
