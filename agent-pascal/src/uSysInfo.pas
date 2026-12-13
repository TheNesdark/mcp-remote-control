{$mode objfpc}{$H+}
{ info job: machine inventory (mirror of SysInfo.cs, registry/drive APIs
  instead of WMI so it also works where WMI misbehaves). }
unit uSysInfo;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure InfoJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  Windows, Registry, uJx, uSettings, uLog;

{$I uVersion.inc}

type
  TRtlOsVersion = record
    dwOSVersionInfoSize: DWORD;
    dwMajorVersion: DWORD;
    dwMinorVersion: DWORD;
    dwBuildNumber: DWORD;
    dwPlatformId: DWORD;
    szCSDVersion: array[0..127] of WideChar;
    wServicePackMajor: Word;
    wServicePackMinor: Word;
    wSuiteMask: Word;
    wProductType: Byte;
    wReserved: Byte;
  end;

function RtlGetVersion(Info: POINTER): LongInt; stdcall;
  external 'ntdll.dll' name 'RtlGetVersion';

type
  TMemStatusEx = record
    dwLength: DWORD;
    dwMemoryLoad: DWORD;
    ullTotalPhys: UInt64;
    ullAvailPhys: UInt64;
    ullTotalPageFile: UInt64;
    ullAvailPageFile: UInt64;
    ullTotalVirtual: UInt64;
    ullAvailVirtual: UInt64;
    ullAvailExtendedVirtual: UInt64;
  end;

function GMSExt(lpBuffer: Pointer): BOOL; stdcall;
  external 'kernel32.dll' name 'GlobalMemoryStatusEx';

function OsRelease: String;
var Info: TRtlOsVersion;
begin
  FillChar(Info, SizeOf(Info), 0);
  Info.dwOSVersionInfoSize := SizeOf(Info);
  if RtlGetVersion(@Info) = 0 then
    Result := Format('%d.%d.%d', [Info.dwMajorVersion, Info.dwMinorVersion,
      Info.dwBuildNumber])
  else
    Result := '0.0.0';
end;

const
  PA_INTEL = 0;
  PA_AMD64 = 9;
  PA_ARM64 = 12;
  PA_UNKNOWN = $FFFF;

function NativeArch: String;
var
  SI: TSystemInfo;
begin
  GetNativeSystemInfo(@SI);
  case SI.wProcessorArchitecture of
    PA_AMD64: Result := 'x64';
    PA_INTEL: Result := 'x86';
    PA_ARM64: Result := 'arm64';
  else
    Result := 'unknown';
  end;
end;

function CpuModel: String;
var
  R: TRegistry;
begin
  Result := '';
  R := TRegistry.Create;
  try
    R.RootKey := HKEY_LOCAL_MACHINE;
    if R.OpenKeyReadOnly('\HARDWARE\DESCRIPTION\System\CentralProcessor\0') then
    try
      if R.ValueExists('ProcessorNameString') then
        Result := Trim(R.ReadString('ProcessorNameString'));
    finally
      R.CloseKey;
    end;
  finally
    R.Free;
  end;
end;

function IpString(A: Cardinal): String;
begin
  Result := Format('%d.%d.%d.%d', [A and $FF, (A shr 8) and $FF,
    (A shr 16) and $FF, (A shr 24) and $FF]);
end;

type
  TMibIpAddrRow = record
    dwAddr: DWORD;
    dwIndex: DWORD;
    dwMask: DWORD;
    dwBCAddr: DWORD;
    dwReasmSize: DWORD;
    unused1: Word;
    wType: Word;
  end;
  TMibIpAddrTable = record
    dwNumEntries: DWORD;
    Table: array[0..0] of TMibIpAddrRow;
  end;
  PMibIpAddrTable = ^TMibIpAddrTable;

function GetIpAddrTable(pIpAddrTable: POINTER; var pdwSize: DWORD;
  bOrder: BOOL): DWORD; stdcall; external 'iphlpapi.dll' name 'GetIpAddrTable';

function NetworkList: TJSONArray;
var
  Size: DWORD;
  Table: PMibIpAddrTable;
  Buf: Pointer;
  Res: DWORD;
  I, Count, MaxEntries: Integer;
  E: TJSONObject;
begin
  Result := TJSONArray.Create;
  Size := 0;
  Res := GetIpAddrTable(nil, Size, False);
  if (Res <> 0) and (Res <> 122) then Exit;
  GetMem(Buf, Size);
  try
    Res := GetIpAddrTable(Buf, Size, False);
    if Res <> 0 then Exit;
    Table := PMibIpAddrTable(Buf);
    MaxEntries := Integer(Size) div SizeOf(TMibIpAddrRow);
    Count := Integer(Table^.dwNumEntries);
    if Count > MaxEntries then Count := MaxEntries;
    if Count < 0 then Count := 0;
    for I := 0 to Count - 1 do
    begin
      if Table^.Table[I].dwAddr = $0100007F then Continue; // 127.0.0.1
      E := TJSONObject.Create;
      E.Elements['iface'] := TJSONString.Create('if' + IntToStr(Table^.Table[I].dwIndex));
      E.Elements['address'] := TJSONString.Create(IpString(Table^.Table[I].dwAddr));
      E.Elements['family'] := TJSONString.Create('IPv4');
      E.Elements['internal'] := TJSONBoolean.Create(False);
      E.Elements['mac'] := TJSONString.Create('');
      Result.Add(E);
    end;
  finally
    FreeMem(Buf);
  end;
end;

function DisksList: TJSONArray;
var
  Mask: DWORD;
  I: Integer;
  RootPath: WideString;
  Typ: DWORD;
  Total, TotalFree, TotalAvail: Int64;
  VolName: array[0..1023] of WideChar;
  E: TJSONObject;
  Used: Int64;
  TotI, FreeI: Int64;
begin
  Result := TJSONArray.Create;
  Mask := GetLogicalDrives;
  for I := 0 to 25 do
  begin
    if (Mask and (1 shl I)) = 0 then Continue;
    RootPath := WideChar(Ord('A') + I) + ':\';
    Typ := GetDriveTypeW(PWideChar(RootPath));
    if Typ <> DRIVE_FIXED then Continue;
    if not GetDiskFreeSpaceExW(PWideChar(RootPath), TotalAvail, Total,
      @TotalFree) then Continue;
    TotI := Total;
    FreeI := TotalAvail;
    Used := TotI - FreeI;
    if Used < 0 then Used := 0;
    FillChar(VolName, SizeOf(VolName), 0);
    GetVolumeInformationW(PWideChar(RootPath), VolName, Length(VolName),
      nil, nil, nil, nil, 0);
    E := TJSONObject.Create;
    E.Elements['mount'] := TJSONString.Create(WideToAcp(RootPath));
    E.Elements['label'] := TJSONString.Create(WideToAcp(WideString(VolName)));
    E.Elements['totalBytes'] := TJSONInt64Number.Create(TotI);
    E.Elements['usedBytes'] := TJSONInt64Number.Create(Used);
    E.Elements['freeBytes'] := TJSONInt64Number.Create(FreeI);
    if TotI > 0 then
      E.Elements['usedPercent'] :=
        TJSONFloatNumber.Create(Round(Used * 1000.0 / TotI) / 10.0)
    else
      E.Elements['usedPercent'] := TJSONInt64Number.Create(0);
    Result.Add(E);
  end;
end;

procedure InfoJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Root, Agent, Os, Cpu, Mem: TJSONObject;
  MS: TMemStatusEx;
  Host: String;
  LoadAvg: TJSONArray;
  CapsArr: TJSONArray;
  I: Integer;
  Meta: TJSONObject;
  SI: TSystemInfo;
begin
  Host := MachineNameStr;
  Root := TJSONObject.Create;
  Agent := TJSONObject.Create;
  Agent.Elements['name'] := TJSONString.Create(Settings.Name);
  Agent.Elements['version'] := TJSONString.Create(PASCAL_VERSION);
  if Settings.HasAgentId then
    Agent.Elements['id'] := TJSONString.Create(Settings.AgentId)
  else
    Agent.Elements['id'] := TJSONNull.Create;
  Agent.Elements['server'] := TJSONString.Create(Settings.ServerUrl);
  CapsArr := TJSONArray.Create;
  CapsArr.Add('exec'); CapsArr.Add('fs'); CapsArr.Add('info'); CapsArr.Add('ps');
  CapsArr.Add('screenshot'); CapsArr.Add('restart'); CapsArr.Add('stream');
  Agent.Elements['caps'] := CapsArr;
  Agent.Elements['uptimeSec'] :=
    TJSONInt64Number.Create(Int64(GetTickCount64) div 1000);
  Root.Elements['agent'] := Agent;

  Root.Elements['host'] := TJSONString.Create(Host);
  Os := TJSONObject.Create;
  Os.Elements['platform'] := TJSONString.Create('win32');
  Os.Elements['type'] := TJSONString.Create('Windows_NT');
  Os.Elements['release'] := TJSONString.Create(OsRelease);
  Os.Elements['arch'] := TJSONString.Create(NativeArch);
  Root.Elements['os'] := Os;

  Root.Elements['user'] := TJSONString.Create(UserNameStr);
  Root.Elements['uptimeSec'] :=
    TJSONInt64Number.Create(Int64(GetTickCount64) div 1000);
  Root.Elements['execPath'] := TJSONString.Create(ExePath);
  Root.Elements['standalone'] := TJSONBoolean.Create(True);

  Cpu := TJSONObject.Create;
  Cpu.Elements['model'] := TJSONString.Create(CpuModel);
  GetSystemInfo(@SI);
  Cpu.Elements['cores'] := TJSONInt64Number.Create(Integer(SI.dwNumberOfProcessors));
  Cpu.Elements['speedMhz'] := TJSONNull.Create;
  LoadAvg := TJSONArray.Create;
  for I := 1 to 3 do LoadAvg.Add(TJSONFloatNumber.Create(0.0));
  Cpu.Elements['loadAvg'] := LoadAvg;
  Root.Elements['cpu'] := Cpu;

  Mem := TJSONObject.Create;
  FillChar(MS, SizeOf(MS), 0);
  MS.dwLength := SizeOf(MS);
  if GMSExt(@MS) then
  begin
    Mem.Elements['totalBytes'] := TJSONInt64Number.Create(Int64(MS.ullTotalPhys));
    Mem.Elements['freeBytes'] := TJSONInt64Number.Create(Int64(MS.ullAvailPhys));
  end
  else
  begin
    Mem.Elements['totalBytes'] := TJSONInt64Number.Create(0);
    Mem.Elements['freeBytes'] := TJSONInt64Number.Create(0);
  end;
  Root.Elements['memory'] := Mem;

  Root.Elements['ips'] := NetworkList;
  Root.Elements['disks'] := DisksList;
  Root.Elements['time'] := TJSONString.Create(NowIso);
  Ctx.StdoutJson(Root);
  Root.Free;

  Meta := TJSONObject.Create;
  Meta.Elements['host'] := TJSONString.Create(Host);
  Meta.Elements['platform'] := TJSONString.Create('win32');
  Outc := OutcomeOk(Meta);
end;

end.
