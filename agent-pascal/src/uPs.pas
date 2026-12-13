{$mode objfpc}{$H+}
{ ps.list / ps.kill via ToolHelp snapshots (ppid included, no WMI needed)
  plus a two-sample CPU% like the C# agent. }
unit uPs;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure PsListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure PsKillJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  Windows, jwatlhelp32, Math, uJx, uProc, uLog;

type
  TProcRec = record
    Pid: Integer;
    PPid: Integer;
    Name: String;
    MemBytes: Int64;
    HasMem: Boolean;
    CpuPercent: Double;
    HasCpu: Boolean;
    Command: String;
    User: String;
  end;
  TProcArray = array of TProcRec;

type
  TProcessMemoryCounters = record
    cb: DWORD;
    PageFaultCount: DWORD;
    PeakWorkingSetSize: PtrUInt;
    WorkingSetSize: PtrUInt;
    QuotaPeakPagedPoolUsage: PtrUInt;
    QuotaPagedPoolUsage: PtrUInt;
    QuotaPeakNonPagedPoolUsage: PtrUInt;
    QuotaNonPagedPoolUsage: PtrUInt;
    PagefileUsage: PtrUInt;
    PeakPagefileUsage: PtrUInt;
  end;

function GetProcessMemoryInfo(hProcess: THandle;
  ppsmemCounters: POINTER; cb: DWORD): BOOL; stdcall;
  external 'psapi.dll' name 'GetProcessMemoryInfo';
function QueryFullProcessImageNameW(hProcess: THandle; flags: DWORD;
  lpExeName: PWideChar; lpdwSize: POINTER): BOOL; stdcall;
  external 'kernel32.dll' name 'QueryFullProcessImageNameW';

{ Enrichment the C# agent gets from WMI Win32_Process (CommandLine) and
  the process token (User). Read raw (PEB via NtQueryInformationProcess,
  TokenUser via advapi32); any failure just leaves the Toolbox fallback. }
function PsReadProcessMemory(hProcess: THandle; base: Pointer;
  buffer: Pointer; size: PtrUInt): Boolean;
var
  ReadN: PtrUInt;
begin
  ReadN := 0;
  Result := ReadProcessMemory(hProcess, base, buffer, size, @ReadN) and
    (ReadN = size);
end;

function PsNtQueryInfoProcess(hProcess: THandle; infoClass: DWORD;
  info: Pointer; infoLen: DWORD): LongInt; stdcall;
  external 'ntdll.dll' name 'NtQueryInformationProcess';

type
  TProcessBasicInfo = record
    ExitStatus: PtrUInt;
    PebBaseAddress: Pointer;
    AffinityMask: PtrUInt;
    BasePriority: LongInt;
    UniqueProcessId: PtrUInt;
    InheritedFromProcessId: PtrUInt;
  end;

function GetCommandLineOfProcess(H: THandle): String;
var
  PBI: TProcessBasicInfo;
  ParamsPtr: Pointer;
  ParamsBase: PtrInt;
  UStr: record
    Length: Word;
    MaximumLength: Word;
    Buffer: PWideChar;
  end;
  WStr: WideString;
  Buf: PWideChar;
begin
  Result := '';
  try
  if PsNtQueryInfoProcess(H, 0, @PBI, SizeOf(PBI)) <> 0 then Exit;
  if PBI.PebBaseAddress = nil then Exit;
  if SizeOf(Pointer) = 8 then
    ParamsBase := PtrInt(PBI.PebBaseAddress) + $20
  else
    ParamsBase := PtrInt(PBI.PebBaseAddress) + $10;
  ParamsPtr := nil;
  if not PsReadProcessMemory(H, Pointer(ParamsBase), @ParamsPtr,
    SizeOf(ParamsPtr)) then Exit;
  if ParamsPtr = nil then Exit;
  FillChar(UStr, SizeOf(UStr), 0);
  if SizeOf(Pointer) = 8 then
    ParamsBase := PtrInt(ParamsPtr) + $70
  else
    ParamsBase := PtrInt(ParamsPtr) + $40;
  if not PsReadProcessMemory(H, Pointer(ParamsBase), @UStr,
    SizeOf(UStr)) then Exit;
  if (UStr.Length = 0) or (UStr.Length > 32766) or (UStr.Buffer = nil) then Exit;
  if (UStr.Length mod 2) <> 0 then Exit;
  { Copy via ReadProcessMemory into a local buffer first: SetString on
    the remote pointer faults the whole job when the address is bad. }
  GetMem(Buf, UStr.Length);
  try
    if not PsReadProcessMemory(H, UStr.Buffer, Buf, UStr.Length) then Exit;
    SetString(WStr, Buf, UStr.Length div 2);
    Result := UTF8Encode(WStr);
  finally
    FreeMem(Buf);
  end;
  except
    on E: Exception do
    begin
      LogDebug('ps: commandline enrich failed',
        '{"error":"' + JsonEscape(E.Message) + '"}');
      Result := '';
    end;
  end;
end;

function PsOpenProcessToken(hProcess: THandle; access: DWORD;
  out Tok: THandle): BOOL; stdcall;
  external 'advapi32.dll' name 'OpenProcessToken';
function PsGetTokenInformation(tok: THandle; cls: DWORD; buf: Pointer;
  len: DWORD; out Needed: DWORD): BOOL; stdcall;
  external 'advapi32.dll' name 'GetTokenInformation';
function PsConvertSidToStringSidW(sid: Pointer; out Str: PWideChar): BOOL;
  stdcall; external 'advapi32.dll' name 'ConvertSidToStringSidW';
function PsLookupAccountSidW(sysName: PWideChar; sid: Pointer;
  nameBuf: PWideChar; nameLen: LPDWORD; domBuf: PWideChar;
  domLen: LPDWORD; useType: PDWORD): BOOL; stdcall;
  external 'advapi32.dll' name 'LookupAccountSidW';
function PsLocalFree(hMem: Pointer): Pointer; stdcall;
  external 'kernel32.dll' name 'LocalFree';

function GetUserOfProcess(H: THandle): String;
var
  Tok: THandle;
  Needed: DWORD;
  Buf: PByte;
  Sid: Pointer;
  SidStr: PWideChar;
  NameW: array[0..255] of WideChar;
  DomW: array[0..255] of WideChar;
  NameLen, DomLen, UseType: DWORD;
  Dom, Nm: String;
begin
  Result := '';
  Tok := 0;
  try
  if not PsOpenProcessToken(H, TOKEN_QUERY, Tok) then Exit;
  try
    Needed := 0;
    PsGetTokenInformation(Tok, 1, nil, 0, Needed); // TokenUser sizing call
    if Needed = 0 then Exit;
    GetMem(Buf, Needed);
    try
      if not PsGetTokenInformation(Tok, 1, Buf, Needed, Needed) then Exit;
      Sid := PPointer(Buf)^;
      if Sid = nil then Exit;
      FillChar(NameW, SizeOf(NameW), 0);
      FillChar(DomW, SizeOf(DomW), 0);
      NameLen := Length(NameW);
      DomLen := Length(DomW);
      UseType := 0;
      if PsLookupAccountSidW(nil, Sid, @NameW[0], @NameLen, @DomW[0],
        @DomLen, @UseType) then
      begin
        Nm := WideToAcp(WideString(PWideChar(@NameW[0])));
        Dom := WideToAcp(WideString(PWideChar(@DomW[0])));
        if Dom <> '' then
          Result := Dom + '\' + Nm
        else
          Result := Nm;
      end
      else if PsConvertSidToStringSidW(Sid, SidStr) then
      begin
        Result := WideToAcp(WideString(SidStr));
        PsLocalFree(SidStr);
      end;
    finally
      FreeMem(Buf);
    end;
  finally
    CloseHandle(Tok);
  end;
  except
    on E: Exception do
    begin
      LogDebug('ps: user enrich failed',
        '{"error":"' + JsonEscape(E.Message) + '"}');
      Result := '';
    end;
  end;
end;

function ProcessTimes100ns(Pid: Integer; out Total: Int64): Boolean;
var
  H: THandle;
  C, E, Cn, U: FILETIME;
begin
  Total := 0;
  Result := False;
  H := OpenProcess(PROCESS_QUERY_INFORMATION or PROCESS_VM_READ, False, Pid);
  if H = 0 then Exit;
  try
    if GetProcessTimes(H, C, E, Cn, U) then
    begin
      Total := ((Int64(Cn.dwHighDateTime) shl 32) or Cn.dwLowDateTime) +
               ((Int64(U.dwHighDateTime) shl 32) or U.dwLowDateTime);
      Result := True;
    end;
  finally
    CloseHandle(H);
  end;
end;

function GetSystemInfoCpuCount: Integer;
var
  SI: TSystemInfo;
begin
  GetSystemInfo(SI);
  Result := Integer(SI.dwNumberOfProcessors);
end;

function Snapshot: TProcArray;
var
  Snap: THandle;
  PE: TProcessEntry32W;
  H: THandle;
  PMC: TProcessMemoryCounters;
  Buf: array[0..1023] of WideChar;
  Sz: DWORD;
  CmdLine: String;
  Idx: Integer;
  First: array of record Pid: Integer; T: Int64 end;
  Second: Int64;
  I, J: Integer;
  Cores: Integer;
  DeltaMs: Double;
begin
  SetLength(Result, 0);
  Snap := CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if Snap = INVALID_HANDLE_VALUE then Exit;
  try
    FillChar(PE, SizeOf(PE), 0);
    PE.dwSize := SizeOf(PE);
    if Process32FirstW(Snap, PE) then
    repeat
      SetLength(Result, Length(Result) + 1);
      Idx := High(Result);
      Result[Idx].Pid := Integer(PE.th32ProcessID);
      Result[Idx].PPid := Integer(PE.th32ParentProcessID);
      Result[Idx].Name := UTF8Encode(WideString(PE.szExeFile));
      Result[Idx].HasMem := False;
      Result[Idx].MemBytes := 0;
      Result[Idx].HasCpu := False;
      Result[Idx].CpuPercent := 0;
      Result[Idx].Command := '';
      Result[Idx].User := '';
      H := OpenProcess(PROCESS_QUERY_INFORMATION or PROCESS_VM_READ, False,
        Result[Idx].Pid);
      if H <> 0 then
      try
        FillChar(PMC, SizeOf(PMC), 0);
        PMC.cb := SizeOf(PMC);
        if GetProcessMemoryInfo(H, @PMC, SizeOf(PMC)) then
        begin
          Result[Idx].MemBytes := Int64(PMC.WorkingSetSize);
          Result[Idx].HasMem := True;
        end;
        Sz := Length(Buf);
        if QueryFullProcessImageNameW(H, 0, Buf, @Sz) then
          Result[Idx].Command := UTF8Encode(WideString(Copy(Buf, 0, Sz)))
        else
          Result[Idx].Command := Result[Idx].Name;
        try
          CmdLine := GetCommandLineOfProcess(H);
        except
          CmdLine := '';
        end;
        if CmdLine <> '' then Result[Idx].Command := CmdLine;
        try
          Result[Idx].User := GetUserOfProcess(H);
        except
          Result[Idx].User := '';
        end;
      finally
        CloseHandle(H);
      end;
    until not Process32NextW(Snap, PE);
  finally
    CloseHandle(Snap);
  end;

  { CPU% from two samples 400 ms apart (same approach as the C# agent) }
  SetLength(First, Length(Result));
  for I := 0 to High(Result) do
  begin
    First[I].Pid := Result[I].Pid;
    if not ProcessTimes100ns(Result[I].Pid, First[I].T) then
      First[I].T := -1;
  end;
  Sleep(400);
  Cores := GetSystemInfoCpuCount;
  if Cores <= 0 then Cores := 1;
  for I := 0 to High(Result) do
  begin
    for J := 0 to High(First) do
      if First[J].Pid = Result[I].Pid then
      begin
        if (First[J].T >= 0) and ProcessTimes100ns(Result[I].Pid, Second) then
        begin
          DeltaMs := Max(0.0, (Second - First[J].T) / 10000.0);
          Result[I].CpuPercent := Round(DeltaMs / 400.0 / Cores * 1000) / 10.0;
          Result[I].HasCpu := True;
        end;
        Break;
      end;
  end;
end;

function TrimExeSuffix(const S: String): String;
var
  I: Integer;
  L: String;
begin
  L := LowerCase(S);
  I := Length(L);
  while (I > 0) and (L[I] in ['.', 'e', 'x']) do Dec(I);
  Result := Copy(L, 1, I);
end;

function IsDescendant(const Snap: TProcArray;
  Candidate, Ancestor: Integer): Boolean;
var
  Cur, Depth, I: Integer;
  Parent: Integer;
  Found: Boolean;
begin
  Result := False;
  Cur := Candidate;
  for Depth := 0 to 31 do
  begin
    Parent := -1;
    Found := False;
    for I := 0 to High(Snap) do
      if Snap[I].Pid = Cur then
      begin
        Parent := Snap[I].PPid;
        Found := True;
        Break;
      end;
    if not Found or (Parent <= 0) then Exit(False);
    if Parent = Ancestor then Exit(True);
    Cur := Parent;
  end;
end;

function KillOne(Pid: Integer; Tree, Force: Boolean;
  out ErrText: String): Boolean;
var
  Cmd: WideString;
  StdOutText, StdErrText: String;
  ExitCode: Integer;
  FirstLine: String;
  P: Integer;
begin
  ErrText := '';
  Cmd := 'taskkill /PID ' + WideString(IntToStr(Pid));
  if Tree then Cmd := Cmd + ' /T';
  if Force then Cmd := Cmd + ' /F';
  if not RunCapture(Cmd, 15000, StdOutText, StdErrText, ExitCode) then
  begin
    ErrText := 'taskkill did not start';
    Exit(False);
  end;
  if ExitCode = 0 then Exit(True);
  FirstLine := Trim(StdErrText);
  if FirstLine = '' then FirstLine := Trim(StdOutText);
  P := Pos(#10, FirstLine);
  if P > 0 then FirstLine := Trim(Copy(FirstLine, 1, P - 1));
  if FirstLine = '' then
    ErrText := Format('taskkill exit %d', [ExitCode])
  else
    ErrText := FirstLine;
  Result := False;
end;

procedure PsListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Filter: String;
  TopN: Integer;
  SortMode: String;
  Snap: array of TProcRec;
  Matched: array of TProcRec;
  I, J, Count: Integer;
  Key: String;
  Text: String;
  Root, Meta: TJSONObject;
  Procs: TJSONArray;
  Entry: TJSONObject;
  Tmp: TProcRec;
  Cmp: Integer;
begin
  Filter := LowerCase(JS_Str(Params, 'filter', ''));
  TopN := Integer(JS_Int(Params, 'top', 100));
  SortMode := JS_Str(Params, 'sort', 'cpu');

  Snap := Snapshot;
  Count := 0;
  SetLength(Matched, Length(Snap));
  for I := 0 to High(Snap) do
  begin
    if Filter = '' then
    begin
      Matched[Count] := Snap[I];
      Inc(Count);
    end
    else
    begin
      Text := LowerCase(Snap[I].Name + ' ' + Snap[I].Command);
      if Pos(Filter, Text) > 0 then
      begin
        Matched[Count] := Snap[I];
        Inc(Count);
      end;
    end;
  end;
  SetLength(Matched, Count);

  { sort (insertion sort is fine at these sizes) }
  for I := 1 to High(Matched) do
  begin
    Tmp := Matched[I];
    J := I - 1;
    while J >= 0 do
    begin
      Cmp := 0;
      if SortMode = 'pid' then
      begin
        if Matched[J].Pid < Tmp.Pid then Cmp := 1;
      end
      else if SortMode = 'name' then
      begin
        if Matched[J].Name > Tmp.Name then Cmp := 1;
      end
      else if SortMode = 'mem' then
      begin
        if (Ord(Matched[J].HasMem) * Int64(Matched[J].MemBytes)) <
           (Ord(Tmp.HasMem) * Int64(Tmp.MemBytes)) then Cmp := 1;
        if (not Matched[J].HasMem) and Tmp.HasMem then Cmp := 1;
        if Matched[J].HasMem and not Tmp.HasMem then Cmp := -1;
      end
      else
      begin
        if (not Matched[J].HasCpu) and Tmp.HasCpu then Cmp := 1
        else if Matched[J].HasCpu and not Tmp.HasCpu then Cmp := -1
        else if Matched[J].CpuPercent < Tmp.CpuPercent then Cmp := 1;
      end;
      if Cmp <= 0 then Break;
      Matched[J + 1] := Matched[J];
      Dec(J);
    end;
    Matched[J + 1] := Tmp;
  end;

  Procs := TJSONArray.Create;
  if TopN > Length(Matched) then TopN := Length(Matched);
  if TopN < 0 then TopN := 0;
  for I := 0 to TopN - 1 do
  begin
    Entry := TJSONObject.Create;
    Entry.Elements['pid'] := TJSONInt64Number.Create(Matched[I].Pid);
    Entry.Elements['ppid'] := TJSONInt64Number.Create(Matched[I].PPid);
    Entry.Elements['name'] := TJSONString.Create(Matched[I].Name);
    if Matched[I].User <> '' then
      Entry.Elements['user'] := TJSONString.Create(Matched[I].User)
    else
      Entry.Elements['user'] := TJSONNull.Create;
    if Matched[I].HasCpu then
      Entry.Elements['cpuPercent'] :=
        TJSONFloatNumber.Create(Matched[I].CpuPercent)
    else
      Entry.Elements['cpuPercent'] := TJSONNull.Create;
    if Matched[I].HasMem then
      Entry.Elements['memBytes'] :=
        TJSONInt64Number.Create(Matched[I].MemBytes)
    else
      Entry.Elements['memBytes'] := TJSONNull.Create;
    Entry.Elements['command'] := TJSONString.Create(Matched[I].Command);
    Procs.Add(Entry);
  end;
  Root := TJSONObject.Create;
  Root.Elements['total'] := TJSONInt64Number.Create(Length(Snap));
  Root.Elements['matched'] := TJSONInt64Number.Create(Count);
  Root.Elements['processes'] := Procs;
  Ctx.StdoutJson(Root);
  Root.Free;

  Meta := TJSONObject.Create;
  Meta.Elements['total'] := TJSONInt64Number.Create(Length(Snap));
  Meta.Elements['matched'] := TJSONInt64Number.Create(Count);
  Meta.Elements['returned'] := TJSONInt64Number.Create(TopN);
  Outc := OutcomeOk(Meta);
end;

procedure PsKillJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  PidFound, NameFound: Boolean;
  PidV: Int64;
  NameS: String;
  ForceF, TreeF: Boolean;
  Snap: array of TProcRec;
  Targets: array of TProcRec;
  Roots: array of TProcRec;
  I, J, OwnPid: Integer;
  Wanted: String;
  Tmp: Int64;
  Outcomes: TJSONArray;
  Entry: TJSONObject;
  Root: TJSONObject;
  Meta: TJSONObject;
  Killed: Integer;
  ErrText: String;
  OkOne: Boolean;
  IsRoot: Boolean;
begin
  PidV := JS_IntOrNil(Params, 'pid', PidFound);
  NameS := JS_StrOrNil(Params, 'name', NameFound);
  if NameFound and (NameS = '') then NameFound := False;
  if (not PidFound) = (not NameFound) then
    // both or neither: C# condition is (pid is null) == IsNullOrEmpty(name)
    if (PidFound and NameFound) or ((not PidFound) and (not NameFound)) then
    begin
      Outc := OutcomeFail('provide exactly one of ''pid'' or ''name''');
      Exit;
    end;
  ForceF := JS_BoolOr(Params, 'force', True);
  TreeF := JS_BoolOr(Params, 'tree', True);

  Snap := Snapshot;
  SetLength(Targets, 0);
  if PidFound then
  begin
    Tmp := PidV;
    J := -1;
    for I := 0 to High(Snap) do
      if Snap[I].Pid = Tmp then begin J := I; Break; end;
    if J < 0 then
    begin
      Outc := OutcomeFail(Format('no process with pid %d', [Tmp]));
      Exit;
    end;
    SetLength(Targets, 1);
    Targets[0] := Snap[J];
  end
  else
  begin
    Wanted := TrimExeSuffix(NameS);
    for I := 0 to High(Snap) do
      if TrimExeSuffix(Snap[I].Name) = Wanted then
      begin
        SetLength(Targets, Length(Targets) + 1);
        Targets[High(Targets)] := Snap[I];
      end;
    if Length(Targets) = 0 then
    begin
      Outc := OutcomeFail(Format('no process named ''%s''', [NameS]));
      Exit;
    end;
  end;

  OwnPid := Integer(GetCurrentProcessId);
  J := 0;
  for I := 0 to High(Targets) do
    if Targets[I].Pid <> OwnPid then
    begin
      Targets[J] := Targets[I];
      Inc(J);
    end;
  SetLength(Targets, J);
  if Length(Targets) = 0 then
  begin
    Outc := OutcomeFail('refusing to kill the agent''s own process');
    Exit;
  end;

  if TreeF then
  begin
    SetLength(Roots, 0);
    for I := 0 to High(Targets) do
    begin
      IsRoot := True;
      for J := 0 to High(Targets) do
        if (Targets[J].Pid <> Targets[I].Pid) and
           IsDescendant(Snap, Targets[I].Pid, Targets[J].Pid) then
        begin
          IsRoot := False;
          Break;
        end;
      if IsRoot then
      begin
        SetLength(Roots, Length(Roots) + 1);
        Roots[High(Roots)] := Targets[I];
      end;
    end;
    Targets := Roots;
  end;

  Outcomes := TJSONArray.Create;
  Killed := 0;
  for I := 0 to High(Targets) do
  begin
    OkOne := KillOne(Targets[I].Pid, TreeF, ForceF, ErrText);
    if OkOne then Inc(Killed);
    Entry := TJSONObject.Create;
    Entry.Elements['pid'] := TJSONInt64Number.Create(Targets[I].Pid);
    Entry.Elements['ok'] := TJSONBoolean.Create(OkOne);
    if OkOne then
      Entry.Elements['error'] := TJSONNull.Create
    else
      Entry.Elements['error'] := TJSONString.Create(ErrText);
    Outcomes.Add(Entry);
  end;

  Root := TJSONObject.Create;
  if PidFound then
    Root.Elements['requested'] := TJSONString.Create(Format('pid %d', [PidV]))
  else
    Root.Elements['requested'] := TJSONString.Create('name ' + NameS);
  Root.Elements['tree'] := TJSONBoolean.Create(TreeF);
  Root.Elements['force'] := TJSONBoolean.Create(ForceF);
  Root.Elements['killedCount'] := TJSONInt64Number.Create(Killed);
  Root.Elements['outcomes'] := Outcomes;
  Meta := TJSONObject.Create;
  Meta.Elements['killedCount'] := TJSONInt64Number.Create(Killed);
  Meta.Elements['outcomes'] := Outcomes.Clone;
  Ctx.StdoutJson(Root);
  Root.Free;
  Outc := OutcomeOk(Meta);
end;

end.
