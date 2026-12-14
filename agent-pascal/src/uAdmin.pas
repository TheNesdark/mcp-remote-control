{$mode objfpc}{$H+}
{ Native administration jobs: printers (WinSpool) and installed-software
  inventory (registry). No PowerShell dependency, so these also work on
  the Windows 7 / PS 2.0 machines where the *Management cmdlets and CIM
  classes the exec-based tools use are missing or slow. }
unit uAdmin;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure PrintersListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersJobsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersPauseJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersResumeJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersCancelJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersSetDefaultJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersTestPageJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure SoftwareListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure DevicesProblemsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure HealthWindowsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersAddJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PrintersRemoveJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure RegistryGetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure RegistrySetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure RegistryDeleteJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  Windows, uJx, uLog, uProc, jsonparser;

{ ---------------- WinSpool ---------------- }

type
  TPrinterInfo2W = record
    pServerName: PWideChar;
    pPrinterName: PWideChar;
    pShareName: PWideChar;
    pPortName: PWideChar;
    pDriverName: PWideChar;
    pComment: PWideChar;
    pLocation: PWideChar;
    pDevMode: Pointer;
    pSepFile: PWideChar;
    pPrintProcessor: PWideChar;
    pDatatype: PWideChar;
    pParameters: PWideChar;
    pSecurityDescriptor: Pointer;
    Attributes: Cardinal;
    Priority: Cardinal;
    DefaultPriority: Cardinal;
    StartTime: Cardinal;
    UntilTime: Cardinal;
    Status: Cardinal;
    cJobs: Cardinal;
    AveragePPM: Cardinal;
  end;
  PPrinterInfo2WArray = ^TPrinterInfo2WArray;
  TPrinterInfo2WArray = array[0..0] of TPrinterInfo2W;

  { Real JOB_INFO_1W (winspool.h): 92 bytes. The extended layout with
    pNotifyName/pPrintProcessor/pParameters/pComment/pStatusText is
    JOB_INFO_2 — using it here misaligned every entry after the first. }
  TJobInfo1W = record
    JobId: Cardinal;
    Pad: Cardinal; // explicit: keeps pPrinterName at offset 8 under any PACKRECORDS setting
    pPrinterName: PWideChar;
    pMachineName: PWideChar;
    pUserName: PWideChar;
    pDocument: PWideChar;
    pDatatype: PWideChar;
    pStatus: PWideChar;
    Status: Cardinal;
    Priority: Cardinal;
    Position: Cardinal;
    TotalPages: Cardinal;
    PagesPrinted: Cardinal;
    Submitted: array[0..7] of Word; // SYSTEMTIME
  end;
  PJobInfo1WArray = ^TJobInfo1WArray;
  TJobInfo1WArray = array[0..0] of TJobInfo1W;

const
  PRINTER_ENUM_LOCAL = $00000002;
  PRINTER_ENUM_CONNECTIONS = $00000004;
  PRINTER_ATTRIBUTE_DEFAULT = $00000004;
  PRINTER_ATTRIBUTE_SHARED = $00000008;
  PRINTER_ATTRIBUTE_NETWORK = $00000010;
  PRINTER_CONTROL_PAUSE = 1;
  PRINTER_CONTROL_RESUME = 2;
  JOB_CONTROL_CANCEL = 5;

function SpoolEnumPrinters(flags: DWORD; name: PWideChar; level: DWORD;
  buf: Pointer; size: DWORD; out Needed: DWORD; out Count: DWORD): BOOL;
  stdcall; external 'winspool.drv' name 'EnumPrintersW';
function SpoolGetDefaultPrinter(buf: PWideChar; len: LPDWORD): BOOL;
  stdcall; external 'winspool.drv' name 'GetDefaultPrinterW';
function SpoolSetDefaultPrinter(name: PWideChar): BOOL;
  stdcall; external 'winspool.drv' name 'SetDefaultPrinterW';
function SpoolOpenPrinter(name: PWideChar; out hPrinter: THandle;
  defaults: Pointer): BOOL;
  stdcall; external 'winspool.drv' name 'OpenPrinterW';
function SpoolClosePrinter(hPrinter: THandle): BOOL;
  stdcall; external 'winspool.drv' name 'ClosePrinter';
function SpoolSetPrinter(hPrinter: THandle; level: DWORD; info: Pointer;
  command: DWORD): BOOL;
  stdcall; external 'winspool.drv' name 'SetPrinterW';
function SpoolEnumJobs(hPrinter: THandle; first, count, level: DWORD;
  buf: Pointer; size: DWORD; out Needed: DWORD; out Returned: DWORD): BOOL;
  stdcall; external 'winspool.drv' name 'EnumJobsW';
function SpoolSetJob(hPrinter: THandle; jobId, level: DWORD; info: Pointer;
  command: DWORD): BOOL;
  stdcall; external 'winspool.drv' name 'SetJobW';

function W2A(P: PWideChar): String;
begin
  if P = nil then
    Result := ''
  else
    Result := WideToAcp(WideString(P));
end;

function SpoolFail(const Step: String): String;
begin
  Result := 'printers: ' + Step + ' failed: ' + SysErrorMessage(GetLastError);
end;

function PrinterStatusTexts(Status: Cardinal): TStringList;
var
  I: Integer;
  Bits: array[0..25] of record Bit: Cardinal; Name: String end;
begin
  Bits[0].Bit := $00000001; Bits[0].Name := 'paused';
  Bits[1].Bit := $00000002; Bits[1].Name := 'error';
  Bits[2].Bit := $00000004; Bits[2].Name := 'pending-deletion';
  Bits[3].Bit := $00000008; Bits[3].Name := 'paper-jam';
  Bits[4].Bit := $00000010; Bits[4].Name := 'paper-out';
  Bits[5].Bit := $00000020; Bits[5].Name := 'manual-feed';
  Bits[6].Bit := $00000040; Bits[6].Name := 'paper-problem';
  Bits[7].Bit := $00000080; Bits[7].Name := 'offline';
  Bits[8].Bit := $00000100; Bits[8].Name := 'io-active';
  Bits[9].Bit := $00000200; Bits[9].Name := 'busy';
  Bits[10].Bit := $00000400; Bits[10].Name := 'printing';
  Bits[11].Bit := $00000800; Bits[11].Name := 'output-bin-full';
  Bits[12].Bit := $00001000; Bits[12].Name := 'not-available';
  Bits[13].Bit := $00002000; Bits[13].Name := 'waiting';
  Bits[14].Bit := $00004000; Bits[14].Name := 'processing';
  Bits[15].Bit := $00008000; Bits[15].Name := 'initializing';
  Bits[16].Bit := $00010000; Bits[16].Name := 'warming-up';
  Bits[17].Bit := $00020000; Bits[17].Name := 'toner-low';
  Bits[18].Bit := $00040000; Bits[18].Name := 'no-toner';
  Bits[19].Bit := $00080000; Bits[19].Name := 'page-punt';
  Bits[20].Bit := $00100000; Bits[20].Name := 'user-intervention';
  Bits[21].Bit := $00200000; Bits[21].Name := 'out-of-memory';
  Bits[22].Bit := $00400000; Bits[22].Name := 'door-open';
  Bits[23].Bit := $00800000; Bits[23].Name := 'server-unknown';
  Bits[24].Bit := $01000000; Bits[25].Bit := 0; Bits[24].Name := 'power-save';
  Bits[25].Name := '';
  Result := TStringList.Create;
  for I := 0 to High(Bits) do
    if (Bits[I].Bit <> 0) and ((Status and Bits[I].Bit) <> 0) then
      Result.Add(Bits[I].Name);
end;

function DefaultPrinterName: String;
var
  Len: DWORD;
  Buf: array[0..511] of WideChar;
begin
  Result := '';
  Len := Length(Buf);
  FillChar(Buf, SizeOf(Buf), 0);
  if SpoolGetDefaultPrinter(@Buf[0], @Len) then
    Result := WideToAcp(WideString(PWideChar(@Buf[0])));
end;

procedure PrintersListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Needed, Count: DWORD;
  Buf: PByte;
  Info: PPrinterInfo2WArray;
  I, J: Integer;
  DefName: String;
  Arr, Texts: TJSONArray;
  Entry: TJSONObject;
  Root, Meta: TJSONObject;
  S: TStringList;
begin
  Needed := 0;
  Count := 0;
  SpoolEnumPrinters(PRINTER_ENUM_LOCAL or PRINTER_ENUM_CONNECTIONS,
    nil, 2, nil, 0, Needed, Count);
  if Needed = 0 then
  begin
    Outc := OutcomeFail(SpoolFail('EnumPrinters'));
    Exit;
  end;
  GetMem(Buf, Needed);
  try
    if not SpoolEnumPrinters(PRINTER_ENUM_LOCAL or PRINTER_ENUM_CONNECTIONS,
      nil, 2, Buf, Needed, Needed, Count) then
    begin
      Outc := OutcomeFail(SpoolFail('EnumPrinters'));
      Exit;
    end;
    DefName := DefaultPrinterName;
    Info := PPrinterInfo2WArray(Buf);
    Arr := TJSONArray.Create;
    for I := 0 to Integer(Count) - 1 do
    begin
      Entry := TJSONObject.Create;
      Entry.Elements['name'] := TJSONString.Create(W2A(Info^[I].pPrinterName));
      Entry.Elements['port'] := TJSONString.Create(W2A(Info^[I].pPortName));
      Entry.Elements['driver'] := TJSONString.Create(W2A(Info^[I].pDriverName));
      Entry.Elements['location'] := TJSONString.Create(W2A(Info^[I].pLocation));
      Entry.Elements['comment'] := TJSONString.Create(W2A(Info^[I].pComment));
      Entry.Elements['server'] := TJSONString.Create(W2A(Info^[I].pServerName));
      Entry.Elements['shared'] := TJSONBoolean.Create(
        (Info^[I].Attributes and PRINTER_ATTRIBUTE_SHARED) <> 0);
      Entry.Elements['network'] := TJSONBoolean.Create(
        (Info^[I].Attributes and PRINTER_ATTRIBUTE_NETWORK) <> 0);
      Entry.Elements['isDefault'] := TJSONBoolean.Create(
        SameText(W2A(Info^[I].pPrinterName), DefName));
      Entry.Elements['status'] := TJSONInt64Number.Create(Info^[I].Status);
      Texts := TJSONArray.Create;
      S := PrinterStatusTexts(Info^[I].Status);
      try
        for J := 0 to S.Count - 1 do Texts.Add(TJSONString.Create(S[J]));
      finally
        S.Free;
      end;
      Entry.Elements['statusText'] := Texts;
      Entry.Elements['jobs'] := TJSONInt64Number.Create(Info^[I].cJobs);
      Arr.Add(Entry);
    end;
    Root := TJSONObject.Create;
    Root.Elements['total'] := TJSONInt64Number.Create(Count);
    if DefName <> '' then
      Root.Elements['default'] := TJSONString.Create(DefName)
    else
      Root.Elements['default'] := TJSONNull.Create;
    Root.Elements['printers'] := Arr;
    Ctx.StdoutJson(Root);
    Root.Free;
    Meta := TJSONObject.Create;
    Meta.Elements['total'] := TJSONInt64Number.Create(Count);
    Outc := OutcomeOk(Meta);
  finally
    FreeMem(Buf);
  end;
end;

function OpenPrinterOrFail(const Name: String; out H: THandle;
  var Outc: TJobOutcome): Boolean;
begin
  Result := SpoolOpenPrinter(PWideChar(WideString(Name)), H, nil);
  if not Result then
    Outc := OutcomeFail(SpoolFail('OpenPrinter(' + Name + ')'));
end;

procedure PrintersJobsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  H: THandle;
  Needed, Returned: DWORD;
  Buf: PByte;
  Jobs: PJobInfo1WArray;
  I: Integer;
  Arr: TJSONArray;
  Entry: TJSONObject;
  Root, Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.jobs: printer: Required');
    Exit;
  end;
  if not OpenPrinterOrFail(Printer, H, Outc) then Exit;
  try
    Needed := 0;
    Returned := 0;
    SpoolEnumJobs(H, 0, $FFFFFFFF, 1, nil, 0, Needed, Returned);
    Arr := TJSONArray.Create;
    if Needed > 0 then
    begin
      GetMem(Buf, Needed);
      try
        if not SpoolEnumJobs(H, 0, $FFFFFFFF, 1, Buf, Needed, Needed, Returned) then
        begin
          Outc := OutcomeFail(SpoolFail('EnumJobs'));
          Exit;
        end;
        Jobs := PJobInfo1WArray(Buf);
        for I := 0 to Integer(Returned) - 1 do
        begin
          Entry := nil;
          try
            Entry := TJSONObject.Create;
            Entry.Elements['jobId'] := TJSONInt64Number.Create(Jobs^[I].JobId);
            Entry.Elements['document'] := TJSONString.Create(W2A(Jobs^[I].pDocument));
            Entry.Elements['user'] := TJSONString.Create(W2A(Jobs^[I].pUserName));
            Entry.Elements['machine'] := TJSONString.Create(W2A(Jobs^[I].pMachineName));
            Entry.Elements['status'] := TJSONInt64Number.Create(Jobs^[I].Status);
            Entry.Elements['statusText'] := TJSONString.Create(W2A(Jobs^[I].pStatus));
            Entry.Elements['totalPages'] := TJSONInt64Number.Create(Jobs^[I].TotalPages);
            Entry.Elements['pagesPrinted'] := TJSONInt64Number.Create(Jobs^[I].PagesPrinted);
            Entry.Elements['position'] := TJSONInt64Number.Create(Jobs^[I].Position);
            if Jobs^[I].Submitted[0] > 0 then
              Entry.Elements['submitted'] := TJSONString.Create(Format(
                '%.4d-%.2d-%.2dT%.2d:%.2d:%.2d',
                [Jobs^[I].Submitted[0], Jobs^[I].Submitted[1],
                 Jobs^[I].Submitted[3], Jobs^[I].Submitted[4],
                 Jobs^[I].Submitted[5], Jobs^[I].Submitted[6]]))
            else
              Entry.Elements['submitted'] := TJSONNull.Create;
            Arr.Add(Entry);
            Entry := nil;
          except
            on E: Exception do
            begin
              LogWarn('printers.jobs entry failed',
                '{"index":' + IntToStr(I) + ',"error":"' +
                JsonEscape(E.Message) + '"}');
              if Entry <> nil then Entry.Free;
            end;
          end;
        end;
      finally
        FreeMem(Buf);
      end;
    end;
    Root := TJSONObject.Create;
    Root.Elements['printer'] := TJSONString.Create(Printer);
    Root.Elements['total'] := TJSONInt64Number.Create(Returned);
    Root.Elements['jobs'] := Arr;
    Ctx.StdoutJson(Root);
    Root.Free;
    Meta := TJSONObject.Create;
    Meta.Elements['total'] := TJSONInt64Number.Create(Returned);
    Outc := OutcomeOk(Meta);
  finally
    SpoolClosePrinter(H);
  end;
end;

procedure PrintersPauseJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  H: THandle;
  Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.pause: printer: Required');
    Exit;
  end;
  if not OpenPrinterOrFail(Printer, H, Outc) then Exit;
  try
    if not SpoolSetPrinter(H, 0, nil, PRINTER_CONTROL_PAUSE) then
    begin
      Outc := OutcomeFail(SpoolFail('SetPrinter(pause)'));
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['printer'] := TJSONString.Create(Printer);
    Meta.Elements['paused'] := TJSONBoolean.Create(True);
    Outc := OutcomeOk(Meta);
  finally
    SpoolClosePrinter(H);
  end;
end;

procedure PrintersResumeJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  H: THandle;
  Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.resume: printer: Required');
    Exit;
  end;
  if not OpenPrinterOrFail(Printer, H, Outc) then Exit;
  try
    if not SpoolSetPrinter(H, 0, nil, PRINTER_CONTROL_RESUME) then
    begin
      Outc := OutcomeFail(SpoolFail('SetPrinter(resume)'));
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['printer'] := TJSONString.Create(Printer);
    Meta.Elements['paused'] := TJSONBoolean.Create(False);
    Outc := OutcomeOk(Meta);
  finally
    SpoolClosePrinter(H);
  end;
end;

procedure PrintersCancelJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  JobId: Int64;
  H: THandle;
  Needed, Returned: DWORD;
  Buf: PByte;
  Jobs: PJobInfo1WArray;
  I, Cancelled: Integer;
  Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.cancelJob: printer: Required');
    Exit;
  end;
  JobId := JS_Int(Params, 'jobId', 0);
  if not OpenPrinterOrFail(Printer, H, Outc) then Exit;
  try
    Cancelled := 0;
    if JobId > 0 then
    begin
      if not SpoolSetJob(H, Cardinal(JobId), 0, nil, JOB_CONTROL_CANCEL) then
      begin
        Outc := OutcomeFail(SpoolFail('SetJob(cancel)'));
        Exit;
      end;
      Cancelled := 1;
    end
    else
    begin
      Needed := 0;
      Returned := 0;
      SpoolEnumJobs(H, 0, $FFFFFFFF, 1, nil, 0, Needed, Returned);
      if Needed > 0 then
      begin
        GetMem(Buf, Needed);
        try
          if SpoolEnumJobs(H, 0, $FFFFFFFF, 1, Buf, Needed, Needed, Returned) then
          begin
            Jobs := PJobInfo1WArray(Buf);
            for I := 0 to Integer(Returned) - 1 do
              if SpoolSetJob(H, Jobs^[I].JobId, 0, nil, JOB_CONTROL_CANCEL) then
                Inc(Cancelled);
          end;
        finally
          FreeMem(Buf);
        end;
      end;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['printer'] := TJSONString.Create(Printer);
    Meta.Elements['cancelled'] := TJSONInt64Number.Create(Cancelled);
    Outc := OutcomeOk(Meta);
  finally
    SpoolClosePrinter(H);
  end;
end;

procedure PrintersSetDefaultJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.setDefault: printer: Required');
    Exit;
  end;
  if not SpoolSetDefaultPrinter(PWideChar(WideString(Printer))) then
  begin
    Outc := OutcomeFail(SpoolFail('SetDefaultPrinter'));
    Exit;
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['default'] := TJSONString.Create(Printer);
  Outc := OutcomeOk(Meta);
end;

procedure PrintersTestPageJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  CmdLine: WideString;
  ExitCode: Integer;
  Started: Boolean;
  Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
    Printer := DefaultPrinterName;
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.testPage: printer: Required (no default printer)');
    Exit;
  end;
  { The canonical Windows test page (printui /k), same as the Printers
    control panel emits. }
  CmdLine := 'rundll32.exe printui.dll,PrintUIEntry /k /n "' +
    WideString(Printer) + '"';
  Started := SpawnWait(CmdLine, 120000, ExitCode);
  if not Started then
  begin
    Outc := OutcomeFail('printers.testPage: failed to start printui');
    Exit;
  end;
  if ExitCode <> 0 then
  begin
    Outc := OutcomeFail('printers.testPage: printui exited ' + IntToStr(ExitCode));
    Exit;
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['printer'] := TJSONString.Create(Printer);
  Meta.Elements['sent'] := TJSONBoolean.Create(True);
  Outc := OutcomeOk(Meta);
end;

{ ---------------- installed software ---------------- }

type
  TSoftRec = record
    Name: String;
    Version: String;
    Publisher: String;
    InstallDate: String;
    InstallLocation: String;
    Scope: String;
  end;
  TSoftArray = array of TSoftRec;

{ Wide registry reads: TRegistry.ReadString returns UTF-8 bytes on this
  FPC setup, which the wire serializer then double-encodes (mojibake in
  accented program names). Reading UTF-16 directly and converting with
  WideToAcp matches the rest of the agent. }
function RegOpenKeyExW(hKey: HKEY; subKey: PWideChar; options: DWORD;
  sam: DWORD; out result: HKEY): LongInt; stdcall;
  external 'advapi32.dll' name 'RegOpenKeyExW';
function RegEnumKeyExW(hKey: HKEY; index: DWORD; name: PWideChar;
  var nameLen: DWORD; reserved: LPDWORD; classBuf: PWideChar;
  classLen: LPDWORD; ft: PFileTime): LongInt; stdcall;
  external 'advapi32.dll' name 'RegEnumKeyExW';
function RegQueryValueExW(hKey: HKEY; valueName: PWideChar;
  reserved: Pointer; out typ: DWORD; data: Pointer;
  var size: DWORD): LongInt; stdcall;
  external 'advapi32.dll' name 'RegQueryValueExW';
function RegCloseKey(hKey: HKEY): LongInt; stdcall;
  external 'advapi32.dll' name 'RegCloseKey';

const
  KEY_READ_ADM = $20019; // KEY_READ (standard rights + query/enumerate)

function RegReadWide(hKey: HKEY; const Name: String): String;
var
  Typ, Size: DWORD;
  Buf: PWideChar;
  DwordVal: Cardinal;
  WStr: WideString;
begin
  Result := '';
  Typ := 0;
  Size := 0;
  if RegQueryValueExW(hKey, PWideChar(WideString(Name)), nil, Typ,
    nil, Size) <> 0 then Exit;
  if Typ = 4 then // REG_DWORD
  begin
    DwordVal := 0;
    Size := SizeOf(DwordVal);
    if RegQueryValueExW(hKey, PWideChar(WideString(Name)), nil, Typ,
      @DwordVal, Size) = 0 then
      Result := IntToStr(DwordVal);
    Exit;
  end;
  if (Typ <> 1) and (Typ <> 2) then Exit; // REG_SZ / REG_EXPAND_SZ only
  if Size = 0 then Exit;
  GetMem(Buf, Size);
  try
    if RegQueryValueExW(hKey, PWideChar(WideString(Name)), nil, Typ,
      Buf, Size) <> 0 then Exit;
    SetString(WStr, Buf, Size div 2);
    while (Length(WStr) > 0) and (WStr[Length(WStr)] = #0) do
      SetLength(WStr, Length(WStr) - 1);
    Result := WideToAcp(WStr);
  finally
    FreeMem(Buf);
  end;
end;

procedure CollectUninstall(Root: HKEY; const BasePath: WideString;
  const Scope: String; var Items: TSoftArray);
var
  hBase, hSub: HKEY;
  Idx: DWORD;
  NameBuf: array[0..255] of WideChar;
  NameLen: DWORD;
  SubName: WideString;
  Nm: String;
begin
  if RegOpenKeyExW(Root, PWideChar(BasePath), 0, KEY_READ_ADM, hBase) <> 0 then Exit;
  try
    Idx := 0;
    while True do
    begin
      NameLen := Length(NameBuf);
      FillChar(NameBuf, SizeOf(NameBuf), 0);
      if RegEnumKeyExW(hBase, Idx, @NameBuf[0], NameLen, nil, nil, nil, nil) <> 0 then Break;
      Inc(Idx);
      SubName := WideString(PWideChar(@NameBuf[0]));
      if RegOpenKeyExW(hBase, PWideChar(SubName), 0, KEY_READ_ADM, hSub) <> 0 then Continue;
      try
        Nm := RegReadWide(hSub, 'DisplayName');
        if Nm = '' then Continue;
        SetLength(Items, Length(Items) + 1);
        Items[High(Items)].Name := Nm;
        Items[High(Items)].Version := RegReadWide(hSub, 'DisplayVersion');
        Items[High(Items)].Publisher := RegReadWide(hSub, 'Publisher');
        Items[High(Items)].InstallDate := RegReadWide(hSub, 'InstallDate');
        Items[High(Items)].InstallLocation := RegReadWide(hSub, 'InstallLocation');
        Items[High(Items)].Scope := Scope;
      finally
        RegCloseKey(hSub);
      end;
    end;
  finally
    RegCloseKey(hBase);
  end;
end;

procedure SoftwareListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Filter, Scope: String;
  Top: Integer;
  Items, Filtered: TSoftArray;
  Seen: TStringList;
  I, J: Integer;
  Key: String;
  Tmp: TSoftRec;
  Arr: TJSONArray;
  Entry: TJSONObject;
  Root, Meta: TJSONObject;
begin
  Filter := LowerCase(JS_Str(Params, 'filter', ''));
  Scope := LowerCase(JS_Str(Params, 'scope', 'machine'));
  Top := Integer(JS_Int(Params, 'top', 200));
  if Top < 1 then Top := 1;
  if Top > 1000 then Top := 1000;
  SetLength(Items, 0);
  if Scope <> 'user' then
  begin
    CollectUninstall(HKEY_LOCAL_MACHINE,
      'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'machine', Items);
    CollectUninstall(HKEY_LOCAL_MACHINE,
      'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'machine', Items);
  end;
  if Scope <> 'machine' then
    CollectUninstall(HKEY_CURRENT_USER,
      'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'user', Items);

  Seen := TStringList.Create;
  Seen.CaseSensitive := False;
  SetLength(Filtered, 0);
  try
    for I := 0 to High(Items) do
    begin
      Key := LowerCase(Items[I].Name) + '|' + LowerCase(Items[I].Version);
      if Seen.IndexOf(Key) >= 0 then Continue;
      Seen.Add(Key);
      if (Filter <> '') and (Pos(Filter, LowerCase(Items[I].Name)) = 0) then Continue;
      SetLength(Filtered, Length(Filtered) + 1);
      Filtered[High(Filtered)] := Items[I];
    end;
  finally
    Seen.Free;
  end;

  { insertion sort by lowercase name (n is at most a few hundred) }
  for I := 1 to High(Filtered) do
  begin
    Tmp := Filtered[I];
    J := I - 1;
    while (J >= 0) and (LowerCase(Filtered[J].Name) > LowerCase(Tmp.Name)) do
    begin
      Filtered[J + 1] := Filtered[J];
      Dec(J);
    end;
    Filtered[J + 1] := Tmp;
  end;

  Arr := TJSONArray.Create;
  for I := 0 to High(Filtered) do
  begin
    if I >= Top then Break;
    Entry := TJSONObject.Create;
    Entry.Elements['name'] := TJSONString.Create(Filtered[I].Name);
    if Filtered[I].Version <> '' then
      Entry.Elements['version'] := TJSONString.Create(Filtered[I].Version)
    else
      Entry.Elements['version'] := TJSONNull.Create;
    if Filtered[I].Publisher <> '' then
      Entry.Elements['publisher'] := TJSONString.Create(Filtered[I].Publisher)
    else
      Entry.Elements['publisher'] := TJSONNull.Create;
    if Filtered[I].InstallDate <> '' then
      Entry.Elements['installDate'] := TJSONString.Create(Filtered[I].InstallDate)
    else
      Entry.Elements['installDate'] := TJSONNull.Create;
    if Filtered[I].InstallLocation <> '' then
      Entry.Elements['installLocation'] := TJSONString.Create(Filtered[I].InstallLocation)
    else
      Entry.Elements['installLocation'] := TJSONNull.Create;
    Entry.Elements['scope'] := TJSONString.Create(Filtered[I].Scope);
    Arr.Add(Entry);
  end;
  Root := TJSONObject.Create;
  Root.Elements['total'] := TJSONInt64Number.Create(Length(Filtered));
  Root.Elements['scope'] := TJSONString.Create(Scope);
  Root.Elements['programs'] := Arr;
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['total'] := TJSONInt64Number.Create(Length(Filtered));
  if Length(Filtered) < Top then
    Meta.Elements['returned'] := TJSONInt64Number.Create(Length(Filtered))
  else
    Meta.Elements['returned'] := TJSONInt64Number.Create(Top);
  Outc := OutcomeOk(Meta);
end;

{ ---------------- devices with problems (SetupAPI/CM) ---------------- }

function SetupDiGetClassDevsW(classGuid: Pointer; enumerator: PWideChar;
  hwndParent: HWND; flags: DWORD): THandle; stdcall;
  external 'setupapi.dll' name 'SetupDiGetClassDevsW';
function SetupDiEnumDeviceInfo(devs: THandle; index: DWORD;
  devInfo: Pointer): BOOL; stdcall;
  external 'setupapi.dll' name 'SetupDiEnumDeviceInfo';
function SetupDiDestroyDeviceInfoList(devs: THandle): BOOL; stdcall;
  external 'setupapi.dll' name 'SetupDiDestroyDeviceInfoList';
function SetupDiGetDeviceInstanceIdW(devs: THandle; devInfo: Pointer;
  buf: PWideChar; size: DWORD; required: PDWORD): BOOL; stdcall;
  external 'setupapi.dll' name 'SetupDiGetDeviceInstanceIdW';
function SetupDiGetDeviceRegistryPropertyW(devs: THandle; devInfo: Pointer;
  prop: DWORD; propType: PDWORD; buf: PByte; size: DWORD;
  required: PDWORD): BOOL; stdcall;
  external 'setupapi.dll' name 'SetupDiGetDeviceRegistryPropertyW';
function SetupDiClassNameFromGuidW(guid: Pointer; buf: PWideChar;
  size: DWORD; required: PDWORD): BOOL; stdcall;
  external 'setupapi.dll' name 'SetupDiClassNameFromGuidW';
function CmLocateDevNodeW(out devInst: DWORD; instanceId: PWideChar;
  flags: DWORD): LongInt; stdcall;
  external 'cfgmgr32.dll' name 'CM_Locate_DevNodeW';
function CmGetDevNodeStatus(out status: DWORD; out problem: DWORD;
  devInst: DWORD; flags: DWORD): LongInt; stdcall;
  external 'cfgmgr32.dll' name 'CM_Get_DevNode_Status';

type
  TSPDevInfoData = record
    cbSize: DWORD;
    Pad1: DWORD; // explicit: ClassGuid must sit at offset 8 (C layout, 40 bytes total)
    ClassGuid: array[0..15] of Byte;
    DevInst: DWORD;
    Pad2: DWORD;
    Reserved: PtrUInt;
  end;

function ProblemText(Code: DWORD): String;
begin
  case Code of
    1: Result := 'not configured correctly (CM_PROB_NOT_CONFIGURED)';
    10: Result := 'cannot start (CM_PROB_FAILED_START)';
    12: Result := 'not enough free resources (CM_PROB_FAILED_RESOURCES)';
    14: Result := 'needs restart to work properly (CM_PROB_NEED_RESTART)';
    16: Result := 'cannot identify all resources (CM_PROB_FAILED_ADD)';
    22: Result := 'device is disabled (CM_PROB_DISABLED)';
    24: Result := 'device not present (CM_PROB_NOT_PRESENT)';
    28: Result := 'drivers not installed (CM_PROB_DRIVER_NOT_INSTALLED)';
    29: Result := 'service disabled (CM_PROB_DISABLED_SERVICE)';
    31: Result := 'driver failed to load (CM_PROB_FAILED_LOAD_DRIVER)';
    34: Result := 'device offline (CM_PROB_DEVICE_OFFLINE)';
    35: Result := 'firmware problem (CM_PROB_FIRMWARE_PROBLEM)';
    43: Result := 'device stopped (CM_PROB_FAILED_POST_START)';
    44: Result := 'device stopped (CM_PROB_HALTED)';
  else
    Result := 'problem code ' + IntToStr(Integer(Code));
  end;
end;

function DevRegistryString(Devs: THandle; Di: Pointer; Prop: DWORD): String;
var
  Buf: array[0..1023] of WideChar;
  Req: DWORD;
begin
  Result := '';
  FillChar(Buf, SizeOf(Buf), 0);
  Req := 0;
  if SetupDiGetDeviceRegistryPropertyW(Devs, Di, Prop, nil, PByte(@Buf[0]),
    SizeOf(Buf), @Req) then
    Result := W2A(PWideChar(@Buf[0]));
end;

procedure DevicesProblemsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Devs: THandle;
  DI: TSPDevInfoData;
  Idx, Status, Problem, DevInst: DWORD;
  InstBuf: array[0..511] of WideChar;
  InstId: String;
  ClsBuf: array[0..255] of WideChar;
  ClsReq: DWORD;
  Nm: String;
  Step: String;
  Arr: TJSONArray;
  Entry: TJSONObject;
  Root, Meta: TJSONObject;
begin
  Devs := SetupDiGetClassDevsW(nil, nil, 0, $00000002 or $00000004);
  if Devs = INVALID_HANDLE_VALUE then
  begin
    Outc := OutcomeFail('devices: SetupDiGetClassDevs failed: ' +
      SysErrorMessage(GetLastError));
    Exit;
  end;
  Arr := TJSONArray.Create;
  try
    Idx := 0;
    while True do
    begin
      Step := 'enum';
      FillChar(DI, SizeOf(DI), 0);
      DI.cbSize := SizeOf(DI);
      if not SetupDiEnumDeviceInfo(Devs, Idx, @DI) then Break;
      Inc(Idx);
      Entry := nil;
      try
        Step := 'instanceId';
        FillChar(InstBuf, SizeOf(InstBuf), 0);
        if not SetupDiGetDeviceInstanceIdW(Devs, @DI, @InstBuf[0],
          Length(InstBuf), nil) then Continue;
        InstId := W2A(PWideChar(@InstBuf[0]));
        Step := 'locate';
        DevInst := 0;
        if CmLocateDevNodeW(DevInst, PWideChar(@InstBuf[0]), 0) <> 0 then Continue;
        Step := 'status';
        Status := 0;
        Problem := 0;
        if CmGetDevNodeStatus(Status, Problem, DevInst, 0) <> 0 then Continue;
        if Problem = 0 then Continue;
        Step := 'name';
        Nm := DevRegistryString(Devs, @DI, $0000000C); // SPDRP_FRIENDLYNAME
        if Nm = '' then Nm := DevRegistryString(Devs, @DI, $00000000); // SPDRP_DEVICEDESC
        if Nm = '' then Nm := InstId;
        Step := 'class';
        Entry := TJSONObject.Create;
        Entry.Elements['name'] := TJSONString.Create(Nm);
        Entry.Elements['instanceId'] := TJSONString.Create(InstId);
        FillChar(ClsBuf, SizeOf(ClsBuf), 0);
        ClsReq := 0;
        if SetupDiClassNameFromGuidW(@DI.ClassGuid, @ClsBuf[0],
          Length(ClsBuf), @ClsReq) then
          Entry.Elements['class'] := TJSONString.Create(W2A(PWideChar(@ClsBuf[0])))
        else
          Entry.Elements['class'] := TJSONNull.Create;
        Step := 'fields';
        Entry.Elements['problemCode'] := TJSONInt64Number.Create(Problem);
        Entry.Elements['problem'] := TJSONString.Create(ProblemText(Problem));
        Entry.Elements['status'] := TJSONInt64Number.Create(Status);
        Arr.Add(Entry);
        Entry := nil;
      except
        on E: Exception do
        begin
          LogWarn('devices.problems entry failed',
            '{"index":' + IntToStr(Integer(Idx)) + ',"step":"' + Step +
            '","error":"' + JsonEscape(E.Message) + '"}');
          if Entry <> nil then Entry.Free;
        end;
      end;
    end;
  finally
    SetupDiDestroyDeviceInfoList(Devs);
  end;
  Root := TJSONObject.Create;
  Root.Elements['total'] := TJSONInt64Number.Create(Arr.Count);
  Root.Elements['devices'] := Arr;
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['total'] := TJSONInt64Number.Create(Arr.Count);
  Outc := OutcomeOk(Meta);
end;

{ ---------------- Windows Update / Defender health ---------------- }

function HealthScript: String;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.Add('$ErrorActionPreference=''SilentlyContinue''');
    L.Add('function Esc($s) { if ($null -eq $s) { return "" } $t = [string]$s; $t = $t.Replace("\", "\\"); $t = $t.Replace(''"'', ''\"''); $t = $t.Replace("`r", " ").Replace("`n", " "); return $t }');
    L.Add('function B($b) { if ($null -eq $b) { return ''null'' } if ($b) { return ''true'' } return ''false'' }');
    L.Add('function S($v) { if ($null -eq $v) { return ''null'' } return ''"'' + (Esc $v) + ''"'' }');
    L.Add('$wuCount = 0; $wuTitles = @()');
    L.Add('try { $sess = New-Object -ComObject Microsoft.Update.Session; $searcher = $sess.CreateUpdateSearcher(); $res = $searcher.Search(''IsInstalled=0''); $wuCount = $res.Updates.Count; foreach ($u in $res.Updates) { if ($wuTitles.Count -lt 20) { $wuTitles += $u.Title } } } catch {}');
    L.Add('$reboot = Test-Path ''HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired''');
    L.Add('$rtp = $null; $av = $null; $sig = $null; $qs = $null; $fs = $null');
    L.Add('try { $mp = Get-MpComputerStatus; $rtp = [bool]$mp.RealTimeProtectionEnabled; $av = [bool]$mp.AntivirusEnabled; if ($mp.AntivirusSignatureLastUpdated) { $sig = "$($mp.AntivirusSignatureLastUpdated)" }; if ($mp.QuickScanEndTime) { $qs = "$($mp.QuickScanEndTime)" }; if ($mp.FullScanEndTime) { $fs = "$($mp.FullScanEndTime)" } } catch { try { $v = (Get-ItemProperty -Path ''HKLM:\SOFTWARE\Microsoft\Windows Defender\Real-Time Protection'' -Name DisableRealtimeMonitoring -ErrorAction Stop).DisableRealtimeMonitoring; $rtp = ($v -eq 0) } catch {} }');
    L.Add('$titlesJson = ($wuTitles | ForEach-Object { ''"'' + (Esc $_) + ''"'' }) -join '',''');
    L.Add('[Console]::WriteLine(' + #39 + '{"pendingUpdates":' + #39 +
      ' + $wuCount + ' + #39 + ',"pendingTitles":[' + #39 + ' + $titlesJson + ' + #39 +
      '],"rebootRequired":' + #39 + ' + (B $reboot) + ' + #39 +
      ',"defender":{"realTimeProtection":' + #39 + ' + (B $rtp) + ' + #39 +
      ',"antivirusEnabled":' + #39 + ' + (B $av) + ' + #39 +
      ',"signatureUpdated":' + #39 + ' + (S $sig) + ' + #39 +
      ',"quickScanEnd":' + #39 + ' + (S $qs) + ' + #39 +
      ',"fullScanEnd":' + #39 + ' + (S $fs) + ' + #39 + '}}' + #39 + ')');
    Result := L.Text;
  finally
    L.Free;
  end;
end;

procedure HealthWindowsJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Script: String;
  WSCommand: WideString;
  WideBytes: RawByteString;
  Encoded: String;
  CmdLine: WideString;
  StdOutText, StdErrText: String;
  ExitCode: Integer;
  Started: Boolean;
  Data: TJSONData;
  Meta: TJSONObject;
begin
  Script := HealthScript;
  WSCommand := AcpToWide(RawByteString(Script));
  SetLength(WideBytes, Length(WSCommand) * 2);
  if Length(WSCommand) > 0 then
    Move(WSCommand[1], WideBytes[1], Length(WideBytes));
  Encoded := B64Encode(WideBytes);
  CmdLine := 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' +
    WideString(Encoded);
  Started := RunCapture(CmdLine, 170000, StdOutText, StdErrText, ExitCode);
  if not Started then
  begin
    Outc := OutcomeFail('health: powershell probe did not start');
    Exit;
  end;
  if ExitCode <> 0 then
  begin
    Outc := OutcomeFail('health: probe exited ' + IntToStr(ExitCode) +
      ' (' + Copy(Trim(StdErrText), 1, 200) + ')');
    Exit;
  end;
  try
    Data := ParseJSONText(RawByteString(Trim(StdOutText)));
  except
    on E: Exception do
    begin
      Outc := OutcomeFail('health: could not parse probe output: ' +
        E.Message + ' (' + Copy(Trim(StdOutText), 1, 120) + ')');
      Exit;
    end;
  end;
  Ctx.StdoutJson(Data);
  Meta := TJSONObject.Create;
  Meta.Elements['pendingUpdates'] := TJSONInt64Number.Create(
    JS_Int(Data, 'pendingUpdates', 0));
  Meta.Elements['rebootRequired'] := TJSONBoolean.Create(
    JS_BoolTrue(Data, 'rebootRequired'));
  Outc := OutcomeOk(Meta);
  Data.Free;
end;

{ ---------------- printers add/remove ---------------- }

function SpoolAddPrinterConnection(name: PWideChar): BOOL; stdcall;
  external 'winspool.drv' name 'AddPrinterConnectionW';
function SpoolAddPrinter(server: PWideChar; level: DWORD;
  info: Pointer): THandle; stdcall;
  external 'winspool.drv' name 'AddPrinterW';
function SpoolDeletePrinter(hPrinter: THandle): BOOL; stdcall;
  external 'winspool.drv' name 'DeletePrinter';

procedure PrintersAddJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Conn, PrinterName, DriverName, PortName, Location, ShareName: String;
  Shared: Boolean;
  Info: TPrinterInfo2W;
  WName, WPort, WDriver, WLoc, WShare: WideString;
  H: THandle;
  Meta: TJSONObject;
begin
  Conn := JS_Str(Params, 'connection', '');
  if Conn <> '' then
  begin
    if not SpoolAddPrinterConnection(PWideChar(WideString(Conn))) then
    begin
      Outc := OutcomeFail(SpoolFail('AddPrinterConnection'));
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['printer'] := TJSONString.Create(Conn);
    Meta.Elements['added'] := TJSONBoolean.Create(True);
    Meta.Elements['connection'] := TJSONBoolean.Create(True);
    Outc := OutcomeOk(Meta);
    Exit;
  end;
  PrinterName := JS_Str(Params, 'printer', '');
  DriverName := JS_Str(Params, 'driver', '');
  PortName := JS_Str(Params, 'port', '');
  Location := JS_Str(Params, 'location', '');
  ShareName := JS_Str(Params, 'shareName', '');
  Shared := JS_BoolTrue(Params, 'shared');
  if PrinterName = '' then
  begin
    Outc := OutcomeFail('printers.add: printer: Required');
    Exit;
  end;
  if DriverName = '' then
  begin
    Outc := OutcomeFail('printers.add: driver: Required for a local/network printer (or use connection for a shared queue)');
    Exit;
  end;
  if PortName = '' then
  begin
    Outc := OutcomeFail('printers.add: port: Required for a local/network printer (or use connection for a shared queue)');
    Exit;
  end;
  WName := WideString(PrinterName);
  WPort := WideString(PortName);
  WDriver := WideString(DriverName);
  WLoc := WideString(Location);
  WShare := WideString(ShareName);
  FillChar(Info, SizeOf(Info), 0);
  Info.pPrinterName := PWideChar(WName);
  Info.pPortName := PWideChar(WPort);
  Info.pDriverName := PWideChar(WDriver);
  Info.pLocation := PWideChar(WLoc);
  Info.pShareName := PWideChar(WShare);
  if Shared then Info.Attributes := Info.Attributes or PRINTER_ATTRIBUTE_SHARED;
  H := SpoolAddPrinter(nil, 2, @Info);
  if H = 0 then
  begin
    Outc := OutcomeFail(SpoolFail('AddPrinter'));
    Exit;
  end;
  SpoolClosePrinter(H);
  Meta := TJSONObject.Create;
  Meta.Elements['printer'] := TJSONString.Create(PrinterName);
  Meta.Elements['added'] := TJSONBoolean.Create(True);
  Outc := OutcomeOk(Meta);
end;

procedure PrintersRemoveJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Printer: String;
  H: THandle;
  Meta: TJSONObject;
begin
  Printer := JS_Str(Params, 'printer', '');
  if Printer = '' then
  begin
    Outc := OutcomeFail('printers.remove: printer: Required');
    Exit;
  end;
  if SameText(Printer, DefaultPrinterName) then
  begin
    Outc := OutcomeFail('printers.remove: cannot remove the default printer (set another default first)');
    Exit;
  end;
  if not OpenPrinterOrFail(Printer, H, Outc) then Exit;
  try
    if not SpoolDeletePrinter(H) then
    begin
      Outc := OutcomeFail(SpoolFail('DeletePrinter'));
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['printer'] := TJSONString.Create(Printer);
    Meta.Elements['removed'] := TJSONBoolean.Create(True);
    Outc := OutcomeOk(Meta);
  finally
    SpoolClosePrinter(H);
  end;
end;

{ ---------------- registry (guarded) ---------------- }

function RegCreateKeyExW(hKey: HKEY; subKey: PWideChar; reserved: DWORD;
  className: PWideChar; options: DWORD; sam: DWORD; sa: Pointer;
  out result: HKEY; disposition: PDWORD): LongInt; stdcall;
  external 'advapi32.dll' name 'RegCreateKeyExW';
function RegSetValueExW(hKey: HKEY; valueName: PWideChar; reserved: DWORD;
  typ: DWORD; data: Pointer; size: DWORD): LongInt; stdcall;
  external 'advapi32.dll' name 'RegSetValueExW';
function RegDeleteValueW(hKey: HKEY; valueName: PWideChar): LongInt; stdcall;
  external 'advapi32.dll' name 'RegDeleteValueW';

const
  KEY_WRITE_ADM = $00020006; // KEY_SET_VALUE | KEY_CREATE_SUB_KEY | STANDARD_RIGHTS_WRITE-ish composite

{ Guardrail: only SOFTWARE subtrees of HKCU/HKLM are reachable. }
function RegistryTarget(Params: TJSONData; Writable: Boolean;
  out Root: HKEY; out Path: String; out KeyHandle: HKEY): Boolean;
var
  RootStr, P: String;
  Up: String;
  WPath: WideString;
  Err: LongInt;
  Disp: DWORD;
begin
  Result := False;
  RootStr := UpperCase(JS_Str(Params, 'root', 'HKCU'));
  Path := JS_Str(Params, 'path', '');
  while (Length(Path) > 0) and (Path[1] = '\') do Delete(Path, 1, 1);
  Up := UpperCase(Path);
  if (Up <> 'SOFTWARE') and (Pos('SOFTWARE\', Up) <> 1) then Exit;
  if RootStr = 'HKLM' then
    Root := HKEY_LOCAL_MACHINE
  else if RootStr = 'HKCU' then
    Root := HKEY_CURRENT_USER
  else
    Exit;
  WPath := WideString(Path);
  KeyHandle := 0;
  if Writable then
    Err := RegCreateKeyExW(Root, PWideChar(WPath), 0, nil, 0, KEY_WRITE_ADM,
      nil, KeyHandle, @Disp)
  else
    Err := RegOpenKeyExW(Root, PWideChar(WPath), 0, KEY_READ_ADM, KeyHandle);
  Result := Err = 0;
end;

procedure RegistryGetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Root: HKEY;
  Path, Name: String;
  HK: HKEY;
  Typ, Size: DWORD;
  Buf: PByte;
  WStr: WideString;
  DwordVal: Cardinal;
  Hex, TypeName: String;
  I: Integer;
  RootObj, Meta: TJSONObject;
begin
  Name := JS_Str(Params, 'name', '');
  if Name = '' then
  begin
    Outc := OutcomeFail('registry.get: name: Required');
    Exit;
  end;
  if not RegistryTarget(Params, False, Root, Path, HK) then
  begin
    Outc := OutcomeFail('registry.get: path not allowed or key not found (only HKCU\\Software\\* and HKLM\\SOFTWARE\\* are readable)');
    Exit;
  end;
  try
    Typ := 0;
    Size := 0;
    if RegQueryValueExW(HK, PWideChar(WideString(Name)), nil, Typ, nil, Size) <> 0 then
    begin
      Outc := OutcomeFail('registry.get: value not found: ' + Name);
      Exit;
    end;
    RootObj := TJSONObject.Create;
    if Root = HKEY_LOCAL_MACHINE then
      RootObj.Elements['root'] := TJSONString.Create('HKLM')
    else
      RootObj.Elements['root'] := TJSONString.Create('HKCU');
    RootObj.Elements['path'] := TJSONString.Create(Path);
    RootObj.Elements['name'] := TJSONString.Create(Name);
    case Typ of
      1: TypeName := 'REG_SZ';
      2: TypeName := 'REG_EXPAND_SZ';
      3: TypeName := 'REG_BINARY';
      4: TypeName := 'REG_DWORD';
    else
      TypeName := 'type-' + IntToStr(Integer(Typ));
    end;
    RootObj.Elements['type'] := TJSONString.Create(TypeName);
    if Typ = 4 then
    begin
      DwordVal := 0;
      Size := SizeOf(DwordVal);
      if RegQueryValueExW(HK, PWideChar(WideString(Name)), nil, Typ,
        @DwordVal, Size) = 0 then
        RootObj.Elements['value'] := TJSONInt64Number.Create(DwordVal);
    end
    else if (Typ = 1) or (Typ = 2) then
    begin
      if Size > 65536 then
      begin
        Outc := OutcomeFail('registry.get: value too large (' +
          IntToStr(Integer(Size)) + ' bytes)');
        RootObj.Free;
        Exit;
      end;
      GetMem(Buf, Size);
      try
        if RegQueryValueExW(HK, PWideChar(WideString(Name)), nil, Typ,
          Buf, Size) = 0 then
        begin
          SetString(WStr, PWideChar(Buf), Size div 2);
          while (Length(WStr) > 0) and (WStr[Length(WStr)] = #0) do
            SetLength(WStr, Length(WStr) - 1);
          RootObj.Elements['value'] := TJSONString.Create(WideToAcp(WStr));
        end;
      finally
        FreeMem(Buf);
      end;
    end
    else if Typ = 3 then
    begin
      if Size > 4096 then
      begin
        Outc := OutcomeFail('registry.get: binary value too large (' +
          IntToStr(Integer(Size)) + ' bytes)');
        RootObj.Free;
        Exit;
      end;
      GetMem(Buf, Size);
      try
        Hex := '';
        if RegQueryValueExW(HK, PWideChar(WideString(Name)), nil, Typ,
          Buf, Size) = 0 then
          for I := 0 to Integer(Size) - 1 do
            Hex := Hex + IntToHex(Buf[I], 2);
        RootObj.Elements['value'] := TJSONString.Create(Hex);
      finally
        FreeMem(Buf);
      end;
    end
    else
    begin
      Outc := OutcomeFail('registry.get: unsupported value type ' + TypeName);
      RootObj.Free;
      Exit;
    end;
    Ctx.StdoutJson(RootObj);
    RootObj.Free;
    Meta := TJSONObject.Create;
    Meta.Elements['type'] := TJSONString.Create(TypeName);
    Outc := OutcomeOk(Meta);
  finally
    RegCloseKey(HK);
  end;
end;

procedure RegistrySetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Root: HKEY;
  Path, Name, TypStr, ValStr: String;
  HK: HKEY;
  Typ: DWORD;
  WVal: WideString;
  DwordVal: Cardinal;
  Err: LongInt;
  Meta: TJSONObject;
begin
  Name := JS_Str(Params, 'name', '');
  TypStr := LowerCase(JS_Str(Params, 'type', 'string'));
  if Name = '' then
  begin
    Outc := OutcomeFail('registry.set: name: Required');
    Exit;
  end;
  if not RegistryTarget(Params, True, Root, Path, HK) then
  begin
    Outc := OutcomeFail('registry.set: path not allowed or cannot create (only HKCU\\Software\\* and HKLM\\SOFTWARE\\* are writable)');
    Exit;
  end;
  try
    if TypStr = 'dword' then
    begin
      DwordVal := Cardinal(JS_Int(Params, 'value', 0));
      Err := RegSetValueExW(HK, PWideChar(WideString(Name)), 0, 4,
        @DwordVal, SizeOf(DwordVal));
      Typ := 4;
    end
    else
    begin
      ValStr := JS_Str(Params, 'value', '');
      WVal := AcpToWide(RawByteString(ValStr));
      if TypStr = 'expand' then Typ := 2 else Typ := 1;
      Err := RegSetValueExW(HK, PWideChar(WideString(Name)), 0, Typ,
        PWideChar(WVal), (Length(WVal) + 1) * 2);
    end;
    if Err <> 0 then
    begin
      Outc := OutcomeFail('registry.set: RegSetValueExW failed (error ' +
        IntToStr(Integer(Err)) + ')');
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['set'] := TJSONBoolean.Create(True);
    Outc := OutcomeOk(Meta);
  finally
    RegCloseKey(HK);
  end;
end;

procedure RegistryDeleteJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Root: HKEY;
  Path, Name: String;
  HK: HKEY;
  Meta: TJSONObject;
begin
  Name := JS_Str(Params, 'name', '');
  if Name = '' then
  begin
    Outc := OutcomeFail('registry.delete: name: Required');
    Exit;
  end;
  if not RegistryTarget(Params, True, Root, Path, HK) then
  begin
    Outc := OutcomeFail('registry.delete: path not allowed or cannot open (only HKCU\\Software\\* and HKLM\\SOFTWARE\\* are writable)');
    Exit;
  end;
  try
    if RegDeleteValueW(HK, PWideChar(WideString(Name))) <> 0 then
    begin
      Outc := OutcomeFail('registry.delete: value not found or access denied: ' + Name);
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['deleted'] := TJSONBoolean.Create(True);
    Outc := OutcomeOk(Meta);
  finally
    RegCloseKey(HK);
  end;
end;

end.
