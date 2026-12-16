{$mode objfpc}{$H+}
{ Java AWT helper client: extracts the embedded McpAwtHelper jar, spawns
  the Attach launcher per operation, parses the dump JSON, drives
  invoke/setText/table/panel/components and hotpatches (with the on-disk
  registry). Port of JavaAwt.cs; the in-JVM helper is reused unchanged. }
unit uAwt;

interface

uses
  SysUtils, Classes, Windows, fpjson;

type
  TAwtNode = record
    ClassName: String;
    Name_: String;
    Text: String;
    AccName: String;
    AccRole: String;
    X, Y, Width, Height: Integer;
    Depth: Integer;
    Visible: Boolean;
    Showing: Boolean;
    Enabled: Boolean;
    Index: Integer;
    WindowOrdinal: Integer;
    Path: String;
    TreeRow: Integer;
  end;
  TAwtNodeArray = array of TAwtNode;

  TAwtTable = class
    Columns: TStringList;
    Rows: TList; // of TStringList
    RowCount: Integer;
    Truncated: Boolean;
    constructor Create;
    destructor Destroy; override;
  end;

  TPanelSpec = record
    Typ: String;
    Name_: String;
    Text: String;
    ActionKind: String;
    ActionArg: String;
  end;

function AwtNodeDisplayName(const N: TAwtNode): String;
function AwtNodeControlType(const N: TAwtNode): String;
function AwtFold(const S: String): String;

function AwtReadTree(Hwnd: Int64; Pid: Integer;
  out Nodes: TAwtNodeArray; out ErrText: String): Boolean;
function AwtStatusJson: TJSONObject;
function AwtInvoke(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  out ErrText: String): Boolean;
function AwtSetText(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  const Value: String; out ErrText: String): Boolean;
function AwtReadTable(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  MaxRows: Integer; out Table: TAwtTable; out ErrText: String): Boolean;
function AwtFindFirstTable(Hwnd: Int64; Pid: Integer;
  out Node: TAwtNode): Boolean;
function AwtFind(Hwnd: Int64; Pid: Integer;
  const NameS, ClassName, ControlType: String;
  HasName, HasClass, HasCtrl: Boolean; Max: Integer;
  HasNear: Boolean; NearX, NearY: Integer;
  out Nodes: TAwtNodeArray): Boolean;
function AwtHelperInfo(Pid: Integer; out Version: String;
  out ModalTitles: TStringList): Boolean;
function AwtShowPanel(Hwnd: Int64; Pid: Integer; const Host: String;
  Comps: array of TPanelSpec; CompCount: Integer;
  out HostOut, ErrText: String): Boolean;
function AwtHidePanel(Hwnd: Int64; Pid: Integer; out ErrText: String): Boolean;
function AwtAddComponent(Hwnd: Int64; Pid: Integer; const Parent: TAwtNode;
  const Comp: TPanelSpec; out NewIndex: Integer; out ErrText: String): Boolean;
function AwtRemoveComponent(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  out ErrText: String): Boolean;
function AwtSetProp(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  const Key, Value: String; out ActualW, ActualH: Integer;
  out ErrText: String): Boolean;
function AwtPatchDelegate(Pid: Integer; const Spec, BackupBase: String;
  SnippetSource: String; HasSnippet: Boolean;
  out Backup, ErrText: String): Boolean;
function AwtProbeClass(Pid: Integer; const ClassToProbe, AnchorClass: String;
  out RawJson: String): Boolean;
function AwtPatchRestore(Pid: Integer; const BackupRoot: String;
  out ErrText: String): Boolean;
function AwtPatchReapply(Pid: Integer; out Applied, Failed: Integer;
  out ErrText: String): Boolean;
function AwtHelperEmbedded: Boolean;

implementation

uses
  uLog, uWin, uJx, uSettings, uProc, jsonparser, Math;

{$IFDEF EMBED_HELPER}
{$R 'helper.res'}
{$ENDIF}

const
  AttachTimeoutMs = 20000;
  CacheTtlMs = 2000;
  HelperResId = 1000;

var
  Gate: TRTLCriticalSection;
  LegacyByPid: TStringList;
  AttachFail: TStringList; // "pid|mode" -> "<until-tick>|<error>" (30 s cooldown)
  CachePids: array of Integer;
  CacheHwnds: array of Int64;
  CacheExpires: array of Int64;
  CacheNodes: array of TAwtNodeArray;
  CacheCount: Integer;

  LastError: String;
  LastAttachTick: Int64;
  LastDurationMs: Int64;
  LastOk: Boolean;
  LastAttachIso: String;

  { Persistent attach-launcher session: one java process (McpAwtAttach
    --serve) reused across operations instead of a JVM startup per op.
    The attach/loadAgent handshake still happens per operation inside
    the launcher; only the launcher JVM is reused. SessLock serializes
    requests (line protocol has no multiplexing). }
  SessLock: TRTLCriticalSection;
  SessProc: THandle = 0;
  SessIn: THandle = 0;   // parent writes requests here (launcher stdin)
  SessOut: THandle = 0;  // parent reads replies here (launcher stdout)
  SessBuf: String = '';
  SessCmdKey: String = '';
  SessFailUntil: Int64 = 0;

function AwtHelperEmbedded: Boolean;
begin
{$IFDEF EMBED_HELPER}
  Result := True;
{$ELSE}
  Result := False;
{$ENDIF}
end;

constructor TAwtTable.Create;
begin
  inherited Create;
  Columns := TStringList.Create;
  Rows := TList.Create;
end;

destructor TAwtTable.Destroy;
var I: Integer;
begin
  for I := 0 to Rows.Count - 1 do TStringList(Rows[I]).Free;
  Rows.Free;
  Columns.Free;
  inherited Destroy;
end;

function IsBlank(const S: String): Boolean;
begin
  Result := Trim(S) = '';
end;

function AwtNodeDisplayName(const N: TAwtNode): String;
begin
  if (not IsBlank(N.Text)) and (N.Text <> '<password>') then Result := N.Text
  else if not IsBlank(N.AccName) then Result := N.AccName
  else if not IsBlank(N.Text) then Result := N.Text
  else Result := N.Name_;
end;

function AwtNodeControlType(const N: TAwtNode): String;
begin
  if N.AccRole = 'push button' then Result := 'Button'
  else if N.AccRole = 'toggle button' then Result := 'Button'
  else if N.AccRole = 'tree item' then Result := 'TreeItem'
  else if (N.AccRole = 'text') or (N.AccRole = 'static text') then Result := 'Text'
  else if N.AccRole = 'password text' then Result := 'Edit'
  else if (N.AccRole = 'text field') or (N.AccRole = 'editable text') then Result := 'Edit'
  else if N.AccRole = 'combo box' then Result := 'ComboBox'
  else if N.AccRole = 'check box' then Result := 'CheckBox'
  else if N.AccRole = 'radio button' then Result := 'RadioButton'
  else if N.AccRole = 'label' then Result := 'Text'
  else if (N.AccRole = 'list') or (N.AccRole = 'list box') then Result := 'List'
  else if N.AccRole = 'table' then Result := 'Table'
  else if N.AccRole = 'tree' then Result := 'Tree'
  else if N.AccRole = 'panel' then Result := 'Pane'
  else if (N.AccRole = 'dialog') or (N.AccRole = 'frame') then Result := 'Window'
  else if N.AccRole = '' then
  begin
    if Pos('Button', N.ClassName) > 0 then Result := 'Button'
    else if Pos('Label', N.ClassName) > 0 then Result := 'Text'
    else if (Pos('TextField', N.ClassName) > 0) or (Pos('TextArea', N.ClassName) > 0) then Result := 'Edit'
    else if Pos('ComboBox', N.ClassName) > 0 then Result := 'ComboBox'
    else if Pos('Tree', N.ClassName) > 0 then Result := 'Tree'
    else if Pos('Table', N.ClassName) > 0 then Result := 'Table'
    else if Pos('List', N.ClassName) > 0 then Result := 'List'
    else Result := 'Custom';
  end
  else
    Result := N.AccRole;
end;

function AwtFold(const S: String): String;
var
  W: WideString;
  I: Integer;
  C: WideChar;
  Mapped: WideString;
  InSpace: Boolean;
begin
  Result := '';
  if S = '' then Exit;
  W := AcpToWide(S);
  Mapped := '';
  InSpace := True; // trim leading
  for I := 1 to Length(W) do
  begin
    C := W[I];
    case Ord(C) of
      $00C0..$00C5: C := 'A';
      $00C6: C := 'A';
      $00C7: C := 'C';
      $00C8..$00CB: C := 'E';
      $00CC..$00CF: C := 'I';
      $00D1: C := 'N';
      $00D2..$00D6: C := 'O';
      $00D9..$00DC: C := 'U';
      $00DD: C := 'Y';
      $00E0..$00E5: C := 'a';
      $00E6: C := 'a';
      $00E7: C := 'c';
      $00E8..$00EB: C := 'e';
      $00EC..$00EF: C := 'i';
      $00F1: C := 'n';
      $00F2..$00F6: C := 'o';
      $00F9..$00FC: C := 'u';
      $00FD, $00FF: C := 'y';
      $00A0: C := ' ';
    end;
    if (Ord(C) >= $0300) and (Ord(C) <= $036F) then Continue; // combining marks
    if C in [' ', #9, #10, #13] then
    begin
      if not InSpace then Mapped := Mapped + ' ';
      InSpace := True;
      Continue;
    end;
    InSpace := False;
    if (C >= 'A') and (C <= 'Z') then
      C := WideChar(Ord(C) + 32);
    Mapped := Mapped + C;
  end;
  while (Length(Mapped) > 0) and (Mapped[Length(Mapped)] = ' ') do
    SetLength(Mapped, Length(Mapped) - 1);
  Result := WideToAcp(Mapped);
end;

{ ---------------- helper jar ---------------- }

function FindResourceW(hModule: HMODULE; lpName: PWideChar;
  lpType: PWideChar): HRSRC; stdcall;
  external 'kernel32.dll' name 'FindResourceW';
function LoadResource(hModule: HMODULE; hResInfo: HRSRC): HGLOBAL; stdcall;
  external 'kernel32.dll' name 'LoadResource';
function LockResource(hResData: HGLOBAL): Pointer; stdcall;
  external 'kernel32.dll' name 'LockResource';
function SizeofResource(hModule: HMODULE; hResInfo: HRSRC): DWORD; stdcall;
  external 'kernel32.dll' name 'SizeofResource';

function HelperJarBytes(out Bytes: RawByteString): Boolean;
var
  Res: HRSRC;
  HG: HGLOBAL;
  P: Pointer;
  Sz: DWORD;
begin
  Result := False;
  Bytes := '';
{$IFDEF EMBED_HELPER}
  Res := FindResourceW(HInstance, PWideChar(PtrUInt(HelperResId)), PWideChar(PtrUInt(10)));
  if Res = 0 then Exit;
  Sz := SizeofResource(HInstance, Res);
  HG := LoadResource(HInstance, Res);
  if HG = 0 then Exit;
  P := LockResource(HG);
  if P = nil then Exit;
  SetString(Bytes, PAnsiChar(P), Integer(Sz));
  Result := True;
{$ELSE}
  Result := False;
{$ENDIF}
end;

function FileSizeByName(const Path: String): Int64;
var FS: TFileStream;
begin
  Result := -1;
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Result := FS.Size;
  finally
    FS.Free;
  end;
end;

function EnsureHelperJar(out ErrText: String): String;
var
  Bytes: RawByteString;
  Hash8, Path, TmpPath: String;
  FS: TFileStream;
  NextToExe: String;
begin
  ErrText := '';
  Result := '';
  NextToExe := IncludeTrailingPathDelimiter(ExeDir) + 'mcp-awt-helper.jar';
  if not HelperJarBytes(Bytes) then
  begin
    if FileExists(NextToExe) then Exit(NextToExe);
    ErrText := 'AWT helper jar is not embedded in this agent build (build requires a JDK)';
    LogWarn('awt: helper jar not embedded');
    Exit;
  end;
  Hash8 := Copy(Sha256HexOf(Bytes), 1, 8);
  Path := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
    'mrc-awt-helper-' + Hash8 + '.jar';
  if (not FileExists(Path)) or (FileSizeByName(Path) <> Length(Bytes)) then
  begin
    TmpPath := Path + '.tmp';
    FS := TFileStream.Create(TmpPath, fmCreate or fmShareDenyNone);
    try
      if Length(Bytes) > 0 then FS.Write(Bytes[1], Length(Bytes));
    finally
      FS.Free;
    end;
    if FileExists(Path) then SysUtils.DeleteFile(Path);
    RenameFile(TmpPath, Path);
  end;
  Result := Path;
end;

function ExtractedHelperJar: String;
var
  SR: TSearchRec;
  Dir: String;
begin
  Result := '';
  Dir := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP'));
  if FindFirst(Dir + 'mrc-awt-helper-*.jar', faAnyFile, SR) = 0 then
  begin
    Result := Dir + SR.Name;
    SysUtils.FindClose(SR);
  end;
end;

{ ---------------- java exe ---------------- }

function ImagePathOfPidLocal(Pid: Integer): String; forward;

procedure AddJavaCandidates(const Pid: Integer; into: TStringList);
var
  Exe: String;
  Dir: String;
  Home: String;
  Roots: TStringList;
  I, J, K: Integer;
  Subs: TStringList;
  SR: TSearchRec;
  BaseDir: String;
  SubDirs: TStringList;
begin
  // target process dir
  Exe := ImagePathOfPidLocal(Pid);
  if Exe <> '' then
  begin
    Dir := ExtractFileDir(Exe);
    if Dir <> '' then
    begin
      into.Add(IncludeTrailingPathDelimiter(Dir) + 'java.exe');
      into.Add(Exe);
    end;
  end;
  Home := SysUtils.GetEnvironmentVariable('JAVA_HOME');
  if Home <> '' then
    into.Add(IncludeTrailingPathDelimiter(Home) + 'bin\java.exe');
  Roots := TStringList.Create;
  Subs := TStringList.Create;
  SubDirs := TStringList.Create;
  try
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles'));
    Roots.Add(SysUtils.GetEnvironmentVariable('ProgramFiles(x86)'));
    Subs.Add('Java');
    Subs.Add('Eclipse Adoptium');
    Subs.Add('Microsoft');
    for I := 0 to Roots.Count - 1 do
    begin
      if Roots[I] = '' then Continue;
      for J := 0 to Subs.Count - 1 do
      begin
        BaseDir := IncludeTrailingPathDelimiter(Roots[I]) + Subs[J];
        if not DirectoryExists(BaseDir) then Continue;
        SubDirs.Clear;
        if FindFirst(BaseDir + '\*.*', faDirectory, SR) = 0 then
        begin
          repeat
            if (SR.Name <> '.') and (SR.Name <> '..') and
               ((SR.Attr and faDirectory) <> 0) then
              SubDirs.Add(SR.Name);
          until FindNext(SR) <> 0;
          SysUtils.FindClose(SR);
        end;
        SubDirs.Sort;
        // descending order like the C# agent
        for K := SubDirs.Count - 1 downto 0 do
          into.Add(IncludeTrailingPathDelimiter(BaseDir) + SubDirs[K] +
            '\bin\java.exe');
      end;
    end;
  finally
    Roots.Free;
    Subs.Free;
    SubDirs.Free;
  end;
end;

type
  TFnQ = function(hProcess: THandle; flags: DWORD; lpExeName: PWideChar;
    lpdwSize: POINTER): BOOL; stdcall;

function QueryImageViaApi(H: THandle; Buf: PWideChar; var Sz: DWORD): String;
var
  Fn: TFnQ;
  Lib: HMODULE;
  WSTmp: WideString;
begin
  Result := '';
  Lib := GetModuleHandle(PChar('kernel32.dll'));
  Fn := TFnQ(GetProcAddress(Lib, PChar('QueryFullProcessImageNameW')));
  if not Assigned(Fn) then Exit;
  if Fn(H, 0, Buf, @Sz) then
    SetString(WSTmp, PWideChar(@Buf[0]), Integer(Sz));
    Result := WideToAcp(WSTmp);
end;

function ImagePathOfPidLocal(Pid: Integer): String;
var
  H: THandle;
  Buf: array[0..1023] of WideChar;
  Sz: DWORD;
begin
  Result := '';
  H := OpenProcess(PROCESS_QUERY_INFORMATION or PROCESS_VM_READ, False, DWORD(Pid));
  if H = 0 then Exit;
  try
    Sz := Length(Buf);
    Result := QueryImageViaApi(H, Buf, Sz);
  finally
    CloseHandle(H);
  end;
end;

function FindJavaExe(Pid: Integer; out UseModules: Boolean;
  out ToolsJar: String): String;
var
  Cands: TStringList;
  I, Pass: Integer;
  Cand, BinDir, HomeDir, CandTools: String;
  CandModules, Capable: Boolean;
begin
  Result := '';
  UseModules := False;
  ToolsJar := '';
  Cands := TStringList.Create;
  try
    AddJavaCandidates(Pid, Cands);
    { Pass 1: first candidate that can actually host the attach API
      (tools.jar for Java 8, a JDK on Java 9+). The target JVM's own
      JRE java.exe comes first in the list but has neither, which made
      every attach die with "produced no output" on JRE-only machines.
      Pass 2: legacy behavior (first existing java.exe). }
    for Pass := 1 to 2 do
      for I := 0 to Cands.Count - 1 do
      begin
        Cand := Cands[I];
        if (Cand = '') or not FileExists(Cand) then Continue;
        BinDir := ExtractFileDir(Cand);
        HomeDir := ExtractFileDir(BinDir);
        CandTools := IncludeTrailingPathDelimiter(HomeDir) + 'lib\tools.jar';
        if not FileExists(CandTools) then CandTools := '';
        CandModules := FileExists(IncludeTrailingPathDelimiter(HomeDir) + 'lib\modules');
        Capable := (CandTools <> '') or
          FileExists(IncludeTrailingPathDelimiter(BinDir) + 'javac.exe');
        if (Pass = 1) and not Capable then Continue;
        UseModules := CandModules;
        ToolsJar := CandTools;
        Exit(Cand);
      end;
  finally
    Cands.Free;
  end;
end;

{ ---------------- run helper ---------------- }

procedure Track(Ok: Boolean; const ErrText: String; StartTick: Int64);
begin
  LastOk := Ok;
  if Ok then LastError := '' else LastError := ErrText;
  LastAttachTick := Int64(GetTickCount64);
  LastAttachIso := NowIso;
  LastDurationMs := Int64(GetTickCount64) - StartTick;
end;

function TempFileName(const Prefix: String): String;
var
  GuidPart: String;
begin
  GuidPart := Format('%x%x%x', [Int64(GetTickCount64),
    LongWord(GetCurrentProcessId), Random(MaxInt)]);
  // pad/trim to 32 hex-ish chars (uniqueness is what matters)
  while Length(GuidPart) < 32 do GuidPart := GuidPart + '0';
  if Length(GuidPart) > 32 then GuidPart := Copy(GuidPart, 1, 32);
  Result := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
    Prefix + GuidPart + '.json';
end;

{ ---------------- persistent launcher session ---------------- }

type
  TAwtSecAttr = record
    nLength: DWORD;
    lpSecurityDescriptor: Pointer;
    bInheritHandle: LongBool;
  end;
  PAwtSecAttr = ^TAwtSecAttr;

  TAwtStartupInfoW = record
    cb: DWORD;
    lpReserved: PWideChar;
    lpDesktop: PWideChar;
    lpTitle: PWideChar;
    dwX: DWORD;
    dwY: DWORD;
    dwXSize: DWORD;
    dwYSize: DWORD;
    dwXCountChars: DWORD;
    dwYCountChars: DWORD;
    dwFillAttribute: DWORD;
    dwFlags: DWORD;
    wShowWindow: Word;
    cbReserved2: Word;
    lpReserved2: PByte;
    hStdInput: THandle;
    hStdOutput: THandle;
    hStdError: THandle;
  end;

  TAwtProcInfo = record
    hProcess: THandle;
    hThread: THandle;
    dwProcessId: DWORD;
    dwThreadId: DWORD;
  end;

const
  AWT_STARTF_USESTDHANDLES = $00000100;
  AWT_CREATE_NO_WINDOW = $08000000;
  AWT_HANDLE_FLAG_INHERIT = $00000001;
  AWT_GENERIC_WRITE = $40000000;
  AWT_FILE_SHARE_READ = $00000001;
  AWT_CREATE_ALWAYS = 2;
  AWT_FILE_ATTRIBUTE_NORMAL_ADM = $00000080;

function AwtCreatePipe(out readH: THandle; out writeH: THandle;
  sa: PAwtSecAttr; size: DWORD): BOOL;
  stdcall; external 'kernel32.dll' name 'CreatePipe';
function AwtCreateProcessW(app: PWideChar; cmd: PWideChar; procAttr: Pointer;
  threadAttr: Pointer; inheritHandles: LongBool; flags: DWORD; env: Pointer;
  cwd: PWideChar; var si: TAwtStartupInfoW; var pi: TAwtProcInfo): BOOL;
  stdcall; external 'kernel32.dll' name 'CreateProcessW';
function AwtPeekNamedPipe(hRead: THandle; buf: Pointer; nBuf: DWORD;
  readPtr: LPDWORD; availPtr: LPDWORD; remainPtr: LPDWORD): BOOL;
  stdcall; external 'kernel32.dll' name 'PeekNamedPipe';
function AwtSetHandleInfo(h: THandle; mask: DWORD; flags: DWORD): BOOL;
  stdcall; external 'kernel32.dll' name 'SetHandleInformation';
function AwtCreateFileW(name: PWideChar; access: DWORD; share: DWORD;
  sa: PAwtSecAttr; creation: DWORD; flags: DWORD; template: THandle): THandle;
  stdcall; external 'kernel32.dll' name 'CreateFileW';

{ Caller must hold SessLock. }
procedure SessKillLocked;
begin
  if SessProc <> 0 then
  begin
    if WaitForSingleObject(SessProc, 0) = WAIT_TIMEOUT then
      TerminateProcess(SessProc, 1);
    CloseHandle(SessProc);
    SessProc := 0;
  end;
  if SessIn <> 0 then begin CloseHandle(SessIn); SessIn := 0; end;
  if SessOut <> 0 then begin CloseHandle(SessOut); SessOut := 0; end;
  SessBuf := '';
  SessCmdKey := '';
end;

{ Caller must hold SessLock. }
function SessAliveLocked: Boolean;
begin
  Result := (SessProc <> 0) and (WaitForSingleObject(SessProc, 0) = WAIT_TIMEOUT);
end;

{ Caller must hold SessLock. }
function SessSpawn(const Pid: Integer; out ErrText: String): Boolean;
var
  Jar, JavaExe, ToolsJar, Cp, CmdLineS, ErrPath: String;
  UseModules: Boolean;
  Sa: TAwtSecAttr;
  Si: TAwtStartupInfoW;
  Pi: TAwtProcInfo;
  InRead, InWrite, OutRead, OutWrite, ErrH: THandle;
  CmdLine: WideString;
begin
  Result := False;
  ErrText := '';
  Jar := EnsureHelperJar(ErrText);
  if Jar = '' then Exit;
  JavaExe := FindJavaExe(Pid, UseModules, ToolsJar);
  if JavaExe = '' then
  begin
    ErrText := 'no java executable found for the target JVM';
    Exit;
  end;
  Cp := Jar;
  if ToolsJar <> '' then Cp := Cp + ';' + ToolsJar;
  CmdLineS := QuoteArg(JavaExe);
  if UseModules then CmdLineS := CmdLineS + ' --add-modules ' + QuoteArg('jdk.attach');
  CmdLineS := CmdLineS + ' -cp ' + QuoteArg(Cp) + ' McpAwtAttach --serve ' + QuoteArg(Jar);

  if SessAliveLocked and (SessCmdKey = CmdLineS) then
  begin
    Result := True;
    Exit;
  end;
  SessKillLocked;

  FillChar(Sa, SizeOf(Sa), 0);
  Sa.nLength := SizeOf(Sa);
  Sa.bInheritHandle := True;
  InRead := 0; InWrite := 0; OutRead := 0; OutWrite := 0; ErrH := 0;
  if not AwtCreatePipe(InRead, InWrite, @Sa, 0) then
  begin
    ErrText := 'persistent launcher: CreatePipe(stdin) failed: ' + SysErrorMessage(GetLastError);
    Exit;
  end;
  if not AwtCreatePipe(OutRead, OutWrite, @Sa, 0) then
  begin
    CloseHandle(InRead);
    CloseHandle(InWrite);
    ErrText := 'persistent launcher: CreatePipe(stdout) failed: ' + SysErrorMessage(GetLastError);
    Exit;
  end;
  ErrPath := TempFileName('mrc-awt-serve-err-');
  ErrH := AwtCreateFileW(PWideChar(WideString(ErrPath)), AWT_GENERIC_WRITE,
    AWT_FILE_SHARE_READ, @Sa, AWT_CREATE_ALWAYS, AWT_FILE_ATTRIBUTE_NORMAL_ADM, 0);
  if ErrH = INVALID_HANDLE_VALUE then
  begin
    CloseHandle(InRead);
    CloseHandle(InWrite);
    CloseHandle(OutRead);
    CloseHandle(OutWrite);
    ErrText := 'persistent launcher: cannot create stderr file: ' + SysErrorMessage(GetLastError);
    Exit;
  end;
  { Parent ends must not be inherited, or the launcher never sees EOF on
    stdin and orphans when the agent exits. }
  AwtSetHandleInfo(InWrite, AWT_HANDLE_FLAG_INHERIT, 0);
  AwtSetHandleInfo(OutRead, AWT_HANDLE_FLAG_INHERIT, 0);

  FillChar(Si, SizeOf(Si), 0);
  Si.cb := SizeOf(Si);
  Si.dwFlags := AWT_STARTF_USESTDHANDLES;
  Si.hStdInput := InRead;
  Si.hStdOutput := OutWrite;
  Si.hStdError := ErrH;
  FillChar(Pi, SizeOf(Pi), 0);
  CmdLine := WideString(CmdLineS);
  if not AwtCreateProcessW(nil, PWideChar(CmdLine), nil, nil, True,
    AWT_CREATE_NO_WINDOW, nil, nil, Si, Pi) then
  begin
    ErrText := 'persistent launcher: cannot start java: ' + SysErrorMessage(GetLastError);
    CloseHandle(InRead);
    CloseHandle(InWrite);
    CloseHandle(OutRead);
    CloseHandle(OutWrite);
    CloseHandle(ErrH);
    Exit;
  end;
  CloseHandle(Pi.hThread);
  CloseHandle(InRead);
  CloseHandle(OutWrite);
  CloseHandle(ErrH);
  SessProc := Pi.hProcess;
  SessIn := InWrite;
  SessOut := OutRead;
  SessBuf := '';
  SessCmdKey := CmdLineS;
  Result := True;
end;

{ One request/response round-trip on the persistent launcher.
  Returns True only with a usable OK payload; every other outcome is
  reported via ErrText and the caller falls back to the one-shot path. }
function SessRequest(Pid: Integer; const Mode, Arg1, Arg2: String;
  HasArg1, HasArg2: Boolean; out Res: String; out ErrText: String): Boolean;
var
  Payload, Line, Resp: String;
  Written: DWORD;
  Deadline: Int64;
  Avail, NRead: DWORD;
  Chunk: array[0..8191] of Byte;
  Raw: RawByteString;
  P: Integer;
begin
  Result := False;
  Res := '';
  ErrText := '';
  EnterCriticalSection(SessLock);
  try
    if Int64(GetTickCount64) < SessFailUntil then
    begin
      ErrText := 'persistent launcher in cooldown';
      Exit;
    end;
    if not SessSpawn(Pid, ErrText) then
    begin
      SessFailUntil := Int64(GetTickCount64) + 60000;
      Exit;
    end;
    Payload := IntToStr(Pid) + #9 + Mode;
    if HasArg1 then Payload := Payload + #9 + Arg1;
    if HasArg2 then Payload := Payload + #9 + Arg2;
    Line := B64Encode(RawByteString(Payload)) + #10;
    Written := 0;
    if not WriteFile(SessIn, Line[1], Length(Line), Written, nil) or
      (Written <> DWORD(Length(Line))) then
    begin
      ErrText := 'persistent launcher write failed: ' + SysErrorMessage(GetLastError);
      SessKillLocked;
      SessFailUntil := Int64(GetTickCount64) + 60000;
      Exit;
    end;
    Deadline := Int64(GetTickCount64) + AttachTimeoutMs;
    Resp := '';
    while True do
    begin
      P := Pos(#10, SessBuf);
      if P > 0 then
      begin
        Resp := Copy(SessBuf, 1, P - 1);
        Delete(SessBuf, 1, P);
        Break;
      end;
      if Int64(GetTickCount64) > Deadline then
      begin
        ErrText := 'persistent launcher timed out';
        SessKillLocked;
        SessFailUntil := Int64(GetTickCount64) + 60000;
        Exit;
      end;
      if not SessAliveLocked then
      begin
        ErrText := 'persistent launcher exited';
        SessKillLocked;
        SessFailUntil := Int64(GetTickCount64) + 60000;
        Exit;
      end;
      Avail := 0;
      if AwtPeekNamedPipe(SessOut, nil, 0, nil, @Avail, nil) and (Avail > 0) then
      begin
        if Avail > SizeOf(Chunk) then Avail := SizeOf(Chunk);
        NRead := 0;
        if ReadFile(SessOut, Chunk, Avail, NRead, nil) and (NRead > 0) then
        begin
          SetLength(Raw, NRead);
          Move(Chunk[0], Raw[1], NRead);
          SessBuf := SessBuf + String(Raw);
        end
        else
          Sleep(10);
      end
      else
        Sleep(10);
    end;
    Resp := Trim(Resp);
    if Copy(Resp, 1, 3) = 'OK ' then
    begin
      Res := String(B64Decode(Copy(Resp, 4, MaxInt)));
      Result := Res <> '';
      if not Result then ErrText := 'persistent launcher returned empty output';
    end
    else if Copy(Resp, 1, 4) = 'ERR ' then
      ErrText := 'java attach (persistent) failed: ' +
        String(B64Decode(Copy(Resp, 5, MaxInt)))
    else
      ErrText := 'persistent launcher bad reply';
  finally
    LeaveCriticalSection(SessLock);
  end;
end;

function RunHelperShot(Pid: Integer; const Mode, Arg1, Arg2: String;
  HasArg1, HasArg2, LegacyOptions: Boolean;
  out ErrText: String): String;
var
  Jar, JavaExe, ToolsJar, OutFile, Options, Cp: String;
  UseModules: Boolean;
  CmdLine: WideString;
  StdOutText, StdErrText: String;
  ExitCode: Integer;
  StartTick: Int64;
  SL: TStringList;
  TruncErr: String;
begin
  Result := '';
  ErrText := '';
  StartTick := Int64(GetTickCount64);
  Jar := EnsureHelperJar(ErrText);
  if Jar = '' then
  begin
    Track(False, ErrText, StartTick);
    Exit;
  end;
  JavaExe := FindJavaExe(Pid, UseModules, ToolsJar);
  if JavaExe = '' then
  begin
    ErrText := 'no java executable found for the target JVM';
    LogWarn('awt: no java executable for attach', '{"pid":' + IntToStr(Pid) + '}');
    Track(False, ErrText, StartTick);
    Exit;
  end;
  OutFile := TempFileName('mrc-awt-' + IntToStr(Pid) + '-');
  if LegacyOptions then
    Options := OutFile
  else
  begin
    Options := OutFile + #1 + Mode;
    if HasArg1 then Options := Options + #1 + Arg1;
    if HasArg2 then Options := Options + #1 + Arg2;
  end;
  Cp := Jar;
  if ToolsJar <> '' then Cp := Cp + ';' + ToolsJar;
  CmdLine := QuoteArg(JavaExe);
  if UseModules then CmdLine := CmdLine + ' --add-modules ' + QuoteArg('jdk.attach');
  CmdLine := CmdLine + ' -cp ' + QuoteArg(Cp) + ' McpAwtAttach ' +
    WideString(IntToStr(Pid)) + ' ' + QuoteArg(Jar) + ' ' + QuoteArg(Options);

  if not RunCapture(CmdLine, AttachTimeoutMs, StdOutText, StdErrText, ExitCode) then
  begin
    ErrText := 'could not start the java attach process';
    Track(False, ErrText, StartTick);
    Exit;
  end;
  if not FileExists(OutFile) then
  begin
    TruncErr := Trim(StdErrText);
    if ExitCode < 0 then
      ErrText := Format('java attach timed out after %d ms', [AttachTimeoutMs])
    else if TruncErr = '' then
      ErrText := Format('java attach exited %d without output', [ExitCode])
    else
    begin
      if Length(TruncErr) > 300 then TruncErr := Copy(TruncErr, 1, 300) + '...';
      ErrText := 'java attach failed: ' + TruncErr;
    end;
    LogWarn('awt: attach produced no output',
      '{"pid":' + IntToStr(Pid) + ',"mode":"' + JsonEscape(Mode) + '"}');
    Track(False, ErrText, StartTick);
    Exit;
  end;
  SL := TStringList.Create;
  try
    SL.LoadFromFile(OutFile);
    Result := SL.Text;
  finally
    SL.Free;
    try SysUtils.DeleteFile(OutFile); except end;
  end;
  Track(True, '', StartTick);
end;

{ Persistent-first dispatcher: reuse the launcher JVM when possible
  (skips a JVM startup per operation), fall back to the proven one-shot
  spawn on any persistent failure. Legacy-protocol JVMs always use the
  one-shot path, exactly as before. }
function RunHelperOnce(Pid: Integer; const Mode, Arg1, Arg2: String;
  HasArg1, HasArg2, LegacyOptions: Boolean;
  out ErrText: String): String;
var
  StartTick: Int64;
  PersErr: String;
begin
  Result := '';
  ErrText := '';
  StartTick := Int64(GetTickCount64);
  if not LegacyOptions then
  begin
    PersErr := '';
    if SessRequest(Pid, Mode, Arg1, Arg2, HasArg1, HasArg2, Result, PersErr) then
    begin
      Track(True, '', StartTick);
      Exit;
    end;
    if Pos('persistent launcher', PersErr) = 1 then
      LogWarn('awt: persistent launcher unavailable, using one-shot attach',
        '{"pid":' + IntToStr(Pid) + ',"error":"' + JsonEscape(PersErr) + '"}');
  end;
  Result := RunHelperShot(Pid, Mode, Arg1, Arg2, HasArg1, HasArg2, LegacyOptions, ErrText);
end;

procedure NoteAttachFail(Pid: Integer; const Mode, ErrText: String);
begin
  if ErrText = '' then Exit;
  EnterCriticalSection(Gate);
  try
    AttachFail.Values[IntToStr(Pid) + '|' + Mode] :=
      IntToStr(Int64(GetTickCount64) + 30000) + '|' + ErrText;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

procedure ClearAttachFail(Pid: Integer; const Mode: String);
var
  Idx: Integer;
begin
  EnterCriticalSection(Gate);
  try
    Idx := AttachFail.IndexOfName(IntToStr(Pid) + '|' + Mode);
    if Idx >= 0 then AttachFail.Delete(Idx);
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function AttachFailActive(Pid: Integer; const Mode: String;
  out ErrText: String): Boolean;
var
  Key, V: String;
  Idx, P: Integer;
  UntilTick: Int64;
begin
  Result := False;
  ErrText := '';
  Key := IntToStr(Pid) + '|' + Mode;
  EnterCriticalSection(Gate);
  try
    Idx := AttachFail.IndexOfName(Key);
    if Idx < 0 then Exit;
    V := AttachFail.Values[Key];
    P := Pos('|', V);
    if P = 0 then
    begin
      AttachFail.Delete(Idx);
      Exit;
    end;
    UntilTick := StrToInt64Def(Copy(V, 1, P - 1), 0);
    if Int64(GetTickCount64) > UntilTick then
    begin
      AttachFail.Delete(Idx);
      Exit;
    end;
    ErrText := Copy(V, P + 1, MaxInt);
    Result := True;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function RunHelper(Pid: Integer; const Mode, Arg1, Arg2: String;
  HasArg1, HasArg2: Boolean; out ErrText: String): String;
var
  Legacy: Boolean;
  Retry: String;
  RetryErr: String;
begin
  Result := '';
  ErrText := '';
  EnterCriticalSection(Gate);
  try
    Legacy := LegacyByPid.IndexOf(IntToStr(Pid)) >= 0;
  finally
    LeaveCriticalSection(Gate);
  end;
  if Legacy and (Mode <> 'dump') then
  begin
    ErrText := 'this JVM was first attached with an older AWT helper (dump only); restart the Java app to enable AWT actions';
    Exit;
  end;
  if AttachFailActive(Pid, Mode, ErrText) then Exit; // recent failure for this pid+mode: fail fast
  Result := RunHelperOnce(Pid, Mode, Arg1, Arg2, HasArg1, HasArg2, Legacy, ErrText);
  if Result <> '' then
  begin
    ClearAttachFail(Pid, Mode);
    Exit;
  end;
  if Legacy or (Mode <> 'dump') then
  begin
    NoteAttachFail(Pid, Mode, ErrText);
    Exit;
  end;
  Retry := RunHelperOnce(Pid, Mode, '', '', False, False, True, RetryErr);
  if Retry <> '' then
  begin
    ClearAttachFail(Pid, Mode);
    EnterCriticalSection(Gate);
    try
      if LegacyByPid.IndexOf(IntToStr(Pid)) < 0 then LegacyByPid.Add(IntToStr(Pid));
    finally
      LeaveCriticalSection(Gate);
    end;
    LogWarn('awt: legacy helper protocol worked for this JVM; dumps use it from now on',
      '{"pid":' + IntToStr(Pid) + '}');
    ErrText := '';
    Exit(Retry);
  end;
  if RetryErr <> '' then ErrText := RetryErr;
  NoteAttachFail(Pid, Mode, ErrText);
end;

{ ---------------- parse tree ---------------- }

function ParseTree(const JsonText: String; WHandle: Int64;
  out Nodes: TAwtNodeArray; out ErrText: String): Boolean;
var
  Root: TJSONData;
  WindowsArr, NodesArr: TJSONArray;
  I, J: Integer;
  Win: TJSONData;
  Chosen, ChosenArea, WW, WH, Area: Int64;
  TargetX, TargetY, TargetW, TargetH: Integer;
  WinW, WinH, WinX, WinY: Integer;
  Scale: Double;
  FoundChosen: Boolean;
  ErrVal: TJSONData;
  N: TJSONData;
  W: Integer;
begin
  Nodes := nil;
  ErrText := '';
  Result := False;
  try
    Root := ParseJSONText(RawByteString(JsonText));
  except
    on E: Exception do
    begin
      ErrText := E.Message;
      Exit;
    end;
  end;
  try
    ErrVal := JGet(Root, 'error');
    if (ErrVal <> nil) and (ErrVal.JSONType <> jtNull) then
    begin
      if JArr(Root, 'windows') = nil then
      begin
        ErrText := JS_Str(Root, 'error', '');
        Exit;
      end;
    end;
    WindowsArr := JArr(Root, 'windows');
    if (WindowsArr = nil) or (WindowsArr.Count = 0) then Exit;
    WindowRectOf(WHandle, TargetX, TargetY, TargetW, TargetH);
    Chosen := -1;
    ChosenArea := -1;
    FoundChosen := False;
    for I := 0 to WindowsArr.Count - 1 do
    begin
      Win := WindowsArr[I];
      WW := JS_Int(Win, 'width', 0);
      WH := JS_Int(Win, 'height', 0);
      Area := WW * WH;
      if (TargetW <= 0) or ((Abs(WW - TargetW) <= 4) and (Abs(WH - TargetH) <= 4)) then
      begin
        if Area > ChosenArea then
        begin
          ChosenArea := Area;
          Chosen := JS_Int(Win, 'index', 0);
          FoundChosen := True;
        end;
      end;
    end;
    if not FoundChosen then
    begin
      if WindowsArr.Count = 1 then
        Chosen := JS_Int(WindowsArr[0], 'index', 0)
      else
        Exit;
    end;
    Win := nil;
    for I := 0 to WindowsArr.Count - 1 do
      if JS_Int(WindowsArr[I], 'index', -1) = Chosen then Win := WindowsArr[I];
    if Win = nil then Exit;
    WinW := Integer(JS_Int(Win, 'width', 0));
    WinH := Integer(JS_Int(Win, 'height', 0));
    WinX := Integer(JS_Int(Win, 'x', 0));
    WinY := Integer(JS_Int(Win, 'y', 0));
    if (WHandle = 0) or (WinW <= 0) then
      Scale := 1.0
    else
      Scale := ScaleOfWindow(WHandle, WinW, WinH);

    NodesArr := JArr(Root, 'nodes');
    if NodesArr = nil then Exit;
    SetLength(Nodes, 0);
    for I := 0 to NodesArr.Count - 1 do
    begin
      N := NodesArr[I];
      W := Integer(JS_Int(N, 'w', -1));
      if W <> Chosen then Continue;
      J := Length(Nodes);
      SetLength(Nodes, J + 1);
      Nodes[J].ClassName := JS_Str(N, 'cls', '');
      Nodes[J].Name_ := JS_Str(N, 'name', '');
      Nodes[J].Text := JS_Str(N, 'text', '');
      Nodes[J].AccName := JS_Str(N, 'accName', '');
      Nodes[J].AccRole := JS_Str(N, 'accRole', '');
      if Scale = 1.0 then
      begin
        Nodes[J].X := Integer(JS_Int(N, 'x', 0));
        Nodes[J].Y := Integer(JS_Int(N, 'y', 0));
        Nodes[J].Width := Integer(JS_Int(N, 'width', 0));
        Nodes[J].Height := Integer(JS_Int(N, 'height', 0));
      end
      else
      begin
        Nodes[J].X := TargetX + Round((JS_Int(N, 'x', 0) - WinX) * Scale);
        Nodes[J].Y := TargetY + Round((JS_Int(N, 'y', 0) - WinY) * Scale);
        Nodes[J].Width := Max(0, Round(JS_Int(N, 'width', 0) * Scale));
        Nodes[J].Height := Max(0, Round(JS_Int(N, 'height', 0) * Scale));
      end;
      Nodes[J].Depth := Max(0, Integer(JS_Int(N, 'd', 0)));
      Nodes[J].Visible := JS_BoolTrue(N, 'visible');
      Nodes[J].Showing := JS_BoolTrue(N, 'showing');
      Nodes[J].Enabled := JS_BoolTrue(N, 'enabled');
      Nodes[J].Index := Length(Nodes) - 1;
      Nodes[J].WindowOrdinal := Integer(Chosen);
      Nodes[J].Path := JS_Str(N, 'path', '');
      Nodes[J].TreeRow := Integer(JS_Int(N, 'row', -1));
    end;
    Result := True;
  finally
    Root.Free;
  end;
end;

procedure CachePut(Pid: Integer; WHandle: Int64;
  const Nodes: TAwtNodeArray);
var I: Integer;
begin
  for I := 0 to CacheCount - 1 do
  begin
    if (CachePids[I] = Pid) and (CacheHwnds[I] = WHandle) then
    begin
      CacheNodes[I] := Copy(Nodes);
      CacheExpires[I] := Int64(GetTickCount64) + CacheTtlMs;
      Exit;
    end;
  end;
  if CacheCount >= Length(CachePids) then
  begin
    SetLength(CachePids, Length(CachePids) + 16);
    SetLength(CacheHwnds, Length(CacheHwnds) + 16);
    SetLength(CacheExpires, Length(CacheExpires) + 16);
    SetLength(CacheNodes, Length(CacheNodes) + 16);
  end;
  CachePids[CacheCount] := Pid;
  CacheHwnds[CacheCount] := WHandle;
  CacheExpires[CacheCount] := Int64(GetTickCount64) + CacheTtlMs;
  CacheNodes[CacheCount] := Copy(Nodes);
  Inc(CacheCount);
end;

procedure InvalidateCache(Pid: Integer);
var I, J: Integer;
begin
  EnterCriticalSection(Gate);
  try
    J := 0;
    for I := 0 to CacheCount - 1 do
    begin
      if CachePids[I] <> Pid then
      begin
        CachePids[J] := CachePids[I];
        CacheHwnds[J] := CacheHwnds[I];
        CacheExpires[J] := CacheExpires[I];
        CacheNodes[J] := CacheNodes[I];
        Inc(J);
      end;
    end;
    CacheCount := J;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function AwtReadTree(Hwnd: Int64; Pid: Integer;
  out Nodes: TAwtNodeArray; out ErrText: String): Boolean;
var
  I: Integer;
  JsonText: String;
  Hit: Boolean;
begin
  SetLength(Nodes, 0);
  ErrText := '';
  Result := False;
  if Pid <= 0 then Exit;
  EnterCriticalSection(Gate);
  try
   try
    Hit := False;
    for I := 0 to CacheCount - 1 do
    begin
      if (CachePids[I] = Pid) and (CacheHwnds[I] = Hwnd) and
         (CacheExpires[I] > Int64(GetTickCount64)) then
      begin
        Nodes := Copy(CacheNodes[I]);
        Hit := True;
        Break;
      end;
    end;
    if Hit then Exit(True);
    JsonText := RunHelper(Pid, 'dump', '', '', False, False, ErrText);
    if JsonText = '' then Exit;
    if not ParseTree(JsonText, Hwnd, Nodes, ErrText) then Exit;
    if Length(Nodes) > 0 then CachePut(Pid, Hwnd, Nodes);
    Result := True;
   except
     on E: Exception do
     begin
       ErrText := E.Message;
       LastError := E.Message;
       LastOk := False;
       LogWarn('awt: tree walk failed',
         '{"pid":' + IntToStr(Pid) + ',"error":"' + JsonEscape(E.Message) + '"}');
     end;
   end;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

procedure InvalidateCachePublic(Pid: Integer);
begin
  InvalidateCache(Pid);
end;

function ParseOk(const JsonText, RunError, Mode: String;
  out ErrText: String): Boolean;
var
  Root: TJSONData;
begin
  Result := False;
  ErrText := '';
  if JsonText = '' then
  begin
    if RunError <> '' then ErrText := RunError else ErrText := Mode + ' failed';
    Exit;
  end;
  if (Pos('"ok"', JsonText) = 0) and (Pos('"nodes"', JsonText) > 0) then
  begin
    ErrText := 'this JVM already loaded an older AWT helper (dump only); restart the Java app to enable AWT actions';
    Exit;
  end;
  try
    Root := ParseJSONText(RawByteString(JsonText));
  except
    on E: Exception do
    begin
      ErrText := E.Message;
      Exit;
    end;
  end;
  try
    if JS_BoolTrue(Root, 'ok') then Exit(True);
    ErrText := JS_Str(Root, 'error', Mode + ' failed');
  finally
    Root.Free;
  end;
end;

function NodeArg(const Node: TAwtNode): String;
begin
  Result := IntToStr(Node.WindowOrdinal) + ':' + IntToStr(Node.Index);
end;

function AwtInvoke(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  out ErrText: String): Boolean;
var JsonText: String;
begin
  JsonText := RunHelper(Pid, 'invoke', NodeArg(Node), '', True, False, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'invoke', ErrText);
end;

function AwtSetText(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  const Value: String; out ErrText: String): Boolean;
var JsonText: String;
begin
  JsonText := RunHelper(Pid, 'setText', NodeArg(Node),
    B64Encode(RawByteString(Value)), True, True, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'setText', ErrText);
end;

function StrVal(Data: TJSONData): String;
begin
  if (Data <> nil) and (Data.JSONType = jtString) then
    Result := ToAcpInternal(Data.AsString)
  else
    Result := '';
end;

function AwtReadTable(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  MaxRows: Integer; out Table: TAwtTable; out ErrText: String): Boolean;
var
  JsonText: String;
  Root: TJSONData;
  Cols, RowsArr, RowArr: TJSONArray;
  I, J: Integer;
  Row: TStringList;
begin
  Table := nil;
  ErrText := '';
  Result := False;
  JsonText := RunHelper(Pid, 'table',
    NodeArg(Node) + ':' + IntToStr(Max(0, MaxRows)), '', True, False, ErrText);
  InvalidateCachePublic(Pid);
  if JsonText = '' then Exit;
  try
    Root := ParseJSONText(RawByteString(JsonText));
  except
    on E: Exception do
    begin
      ErrText := E.Message;
      Exit;
    end;
  end;
  try
    if not JS_BoolTrue(Root, 'ok') then
    begin
      ErrText := JS_Str(Root, 'error', 'table read failed');
      Exit;
    end;
    Table := TAwtTable.Create;
    Cols := JArr(Root, 'columns');
    if Cols <> nil then
      for I := 0 to Cols.Count - 1 do
        Table.Columns.Add(StrVal(Cols[I]));
    RowsArr := JArr(Root, 'rows');
    if RowsArr <> nil then
    begin
      for I := 0 to RowsArr.Count - 1 do
      begin
        Row := TStringList.Create;
        RowArr := nil;
        if RowsArr[I] is TJSONArray then
        begin
          RowArr := TJSONArray(RowsArr[I]);
          for J := 0 to RowArr.Count - 1 do
            Row.Add(StrVal(RowArr[J]));
        end;
        Table.Rows.Add(Row);
      end;
    end;
    Table.RowCount := Integer(JS_Int(Root, 'rowCount', 0));
    Table.Truncated := JS_BoolTrue(Root, 'truncated');
    Result := True;
  finally
    Root.Free;
  end;
end;

function AwtFindFirstTable(Hwnd: Int64; Pid: Integer;
  out Node: TAwtNode): Boolean;
var
  Nodes: TAwtNodeArray;
  ErrText: String;
  I: Integer;
begin
  Result := False;
  if not AwtReadTree(Hwnd, Pid, Nodes, ErrText) then Exit;
  for I := 0 to High(Nodes) do
  begin
    if (Pos('JTable', Nodes[I].ClassName) > 0) or
       (Nodes[I].AccRole = 'table') then
    begin
      Node := Nodes[I];
      Exit(True);
    end;
  end;
end;

function ContainsCI2(const Hay, Needle: String): Boolean;
begin
  Result := Pos(LowerCase(Needle), LowerCase(Hay)) > 0;
end;

function AwtFind(Hwnd: Int64; Pid: Integer;
  const NameS, ClassName, ControlType: String;
  HasName, HasClass, HasCtrl: Boolean; Max: Integer;
  HasNear: Boolean; NearX, NearY: Integer;
  out Nodes: TAwtNodeArray): Boolean;
var
  All: TAwtNodeArray;
  ErrText: String;
  I, J: Integer;
  Key: String;
  Disp, AccN, Nm: String;
  Ctrl: String;
  TmpNode: TAwtNode;
  DX, DY, D1, D2: Int64;
begin
  SetLength(Nodes, 0);
  Result := False;
  if not AwtReadTree(Hwnd, Pid, All, ErrText) then Exit;
  Result := True;
  for I := 0 to High(All) do
  begin
    if (not HasNear) and (Length(Nodes) >= Max) then Break;
    if HasNear and (Length(Nodes) >= 500) then Break;
    Disp := AwtFold(AwtNodeDisplayName(All[I]));
    AccN := AwtFold(All[I].AccName);
    Nm := AwtFold(All[I].Name_);
    Key := AwtFold(NameS);
    if HasName and (Pos(Key, Disp) = 0) and (Pos(Key, AccN) = 0) and
       (Pos(Key, Nm) = 0) then Continue;
    if HasClass and not ContainsCI2(All[I].ClassName, ClassName) and
       not ContainsCI2(All[I].AccRole, ClassName) then Continue;
    Ctrl := AwtNodeControlType(All[I]);
    if HasCtrl and not ContainsCI2(Ctrl, ControlType) and
       not ContainsCI2(All[I].AccRole, ControlType) then Continue;
    SetLength(Nodes, Length(Nodes) + 1);
    Nodes[High(Nodes)] := All[I];
  end;
  if HasNear then
  begin
    // insertion sort by squared center distance
    for I := 1 to High(Nodes) do
    begin
      TmpNode := Nodes[I];
      J := I - 1;
      while J >= 0 do
      begin
        DX := (Nodes[J].X + Nodes[J].Width div 2) - NearX;
        DY := (Nodes[J].Y + Nodes[J].Height div 2) - NearY;
        D1 := DX * DX + DY * DY;
        DX := (TmpNode.X + TmpNode.Width div 2) - NearX;
        DY := (TmpNode.Y + TmpNode.Height div 2) - NearY;
        D2 := DX * DX + DY * DY;
        if D1 <= D2 then Break;
        Nodes[J + 1] := Nodes[J];
        Dec(J);
      end;
      Nodes[J + 1] := TmpNode;
    end;
    if Length(Nodes) > Max then SetLength(Nodes, Max);
  end;
end;

function AwtHelperInfo(Pid: Integer; out Version: String;
  out ModalTitles: TStringList): Boolean;
var
  JsonText, ErrText: String;
  Root: TJSONData;
  Wins: TJSONArray;
  I: Integer;
begin
  Version := '';
  ModalTitles := TStringList.Create;
  Result := False;
  if Pid <= 0 then Exit;
  JsonText := RunHelper(Pid, 'dump', '', '', False, False, ErrText);
  if JsonText = '' then Exit;
  try
    Root := ParseJSONText(RawByteString(JsonText));
  except
    Exit;
  end;
  try
    Version := JS_Str(Root, 'helperVersion', '');
    Wins := JArr(Root, 'windows');
    if Wins <> nil then
      for I := 0 to Wins.Count - 1 do
        if JS_BoolTrue(Wins[I], 'modal') then
          ModalTitles.Add(JS_Str(Wins[I], 'title', ''));
    Result := True;
  finally
    Root.Free;
  end;
end;

function EscapePanelField(const S: String): String;
begin
  Result := StringReplace(S, '\', '\\', [rfReplaceAll]);
  Result := StringReplace(Result, '|', '\|', [rfReplaceAll]);
  Result := StringReplace(Result, #13#10, #10, [rfReplaceAll]);
  Result := StringReplace(Result, #10, '\n', [rfReplaceAll]);
end;

function EncodePanelLine(const C: TPanelSpec): String;
begin
  Result := EscapePanelField(C.Typ) + '|' + EscapePanelField(C.Name_) + '|' +
    EscapePanelField(C.Text) + '|' + EscapePanelField(C.ActionKind) + '|' +
    EscapePanelField(C.ActionArg);
end;

function AwtShowPanel(Hwnd: Int64; Pid: Integer; const Host: String;
  Comps: array of TPanelSpec; CompCount: Integer;
  out HostOut, ErrText: String): Boolean;
var
  SpecB64: String;
  I: Integer;
  SpecText: String;
  JsonText: String;
  Root: TJSONData;
begin
  HostOut := '';
  if CompCount > 0 then
  begin
    SpecText := '';
    for I := 0 to CompCount - 1 do
    begin
      if I > 0 then SpecText := SpecText + #10;
      SpecText := SpecText + EncodePanelLine(Comps[I]);
    end;
    SpecB64 := B64Encode(RawByteString(SpecText));
    JsonText := RunHelper(Pid, 'panel', Host, SpecB64, True, True, ErrText);
  end
  else
    JsonText := RunHelper(Pid, 'panel', Host, '', True, False, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'panel', ErrText);
  if Result then
  begin
    try
      Root := ParseJSONText(RawByteString(JsonText));
      try
        HostOut := JS_Str(Root, 'host', '');
      finally
        Root.Free;
      end;
    except
    end;
  end;
end;

function AwtHidePanel(Hwnd: Int64; Pid: Integer; out ErrText: String): Boolean;
var JsonText: String;
begin
  JsonText := RunHelper(Pid, 'panelClose', '', '', False, False, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'panelClose', ErrText);
end;

function AwtAddComponent(Hwnd: Int64; Pid: Integer; const Parent: TAwtNode;
  const Comp: TPanelSpec; out NewIndex: Integer; out ErrText: String): Boolean;
var
  JsonText: String;
  Root: TJSONData;
begin
  NewIndex := -1;
  JsonText := RunHelper(Pid, 'addComp', NodeArg(Parent),
    B64Encode(RawByteString(EncodePanelLine(Comp))), True, True, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'addComp', ErrText);
  if Result then
  begin
    try
      Root := ParseJSONText(RawByteString(JsonText));
      try
        NewIndex := Integer(JS_Int(Root, 'index', -1));
      finally
        Root.Free;
      end;
    except
    end;
  end;
end;

function AwtRemoveComponent(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  out ErrText: String): Boolean;
var JsonText: String;
begin
  JsonText := RunHelper(Pid, 'removeComp', NodeArg(Node), '', True, False, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'removeComp', ErrText);
end;

function AwtSetProp(Hwnd: Int64; Pid: Integer; const Node: TAwtNode;
  const Key, Value: String; out ActualW, ActualH: Integer;
  out ErrText: String): Boolean;
var
  JsonText: String;
  Root: TJSONData;
begin
  ActualW := -1;
  ActualH := -1;
  JsonText := RunHelper(Pid, 'setProp', NodeArg(Node),
    Key + '=' + B64Encode(RawByteString(Value)), True, True, ErrText);
  InvalidateCachePublic(Pid);
  Result := ParseOk(JsonText, ErrText, 'setProp', ErrText);
  if Result then
  begin
    try
      Root := ParseJSONText(RawByteString(JsonText));
      try
        ActualW := Integer(JS_Int(Root, 'width', -1));
        ActualH := Integer(JS_Int(Root, 'height', -1));
      finally
        Root.Free;
      end;
    except
    end;
  end;
end;

{ ---------------- patch registry ---------------- }

function PatchRegistryPath: String;
begin
  Result := IncludeTrailingPathDelimiter(LocalDir) + 'hotpatches.json';
end;

type
  TPatchRecord = record
    Spec: String;
    Backup: String;
    Source: String;
  end;
  TPatchArray = array of TPatchRecord;

function LoadPatchRegistry: TPatchArray;
var
  SL: TStringList;
  Root: TJSONData;
  Arr: TJSONArray;
  I: Integer;
begin
  SetLength(Result, 0);
  if not FileExists(PatchRegistryPath) then Exit;
  SL := TStringList.Create;
  try
    try
      SL.LoadFromFile(PatchRegistryPath);
      Root := GetJSON(SL.Text);
    except
      Exit;
    end;
    try
      if Root is TJSONArray then
      begin
        Arr := TJSONArray(Root);
        SetLength(Result, Arr.Count);
        for I := 0 to Arr.Count - 1 do
        begin
          Result[I].Spec := JS_Str(Arr[I], 'Spec', '');
          Result[I].Backup := JS_Str(Arr[I], 'Backup', '');
          Result[I].Source := JS_Str(Arr[I], 'Source', '');
        end;
      end;
    finally
      Root.Free;
    end;
  finally
    SL.Free;
  end;
end;

procedure SavePatchRegistry(const Records: TPatchArray);
var
  Arr: TJSONArray;
  O: TJSONObject;
  I: Integer;
  Tmp: String;
  SL: TStringList;
begin
  Arr := TJSONArray.Create;
  for I := 0 to High(Records) do
  begin
    O := TJSONObject.Create;
    O.Elements['Spec'] := TJSONString.Create(Records[I].Spec);
    O.Elements['Backup'] := TJSONString.Create(Records[I].Backup);
    O.Elements['Source'] := TJSONString.Create(Records[I].Source);
    Arr.Add(O);
  end;
  try
    Tmp := PatchRegistryPath + '.tmp';
    SL := TStringList.Create;
    try
      SL.Text := JsonSerialize(Arr);
      SL.SaveToFile(Tmp);
    finally
      SL.Free;
    end;
    if FileExists(PatchRegistryPath) then SysUtils.DeleteFile(PatchRegistryPath);
    RenameFile(Tmp, PatchRegistryPath);
  except
    on E: Exception do
      LogWarn('awt: saving patch registry failed',
        '{"error":"' + JsonEscape(E.Message) + '"}');
  end;
  Arr.Free;
end;

procedure RecordPatch(const Spec, Backup, Source: String);
var
  Records: TPatchArray;
  I, Count: Integer;
begin
  EnterCriticalSection(Gate);
  try
    Records := LoadPatchRegistry;
    Count := 0;
    for I := 0 to High(Records) do
      if Records[I].Spec <> Spec then
      begin
        Records[Count] := Records[I];
        Inc(Count);
      end;
    SetLength(Records, Count + 1);
    Records[Count].Spec := Spec;
    Records[Count].Backup := Backup;
    Records[Count].Source := Source;
    SavePatchRegistry(Records);
  finally
    LeaveCriticalSection(Gate);
  end;
end;

procedure UnrecordPatches(const BackupRoot: String);
var
  Root: String;
  Records: TPatchArray;
  I, Count, Before: Integer;
begin
  Root := BackupRoot;
  while (Length(Root) > 0) and (Root[Length(Root)] in ['\', '/']) do
    SetLength(Root, Length(Root) - 1);
  EnterCriticalSection(Gate);
  try
    Records := LoadPatchRegistry;
    Before := Length(Records);
    Count := 0;
    for I := 0 to High(Records) do
    begin
      if Copy(LowerCase(Records[I].Backup), 1, Length(Root)) <>
         LowerCase(Root) then
      begin
        Records[Count] := Records[I];
        Inc(Count);
      end;
    end;
    if Count <> Before then
    begin
      SetLength(Records, Count);
      SavePatchRegistry(Records);
    end;
  finally
    LeaveCriticalSection(Gate);
  end;
end;

function AwtPatchDelegate(Pid: Integer; const Spec, BackupBase: String;
  SnippetSource: String; HasSnippet: Boolean;
  out Backup, ErrText: String): Boolean;
var
  Mode, Arg2, SrcPath, SrcDir: String;
  JsonText: String;
  Root: TJSONData;
  Bytes: RawByteString;
  FS: TFileStream;
begin
  Backup := '';
  Arg2 := BackupBase;
  if HasSnippet then
  begin
    Mode := 'snippetPatch';
    Bytes := RawByteString(SnippetSource);
    SrcDir := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
      'mrc-snippets';
    ForceDirectories(SrcDir);
    SrcPath := SrcDir + '\snippet-' + Copy(Sha256HexOf(Bytes), 1, 12) + '.java';
    FS := TFileStream.Create(SrcPath, fmCreate or fmShareDenyNone);
    try
      if Length(Bytes) > 0 then FS.Write(Bytes[1], Length(Bytes));
    finally
      FS.Free;
    end;
    Arg2 := BackupBase + #2 + SrcPath;
  end
  else
    Mode := 'patchDelegate';
  JsonText := RunHelper(Pid, Mode, Spec, Arg2, True, True, ErrText);
  Result := ParseOk(JsonText, ErrText, 'patchDelegate', ErrText);
  if Result then
  begin
    try
      Root := ParseJSONText(RawByteString(JsonText));
      try
        Backup := JS_Str(Root, 'backup', '');
      finally
        Root.Free;
      end;
    except
    end;
    RecordPatch(Spec, Backup, SnippetSource);
  end;
end;

function AwtProbeClass(Pid: Integer; const ClassToProbe, AnchorClass: String;
  out RawJson: String): Boolean;
var ErrText: String;
begin
  RawJson := RunHelper(Pid, 'probeClass', ClassToProbe, AnchorClass,
    True, True, ErrText);
  Result := RawJson <> '';
end;

function AwtPatchRestore(Pid: Integer; const BackupRoot: String;
  out ErrText: String): Boolean;
var JsonText: String;
begin
  JsonText := RunHelper(Pid, 'patchRestore', BackupRoot, '', True, False, ErrText);
  Result := ParseOk(JsonText, ErrText, 'patchRestore', ErrText);
  if Result then UnrecordPatches(BackupRoot);
end;

function ParentDirOf(const Path: String): String;
begin
  Result := ExtractFileDir(Path);
end;

function AwtPatchReapply(Pid: Integer; out Applied, Failed: Integer;
  out ErrText: String): Boolean;
var
  Records: TPatchArray;
  I: Integer;
  BackupBase, Backup, OneErr: String;
begin
  Applied := 0;
  Failed := 0;
  ErrText := '';
  EnterCriticalSection(Gate);
  try
    Records := LoadPatchRegistry;
  finally
    LeaveCriticalSection(Gate);
  end;
  if Length(Records) = 0 then
  begin
    ErrText := 'no recorded hotpatches';
    Exit(False);
  end;
  Result := True;
  for I := 0 to High(Records) do
  begin
    BackupBase := ParentDirOf(ParentDirOf(ParentDirOf(Records[I].Backup)));
    if BackupBase = '' then
      BackupBase := SysUtils.GetEnvironmentVariable('TEMP');
    if AwtPatchDelegate(Pid, Records[I].Spec, BackupBase, Records[I].Source,
      Records[I].Source <> '', Backup, OneErr) then
      Inc(Applied)
    else
    begin
      Inc(Failed);
      ErrText := OneErr;
    end;
  end;
  if Failed > 0 then Result := False;
end;

function AwtStatusJson: TJSONObject;
var
  JarPath: String;
  LegacyArr: TJSONArray;
  Pids: TStringList;
  I: Integer;
begin
  Result := TJSONObject.Create;
  Result.Elements['helperEmbedded'] :=
    TJSONBoolean.Create(AwtHelperEmbedded);
  JarPath := ExtractedHelperJar;
  if JarPath <> '' then
    Result.Elements['helperJar'] := TJSONString.Create(JarPath)
  else
    Result.Elements['helperJar'] := TJSONNull.Create;
  EnterCriticalSection(Gate);
  try
    if LastError <> '' then
      Result.Elements['lastError'] := TJSONString.Create(LastError)
    else
      Result.Elements['lastError'] := TJSONNull.Create;
    Result.Elements['lastDurationMs'] :=
      TJSONInt64Number.Create(LastDurationMs);
    Result.Elements['lastOk'] := TJSONBoolean.Create(LastOk);
    Result.Elements['cacheEntries'] := TJSONInt64Number.Create(CacheCount);
    Pids := TStringList.Create;
    try
      Pids.Assign(LegacyByPid);
      Pids.Sort;
      LegacyArr := TJSONArray.Create;
      for I := 0 to Pids.Count - 1 do
        LegacyArr.Add(TJSONInt64Number.Create(StrToIntDef(Pids[I], 0)));
      Result.Elements['legacyHelperPids'] := LegacyArr;
    finally
      Pids.Free;
    end;
  finally
    LeaveCriticalSection(Gate);
  end;
  if LastAttachIso <> '' then
    Result.Elements['lastAttachUtc'] := TJSONString.Create(LastAttachIso)
  else
    Result.Elements['lastAttachUtc'] := TJSONNull.Create;
end;

initialization
  InitializeCriticalSection(Gate);
  InitializeCriticalSection(SessLock);
  LegacyByPid := TStringList.Create;
  LegacyByPid.CaseSensitive := False;
  AttachFail := TStringList.Create;
  AttachFail.CaseSensitive := False;
finalization
  EnterCriticalSection(SessLock);
  try
    SessKillLocked;
  finally
    LeaveCriticalSection(SessLock);
  end;
  DeleteCriticalSection(SessLock);
  LegacyByPid.Free;
  AttachFail.Free;
  DeleteCriticalSection(Gate);
end.
