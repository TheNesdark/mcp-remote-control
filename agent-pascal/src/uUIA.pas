{$mode objfpc}{$H+}
{ Raw COM UIAutomation (no FlaUI equivalent in Pascal): vtables and GUIDs
  taken from the UIAutomationClient headers. Must be used from ONE thread
  (the CUA STA thread owns the automation object), like the C# engine. }
unit uUIA;

interface

uses
  SysUtils, Classes, Windows;

type
  TGuidRec = record
    D1: Cardinal;
    D2: Word;
    D3: Word;
    D4: array[0..7] of Byte;
  end;

  TPropValue = record
    Vt: Word;
    IVal: Int64;
    BStr: WideString;
    BoolVal: Boolean;
    Punk: Pointer;
    ArrDbl: array[0..3] of Double;
  end;

function MkGuid(D1: Cardinal; D2, D3: Word;
  B0,B1,B2,B3,B4,B5,B6,B7: Byte): TGuidRec;

{ lifecycle (call from the CUA thread) }
procedure UIAEnsureInit;
procedure UIAFree;

{ automation-level }
function UIAElementFromHandle(WHandle: HWND): Pointer;
function UIARootElement: Pointer;
function UIAControlViewWalker: Pointer;

{ element basics }
procedure UIRelease(P: Pointer);
function UIAddRef(P: Pointer): Cardinal;
function ElSetFocus(El: Pointer): Boolean;
function ElGetProperty(El: Pointer; PropId: Integer;
  out Res: TPropValue): Boolean;
function ElName(El: Pointer): String;
function ElAutomationId(El: Pointer): String;
function ElClassName(El: Pointer): String;
function ElProcessId(El: Pointer): Integer;
function ElControlTypeName(El: Pointer): String;
function ElIsEnabled(El: Pointer): Boolean;
function ElIsOffscreen(El: Pointer): Boolean;
function ElNativeHandle(El: Pointer): Int64;
function ElBounds(El: Pointer; out X, Y, W, H: Integer): Boolean;
function ElCurrentPattern(El: Pointer; PatternId: Integer): Pointer;

{ tree walker }
function WalkerFirstChild(Walker, El: Pointer): Pointer;
function WalkerNextSibling(Walker, El: Pointer): Pointer;
function WalkerParent(Walker, El: Pointer): Pointer;

{ patterns }
function PatternInvoke(Pattern: Pointer): Boolean;
function PatternValueSet(Pattern: Pointer; const S: String): Boolean;
function PatternValueGet(Pattern: Pointer; out S: String): Boolean;
function PatternToggle(Pattern: Pointer): Boolean;
function PatternSelect(Pattern: Pointer): Boolean;
function PatternExpand(Pattern: Pointer): Boolean;
function PatternCollapse(Pattern: Pointer): Boolean;
function GridRowCount(Pattern: Pointer; out N: Integer): Boolean;
function GridColumnCount(Pattern: Pointer; out N: Integer): Boolean;
function GridGetItem(Pattern: Pointer; Row, Col: Integer): Pointer;

const
  UIA_PATTERN_INVOKE = 10000;
  UIA_PATTERN_SELECTIONITEM = 10010;
  UIA_PATTERN_VALUE = 10002;
  UIA_PATTERN_SCROLL = 10004;
  UIA_PATTERN_EXPANDCOLLAPSE = 10005;
  UIA_PATTERN_GRID = 10006;
  UIA_PATTERN_WINDOW = 10009;
  UIA_PATTERN_TOGGLE = 10015;

implementation

uses
  uJx;

const
  IID_IUIAUTOMATION: TGuidRec = (
    D1: $30CBE57D; D2: $D9D0; D3: $452A;
    D4: ($AB, $13, $7A, $C5, $AC, $48, $25, $EE));
  CLSID_CUIAUTOMATION: TGuidRec = (
    D1: $FF48DBA4; D2: $60EF; D3: $4201;
    D4: ($AA, $87, $54, $10, $3E, $EF, $59, $4E));
  CLSID_CUIAUTOMATION8_D1 = $E22AD333;

type
  TVariantRec = record
    vt: Word;
    wR1, wR2, wR3: Word;
    case Integer of
      0: (lVal: Int64);
      1: (iVal: Longint);
      2: (uiVal: Cardinal);
      3: (bVal: WordBool);
      4: (bstrVal: Pointer);
      5: (punkVal: Pointer);
      6: (dblVal: Double);
      7: (parray: Pointer);
  end;

  PFnTable = array[0..127] of Pointer;
  PFnTablePtr = ^PFnTable;
  TFnIUnknown = function(Self: Pointer): Cardinal; stdcall;
  TFnGetProp = function(Self: Pointer; PropId: Integer; PVar: Pointer): LongInt; stdcall;
  TFnGetRect = function(Self: Pointer; out PRect: TRect): LongInt; stdcall;
  TFnGetPattern = function(Self: Pointer; PatternId: Integer; out PPunk: Pointer): LongInt; stdcall;
  TFnFromHandle = function(Self: Pointer; HWnd: HWND; out PEl: Pointer): LongInt; stdcall;
  TFnGetOut = function(Self: Pointer; out POut: Pointer): LongInt; stdcall;
  TFnWalker = function(Self: Pointer; El: Pointer; out POut: Pointer): LongInt; stdcall;
  TFnNoArgs = function(Self: Pointer): LongInt; stdcall;
  TFnSetBStr = function(Self: Pointer; BStr: Pointer): LongInt; stdcall;
  TFnGetBStr = function(Self: Pointer; out PBStr: Pointer): LongInt; stdcall;
  TFnGridItem = function(Self: Pointer; Row, Col: Integer; out PEl: Pointer): LongInt; stdcall;
  TFnGetInt = function(Self: Pointer; out PVal: Integer): LongInt; stdcall;

function CoCreateInstance(clsid: Pointer; unkOuter: Pointer; clsCtx: DWORD;
  iid: Pointer; ppv: POINTER): LongInt; stdcall;
  external 'ole32.dll' name 'CoCreateInstance';
function CoInitializeEx(pvReserved: Pointer; dwCoInit: DWORD): LongInt; stdcall;
  external 'ole32.dll' name 'CoInitializeEx';
procedure CoUninitialize; stdcall;
  external 'ole32.dll' name 'CoUninitialize';
procedure VariantInit(pv: Pointer); stdcall;
  external 'oleaut32.dll' name 'VariantInit';
function VariantClear(pv: Pointer): LongInt; stdcall;
  external 'oleaut32.dll' name 'VariantClear';
function SysAllocString(P: PWideChar): Pointer; stdcall;
  external 'oleaut32.dll' name 'SysAllocString';
procedure SysFreeString(bstr: Pointer); stdcall;
  external 'oleaut32.dll' name 'SysFreeString';
function SysStringLen(bstr: Pointer): UINT; stdcall;
  external 'oleaut32.dll' name 'SysStringLen';
function SafeArrayAccessData(psa: Pointer; out ppvData: Pointer): LongInt; stdcall;
  external 'oleaut32.dll' name 'SafeArrayAccessData';
function SafeArrayUnaccessData(psa: Pointer): LongInt; stdcall;
  external 'oleaut32.dll' name 'SafeArrayUnaccessData';

function MkGuid(D1: Cardinal; D2, D3: Word;
  B0,B1,B2,B3,B4,B5,B6,B7: Byte): TGuidRec;
begin
  Result.D1 := D1;
  Result.D2 := D2;
  Result.D3 := D3;
  Result.D4[0] := B0; Result.D4[1] := B1; Result.D4[2] := B2; Result.D4[3] := B3;
  Result.D4[4] := B4; Result.D4[5] := B5; Result.D4[6] := B6; Result.D4[7] := B7;
end;

function Slot(P: Pointer; Idx: Integer): Pointer;
var
  Vtbl: Pointer;
begin
  Vtbl := PPointer(P)^;
  Result := PFnTablePtr(Vtbl)^[Idx];
end;

var
  FAutomation: Pointer = nil;
  FInited: Boolean = False;
  FInitThread: Cardinal = 0;

procedure UIAEnsureInit;
var
  HR: LongInt;
  Clsid: TGuidRec;
  Iid: TGuidRec;
begin
  if FAutomation <> nil then Exit;
  if not FInited then
  begin
    HR := CoInitializeEx(nil, 2); // COINIT_APARTMENTTHREADED
    FInited := True;
    FInitThread := GetCurrentThreadId;
  end;
  LoadLibrary('UIAutomationCore.dll');
  Clsid := CLSID_CUIAUTOMATION;
  Iid := IID_IUIAUTOMATION;
  HR := CoCreateInstance(@Clsid, nil, 1, @Iid, @FAutomation); // CLSCTX_INPROC_SERVER
  if HR <> 0 then
  begin
    Clsid := MkGuid(CLSID_CUIAUTOMATION8_D1, $B25F, $460C, $83, $D0, $05, $81, $10, $73, $95, $C9);
    HR := CoCreateInstance(@Clsid, nil, 1, @Iid, @FAutomation);
  end;
  if HR <> 0 then
    raise Exception.CreateFmt('CoCreateInstance(CUIAutomation) failed: 0x%x', [HR]);
end;

procedure UIAFree;
begin
  if FAutomation <> nil then
  begin
    UIRelease(FAutomation);
    FAutomation := nil;
  end;
  if FInited then
  begin
    CoUninitialize;
    FInited := False;
  end;
end;

procedure UIRelease(P: Pointer);
var Fn: TFnIUnknown;
begin
  if P = nil then Exit;
  Fn := TFnIUnknown(Slot(P, 2));
  Fn(P);
end;

function UIAddRef(P: Pointer): Cardinal;
var Fn: TFnIUnknown;
begin
  Fn := TFnIUnknown(Slot(P, 1));
  Result := Fn(P);
end;

function UIAElementFromHandle(WHandle: HWND): Pointer;
var
  Fn: TFnFromHandle;
  HR: LongInt;
begin
  Result := nil;
  UIAEnsureInit;
  Fn := TFnFromHandle(Slot(FAutomation, 6)); // ElementFromHandle
  HR := Fn(FAutomation, WHandle, Result);
  if HR <> 0 then Result := nil;
end;

function UIARootElement: Pointer;
var
  Fn: TFnGetOut;
  HR: LongInt;
begin
  Result := nil;
  UIAEnsureInit;
  Fn := TFnGetOut(Slot(FAutomation, 5)); // GetRootElement
  HR := Fn(FAutomation, Result);
  if HR <> 0 then Result := nil;
end;

function UIAControlViewWalker: Pointer;
var
  Fn: TFnGetOut;
  HR: LongInt;
begin
  Result := nil;
  UIAEnsureInit;
  Fn := TFnGetOut(Slot(FAutomation, 14)); // get_ControlViewWalker
  HR := Fn(FAutomation, Result);
  if HR <> 0 then Result := nil;
end;

function ElSetFocus(El: Pointer): Boolean;
var
  Fn: TFnNoArgs;
begin
  Fn := TFnNoArgs(Slot(El, 3)); // SetFocus
  Result := Fn(El) = 0;
end;

function ElGetProperty(El: Pointer; PropId: Integer;
  out Res: TPropValue): Boolean;
var
  Fn: TFnGetProp;
  V: TVariantRec;
  HR: LongInt;
  DataPtr: Pointer;
  I: Integer;
  PD: PDouble;
begin
  Res.Vt := 0;
  Res.IVal := 0;
  Res.BStr := '';
  Res.BoolVal := False;
  Res.Punk := nil;
  for I := 0 to 3 do Res.ArrDbl[I] := 0;
  Result := False;
  if El = nil then Exit;
  FillChar(V, SizeOf(V), 0);
  VariantInit(@V);
  Fn := TFnGetProp(Slot(El, 10)); // GetCurrentPropertyValue
  HR := Fn(El, PropId, @V);
  if HR <> 0 then
  begin
    VariantClear(@V);
    Exit(False);
  end;
  Res.Vt := V.vt;
  case V.vt of
    3: Res.IVal := V.iVal;                 // VT_I4
    2: Res.IVal := V.iVal;                 // VT_I2
    11: Res.BoolVal := V.bVal;             // VT_BOOL
    8:
    begin
      if V.bstrVal <> nil then
        SetString(Res.BStr, PWideChar(V.bstrVal), Integer(SysStringLen(V.bstrVal)))
      else
        Res.BStr := '';
    end;
    13: Res.Punk := V.punkVal;             // VT_UNKNOWN
    8197: // VT_ARRAY|VT_R4 (BoundingRectangle)
    begin
      if SafeArrayAccessData(V.parray, DataPtr) = 0 then
      begin
        Res.ArrDbl[0] := PSingle(DataPtr)^;
        Res.ArrDbl[1] := PSingle(PAnsiChar(DataPtr) + 4)^;
        Res.ArrDbl[2] := PSingle(PAnsiChar(DataPtr) + 8)^;
        Res.ArrDbl[3] := PSingle(PAnsiChar(DataPtr) + 12)^;
        SafeArrayUnaccessData(V.parray);
      end;
    end;
    8205: // VT_ARRAY|VT_R8
    begin
      if SafeArrayAccessData(V.parray, DataPtr) = 0 then
      begin
        PD := PDouble(DataPtr);
        for I := 0 to 3 do Res.ArrDbl[I] := PD[I];
        SafeArrayUnaccessData(V.parray);
      end;
    end;
  end;
  VariantClear(@V);
  Result := True;
end;

function PropStr(El: Pointer; PropId: Integer): String;
var
  Res: TPropValue;
begin
  if ElGetProperty(El, PropId, Res) and (Res.Vt = 8) then
    Result := WideToAcp(Res.BStr)
  else
    Result := '';
end;

function ElPropInt(El: Pointer; PropId: Integer; Def: Integer): Integer;
var
  Res: TPropValue;
begin
  if ElGetProperty(El, PropId, Res) then
    Result := Integer(Res.IVal)
  else
    Result := Def;
end;

function ElPropBool(El: Pointer; PropId: Integer): Boolean;
var
  Res: TPropValue;
begin
  Result := False;
  if ElGetProperty(El, PropId, Res) then
    Result := Res.BoolVal;
end;

function ElName(El: Pointer): String;
begin Result := PropStr(El, 30005); end;

function ElAutomationId(El: Pointer): String;
begin Result := PropStr(El, 30011); end;

function ElClassName(El: Pointer): String;
begin Result := PropStr(El, 30012); end;

function ElProcessId(El: Pointer): Integer;
begin Result := ElPropInt(El, 30002, 0); end;

function ElIsEnabled(El: Pointer): Boolean;
begin Result := ElPropBool(El, 30010); end;

function ElIsOffscreen(El: Pointer): Boolean;
begin Result := ElPropBool(El, 30022); end;

function ElNativeHandle(El: Pointer): Int64;
begin Result := ElPropInt(El, 30020, 0); end;

function ControlTypeNameOf(Id: Integer): String;
const
  Names: array[50000..50040] of String = (
    'Button','Calendar','CheckBox','ComboBox','Edit','Hyperlink','Image',
    'ListItem','List','Menu','MenuBar','MenuItem','ProgressBar','RadioButton',
    'ScrollBar','Slider','Spinner','StatusBar','Tab','TabItem','Text',
    'ToolBar','ToolTip','Tree','TreeItem','Custom','Group','Thumb','DataGrid',
    'DataItem','Document','SplitButton','Window','Pane','Header','HeaderItem',
    'Table','TitleBar','Separator','SemanticZoom','AppBar');
begin
  if (Id >= 50000) and (Id <= 50040) then
    Result := Names[Id]
  else
    Result := 'Custom';
end;

function ElControlTypeName(El: Pointer): String;
var Id: Integer;
begin
  Id := ElPropInt(El, 30003, 50025);
  Result := ControlTypeNameOf(Id);
end;

function ElBounds(El: Pointer; out X, Y, W, H: Integer): Boolean;
var
  Res: TPropValue;
  R: TRect;
  Fn: TFnGetRect;
  HR: LongInt;
begin
  X := 0; Y := 0; W := 0; H := 0;
  Result := False;
  if El = nil then Exit;
  // Prefer the typed getter (slot 43): GetCurrentPropertyValue(30001)
  // returns VT_EMPTY for elements whose provider only implements the
  // property getter.
  Fn := TFnGetRect(Slot(El, 43));
  HR := Fn(El, R);
  if HR = 0 then
  begin
    X := R.Left;
    Y := R.Top;
    W := R.Right - R.Left;
    H := R.Bottom - R.Top;
    Exit(True);
  end;
  if not ElGetProperty(El, 30001, Res) then Exit;
  if (Res.Vt <> 8205) and (Res.Vt <> 8197) then Exit;
  X := Trunc(Res.ArrDbl[0]);
  Y := Trunc(Res.ArrDbl[1]);
  W := Trunc(Res.ArrDbl[2]) - X;
  H := Trunc(Res.ArrDbl[3]) - Y;
  Result := True;
end;

function ElCurrentPattern(El: Pointer; PatternId: Integer): Pointer;
var
  Fn: TFnGetPattern;
  HR: LongInt;
begin
  Result := nil;
  if El = nil then Exit;
  Fn := TFnGetPattern(Slot(El, 16)); // GetCurrentPattern
  HR := Fn(El, PatternId, Result);
  if HR <> 0 then Result := nil;
end;

function WalkerCall(Walker, El: Pointer; Idx: Integer): Pointer;
var
  Fn: TFnWalker;
  HR: LongInt;
begin
  Result := nil;
  if (Walker = nil) or (El = nil) then Exit;
  Fn := TFnWalker(Slot(Walker, Idx));
  HR := Fn(Walker, El, Result);
  if HR <> 0 then Result := nil;
end;

function WalkerFirstChild(Walker, El: Pointer): Pointer;
begin Result := WalkerCall(Walker, El, 4); end;

function WalkerNextSibling(Walker, El: Pointer): Pointer;
begin Result := WalkerCall(Walker, El, 6); end;

function WalkerParent(Walker, El: Pointer): Pointer;
begin Result := WalkerCall(Walker, El, 3); end;

function PatternNoArgs(Pattern: Pointer; Idx: Integer): Boolean;
var
  Fn: TFnNoArgs;
begin
  Result := False;
  if Pattern = nil then Exit;
  Fn := TFnNoArgs(Slot(Pattern, Idx));
  Result := Fn(Pattern) = 0;
end;

function PatternInvoke(Pattern: Pointer): Boolean;
begin Result := PatternNoArgs(Pattern, 3); end;

function PatternToggle(Pattern: Pointer): Boolean;
begin Result := PatternNoArgs(Pattern, 3); end;

function PatternSelect(Pattern: Pointer): Boolean;
begin Result := PatternNoArgs(Pattern, 3); end;

function PatternExpand(Pattern: Pointer): Boolean;
begin Result := PatternNoArgs(Pattern, 3); end;

function PatternCollapse(Pattern: Pointer): Boolean;
begin Result := PatternNoArgs(Pattern, 4); end;

function PatternValueSet(Pattern: Pointer; const S: String): Boolean;
var
  Fn: TFnSetBStr;
  BStr: Pointer;
  W: WideString;
begin
  Result := False;
  if Pattern = nil then Exit;
  W := AcpToWide(S);
  BStr := SysAllocString(PWideChar(W));
  Fn := TFnSetBStr(Slot(Pattern, 3)); // SetValue
  Result := Fn(Pattern, BStr) = 0;
  SysFreeString(BStr);
end;

function PatternValueGet(Pattern: Pointer; out S: String): Boolean;
var
  Fn: TFnGetBStr;
  BStr: Pointer;
  WS: WideString;
  HR: LongInt;
begin
  Result := False;
  S := '';
  if Pattern = nil then Exit;
  Fn := TFnGetBStr(Slot(Pattern, 4)); // get_CurrentValue
  HR := Fn(Pattern, BStr);
  if HR <> 0 then Exit;
  if BStr <> nil then
  begin
    SetString(WS, PWideChar(BStr), Integer(SysStringLen(BStr)));
    S := WideToAcp(WS);
  end
  else
    S := '';
  SysFreeString(BStr);
  Result := True;
end;

function GridCount(Pattern: Pointer; Idx: Integer; out N: Integer): Boolean;
var
  Fn: TFnGetInt;
  HR: LongInt;
begin
  Result := False;
  N := 0;
  if Pattern = nil then Exit;
  Fn := TFnGetInt(Slot(Pattern, Idx));
  HR := Fn(Pattern, N);
  Result := HR = 0;
end;

function GridRowCount(Pattern: Pointer; out N: Integer): Boolean;
begin Result := GridCount(Pattern, 4, N); end;

function GridColumnCount(Pattern: Pointer; out N: Integer): Boolean;
begin Result := GridCount(Pattern, 5, N); end;

function GridGetItem(Pattern: Pointer; Row, Col: Integer): Pointer;
var
  Fn: TFnGridItem;
  HR: LongInt;
begin
  Result := nil;
  if Pattern = nil then Exit;
  Fn := TFnGridItem(Slot(Pattern, 3)); // GetItem
  HR := Fn(Pattern, Row, Col, Result);
  if HR <> 0 then Result := nil;
end;

end.
