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
procedure ServicesListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure ServicesStartJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure ServicesStopJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure TasksListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure EventLogJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure DiskHealthJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure UpdatesPendingJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure ClipboardGetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure ClipboardSetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure NetInfoJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
{ MAC addresses (colon format) of the machine's adapters, for the hello
  frame so the hub can Wake-on-LAN a machine that is currently offline. }
function AdapterMacList: TStringList;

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

{ ---------------- native jobs: services / tasks / eventlog / disk /
  updates / clipboard / network (no PowerShell dependency) ---------------- }

function SvcFail(const Step: String): String;
begin
  Result := 'services: ' + Step + ' failed: ' + SysErrorMessage(GetLastError);
end;

function SvcStateName(S: Cardinal): String;
begin
  case S of
    1: Result := 'stopped';
    2: Result := 'start-pending';
    3: Result := 'stop-pending';
    4: Result := 'running';
    5: Result := 'continue-pending';
    6: Result := 'pause-pending';
    7: Result := 'paused';
  else
    Result := 'unknown-' + IntToStr(Integer(S));
  end;
end;

function SvcStartTypeName(S: Cardinal): String;
begin
  case S of
    0: Result := 'boot';
    1: Result := 'system';
    2: Result := 'auto';
    3: Result := 'manual';
    4: Result := 'disabled';
  else
    Result := 'unknown-' + IntToStr(Integer(S));
  end;
end;

type
  TSvcHandle = THandle;
  TServiceStatusProcessRec = record
    dwServiceType: DWORD;
    dwCurrentState: DWORD;
    dwControlsAccepted: DWORD;
    dwWin32ExitCode: DWORD;
    dwServiceSpecificExitCode: DWORD;
    dwCheckPoint: DWORD;
    dwWaitHint: DWORD;
    dwProcessId: DWORD;
    dwServiceFlags: DWORD;
  end;
  TEnumSvcStatusProcessW = record
    lpServiceName: PWideChar;
    lpDisplayName: PWideChar;
    ServiceStatusProcess: TServiceStatusProcessRec;
  end;
  TEnumSvcArray = array[0..100000] of TEnumSvcStatusProcessW;
  PEnumSvcArray = ^TEnumSvcArray;
  TQueryServiceConfigWRec = record
    dwServiceType: DWORD;
    dwStartType: DWORD;
    dwErrorControl: DWORD;
    lpBinaryPathName: PWideChar;
    lpLoadOrderGroup: PWideChar;
    dwTagId: DWORD;
    lpDependencies: PWideChar;
    lpServiceStartName: PWideChar;
    lpDisplayName: PWideChar;
  end;
  PQueryServiceConfigWRec = ^TQueryServiceConfigWRec;
  TServiceStatusRec = record
    dwServiceType: DWORD;
    dwCurrentState: DWORD;
    dwControlsAccepted: DWORD;
    dwWin32ExitCode: DWORD;
    dwServiceSpecificExitCode: DWORD;
    dwCheckPoint: DWORD;
    dwWaitHint: DWORD;
  end;

const
  SC_MANAGER_CONNECT_ADM = $0001;
  SC_MANAGER_ENUMERATE_SERVICES_ADM = $0004;
  SERVICE_QUERY_CONFIG_ADM = $0001;
  SERVICE_QUERY_STATUS_ADM = $0004;
  SERVICE_START_ADM = $0010;
  SERVICE_STOP_ADM = $0020;
  SERVICE_CONTROL_STOP_ADM = 1;
  SERVICE_WIN32_ADM = $00000030; // SERVICE_WIN32_SHARE_PROCESS|OWN_PROCESS is $30
  SERVICE_ACTIVE_ADM = $00000001;
  SERVICE_INACTIVE_ADM = $00000002;
  ERROR_MORE_DATA_ADM = 234;
  ERROR_SERVICE_ALREADY_RUNNING_ADM = 1056;
  ERROR_SERVICE_NOT_ACTIVE_ADM = 1062;

function SvcOpenManager(machine: PWideChar; db: PWideChar; access: DWORD): TSvcHandle;
  stdcall; external 'advapi32.dll' name 'OpenSCManagerW';
function SvcEnumServices(h: TSvcHandle; svcType: DWORD; svcState: DWORD;
  buf: Pointer; size: DWORD; out needed: DWORD; out count: DWORD;
  out resume: DWORD): BOOL;
  stdcall; external 'advapi32.dll' name 'EnumServicesStatusExW';
function SvcOpenService(h: TSvcHandle; name: PWideChar; access: DWORD): TSvcHandle;
  stdcall; external 'advapi32.dll' name 'OpenServiceW';
function SvcStartService(h: TSvcHandle; argc: DWORD; argv: Pointer): BOOL;
  stdcall; external 'advapi32.dll' name 'StartServiceW';
function SvcControlService(h: TSvcHandle; ctrl: DWORD; out status: TServiceStatusRec): BOOL;
  stdcall; external 'advapi32.dll' name 'ControlService';
function SvcQueryStatus(h: TSvcHandle; out status: TServiceStatusRec): BOOL;
  stdcall; external 'advapi32.dll' name 'QueryServiceStatus';
function SvcQueryConfig(h: TSvcHandle; buf: Pointer; size: DWORD; out needed: DWORD): BOOL;
  stdcall; external 'advapi32.dll' name 'QueryServiceConfigW';
function SvcCloseService(h: TSvcHandle): BOOL;
  stdcall; external 'advapi32.dll' name 'CloseServiceHandle';

function SvcStartTypeOf(const SvcName: String): String;
var
  Mgr, Svc: TSvcHandle;
  Buf: Pointer;
  Size, Needed: DWORD;
  Cfg: ^TQueryServiceConfigWRec;
  Tries: Integer;
begin
  Result := '';
  Mgr := SvcOpenManager(nil, nil, SC_MANAGER_CONNECT_ADM);
  if Mgr = 0 then Exit;
  try
    Svc := SvcOpenService(Mgr, PWideChar(WideString(SvcName)), SERVICE_QUERY_CONFIG_ADM);
    if Svc = 0 then Exit;
    try
      Size := 16384;
      Buf := nil;
      for Tries := 1 to 4 do
      begin
        ReallocMem(Buf, Size);
        Needed := 0;
        if SvcQueryConfig(Svc, Buf, Size, Needed) then
        begin
          Cfg := PQueryServiceConfigWRec(Buf);
          Result := SvcStartTypeName(Cfg^.dwStartType);
          Break;
        end;
        if Needed > Size then Size := Needed else Break;
      end;
      ReallocMem(Buf, 0);
    finally
      SvcCloseService(Svc);
    end;
  finally
    SvcCloseService(Mgr);
  end;
end;

procedure ServicesListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Filter, StateName: String;
  Limit: Integer;
  Mgr: TSvcHandle;
  States: array[0..1] of DWORD;
  StateCount, SI: Integer;
  Buf: Pointer;
  Size, Needed, Count, Resume, Total: DWORD;
  Items: ^TEnumSvcArray;
  I: Integer;
  NameS, DisplayS: String;
  Obj: TJSONObject;
  Root, Meta: TJSONObject;
  Arr: TJSONArray;
  StateCode: DWORD;
begin
  Filter := LowerCase(JS_Str(Params, 'filter', ''));
  StateName := LowerCase(JS_Str(Params, 'state', ''));
  Limit := Integer(JS_Int(Params, 'limit', 500));
  if Limit <= 0 then Limit := 500;
  StateCount := 0;
  if StateName = '' then
  begin
    States[0] := SERVICE_ACTIVE_ADM;
    States[1] := SERVICE_INACTIVE_ADM;
    StateCount := 2;
  end
  else
  begin
    StateCode := 0;
    if StateName = 'running' then StateCode := 4
    else if StateName = 'stopped' then StateCode := 1
    else if StateName = 'paused' then StateCode := 7
    else if (StateName = 'active') then StateCode := SERVICE_ACTIVE_ADM
    else if (StateName = 'inactive') then StateCode := SERVICE_INACTIVE_ADM;
    if StateCode = 0 then
    begin
      Outc := OutcomeFail('services.list: state must be running|stopped|paused|active|inactive');
      Exit;
    end;
    if (StateCode = SERVICE_ACTIVE_ADM) or (StateCode = SERVICE_INACTIVE_ADM) then
    begin
      States[0] := StateCode;
      StateCount := 1;
    end
    else
    begin
      { exact service state: enumerate active and match dwCurrentState }
      States[0] := SERVICE_ACTIVE_ADM;
      States[1] := SERVICE_INACTIVE_ADM;
      StateCount := 2;
    end;
  end;

  Mgr := SvcOpenManager(nil, nil, SC_MANAGER_ENUMERATE_SERVICES_ADM or SC_MANAGER_CONNECT_ADM);
  if Mgr = 0 then
  begin
    Outc := OutcomeFail(SvcFail('OpenSCManager'));
    Exit;
  end;
  Arr := TJSONArray.Create;
  Total := 0;
  try
    for SI := 0 to StateCount - 1 do
    begin
      Buf := nil;
      Size := 0;
      Needed := 0;
      Count := 0;
      Resume := 0;
      SvcEnumServices(Mgr, SERVICE_WIN32_ADM, States[SI], nil, 0, Needed, Count, Resume);
      if Needed = 0 then Continue;
      Size := Needed;
      GetMem(Buf, Size);
      try
        Resume := 0;
        if not SvcEnumServices(Mgr, SERVICE_WIN32_ADM, States[SI], Buf, Size,
          Needed, Count, Resume) then
        begin
          Outc := OutcomeFail(SvcFail('EnumServicesStatusEx'));
          Exit;
        end;
        Items := PEnumSvcArray(Buf);
        for I := 0 to Integer(Count) - 1 do
        begin
          NameS := W2A(Items^[I].lpServiceName);
          DisplayS := W2A(Items^[I].lpDisplayName);
          if (StateName <> '') and (StateCode > 2) and
            (Items^[I].ServiceStatusProcess.dwCurrentState <> StateCode) then
            Continue;
          Inc(Total);
          if (Filter <> '') and (Pos(Filter, LowerCase(NameS)) = 0) and
            (Pos(Filter, LowerCase(DisplayS)) = 0) then
            Continue;
          if Arr.Count >= Limit then Continue;
          Obj := TJSONObject.Create;
          Obj.Elements['name'] := TJSONString.Create(NameS);
          Obj.Elements['display'] := TJSONString.Create(DisplayS);
          Obj.Elements['state'] := TJSONString.Create(
            SvcStateName(Items^[I].ServiceStatusProcess.dwCurrentState));
          Obj.Elements['type'] := TJSONInt64Number.Create(
            Int64(Items^[I].ServiceStatusProcess.dwServiceType));
          Obj.Elements['pid'] := TJSONInt64Number.Create(
            Int64(Items^[I].ServiceStatusProcess.dwProcessId));
          Obj.Elements['startType'] := TJSONString.Create(SvcStartTypeOf(NameS));
          Arr.Add(Obj);
        end;
      finally
        FreeMem(Buf);
      end;
    end;
  finally
    SvcCloseService(Mgr);
  end;
  Root := TJSONObject.Create;
  Root.Elements['services'] := Arr;
  Root.Elements['total'] := TJSONInt64Number.Create(Int64(Total));
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['count'] := TJSONInt64Number.Create(Int64(Arr.Count));
  Meta.Elements['total'] := TJSONInt64Number.Create(Int64(Total));
  Outc := OutcomeOk(Meta);
end;

procedure ServicesActionJob(const Kind: String; Params: TJSONData; Ctx: TJobContext;
  var Outc: TJobOutcome);
var
  SvcName: String;
  Mgr, Svc: TSvcHandle;
  Status: TServiceStatusRec;
  Err: Cardinal;
  Meta: TJSONObject;
begin
  SvcName := JS_Str(Params, 'name', '');
  if SvcName = '' then
  begin
    Outc := OutcomeFail('services.' + Kind + ': name: Required');
    Exit;
  end;
  Mgr := SvcOpenManager(nil, nil, SC_MANAGER_CONNECT_ADM);
  if Mgr = 0 then
  begin
    Outc := OutcomeFail(SvcFail('OpenSCManager'));
    Exit;
  end;
  try
    if Kind = 'start' then
      Svc := SvcOpenService(Mgr, PWideChar(WideString(SvcName)), SERVICE_START_ADM or SERVICE_QUERY_STATUS_ADM)
    else
      Svc := SvcOpenService(Mgr, PWideChar(WideString(SvcName)), SERVICE_STOP_ADM or SERVICE_QUERY_STATUS_ADM);
    if Svc = 0 then
    begin
      Outc := OutcomeFail(SvcFail('OpenService(' + SvcName + ')'));
      Exit;
    end;
    try
      if Kind = 'start' then
      begin
        if not SvcStartService(Svc, 0, nil) then
        begin
          Err := GetLastError;
          if Err <> ERROR_SERVICE_ALREADY_RUNNING_ADM then
          begin
            Outc := OutcomeFail('services: StartService(' + SvcName + ') failed: ' +
              SysErrorMessage(Err));
            Exit;
          end;
        end;
      end
      else
      begin
        if not SvcControlService(Svc, SERVICE_CONTROL_STOP_ADM, Status) then
        begin
          Err := GetLastError;
          if Err <> ERROR_SERVICE_NOT_ACTIVE_ADM then
          begin
            Outc := OutcomeFail('services: ControlService(stop ' + SvcName + ') failed: ' +
              SysErrorMessage(Err));
            Exit;
          end;
        end;
      end;
      Meta := TJSONObject.Create;
      Meta.Elements['name'] := TJSONString.Create(SvcName);
      Meta.Elements['action'] := TJSONString.Create(Kind);
      if SvcQueryStatus(Svc, Status) then
        Meta.Elements['state'] := TJSONString.Create(SvcStateName(Status.dwCurrentState))
      else
        Meta.Elements['state'] := TJSONNull.Create;
      Outc := OutcomeOk(Meta);
    finally
      SvcCloseService(Svc);
    end;
  finally
    SvcCloseService(Mgr);
  end;
end;

procedure ServicesStartJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
begin
  ServicesActionJob('start', Params, Ctx, Outc);
end;

procedure ServicesStopJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
begin
  ServicesActionJob('stop', Params, Ctx, Outc);
end;

{ ---------------- scheduled tasks (schtasks CSV, positional columns) ---------------- }

function SplitCsvLine(const S: String): TStringList;
var
  I: Integer;
  Cur: String;
  InQ: Boolean;
  C: Char;
begin
  Result := TStringList.Create;
  Cur := '';
  InQ := False;
  I := 1;
  while I <= Length(S) do
  begin
    C := S[I];
    if InQ then
    begin
      if C = '"' then
      begin
        if (I < Length(S)) and (S[I + 1] = '"') then
        begin
          Cur := Cur + '"';
          Inc(I);
        end
        else
          InQ := False;
      end
      else
        Cur := Cur + C;
    end
    else if C = '"' then
      InQ := True
    else if C = ',' then
    begin
      Result.Add(Cur);
      Cur := '';
    end
    else
      Cur := Cur + C;
    Inc(I);
  end;
  Result.Add(Cur);
end;

procedure TasksListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Filter: String;
  Limit: Integer;
  StdOutText, StdErrText: String;
  ExitCode: Integer;
  Started: Boolean;
  Lines, Fields: TStringList;
  I: Integer;
  Root, Meta, Obj: TJSONObject;
  Arr: TJSONArray;
  Total: Integer;
  function Field(Idx: Integer): String;
  begin
    if (Idx >= 0) and (Idx < Fields.Count) then Result := Fields[Idx] else Result := '';
  end;
begin
  Filter := LowerCase(JS_Str(Params, 'filter', ''));
  Limit := Integer(JS_Int(Params, 'limit', 1000));
  if Limit <= 0 then Limit := 1000;
  Started := RunCapture('schtasks.exe /query /fo CSV /v', 90000, StdOutText, StdErrText, ExitCode);
  if not Started then
  begin
    Outc := OutcomeFail('tasks.list: schtasks did not start');
    Exit;
  end;
  if ExitCode <> 0 then
  begin
    Outc := OutcomeFail('tasks.list: schtasks exited ' + IntToStr(ExitCode) +
      ' (' + Copy(Trim(StdErrText), 1, 200) + ')');
    Exit;
  end;
  Lines := TStringList.Create;
  Arr := TJSONArray.Create;
  Total := 0;
  try
    Lines.Text := StdOutText;
    for I := 1 to Lines.Count - 1 do
    begin
      if Trim(Lines[I]) = '' then Continue;
      Fields := SplitCsvLine(Lines[I]);
      try
        Inc(Total);
        if (Filter <> '') and (Pos(Filter, LowerCase(Field(0))) = 0) then Continue;
        if Arr.Count >= Limit then Continue;
        { Positional columns are locale-independent (only headers localize):
          0=name 1=next run 2=status 3=last run 4=last result. }
        Obj := TJSONObject.Create;
        Obj.Elements['name'] := TJSONString.Create(Field(0));
        Obj.Elements['nextRun'] := TJSONString.Create(Field(1));
        Obj.Elements['status'] := TJSONString.Create(Field(2));
        Obj.Elements['lastRun'] := TJSONString.Create(Field(3));
        Obj.Elements['lastResult'] := TJSONString.Create(Field(4));
        Arr.Add(Obj);
      finally
        Fields.Free;
      end;
    end;
  finally
    Lines.Free;
  end;
  Root := TJSONObject.Create;
  Root.Elements['tasks'] := Arr;
  Root.Elements['total'] := TJSONInt64Number.Create(Int64(Total));
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['count'] := TJSONInt64Number.Create(Int64(Arr.Count));
  Meta.Elements['total'] := TJSONInt64Number.Create(Int64(Total));
  Outc := OutcomeOk(Meta);
end;

{ ---------------- event log ---------------- }

const
  EVENTLOG_SEQUENTIAL_READ_ADM = $0001;
  EVENTLOG_BACKWARDS_READ_ADM = $0004;
  EV_HEADER_SIZE = 56; // EVENTLOGRECORD fixed part, strings follow

function EvOpenLog(serverName: PWideChar; logName: PWideChar; access: DWORD): THandle;
  stdcall; external 'advapi32.dll' name 'OpenEventLogW';
function EvReadLog(h: THandle; flags: DWORD; rec: DWORD; buf: Pointer; size: DWORD;
  out readBytes: DWORD; out minToRead: DWORD): BOOL;
  stdcall; external 'advapi32.dll' name 'ReadEventLogW';
function EvCloseLog(h: THandle): BOOL;
  stdcall; external 'advapi32.dll' name 'CloseEventLog';

function EvTypeName(T: Word): String;
begin
  case T of
    1: Result := 'error';
    2: Result := 'warning';
    4: Result := 'information';
    8: Result := 'audit-success';
    16: Result := 'audit-failure';
  else
    Result := 'type-' + IntToStr(Integer(T));
  end;
end;

function EvTimeStr(UnixSec: Cardinal): String;
begin
  Result := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss"Z"', 25569 + (UnixSec / 86400));
end;

procedure EventLogJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  LogName, Level: String;
  Want: Integer;
  WLog: WideString;
  H: THandle;
  Buf: PByte;
  BufSize: DWORD;
  BytesRead, MinToRead: DWORD;
  Err: Cardinal;
  Off: Cardinal;
  RecLen, StrOff: DWORD;
  EvType, NumStr: Word;
  TypeFilter: Integer;
  Scanned, I: Integer;
  Src: WideString;
  StrList: TStringList;
  Cur: PByte;
  WS: WideString;
  Root, Meta, Obj: TJSONObject;
  Arr: TJSONArray;
  Msg: String;
  J: Integer;
  function RDWord(At: Cardinal): Cardinal;
  begin
    Result := PCardinal(Buf + Off + At)^;
  end;
begin
  LogName := JS_Str(Params, 'log', 'System');
  if LogName = '' then LogName := 'System';
  Level := LowerCase(JS_Str(Params, 'level', ''));
  TypeFilter := 0;
  if Level = 'error' then TypeFilter := 1
  else if Level = 'warning' then TypeFilter := 2
  else if Level = 'information' then TypeFilter := 4
  else if (Level <> '') and (Level <> 'all') then
  begin
    Outc := OutcomeFail('eventlog.query: level must be error|warning|information|all');
    Exit;
  end;
  Want := Integer(JS_Int(Params, 'count', 20));
  if Want < 1 then Want := 1;
  if Want > 200 then Want := 200;

  WLog := WideString(LogName);
  H := EvOpenLog(nil, PWideChar(WLog), GENERIC_READ);
  if H = 0 then
  begin
    // Some builds want READ_CONTROL instead; retry with that mask.
    H := EvOpenLog(nil, PWideChar(WLog), $00020000);
  end;
  if H = 0 then
  begin
    Outc := OutcomeFail('eventlog: OpenEventLog(' + LogName + ') failed: ' +
      SysErrorMessage(GetLastError));
    Exit;
  end;

  Arr := TJSONArray.Create;
  Scanned := 0;
  BufSize := 65536;
  GetMem(Buf, BufSize);
  try
    while Arr.Count < Want do
    begin
      BytesRead := 0;
      MinToRead := 0;
      if not EvReadLog(H, EVENTLOG_SEQUENTIAL_READ_ADM or EVENTLOG_BACKWARDS_READ_ADM,
        0, Buf, BufSize, BytesRead, MinToRead) then
      begin
        Err := GetLastError;
        if (Arr.Count = 0) and (Err <> 259) then // ERROR_NO_MORE_ITEMS = 259: empty log is fine above
          Outc := OutcomeFail('eventlog: ReadEventLog failed: ' + SysErrorMessage(Err));
        Break;
      end;
      if BytesRead = 0 then Break;
      Off := 0;
      while (Off + EV_HEADER_SIZE <= BytesRead) and (Arr.Count < Want) and (Scanned < 2000) do
      begin
        RecLen := RDWord(0);
        if (RecLen = 0) or (Off + RecLen > BytesRead) then Break;
        Inc(Scanned);
        EvType := PWord(Buf + Off + 24)^;
        NumStr := PWord(Buf + Off + 26)^;
        if (TypeFilter = 0) or (Integer(EvType) = TypeFilter) then
        begin
          Src := WideString(PWideChar(Buf + Off + EV_HEADER_SIZE));
          StrOff := RDWord(44);
          StrList := TStringList.Create;
          try
            Cur := Buf + Off + StrOff;
            for J := 1 to Integer(NumStr) do
            begin
              if Cardinal(Cur - (Buf + Off)) + 2 > RecLen then Break;
              WS := WideString(PWideChar(Cur));
              StrList.Add(WideToAcp(WS));
              Inc(Cur, (Length(WS) + 1) * 2);
            end;
            Msg := '';
            for J := 0 to StrList.Count - 1 do
            begin
              if Msg <> '' then Msg := Msg + ' ';
              Msg := Msg + StrList[J];
            end;
            Obj := TJSONObject.Create;
            Obj.Elements['time'] := TJSONString.Create(EvTimeStr(RDWord(12)));
            Obj.Elements['record'] := TJSONInt64Number.Create(Int64(RDWord(8)));
            Obj.Elements['eventId'] := TJSONInt64Number.Create(Int64(RDWord(20) and $FFFF));
            Obj.Elements['type'] := TJSONString.Create(EvTypeName(EvType));
            Obj.Elements['source'] := TJSONString.Create(WideToAcp(Src));
            Obj.Elements['message'] := TJSONString.Create(Msg);
            Arr.Add(Obj);
          finally
            StrList.Free;
          end;
        end;
        Inc(Off, RecLen);
      end;
      if (BytesRead = 0) or (Off = 0) then Break;
    end;
  finally
    FreeMem(Buf);
    EvCloseLog(H);
  end;
  if (not Outc.Ok) and (Outc.ErrorText <> '') and (Arr.Count = 0) then
  begin
    Arr.Free;
    Exit; // failure already set above
  end;
  Root := TJSONObject.Create;
  Root.Elements['log'] := TJSONString.Create(LogName);
  Root.Elements['events'] := Arr;
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['count'] := TJSONInt64Number.Create(Int64(Arr.Count));
  Meta.Elements['scanned'] := TJSONInt64Number.Create(Int64(Scanned));
  Outc := OutcomeOk(Meta);
end;

{ ---------------- disks ---------------- }

function DriveTypeName(T: Cardinal): String;
begin
  case T of
    0: Result := 'unknown';
    1: Result := 'no-root';
    2: Result := 'removable';
    3: Result := 'fixed';
    4: Result := 'network';
    5: Result := 'cdrom';
    6: Result := 'ramdisk';
  else
    Result := 'type-' + IntToStr(Integer(T));
  end;
end;

procedure DiskHealthJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Buf: array[0..4095] of WideChar;
  Sz: DWORD;
  P: PWideChar;
  RootName: String;
  LabelBuf: array[0..255] of WideChar;
  Serial: DWORD;
  MaxComp, Flags: DWORD;
  FreeAvail, TotalB, TotalFree: Int64;
  Arr: TJSONArray;
  Obj, Root, Meta: TJSONObject;
begin
  Arr := TJSONArray.Create;
  Sz := GetLogicalDriveStringsW(4096, @Buf[0]);
  P := @Buf[0];
  while (Sz > 0) and (P^ <> #0) do
  begin
    RootName := WideToAcp(WideString(P));
    Obj := TJSONObject.Create;
    Obj.Elements['drive'] := TJSONString.Create(RootName);
    Obj.Elements['type'] := TJSONString.Create(DriveTypeName(
      GetDriveTypeW(PWideChar(WideString(RootName)))));
    FillChar(LabelBuf, SizeOf(LabelBuf), 0);
    Serial := 0;
    if GetVolumeInformationW(PWideChar(WideString(RootName)), @LabelBuf[0],
      Length(LabelBuf), @Serial, @MaxComp, @Flags, nil, 0) then
    begin
      Obj.Elements['label'] := TJSONString.Create(WideToAcp(WideString(LabelBuf)));
      Obj.Elements['serial'] := TJSONString.Create(Format('%.8x', [Serial]));
    end
    else
    begin
      Obj.Elements['label'] := TJSONString.Create('');
      Obj.Elements['serial'] := TJSONNull.Create;
    end;
    FreeAvail := 0;
    TotalB := 0;
    TotalFree := 0;
    if GetDiskFreeSpaceExW(PWideChar(WideString(RootName)), @FreeAvail, @TotalB, @TotalFree) then
    begin
      Obj.Elements['totalBytes'] := TJSONInt64Number.Create(TotalB);
      Obj.Elements['freeBytes'] := TJSONInt64Number.Create(TotalFree);
      Obj.Elements['freeForCallerBytes'] := TJSONInt64Number.Create(FreeAvail);
      if TotalB > 0 then
        Obj.Elements['freePercent'] := TJSONFloatNumber.Create(
          (TotalFree * 100) / TotalB);
    end
    else
    begin
      Obj.Elements['totalBytes'] := TJSONNull.Create;
      Obj.Elements['freeBytes'] := TJSONNull.Create;
    end;
    Arr.Add(Obj);
    Inc(P, Length(WideString(P)) + 1);
  end;
  Root := TJSONObject.Create;
  Root.Elements['drives'] := Arr;
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['count'] := TJSONInt64Number.Create(Int64(Arr.Count));
  Outc := OutcomeOk(Meta);
end;

{ ---------------- pending updates / reboot (registry flags, no PS) ---------------- }

function RegKeyExistsAdm(Root: HKEY; const Path: String): Boolean;
var
  HK: HKEY;
begin
  Result := False;
  if RegOpenKeyExW(Root, PWideChar(WideString(Path)), 0, KEY_READ_ADM, HK) = 0 then
  begin
    RegCloseKey(HK);
    Result := True;
  end;
end;

procedure UpdatesPendingJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  CbsPend, WuPend, RenPend: Boolean;
  HK: HKEY;
  Typ, Size: DWORD;
  Root, Meta: TJSONObject;
begin
  CbsPend := RegKeyExistsAdm(HKEY_LOCAL_MACHINE,
    'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending');
  WuPend := RegKeyExistsAdm(HKEY_LOCAL_MACHINE,
    'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired');
  RenPend := False;
  if RegOpenKeyExW(HKEY_LOCAL_MACHINE,
    PWideChar(WideString('SYSTEM\CurrentControlSet\Control\Session Manager')),
    0, KEY_READ_ADM, HK) = 0 then
  try
    Size := 0;
    if RegQueryValueExW(HK,
      PWideChar(WideString('PendingFileRenameOperations')), nil, Typ, nil, Size) = 0 then
      RenPend := Size > 0;
  finally
    RegCloseKey(HK);
  end;
  Root := TJSONObject.Create;
  Root.Elements['rebootRequired'] := TJSONBoolean.Create(CbsPend or WuPend);
  Root.Elements['cbsRebootPending'] := TJSONBoolean.Create(CbsPend);
  Root.Elements['wuRebootRequired'] := TJSONBoolean.Create(WuPend);
  Root.Elements['pendingFileRenames'] := TJSONBoolean.Create(RenPend);
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['rebootRequired'] := TJSONBoolean.Create(CbsPend or WuPend);
  Outc := OutcomeOk(Meta);
end;

{ ---------------- clipboard (user session) ---------------- }

const
  CF_TEXT_ADM = 1;
  CF_UNICODETEXT_ADM = 13;

{ NOTE: do not import IsClipboardFormat from user32.dll — it is missing
  from some Windows user32 builds and the loader then refuses to start
  the process at all (entry point not found). GetClipboardData returning
  0 already means "format not available", so no format probe is needed. }

procedure ClipboardGetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Root, Meta: TJSONObject;
  H: THandle;
  P: Pointer;
  WS: WideString;
  AnsiBuf: array[0..65535] of AnsiChar;
  S: String;
  I: Integer;
begin
  Root := TJSONObject.Create;
  if not OpenClipboard(0) then
  begin
    Root.Elements['available'] := TJSONBoolean.Create(False);
    Root.Elements['text'] := TJSONString.Create('');
    Root.Elements['format'] := TJSONString.Create('none');
    Ctx.StdoutJson(Root);
    Root.Free;
    Outc := OutcomeFail('clipboard: cannot open clipboard (no interactive desktop session?)');
    Exit;
  end;
  try
    H := GetClipboardData(CF_UNICODETEXT_ADM);
    if H <> 0 then
    begin
        P := GlobalLock(H);
        if P <> nil then
        try
          WS := WideString(PWideChar(P));
          Root.Elements['available'] := TJSONBoolean.Create(True);
          Root.Elements['format'] := TJSONString.Create('unicode');
          Root.Elements['text'] := TJSONString.Create(WideToAcp(WS));
          Ctx.StdoutJson(Root);
          Root.Free;
          Meta := TJSONObject.Create;
          Meta.Elements['chars'] := TJSONInt64Number.Create(Int64(Length(WS)));
          Outc := OutcomeOk(Meta);
          Exit;
        finally
          GlobalUnlock(H);
        end;
    end;
    H := GetClipboardData(CF_TEXT_ADM);
    if H <> 0 then
    begin
        P := GlobalLock(H);
        if P <> nil then
        try
          S := '';
          for I := 0 to 65535 do
          begin
            if PAnsiChar(P)[I] = #0 then Break;
            S := S + PAnsiChar(P)[I];
          end;
          Root.Elements['available'] := TJSONBoolean.Create(True);
          Root.Elements['format'] := TJSONString.Create('ansi');
          Root.Elements['text'] := TJSONString.Create(S);
          Ctx.StdoutJson(Root);
          Root.Free;
          Meta := TJSONObject.Create;
          Meta.Elements['chars'] := TJSONInt64Number.Create(Int64(Length(S)));
          Outc := OutcomeOk(Meta);
          Exit;
        finally
          GlobalUnlock(H);
        end;
    end;
    Root.Elements['available'] := TJSONBoolean.Create(False);
    Root.Elements['format'] := TJSONString.Create('none');
    Root.Elements['text'] := TJSONString.Create('');
    Ctx.StdoutJson(Root);
    Root.Free;
    Meta := TJSONObject.Create;
    Meta.Elements['chars'] := TJSONInt64Number.Create(0);
    Outc := OutcomeOk(Meta);
  finally
    CloseClipboard;
  end;
end;

procedure ClipboardSetJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  FoundP: Boolean;
  Text: String;
  WS: WideString;
  Mem: HGLOBAL;
  P: Pointer;
  Meta: TJSONObject;
begin
  Text := JS_StrOrNil(Params, 'text', FoundP);
  if not FoundP then
  begin
    Outc := OutcomeFail('clipboard.set: text: Required');
    Exit;
  end;
  WS := AcpToWide(RawByteString(Text));
  if not OpenClipboard(0) then
  begin
    Outc := OutcomeFail('clipboard: cannot open clipboard (no interactive desktop session?)');
    Exit;
  end;
  try
    EmptyClipboard;
    Mem := GlobalAlloc(GMEM_MOVEABLE, (Cardinal(Length(WS)) + 1) * 2);
    if Mem = 0 then
    begin
      Outc := OutcomeFail('clipboard: GlobalAlloc failed: ' + SysErrorMessage(GetLastError));
      Exit;
    end;
    P := GlobalLock(Mem);
    if P = nil then
    begin
      GlobalFree(Mem);
      Outc := OutcomeFail('clipboard: GlobalLock failed: ' + SysErrorMessage(GetLastError));
      Exit;
    end;
    if Length(WS) > 0 then Move(WS[1], P^, Length(WS) * 2);
    PWideChar(P)[Length(WS)] := #0;
    GlobalUnlock(Mem);
    if SetClipboardData(CF_UNICODETEXT_ADM, Mem) = 0 then
    begin
      GlobalFree(Mem);
      Outc := OutcomeFail('clipboard: SetClipboardData failed: ' +
        SysErrorMessage(GetLastError));
      Exit;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['chars'] := TJSONInt64Number.Create(Int64(Length(WS)));
    Outc := OutcomeOk(Meta);
  finally
    CloseClipboard;
  end;
end;

{ ---------------- network adapters (registry NetworkCards; no struct io) ---------------- }

function FormatMacHex(const Hex: String): String;
var
  Clean: String;
  I: Integer;
  C: Char;
begin
  Result := '';
  Clean := '';
  for I := 1 to Length(Hex) do
  begin
    C := UpCase(Hex[I]);
    if C in ['0'..'9', 'A'..'F'] then Clean := Clean + C;
  end;
  if Length(Clean) < 12 then Exit;
  Clean := Copy(Clean, 1, 12);
  if Clean = '000000000000' then Exit;
  for I := 1 to 6 do
  begin
    if I > 1 then Result := Result + ':';
    Result := Result + Copy(Clean, (I - 1) * 2 + 1, 2);
  end;
end;

procedure CollectAdapters(Items: TJSONArray; Macs: TStringList);
var
  Base: HKEY;
  Idx: DWORD;
  NameBuf: array[0..255] of WideChar;
  NameLen: DWORD;
  Sub: HKEY;
  Desc, Phys, GuidS, Mac: String;
  Obj: TJSONObject;
begin
  if RegOpenKeyExW(HKEY_LOCAL_MACHINE,
    PWideChar(WideString('SOFTWARE\Microsoft\Windows NT\CurrentVersion\NetworkCards')),
    0, KEY_READ_ADM, Base) <> 0 then Exit;
  try
    Idx := 0;
    while True do
    begin
      NameLen := Length(NameBuf);
      if RegEnumKeyExW(Base, Idx, NameBuf, NameLen, nil, nil, nil, nil) <> 0 then Break;
      Inc(Idx);
      if RegOpenKeyExW(Base, PWideChar(WideString(PWideChar(@NameBuf[0]))),
        0, KEY_READ_ADM, Sub) <> 0 then Continue;
      try
        Desc := RegReadWide(Sub, 'Description');
        Phys := RegReadWide(Sub, 'PhysicalAddress');
        GuidS := RegReadWide(Sub, 'ServiceName');
      finally
        RegCloseKey(Sub);
      end;
      Mac := FormatMacHex(Phys);
      if Mac = '' then Continue;
      if Macs <> nil then Macs.Add(Mac);
      if Items <> nil then
      begin
        Obj := TJSONObject.Create;
        Obj.Elements['mac'] := TJSONString.Create(Mac);
        Obj.Elements['description'] := TJSONString.Create(Desc);
        Obj.Elements['guid'] := TJSONString.Create(GuidS);
        Items.Add(Obj);
      end;
    end;
  finally
    RegCloseKey(Base);
  end;
end;

function AdapterMacList: TStringList;
begin
  Result := TStringList.Create;
  { The hello frame must go out no matter what: enumeration problems on a
    given machine (odd registry data) must never take the connection down
    with them. Any failure here just yields an empty/short list. }
  try
    CollectAdapters(nil, Result);
  except
    Result.Clear;
  end;
  while Result.Count > 16 do Result.Delete(Result.Count - 1);
end;

procedure NetInfoJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Arr: TJSONArray;
  Root, Meta: TJSONObject;
begin
  Arr := TJSONArray.Create;
  CollectAdapters(Arr, nil);
  Root := TJSONObject.Create;
  Root.Elements['adapters'] := Arr;
  Ctx.StdoutJson(Root);
  Root.Free;
  Meta := TJSONObject.Create;
  Meta.Elements['count'] := TJSONInt64Number.Create(Int64(Arr.Count));
  Outc := OutcomeOk(Meta);
end;

end.
