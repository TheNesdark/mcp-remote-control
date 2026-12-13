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

implementation

uses
  Windows, Registry, uJx, uLog, uProc, jsonparser;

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

  TJobInfo1W = record
    JobId: Cardinal;
    pDocument: PWideChar;
    pMachineName: PWideChar;
    pPrinterName: PWideChar;
    pUserName: PWideChar;
    pNotifyName: PWideChar;
    pDatatype: PWideChar;
    pPrintProcessor: PWideChar;
    pParameters: PWideChar;
    pComment: PWideChar;
    pStatusText: PWideChar;
    Status: Cardinal;
    Priority: Cardinal;
    Position: Cardinal;
    StartTime: Cardinal;
    UntilTime: Cardinal;
    TotalPages: Cardinal;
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
          Entry := TJSONObject.Create;
          Entry.Elements['jobId'] := TJSONInt64Number.Create(Jobs^[I].JobId);
          Entry.Elements['document'] := TJSONString.Create(W2A(Jobs^[I].pDocument));
          Entry.Elements['user'] := TJSONString.Create(W2A(Jobs^[I].pUserName));
          Entry.Elements['machine'] := TJSONString.Create(W2A(Jobs^[I].pMachineName));
          Entry.Elements['status'] := TJSONInt64Number.Create(Jobs^[I].Status);
          Entry.Elements['statusText'] := TJSONString.Create(W2A(Jobs^[I].pStatusText));
          Entry.Elements['totalPages'] := TJSONInt64Number.Create(Jobs^[I].TotalPages);
          Entry.Elements['position'] := TJSONInt64Number.Create(Jobs^[I].Position);
          Arr.Add(Entry);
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

function RegValueString(R: TRegistry; const Name: String): String;
begin
  Result := '';
  try
    if R.ValueExists(Name) then
      Result := R.ReadString(Name);
  except
    try
      Result := IntToStr(R.ReadInteger(Name));
    except
      Result := '';
    end;
  end;
end;

procedure CollectUninstall(const BasePath: String; const Scope: String;
  var Items: TSoftArray);
var
  R: TRegistry;
  Names: TStringList;
  I: Integer;
  Nm, Ver, Pub: String;
begin
  R := TRegistry.Create;
  try
    R.RootKey := HKEY_CURRENT_USER;
    if Scope = 'machine' then R.RootKey := HKEY_LOCAL_MACHINE;
    if not R.OpenKeyReadOnly(BasePath) then Exit;
    Names := TStringList.Create;
    try
      R.GetKeyNames(Names);
    finally
      R.CloseKey;
    end;
    for I := 0 to Names.Count - 1 do
    begin
      if not R.OpenKeyReadOnly(BasePath + '\' + Names[I]) then Continue;
      try
        Nm := RegValueString(R, 'DisplayName');
        if Nm = '' then Continue;
        Ver := RegValueString(R, 'DisplayVersion');
        Pub := RegValueString(R, 'Publisher');
        SetLength(Items, Length(Items) + 1);
        Items[High(Items)].Name := Nm;
        Items[High(Items)].Version := Ver;
        Items[High(Items)].Publisher := Pub;
        Items[High(Items)].InstallDate := RegValueString(R, 'InstallDate');
        Items[High(Items)].InstallLocation := RegValueString(R, 'InstallLocation');
        Items[High(Items)].Scope := Scope;
      finally
        R.CloseKey;
      end;
    end;
    Names.Free;
  finally
    R.Free;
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
    CollectUninstall('\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'machine', Items);
    CollectUninstall('\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'machine', Items);
  end;
  if Scope <> 'machine' then
    CollectUninstall('\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'user', Items);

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

end.
