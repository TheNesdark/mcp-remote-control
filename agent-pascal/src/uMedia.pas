{$mode objfpc}{$H+}
{ Media jobs: camera (ffmpeg dshow still), record (GDI frames + ffmpeg
  x264 encode or pure MJPEG-AVI fallback), live stream (ffmpeg gdigrab /
  dshow MJPEG pump or GDI fallback), and diagnose. Port of Camera.cs,
  Record.cs, Stream.cs, Diagnose.cs. }
unit uMedia;

interface

uses
  SysUtils, Classes, Windows, fpjson, uJobs, uConn;

procedure CameraJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure RecordJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure RecordStatusJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure DiagnoseJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
function FindFfmpeg: String;
function RecordStatusObj: TJSONObject;

type
  TStreamManager = class(TStreamMgr)
  private
    FSend: TTextSend;
    FSessions: TStringList; // streamId -> TStreamSession
    FLock: TRTLCriticalSection;
  public
    constructor Create(Send: TTextSend);
    destructor Destroy; override;
    procedure Start(const StreamId, Source: String; Fps, Quality,
      MaxWidth: Integer; const DeviceSel: String); override;
    procedure Stop(const StreamId: String); override;
    procedure StopAll; override;
    function AnyActive: Boolean;
  end;

implementation

uses
  uJx, uLog, uWin, uShot, uProc, uSettings, uJab, uAwt, jsonparser, Math;

{$I uVersion.inc}

{ ---------------- ffmpeg / camera ---------------- }

function FindFfmpeg: String;
var
  Cand: String;
  PathEnv: String;
  Parts: TStringList;
  I: Integer;
begin
  Result := '';
  Cand := IncludeTrailingPathDelimiter(ExeDir) + 'ffmpeg.exe';
  if FileExists(Cand) then Exit(Cand);
  PathEnv := SysUtils.GetEnvironmentVariable('PATH');
  Parts := TStringList.Create;
  try
    Parts.CommaText := StringReplace(PathEnv, ';', ',', [rfReplaceAll]);
    for I := 0 to Parts.Count - 1 do
    begin
      Cand := IncludeTrailingPathDelimiter(Trim(Parts[I])) + 'ffmpeg.exe';
      if FileExists(Cand) then Exit(Cand);
    end;
  finally
    Parts.Free;
  end;
end;

function VideoDevices(const Ffmpeg: String): TStringList;
var
  StdOutText, StdErrText: String;
  ExitCode: Integer;
  Lines: TStringList;
  I, Q1, Q2: Integer;
  Line, Name: String;
begin
  Result := TStringList.Create;
  Result.CaseSensitive := False;
  if not RunCapture(QuoteArg(Ffmpeg) + ' -list_devices true -f dshow -i dummy',
    10000, StdOutText, StdErrText, ExitCode) then Exit;
  Lines := TStringList.Create;
  try
    Lines.Text := StdErrText;
    for I := 0 to Lines.Count - 1 do
    begin
      Line := Lines[I];
      if Pos('(video)', Line) > 0 then
      begin
        Q1 := Pos('"', Line);
        Q2 := LastDelimiter('"', Line);
        if (Q1 > 0) and (Q2 > Q1) then
        begin
          Name := Copy(Line, Q1 + 1, Q2 - Q1 - 1);
          if Result.IndexOf(Name) < 0 then Result.Add(Name);
        end;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

function FirstVideoDevice(const Ffmpeg: String): String;
var
  Devs: TStringList;
begin
  Result := '';
  Devs := VideoDevices(Ffmpeg);
  try
    if Devs.Count > 0 then Result := Devs[0];
  finally
    Devs.Free;
  end;
end;

{ '' = first device; all-digits = 1-based index; otherwise exact name
  (case-insensitive). '' when nothing matches. }
function ResolveVideoDevice(const Ffmpeg, Sel: String): String;
var
  Devs: TStringList;
  I, Idx: Integer;
  AllDigits: Boolean;
begin
  Result := '';
  Devs := VideoDevices(Ffmpeg);
  try
    if Devs.Count = 0 then Exit;
    if Sel = '' then Exit(Devs[0]);
    AllDigits := True;
    for I := 1 to Length(Sel) do
      if (Sel[I] < '0') or (Sel[I] > '9') then
      begin
        AllDigits := False;
        Break;
      end;
    if AllDigits then
    begin
      Idx := StrToIntDef(Sel, 0);
      if (Idx >= 1) and (Idx <= Devs.Count) then Result := Devs[Idx - 1];
      Exit;
    end;
    for I := 0 to Devs.Count - 1 do
      if SameText(Devs[I], Sel) then Exit(Devs[I]);
  finally
    Devs.Free;
  end;
end;

function GuidHex32: String;
begin
  Result := Format('%x%x%x%x', [Int64(GetTickCount64),
    LongWord(GetCurrentProcessId), Random(MaxInt), Random(MaxInt)]);
  while Length(Result) < 32 do Result := Result + '0';
  if Length(Result) > 32 then Result := Copy(Result, 1, 32);
end;

procedure CameraJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Format: String;
  Quality: Integer;
  Ffmpeg, Device, DeviceSel, TmpPath, CmdLine: String;
  ExitCode: Integer;
  Started: Boolean;
  StartTick: Int64;
  Elapsed: Int64;
  Bytes, Encoded: RawByteString;
  Pix: TPixBuf;
  FS: TFileStream;
  B64: String;
  I: Integer;
  Meta: TJSONObject;
  Qv: Integer;
begin
  Format := LowerCase(JS_Str(Params, 'format', 'jpeg'));
  if (Format <> 'png') and (Format <> 'jpeg') then Format := 'jpeg';
  Quality := Integer(JS_Int(Params, 'quality', 70));
  if Quality < 1 then Quality := 1;
  if Quality > 100 then Quality := 100;

  Ffmpeg := FindFfmpeg;
  if Ffmpeg = '' then
  begin
    Outc := OutcomeFail('camera failed: ffmpeg not found');
    Exit;
  end;
  DeviceSel := JS_Str(Params, 'device', '');
  Device := ResolveVideoDevice(Ffmpeg, DeviceSel);
  if Device = '' then
  begin
    if DeviceSel <> '' then
      Outc := OutcomeFail('camera failed: video device not found: ' + DeviceSel)
    else
      Outc := OutcomeFail('camera failed: no video input device found');
    Exit;
  end;
  TmpPath := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) +
    'mrc-cam-' + GuidHex32 + '.jpg';
  Qv := 31 - Quality div 4;
  if Qv < 2 then Qv := 2;
  CmdLine := QuoteArg(Ffmpeg) + ' -y -f dshow -i video="' + Device +
    '" -frames:v 1 -q:v ' + IntToStr(Qv) + ' ' + QuoteArg(TmpPath);
  StartTick := Int64(GetTickCount64);
  Started := SpawnWait(WideString(CmdLine), 15000, ExitCode);
  Elapsed := Int64(GetTickCount64) - StartTick;
  if not Started then
  begin
    Outc := OutcomeFail('camera failed: ffmpeg did not start');
    Exit;
  end;
  if Elapsed >= 15000 then
  begin
    Outc := OutcomeFail('camera failed: ffmpeg timeout');
    Exit;
  end;
  if (ExitCode <> 0) or not FileExists(TmpPath) then
  begin
    Outc := OutcomeFail('camera failed: ffmpeg exited ' + IntToStr(ExitCode));
    Exit;
  end;
  FS := TFileStream.Create(TmpPath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Bytes, FS.Size);
    if FS.Size > 0 then FS.Read(Bytes[1], FS.Size);
  finally
    FS.Free;
    try SysUtils.DeleteFile(TmpPath); except end;
  end;
  if Length(Bytes) = 0 then
  begin
    Outc := OutcomeFail('camera failed: empty capture');
    Exit;
  end;
  try
    Pix := PixFromImageBytes(Bytes);
    Encoded := EncodePix(Pix, Format, Quality);
  except
    on E: Exception do
    begin
      Outc := OutcomeFail('camera failed: ' + E.Message);
      Exit;
    end;
  end;
  B64 := B64Encode(Encoded);
  I := 1;
  while I <= Length(B64) do
  begin
    Ctx.Stdout(Copy(B64, I, 262144), 'base64');
    Inc(I, 262144);
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['format'] := TJSONString.Create(Format);
  Meta.Elements['bytes'] := TJSONInt64Number.Create(Length(Encoded));
  Meta.Elements['sha256'] := TJSONString.Create(Sha256HexOf(Encoded));
  Meta.Elements['device'] := TJSONString.Create(Device);
  Meta.Elements['width'] := TJSONInt64Number.Create(Pix.W);
  Meta.Elements['height'] := TJSONInt64Number.Create(Pix.H);
  Outc := OutcomeOk(Meta);
end;

{ ---------------- record ---------------- }

type
  TOpenRec = record
    Active: Boolean;
    FrameDir: String;
    OutPath: String;
    Frames: Int64;
    Fps: Integer;
    W, H: Integer;
    StartedTick: Int64;
    StopEvent: THandle;
    Thread: TThread;
  end;

  TSplitRec = record
    HasState: Boolean;
    FrameDir: String;
    OutPath: String;
    Frames: Integer;
    Fps: Integer;
    W, H: Integer;
    Encoder: String;
    ErrText: String;
    Done: Boolean;
    ProcStarted: Boolean;
    ProcHandle: THandle;
    ThreadHandle: THandle;
  end;

var
  RecLock: TRTLCriticalSection;
  OpenRec: TOpenRec;
  SplitRec: TSplitRec;

function TempPathOf(const Name: String): String;
begin
  Result := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('TEMP')) + Name;
end;

function Pad6(N: Integer): String;
begin
  Result := IntToStr(N);
  while Length(Result) < 6 do Result := '0' + Result;
end;

procedure TargetArea(Params: TJSONData; out X, Y, W, H: Integer);
var
  WidFound: Boolean;
  Wid: Int64;
  XF, YF, WF, HF: Boolean;
  XV, YV, WV, HV: Int64;
begin
  Wid := JS_IntOrNil(Params, 'window_id', WidFound);
  if WidFound and WindowRectOf(Wid, X, Y, W, H) and (W > 0) and (H > 0) then Exit;
  XV := JS_IntOrNil(Params, 'x', XF);
  YV := JS_IntOrNil(Params, 'y', YF);
  WV := JS_IntOrNil(Params, 'width', WF);
  HV := JS_IntOrNil(Params, 'height', HF);
  if XF and YF and WF and HF and (WV > 0) and (HV > 0) then
  begin
    X := Integer(XV); Y := Integer(YV);
    W := Integer(WV); H := Integer(HV);
    Exit;
  end;
  VirtualRect(X, Y, W, H);
end;

function CaptureFramesFixed(const FrameDir: String; X, Y, W, H: Integer;
  Seconds, Fps: Integer; Ctx: TJobContext): Integer;
var
  Total, PerMs, Budget, I: Integer;
  Elapsed, Target: Int64;
  StartTick: Int64;
  Pix: TPixBuf;
  Path: String;
begin
  Result := 0;
  Total := Seconds * Fps;
  PerMs := 1000 div Fps;
  if PerMs < 1 then PerMs := 1;
  Budget := Seconds * 1000;
  StartTick := Int64(GetTickCount64);
  for I := 0 to Total - 1 do
  begin
    if (Ctx <> nil) and (Ctx.IsCancelled or Ctx.IsTimedOut) then Break;
    Pix := CaptureRectPix(X, Y, W, H);
    Path := IncludeTrailingPathDelimiter(FrameDir) + Pad6(I) + '.jpg';
    if SavePixFile(Pix, Path, 'jpeg', 75) then Inc(Result);
    Elapsed := Int64(GetTickCount64) - StartTick;
    Target := (I + 1) * PerMs;
    if (Elapsed < Target) and (Target < Budget) then
      Sleep(Integer(Target - Elapsed))
    else if Elapsed >= Budget then
      Break;
  end;
end;

type
  TOpenCaptureThread = class(TThread)
  private
    FX, FY, FW, FH: Integer;
    FDir: String;
    FFps: Integer;
    FStop: THandle;
  public
    constructor Create(X, Y, W, H: Integer; const Dir: String;
      Fps: Integer; StopEvent: THandle);
    procedure Execute; override;
  end;

constructor TOpenCaptureThread.Create(X, Y, W, H: Integer; const Dir: String;
  Fps: Integer; StopEvent: THandle);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FX := X; FY := Y; FW := W; FH := H;
  FDir := Dir;
  FFps := Fps;
  FStop := StopEvent;
  Start;
end;

procedure TOpenCaptureThread.Execute;
var
  PerMs, I: Integer;
  StartTick, Elapsed, Target: Int64;
  Pix: TPixBuf;
  Path: String;
  WaitMs: Integer;
begin
  PerMs := 1000 div FFps;
  if PerMs < 1 then PerMs := 1;
  StartTick := Int64(GetTickCount64);
  I := 0;
  while WaitForSingleObject(FStop, 0) <> WAIT_OBJECT_0 do
  begin
    Pix := CaptureRectPix(FX, FY, FW, FH);
    Path := IncludeTrailingPathDelimiter(FDir) + Pad6(I) + '.jpg';
    if SavePixFile(Pix, Path, 'jpeg', 75) then
    begin
      EnterCriticalSection(RecLock);
      try
        OpenRec.Frames := I + 1;
      finally
        LeaveCriticalSection(RecLock);
      end;
      Inc(I);
    end;
    Elapsed := Int64(GetTickCount64) - StartTick;
    Target := Int64(I) * PerMs;
    if Elapsed < Target then
    begin
      WaitMs := Integer(Target - Elapsed);
      if WaitMs > PerMs then WaitMs := PerMs;
      WaitForSingleObject(FStop, Cardinal(WaitMs));
    end;
  end;
end;

procedure DeleteDirRecursive(const Dir: String);
var
  SR: TSearchRec;
  Full: String;
begin
  if FindFirst(Dir + '\*.*', faAnyFile, SR) = 0 then
  begin
    repeat
      if (SR.Name <> '.') and (SR.Name <> '..') then
      begin
        Full := IncludeTrailingPathDelimiter(Dir) + SR.Name;
        if (SR.Attr and faDirectory) <> 0 then
          DeleteDirRecursive(Full)
        else
          SysUtils.DeleteFile(Full);
      end;
    until FindNext(SR) <> 0;
    SysUtils.FindClose(SR);
  end;
  RemoveDir(Dir);
end;

procedure RunFfmpegEncodeSync(const FrameDir, OutPath: String; Fps: Integer);
var
  Ffmpeg, CmdLine: String;
  ExitCode: Integer;
begin
  Ffmpeg := FindFfmpeg;
  if Ffmpeg = '' then raise Exception.Create('ffmpeg not found');
  CmdLine := QuoteArg(Ffmpeg) + ' -y -framerate ' + IntToStr(Fps) +
    ' -start_number 0 -i "' + FrameDir + '\%06d.jpg" -c:v libx264 -pix_fmt yuv420p -crf 23 -movflags +faststart ' +
    QuoteArg(OutPath);
  if not SpawnWait(WideString(CmdLine), 600000, ExitCode) then
    raise Exception.Create('ffmpeg did not start');
  if ExitCode <> 0 then
    raise Exception.Create('ffmpeg exited ' + IntToStr(ExitCode));
end;

procedure StartFfmpegEncode(const FrameDir, OutPath: String; Fps: Integer;
  out ProcHandle, ThreadHandle: THandle);
var
  Ffmpeg, CmdLine: String;
  SI: TStartupInfoW;
  PI: TProcessInformation;
begin
  ProcHandle := 0;
  ThreadHandle := 0;
  Ffmpeg := FindFfmpeg;
  if Ffmpeg = '' then raise Exception.Create('ffmpeg not found');
  CmdLine := QuoteArg(Ffmpeg) + ' -y -framerate ' + IntToStr(Fps) +
    ' -start_number 0 -i "' + FrameDir + '\%06d.jpg" -c:v libx264 -pix_fmt yuv420p -crf 23 -movflags +faststart ' +
    QuoteArg(OutPath);
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  if not CreateProcessW(nil, PwideChar(WideString(CmdLine)), nil, nil, False,
    CREATE_NO_WINDOW, nil, nil, SI, PI) then
    raise Exception.Create('ffmpeg did not start');
  ProcHandle := PI.hProcess;
  ThreadHandle := PI.hThread;
end;

procedure WriteU32(FS: TFileStream; V: Cardinal);
var B: array[0..3] of Byte;
begin
  B[0] := Byte(V); B[1] := Byte(V shr 8); B[2] := Byte(V shr 16); B[3] := Byte(V shr 24);
  FS.Write(B, 4);
end;

procedure WriteU16(FS: TFileStream; V: Word);
var B: array[0..1] of Byte;
begin
  B[0] := Byte(V); B[1] := Byte(V shr 8);
  FS.Write(B, 2);
end;

procedure WriteI32(FS: TFileStream; V: Integer);
begin
  WriteU32(FS, Cardinal(V));
end;

procedure WriteTag(FS: TFileStream; const S: String);
begin
  FS.Write(S[1], Length(S));
end;

procedure PatchU32(FS: TFileStream; Pos: Int64; V: Cardinal);
var Cur: Int64;
begin
  Cur := FS.Position;
  FS.Seek(Pos, soFromBeginning);
  WriteU32(FS, V);
  FS.Seek(Cur, soFromBeginning);
end;

function FileBytesOf(const Path: String): RawByteString;
var FS: TFileStream;
begin
  Result := '';
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, FS.Size);
    if FS.Size > 0 then FS.Read(Result[1], FS.Size);
  finally
    FS.Free;
  end;
end;

procedure WriteMjpegAvi(const FrameDir, OutPath: String;
  FrameCount, Fps, W, H: Integer);
var
  Names: TStringList;
  SR: TSearchRec;
  FS: TFileStream;
  I: Integer;
  FrameBytes: RawByteString;
  PayloadLen: Int64;
  IndexData: RawByteString;
  Entry: RawByteString;
  RiffSizePos, HdrlSizePos, StrlSizePos, MoviSizePos: Int64;
  IdxCount: Integer;
  ZeroByte: Byte;
  Off: Cardinal;
  Take: Integer;
  TmpEntry: RawByteString;
begin
  Names := TStringList.Create;
  FS := nil;
  try
    if FindFirst(IncludeTrailingPathDelimiter(FrameDir) + '*.jpg', faAnyFile, SR) = 0 then
    begin
      repeat
        Names.Add(SR.Name);
      until FindNext(SR) <> 0;
      SysUtils.FindClose(SR);
    end;
    Names.Sort;
    Take := FrameCount;
    if Take > Names.Count then Take := Names.Count;

    // first pass: compute movi payload length
    PayloadLen := 0;
    for I := 0 to Take - 1 do
    begin
      FrameBytes := FileBytesOf(IncludeTrailingPathDelimiter(FrameDir) + Names[I]);
      Inc(PayloadLen, 8 + Length(FrameBytes) + (Length(FrameBytes) mod 2));
    end;

    FS := TFileStream.Create(OutPath, fmCreate or fmShareDenyNone);
    WriteTag(FS, 'RIFF');
    RiffSizePos := FS.Position;
    WriteU32(FS, 0);
    WriteTag(FS, 'AVI ');
    WriteTag(FS, 'LIST');
    HdrlSizePos := FS.Position;
    WriteU32(FS, 0);
    WriteTag(FS, 'hdrl');
    // avih
    WriteTag(FS, 'avih');
    WriteU32(FS, 56);
    WriteU32(FS, 1000000 div Fps);
    WriteU32(FS, Cardinal(W * H * 3 * Fps));
    WriteU32(FS, 0);
    WriteU32(FS, $10);
    WriteU32(FS, Cardinal(Take));
    WriteU32(FS, 0);
    WriteU32(FS, 1);
    WriteU32(FS, Cardinal(PayloadLen));
    WriteU32(FS, Cardinal(W));
    WriteU32(FS, Cardinal(H));
    WriteU32(FS, 0); WriteU32(FS, 0); WriteU32(FS, 0); WriteU32(FS, 0);
    // strl
    WriteTag(FS, 'LIST');
    StrlSizePos := FS.Position;
    WriteU32(FS, 0);
    WriteTag(FS, 'strl');
    WriteTag(FS, 'strh');
    WriteU32(FS, 56);
    WriteTag(FS, 'vids');
    WriteTag(FS, 'MJPG');
    WriteU32(FS, 0);
    WriteU32(FS, 0); // priority/language
    WriteU32(FS, 0); // initial frames
    WriteU32(FS, 1); // scale
    WriteU32(FS, Cardinal(Fps));
    WriteU32(FS, 0); // start
    WriteU32(FS, Cardinal(Take));
    WriteU32(FS, Cardinal(PayloadLen));
    WriteU32(FS, $FFFFFFFF);
    WriteU32(FS, 0);
    WriteU16(FS, 0); WriteU16(FS, 0); WriteU16(FS, Word(W)); WriteU16(FS, Word(H));
    // strf
    WriteTag(FS, 'strf');
    WriteU32(FS, 40);
    WriteI32(FS, W);
    WriteI32(FS, H);
    WriteU16(FS, 1);
    WriteU16(FS, 24);
    WriteTag(FS, 'MJPG');
    WriteU32(FS, Cardinal(W * H * 3));
    WriteU32(FS, 0); WriteU32(FS, 0); WriteU32(FS, 0); WriteU32(FS, 0);
    // movi
    WriteTag(FS, 'LIST');
    MoviSizePos := FS.Position;
    WriteU32(FS, 0);
    WriteTag(FS, 'movi');
    IndexData := '';
    IdxCount := 0;
    Off := 4;
    for I := 0 to Take - 1 do
    begin
      FrameBytes := FileBytesOf(IncludeTrailingPathDelimiter(FrameDir) + Names[I]);
      SetString(Entry, PAnsiChar('00dc'), 4);
      IndexData := IndexData + Entry;
      // flags 0x10, offset, size
      SetLength(TmpEntry, 12);
      PCardinal(@TmpEntry[1])^ := $10;
      PCardinal(@TmpEntry[5])^ := Off;
      PCardinal(@TmpEntry[9])^ := Cardinal(Length(FrameBytes));
      IndexData := IndexData + TmpEntry;
      Inc(IdxCount);
      WriteTag(FS, '00dc');
      if Length(FrameBytes) > 0 then FS.Write(FrameBytes[1], Length(FrameBytes));
      if Length(FrameBytes) mod 2 = 1 then begin ZeroByte := 0; FS.Write(ZeroByte, 1); end;
      Inc(Off, Cardinal(8 + Length(FrameBytes) + (Length(FrameBytes) mod 2)));
    end;
    // idx1
    WriteTag(FS, 'idx1');
    WriteU32(FS, Cardinal(Length(IndexData)));
    if Length(IndexData) > 0 then FS.Write(IndexData[1], Length(IndexData));

    // patches
    PatchU32(FS, RiffSizePos, Cardinal(FS.Size - 8));
    PatchU32(FS, HdrlSizePos, Cardinal(4 + 64 + 12 + 4 + 64 + 48));
    PatchU32(FS, StrlSizePos, Cardinal(4 + 64 + 48));
    PatchU32(FS, MoviSizePos, Cardinal(4 + PayloadLen));
  finally
    if FS <> nil then FS.Free;
    Names.Free;
  end;
end;

function RecordMeta(const OutPath: String; Frames, Fps, Seconds: Integer;
  W, H: Integer; const Encoder: String; Done: Boolean;
  const Status: String): TJSONObject;
var
  Size: Int64;
  FS: TFileStream;
begin
  Size := 0;
  if FileExists(OutPath) then
  begin
    FS := TFileStream.Create(OutPath, fmOpenRead or fmShareDenyNone);
    try
      Size := FS.Size;
    finally
      FS.Free;
    end;
  end;
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  Result.Elements['status'] := TJSONString.Create(Status);
  Result.Elements['done'] := TJSONBoolean.Create(Done);
  Result.Elements['path'] := TJSONString.Create(OutPath);
  Result.Elements['bytes'] := TJSONInt64Number.Create(Size);
  Result.Elements['frames'] := TJSONInt64Number.Create(Frames);
  Result.Elements['fps'] := TJSONInt64Number.Create(Fps);
  Result.Elements['duration_sec'] := TJSONInt64Number.Create(Seconds);
  Result.Elements['resolution'] := TJSONString.Create(IntToStr(W) + 'x' + IntToStr(H));
  Result.Elements['encoder'] := TJSONString.Create(Encoder);
end;

function RecordStatusObj: TJSONObject;
var
  X, Y, W, H: Integer;
  ElapsedSec: Double;
begin
  Result := TJSONObject.Create;
  Result.Elements['ok'] := TJSONBoolean.Create(True);
  EnterCriticalSection(RecLock);
  try
    Result.Elements['active'] := TJSONBoolean.Create(OpenRec.Active);
    if OpenRec.Active then
      ElapsedSec := (Int64(GetTickCount64) - OpenRec.StartedTick) / 1000.0
    else
      ElapsedSec := 0;
    Result.Elements['elapsed_sec'] := TJSONFloatNumber.Create(ElapsedSec);
    Result.Elements['frames'] := TJSONInt64Number.Create(OpenRec.Frames);
    Result.Elements['fps'] := TJSONInt64Number.Create(OpenRec.Fps);
    if (not OpenRec.Active) and ((OpenRec.W <= 0) or (OpenRec.H <= 0)) then
    begin
      VirtualRect(X, Y, W, H);
      Result.Elements['resolution'] :=
        TJSONString.Create(IntToStr(W) + 'x' + IntToStr(H));
    end
    else
      Result.Elements['resolution'] :=
        TJSONString.Create(IntToStr(OpenRec.W) + 'x' + IntToStr(OpenRec.H));
  finally
    LeaveCriticalSection(RecLock);
  end;
end;

procedure RecordJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  OpFound: Boolean;
  Operation: String;
  Seconds, Fps: Integer;
  X, Y, W, H: Integer;
  FrameDir, OutPath, Encoder: String;
  HasFfmpeg: Boolean;
  Frames: Integer;
  IsSplit: Boolean;
  Meta: TJSONObject;
  StartTick: Int64;
  ElapsedSec: Integer;
  KeepFrames: Boolean;
begin
  Operation := JS_StrOrNil(Params, 'operation', OpFound);
  if OpFound and (Operation = 'status') then
  begin
    Outc := OutcomeOk(RecordStatusObj);
    Exit;
  end;

  if OpFound and (Operation = 'start') then
  begin
    if not JS_BoolTrue(Params, 'confirm') then
      raise Exception.Create('record requires confirm=1');
    Fps := Integer(JS_Int(Params, 'fps', 4));
    if Fps < 1 then Fps := 1;
    if Fps > 10 then Fps := 10;
    TargetArea(Params, X, Y, W, H);
    FrameDir := TempPathOf('mrc-rec-open-frames-' + GuidHex32);
    ForceDirectories(FrameDir);
    HasFfmpeg := FindFfmpeg <> '';
    if HasFfmpeg then
      OutPath := TempPathOf('mrc-rec-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.mp4')
    else
      OutPath := TempPathOf('mrc-rec-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.avi');
    EnterCriticalSection(RecLock);
    try
      if OpenRec.Active then
      begin
        Outc := OutcomeFail('a recording is already in progress (stop it first)');
        Exit;
      end;
      OpenRec.Active := True;
      OpenRec.FrameDir := FrameDir;
      OpenRec.OutPath := OutPath;
      OpenRec.Frames := 0;
      OpenRec.Fps := Fps;
      OpenRec.W := W;
      OpenRec.H := H;
      OpenRec.StartedTick := Int64(GetTickCount64);
      OpenRec.StopEvent := CreateEvent(nil, True, False, nil);
      if HasFfmpeg then Encoder := 'ffmpeg/h264' else Encoder := 'mjpeg-avi';
      OpenRec.Thread := TOpenCaptureThread.Create(X, Y, W, H, FrameDir, Fps,
        OpenRec.StopEvent);
    finally
      LeaveCriticalSection(RecLock);
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['ok'] := TJSONBoolean.Create(True);
    Meta.Elements['status'] := TJSONString.Create('recording');
    Meta.Elements['active'] := TJSONBoolean.Create(True);
    Meta.Elements['fps'] := TJSONInt64Number.Create(Fps);
    Meta.Elements['resolution'] :=
      TJSONString.Create(IntToStr(W) + 'x' + IntToStr(H));
    Meta.Elements['encoder'] := TJSONString.Create(Encoder);
    Meta.Elements['hint'] := TJSONString.Create(
      'call record operation=stop to finish and get the clip');
    Outc := OutcomeOk(Meta);
    Exit;
  end;

  if OpFound and (Operation = 'stop') then
  begin
    EnterCriticalSection(RecLock);
    try
      if not OpenRec.Active then
      begin
        Outc := OutcomeFail('no open recording to stop (call operation=start first)');
        Exit;
      end;
      SetEvent(OpenRec.StopEvent);
      FrameDir := OpenRec.FrameDir;
      OutPath := OpenRec.OutPath;
      Fps := OpenRec.Fps;
      W := OpenRec.W;
      H := OpenRec.H;
      Frames := Integer(OpenRec.Frames);
      StartTick := OpenRec.StartedTick;
    finally
      LeaveCriticalSection(RecLock);
    end;
    if OpenRec.Thread <> nil then
    begin
      OpenRec.Thread.WaitFor;
      OpenRec.Thread.Free;
    end;
    EnterCriticalSection(RecLock);
    try
      Frames := Integer(OpenRec.Frames);
      StartTick := OpenRec.StartedTick;
      OutPath := OpenRec.OutPath;
      FrameDir := OpenRec.FrameDir;
      Fps := OpenRec.Fps;
      W := OpenRec.W;
      H := OpenRec.H;
      OpenRec.Active := False;
      OpenRec.FrameDir := '';
      OpenRec.OutPath := '';
      OpenRec.Frames := 0;
      if OpenRec.StopEvent <> 0 then
      begin
        CloseHandle(OpenRec.StopEvent);
        OpenRec.StopEvent := 0;
      end;
      OpenRec.Thread := nil;
    finally
      LeaveCriticalSection(RecLock);
    end;
    ElapsedSec := Round((Int64(GetTickCount64) - StartTick) / 1000.0);
    if ElapsedSec < 1 then ElapsedSec := 1;
    if Frames = 0 then
    begin
      Outc := OutcomeFail('captured zero frames');
      Exit;
    end;
    KeepFrames := False;
    try
      if FindFfmpeg <> '' then
      begin
        RunFfmpegEncodeSync(FrameDir, OutPath, Fps);
        Encoder := 'ffmpeg/h264';
      end
      else
      begin
        WriteMjpegAvi(FrameDir, OutPath, Frames, Fps, W, H);
        Encoder := 'mjpeg-avi';
      end;
    except
      on E: Exception do
      begin
        Outc := OutcomeFail(E.Message + '; frames kept in ' + FrameDir);
        Exit;
      end;
    end;
    if not KeepFrames then DeleteDirRecursive(FrameDir);
    Outc := OutcomeOk(RecordMeta(OutPath, Frames, Fps, ElapsedSec, W, H,
      Encoder, True, 'done'));
    Exit;
  end;

  if OpFound and (Operation <> '') then
  begin
    Outc := OutcomeFail('unknown record operation: ' + Operation);
    Exit;
  end;

  { fixed duration mode }
  Seconds := Integer(JS_Int(Params, 'duration_sec', 10));
  if Seconds < 1 then Seconds := 1;
  if Seconds > 60 then Seconds := 60;
  Fps := Integer(JS_Int(Params, 'fps', 4));
  if Fps < 1 then Fps := 1;
  if Fps > 10 then Fps := 10;
  TargetArea(Params, X, Y, W, H);
  FrameDir := TempPathOf('mrc-rec-frames-' + GuidHex32);
  ForceDirectories(FrameDir);
  HasFfmpeg := FindFfmpeg <> '';
  if HasFfmpeg then
  begin
    OutPath := TempPathOf('mrc-rec-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.mp4');
    Encoder := 'ffmpeg/h264';
  end
  else
  begin
    OutPath := TempPathOf('mrc-rec-' + FormatDateTime('yyyymmdd"-"hhnnss', SysUtils.Now) + '.avi');
    Encoder := 'mjpeg-avi';
  end;
  Frames := CaptureFramesFixed(FrameDir, X, Y, W, H, Seconds, Fps, Ctx);
  if Frames = 0 then
  begin
    Outc := OutcomeFail('captured zero frames');
    Exit;
  end;
  IsSplit := Seconds > 15;
  if not IsSplit then
  begin
    try
      if HasFfmpeg then
        RunFfmpegEncodeSync(FrameDir, OutPath, Fps)
      else
        WriteMjpegAvi(FrameDir, OutPath, Frames, Fps, W, H);
    finally
      DeleteDirRecursive(FrameDir);
    end;
    Outc := OutcomeOk(RecordMeta(OutPath, Frames, Fps, Seconds, W, H,
      Encoder, True, 'done'));
    Exit;
  end;
  // split mode: encode in background, poll via record.status
  EnterCriticalSection(RecLock);
  try
    SplitRec.HasState := True;
    SplitRec.FrameDir := FrameDir;
    SplitRec.OutPath := OutPath;
    SplitRec.Frames := Frames;
    SplitRec.Fps := Fps;
    SplitRec.W := W;
    SplitRec.H := H;
    SplitRec.Encoder := Encoder;
    SplitRec.ErrText := '';
    SplitRec.Done := False;
    SplitRec.ProcStarted := False;
    SplitRec.ProcHandle := 0;
    SplitRec.ThreadHandle := 0;
    if HasFfmpeg then
    begin
      try
        StartFfmpegEncode(FrameDir, OutPath, Fps, SplitRec.ProcHandle,
          SplitRec.ThreadHandle);
        SplitRec.ProcStarted := True;
      except
        on E: Exception do SplitRec.ErrText := E.Message;
      end;
    end;
  finally
    LeaveCriticalSection(RecLock);
  end;
  Outc := OutcomeOk(RecordMeta(OutPath, Frames, Fps, Seconds, W, H,
    Encoder, False, 'encoding'));
end;

procedure RecordStatusJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Meta: TJSONObject;
  ExitCode: Cardinal;
  Res: DWORD;
  Size: Int64;
  FS: TFileStream;
  DirToDelete, OutToWrite: String;
  Frames, Fps, W, H: Integer;
  Encoder: String;
begin
  EnterCriticalSection(RecLock);
  try
    if not SplitRec.HasState then
    begin
      Outc := OutcomeFail('no split recording to report on');
      Exit;
    end;
    if SplitRec.ErrText <> '' then
    begin
      Outc := OutcomeFail(SplitRec.ErrText);
      Exit;
    end;
    if not SplitRec.Done then
    begin
      if SplitRec.Encoder = 'mjpeg-avi' then
      begin
        DirToDelete := SplitRec.FrameDir;
        OutToWrite := SplitRec.OutPath;
        Frames := SplitRec.Frames;
        Fps := SplitRec.Fps;
        W := SplitRec.W;
        H := SplitRec.H;
        try
          WriteMjpegAvi(DirToDelete, OutToWrite, Frames, Fps, W, H);
        except
          on E: Exception do
          begin
            SplitRec.ErrText := E.Message;
            Outc := OutcomeFail(E.Message);
            Exit;
          end;
        end;
        SplitRec.Done := True;
        DeleteDirRecursive(DirToDelete);
        SplitRec.HasState := False;
        SplitRec.FrameDir := '';
      end
      else if SplitRec.ProcStarted then
      begin
        Res := WaitForSingleObject(SplitRec.ProcHandle, 0);
        if Res = WAIT_OBJECT_0 then
        begin
          GetExitCodeProcess(SplitRec.ProcHandle, ExitCode);
          CloseHandle(SplitRec.ProcHandle);
          CloseHandle(SplitRec.ThreadHandle);
          SplitRec.ProcHandle := 0;
          SplitRec.ThreadHandle := 0;
          SplitRec.ProcStarted := False;
          if ExitCode <> 0 then
          begin
            SplitRec.ErrText := 'ffmpeg exited ' + IntToStr(ExitCode);
            Outc := OutcomeFail(SplitRec.ErrText);
            Exit;
          end;
          SplitRec.Done := True;
          DeleteDirRecursive(SplitRec.FrameDir);
          SplitRec.HasState := False;
          SplitRec.FrameDir := '';
        end;
      end
      else
      begin
        // ffmpeg launch failed at start is stored in ErrText above; reaching
        // here means no process and no error: treat as encoding.
      end;
    end;
    Meta := TJSONObject.Create;
    Meta.Elements['ok'] := TJSONBoolean.Create(True);
    if SplitRec.Done then
      Meta.Elements['status'] := TJSONString.Create('done')
    else
      Meta.Elements['status'] := TJSONString.Create('encoding');
    Meta.Elements['done'] := TJSONBoolean.Create(SplitRec.Done);
    Meta.Elements['path'] := TJSONString.Create(SplitRec.OutPath);
    Size := 0;
    if SplitRec.Done and FileExists(SplitRec.OutPath) then
    begin
      FS := TFileStream.Create(SplitRec.OutPath, fmOpenRead or fmShareDenyNone);
      try
        Size := FS.Size;
      finally
        FS.Free;
      end;
    end;
    Meta.Elements['bytes'] := TJSONInt64Number.Create(Size);
    Meta.Elements['frames'] := TJSONInt64Number.Create(SplitRec.Frames);
    Meta.Elements['fps'] := TJSONInt64Number.Create(SplitRec.Fps);
    Meta.Elements['resolution'] :=
      TJSONString.Create(IntToStr(SplitRec.W) + 'x' + IntToStr(SplitRec.H));
    Meta.Elements['encoder'] := TJSONString.Create(SplitRec.Encoder);
    Outc := OutcomeOk(Meta);
  finally
    LeaveCriticalSection(RecLock);
  end;
end;

{ ---------------- stream ---------------- }

type
  TStreamSession = class
    StreamId: String;
    Source: String;
    DeviceSel: String;
    Fps: Integer;
    Quality: Integer;
    MaxWidth: Integer;
    StopEvent: THandle;
    ProcHandle: THandle;
    ThreadHandle: THandle;
    StdOutRead: THandle;
    StdErrRead: THandle;
    Thread: TThread;
    ErrThread: TThread;
    Seq: Int64;
    Dropped: Integer;
    Manager: TStreamManager;
    ErrTail: TStringList;
    ErrLock: TRTLCriticalSection;
    ExitCode: Integer;
    HasExitCode: Boolean;
  end;

  TErrDrainThread = class(TThread)
  private
    FSession: TStreamSession;
  public
    constructor Create(S: TStreamSession);
    procedure Execute; override;
  end;

  TPumpThread = class(TThread)
  private
    FSession: TStreamSession;
  public
    constructor Create(S: TStreamSession);
    procedure Execute; override;
  end;

  TGdiThread = class(TThread)
  private
    FSession: TStreamSession;
  public
    constructor Create(S: TStreamSession);
    procedure Execute; override;
  end;

constructor TStreamManager.Create(Send: TTextSend);
begin
  inherited Create;
  FSend := Send;
  FSessions := TStringList.Create;
  InitializeCriticalSection(FLock);
end;

destructor TStreamManager.Destroy;
begin
  StopAll;
  FSessions.Free;
  DeleteCriticalSection(FLock);
  inherited Destroy;
end;

function TStreamManager.AnyActive: Boolean;
begin
  EnterCriticalSection(FLock);
  try
    Result := FSessions.Count > 0;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure StreamSendState(Mgr: TStreamManager; const StreamId, Status,
  ErrText: String; Fps: Integer; HasFps: Boolean);
var
  O: TJSONObject;
  S: RawByteString;
begin
  O := TJSONObject.Create;
  try
    O.Elements['type'] := TJSONString.Create('stream.state');
    O.Elements['streamId'] := TJSONString.Create(StreamId);
    O.Elements['status'] := TJSONString.Create(Status);
    if ErrText <> '' then
      O.Elements['error'] := TJSONString.Create(ErrText);
    if HasFps then
      O.Elements['fps'] := TJSONInt64Number.Create(Fps);
    S := RawByteString(JsonSerialize(O));
  finally
    O.Free;
  end;
  if Assigned(Mgr.FSend) then Mgr.FSend(S);
end;

procedure StreamDispatchFrame(S: TStreamSession; const Jpeg: RawByteString);
var
  O: TJSONObject;
  Str: RawByteString;
begin
  if Length(Jpeg) = 0 then Exit;
  if Length(Jpeg) > 512 * 1024 then
  begin
    Inc(S.Dropped);
    if (S.Dropped mod 25) = 1 then
      LogWarn('stream: oversized frame dropped',
        '{"dropped":' + IntToStr(S.Dropped) + '}');
    Exit;
  end;
  O := TJSONObject.Create;
  try
    O.Elements['type'] := TJSONString.Create('stream.frame');
    O.Elements['streamId'] := TJSONString.Create(S.StreamId);
    O.Elements['seq'] := TJSONInt64Number.Create(S.Seq);
    O.Elements['data'] := TJSONString.Create(B64Encode(Jpeg));
    O.Elements['bytes'] := TJSONInt64Number.Create(Length(Jpeg));
    Str := RawByteString(JsonSerialize(O));
  finally
    O.Free;
  end;
  Inc(S.Seq);
  if Assigned(S.Manager.FSend) then S.Manager.FSend(Str);
end;

constructor TErrDrainThread.Create(S: TStreamSession);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FSession := S;
  Start;
end;

procedure TErrDrainThread.Execute;
var
  Buf: array[0..4095] of Byte;
  N: Cardinal;
  Text: String;
  Lines: TStringList;
  I: Integer;
begin
  Lines := TStringList.Create;
  try
    while ReadFile(FSession.StdErrRead, Buf, SizeOf(Buf), N, nil) and (N > 0) do
    begin
      SetString(Text, PAnsiChar(@Buf[0]), Integer(N));
      Lines.Text := Text;
      EnterCriticalSection(FSession.ErrLock);
      try
        for I := 0 to Lines.Count - 1 do
        begin
          if Trim(Lines[I]) = '' then Continue;
          FSession.ErrTail.Add(Lines[I]);
          while FSession.ErrTail.Count > 4 do FSession.ErrTail.Delete(0);
        end;
      finally
        LeaveCriticalSection(FSession.ErrLock);
      end;
    end;
  finally
    Lines.Free;
  end;
end;

constructor TPumpThread.Create(S: TStreamSession);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FSession := S;
  Start;
end;

procedure TPumpThread.Execute;
var
  Pending: RawByteString;
  Buf: array[0..65535] of Byte;
  N: Cardinal;
  SOI, EOI, I: Integer;
  Frame: RawByteString;
  Chunk: RawByteString;
  ReadErr: String;
  Tail: String;
  Code: Cardinal;
  Msg: String;
begin
  Pending := '';
  ReadErr := '';
  while WaitForSingleObject(FSession.StopEvent, 0) <> WAIT_OBJECT_0 do
  begin
    if not ReadFile(FSession.StdOutRead, Buf, SizeOf(Buf), N, nil) then
    begin
      if N = 0 then Break;
      ReadErr := 'capture read failed: ' + SysErrorMessage(GetLastError);
      Break;
    end;
    if N = 0 then Break;
    SetString(Chunk, PAnsiChar(@Buf[0]), Integer(N));
    Pending := Pending + Chunk;
    // split frames
    while True do
    begin
      SOI := -1;
      for I := 1 to Length(Pending) - 1 do
      begin
        if (Pending[I] = #$FF) and (Pending[I + 1] = #$D8) then
        begin
          SOI := I;
          Break;
        end;
      end;
      if SOI < 0 then
      begin
        if (Length(Pending) > 0) and (Pending[Length(Pending)] = #$FF) then
          Pending := #$FF
        else
          Pending := '';
        Break;
      end;
      EOI := -1;
      for I := SOI + 2 to Length(Pending) - 1 do
      begin
        if (Pending[I] = #$FF) and (Pending[I + 1] = #$D9) then
        begin
          EOI := I;
          Break;
        end;
      end;
      if EOI < 0 then
      begin
        if SOI > 1 then Pending := Copy(Pending, SOI, MaxInt);
        Break;
      end;
      Frame := Copy(Pending, SOI, EOI + 2 - SOI);
      Pending := Copy(Pending, EOI + 2, MaxInt);
      StreamDispatchFrame(FSession, Frame);
      if WaitForSingleObject(FSession.StopEvent, 0) = WAIT_OBJECT_0 then Break;
    end;
  end;
  // finished: report error unless stopping
  if WaitForSingleObject(FSession.StopEvent, 0) <> WAIT_OBJECT_0 then
  begin
    WaitForSingleObject(FSession.ProcHandle, 2000);
    if GetExitCodeProcess(FSession.ProcHandle, Code) then
    begin
      FSession.ExitCode := Integer(Code);
      FSession.HasExitCode := True;
    end;
    EnterCriticalSection(FSession.ErrLock);
    try
      Tail := '';
      for I := 0 to FSession.ErrTail.Count - 1 do
      begin
        if I > 0 then Tail := Tail + ' | ';
        Tail := Tail + FSession.ErrTail[I];
      end;
    finally
      LeaveCriticalSection(FSession.ErrLock);
    end;
    if ReadErr <> '' then
      StreamSendState(FSession.Manager, FSession.StreamId, 'error', ReadErr, 0, False)
    else
    begin
      Msg := 'the capture process ended (ffmpeg exit ' +
        IntToStr(FSession.ExitCode) + ')';
      if Tail <> '' then Msg := Msg + ': ' + Tail;
      StreamSendState(FSession.Manager, FSession.StreamId, 'error', Msg, 0, False);
    end;
  end;
end;

constructor TGdiThread.Create(S: TStreamSession);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FSession := S;
  Start;
end;

procedure TGdiThread.Execute;
var
  FpsEff, PerMs, I: Integer;
  StartTick: Int64;
  Pix: TPixBuf;
  Encoded: RawByteString;
  ErrMsg: String;
  Elapsed, Target: Int64;
begin
  ErrMsg := '';
  FpsEff := FSession.Fps;
  if FpsEff > 10 then FpsEff := 10;
  if FpsEff < 1 then FpsEff := 1;
  PerMs := 1000 div FpsEff;
  if PerMs < 1 then PerMs := 1;
  StartTick := Int64(GetTickCount64);
  I := 0;
  try
    while WaitForSingleObject(FSession.StopEvent, 0) <> WAIT_OBJECT_0 do
    begin
      Pix := CaptureVirtualScreen;
      if (Pix.W <= 0) or (Pix.H <= 0) then
        raise Exception.Create('no screen to capture');
      if Pix.W > FSession.MaxWidth then
        Pix := ResizePix(Pix, FSession.MaxWidth);
      Encoded := EncodePix(Pix, 'jpeg', FSession.Quality);
      if Length(Encoded) > 512 * 1024 then
        Encoded := EncodePix(Pix, 'jpeg', 35);
      StreamDispatchFrame(FSession, Encoded);
      Elapsed := Int64(GetTickCount64) - StartTick;
      Target := Int64(I + 1) * PerMs;
      if Elapsed < Target then
        WaitForSingleObject(FSession.StopEvent, Cardinal(Target - Elapsed));
      Inc(I);
    end;
  except
    on E: Exception do ErrMsg := 'capture loop failed: ' + E.Message;
  end;
  if (ErrMsg <> '') and (WaitForSingleObject(FSession.StopEvent, 0) <> WAIT_OBJECT_0) then
    StreamSendState(FSession.Manager, FSession.StreamId, 'error', ErrMsg, 0, False);
end;

function QualityToQscale(Quality: Integer): Integer;
begin
  Result := 31 - Round(Quality * 0.38);
  if Result < 2 then Result := 2;
  if Result > 31 then Result := 31;
end;

procedure FreeSession(S: TStreamSession);
begin
  if S.Thread <> nil then
  begin
    S.Thread.WaitFor;
    S.Thread.Free;
  end;
  if S.ErrThread <> nil then
  begin
    S.ErrThread.WaitFor;
    S.ErrThread.Free;
  end;
  if S.StdOutRead <> 0 then CloseHandle(S.StdOutRead);
  if S.StdErrRead <> 0 then CloseHandle(S.StdErrRead);
  if S.ProcHandle <> 0 then
  begin
    TerminateProcess(S.ProcHandle, 1);
    CloseHandle(S.ProcHandle);
  end;
  if S.ThreadHandle <> 0 then CloseHandle(S.ThreadHandle);
  if S.StopEvent <> 0 then CloseHandle(S.StopEvent);
  S.ErrTail.Free;
  DeleteCriticalSection(S.ErrLock);
  S.Free;
end;

procedure TStreamManager.Start(const StreamId, Source: String;
  Fps, Quality, MaxWidth: Integer; const DeviceSel: String);
var
  S: TStreamSession;
  SrcNorm, Ffmpeg, Device: String;
  SI: TStartupInfoW;
  PI: TProcessInformation;
  SecA: TSecurityAttributes;
  CmdLine: WideString;
  NulHandle: THandle;
  OutW, ErrW: THandle;
  OutR2, ErrR2: THandle;
begin
  SrcNorm := Source;
  if SrcNorm <> 'camera' then SrcNorm := 'screen';
  if Fps < 1 then Fps := 1;
  if Fps > 30 then Fps := 30;
  if Quality < 1 then Quality := 1;
  if Quality > 100 then Quality := 100;
  if MaxWidth < 160 then MaxWidth := 160;
  if MaxWidth > 4096 then MaxWidth := 4096;

  EnterCriticalSection(FLock);
  try
    if FSessions.IndexOf(StreamId) >= 0 then Exit;
  finally
    LeaveCriticalSection(FLock);
  end;

  S := TStreamSession.Create;
  S.StreamId := StreamId;
  S.Source := SrcNorm;
  S.DeviceSel := DeviceSel;
  S.Fps := Fps;
  S.Quality := Quality;
  S.MaxWidth := MaxWidth;
  S.StopEvent := CreateEvent(nil, True, False, nil);
  S.Manager := Self;
  S.ErrTail := TStringList.Create;
  InitializeCriticalSection(S.ErrLock);

  Ffmpeg := FindFfmpeg;
  if SrcNorm = 'camera' then
  begin
    if Ffmpeg = '' then
    begin
      StreamSendState(Self, StreamId, 'error',
        'ffmpeg not found on the agent machine (the camera source needs it)', 0, False);
      FreeSession(S);
      Exit;
    end;
    Device := ResolveVideoDevice(Ffmpeg, DeviceSel);
    if Device = '' then
    begin
      if DeviceSel <> '' then
        StreamSendState(Self, StreamId, 'error',
          'video device not found: ' + DeviceSel, 0, False)
      else
        StreamSendState(Self, StreamId, 'error', 'no video input device found', 0, False);
      FreeSession(S);
      Exit;
    end;
  end;

  EnterCriticalSection(FLock);
  try
    FSessions.AddObject(StreamId, S);
  finally
    LeaveCriticalSection(FLock);
  end;

  if Ffmpeg <> '' then
  begin
    FillChar(SecA, SizeOf(SecA), 0);
    SecA.nLength := SizeOf(SecA);
    SecA.bInheritHandle := True;
    OutR2 := 0; ErrR2 := 0; OutW := 0; ErrW := 0;
    if not CreatePipe(OutR2, OutW, @SecA, 0) then
    begin
      StreamSendState(Self, StreamId, 'error', 'cannot create stdout pipe', 0, False);
      EnterCriticalSection(FLock);
      try FSessions.Delete(FSessions.IndexOf(StreamId)); finally LeaveCriticalSection(FLock); end;
      FreeSession(S);
      Exit;
    end;
    if not CreatePipe(ErrR2, ErrW, @SecA, 0) then
    begin
      CloseHandle(OutR2); CloseHandle(OutW);
      StreamSendState(Self, StreamId, 'error', 'cannot create stderr pipe', 0, False);
      EnterCriticalSection(FLock);
      try FSessions.Delete(FSessions.IndexOf(StreamId)); finally LeaveCriticalSection(FLock); end;
      FreeSession(S);
      Exit;
    end;
    S.StdOutRead := OutR2;
    S.StdErrRead := ErrR2;
    NulHandle := CreateFile('NUL', GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE,
      nil, OPEN_EXISTING, 0, 0);
    { Camera: no dshow input framerate (fixed-rate webcams, e.g. 30 fps,
      reject the negotiation with "Could not set video options / I/O
      error"); capture native and downsample with the fps filter. }
    if SrcNorm = 'camera' then
      CmdLine := QuoteArg(Ffmpeg) + ' -hide_banner -loglevel warning -f dshow' +
        ' -i video="' + WideString(Device) +
        '" -vf scale=''min(' + WideString(IntToStr(MaxWidth)) +
        ',iw)'':-2,fps=' + WideString(IntToStr(Fps)) +
        ' -q:v ' + WideString(IntToStr(QualityToQscale(Quality))) +
        ' -f image2pipe -c:v mjpeg -'
    else
      CmdLine := QuoteArg(Ffmpeg) + ' -hide_banner -loglevel warning -f gdigrab -framerate ' +
        WideString(IntToStr(Fps)) + ' -i desktop -vf scale=''min(' +
        WideString(IntToStr(MaxWidth)) + ',iw)'':-2 -q:v ' +
        WideString(IntToStr(QualityToQscale(Quality))) +
        ' -f image2pipe -c:v mjpeg -';
    FillChar(SI, SizeOf(SI), 0);
    SI.cb := SizeOf(SI);
    SI.dwFlags := STARTF_USESTDHANDLES;
    SI.hStdInput := NulHandle;
    SI.hStdOutput := OutW;
    SI.hStdError := ErrW;
    FillChar(PI, SizeOf(PI), 0);
    if not CreateProcessW(nil, PwideChar(CmdLine), nil, nil, True,
      CREATE_NO_WINDOW, nil, nil, SI, PI) then
    begin
      CloseHandle(OutW);
      CloseHandle(ErrW);
      if NulHandle <> INVALID_HANDLE_VALUE then CloseHandle(NulHandle);
      StreamSendState(Self, StreamId, 'error',
        'capture process failed to start: ' + SysErrorMessage(GetLastError), 0, False);
      EnterCriticalSection(FLock);
      try FSessions.Delete(FSessions.IndexOf(StreamId)); finally LeaveCriticalSection(FLock); end;
      FreeSession(S);
      Exit;
    end;
    CloseHandle(OutW);
    CloseHandle(ErrW);
    if NulHandle <> INVALID_HANDLE_VALUE then CloseHandle(NulHandle);
    S.ProcHandle := PI.hProcess;
    S.ThreadHandle := PI.hThread;
    StreamSendState(Self, StreamId, 'started', '', Fps, True);
    S.ErrThread := TErrDrainThread.Create(S);
    S.Thread := TPumpThread.Create(S);
  end
  else
  begin
    StreamSendState(Self, StreamId, 'started', '', Fps, True);
    S.Thread := TGdiThread.Create(S);
  end;
end;

procedure TStreamManager.Stop(const StreamId: String);
var
  Idx: Integer;
  S: TStreamSession;
begin
  EnterCriticalSection(FLock);
  try
    Idx := FSessions.IndexOf(StreamId);
    if Idx < 0 then Exit;
    S := TStreamSession(FSessions.Objects[Idx]);
    FSessions.Delete(Idx);
  finally
    LeaveCriticalSection(FLock);
  end;
  StreamSendState(Self, StreamId, 'stopped', '', 0, False);
  SetEvent(S.StopEvent);
  if S.ProcHandle <> 0 then TerminateProcess(S.ProcHandle, 1);
  FreeSession(S);
end;

procedure TStreamManager.StopAll;
var
  I: Integer;
  S: TStreamSession;
  List: array of TStreamSession;
begin
  EnterCriticalSection(FLock);
  try
    SetLength(List, FSessions.Count);
    for I := 0 to FSessions.Count - 1 do
      List[I] := TStreamSession(FSessions.Objects[I]);
    FSessions.Clear;
  finally
    LeaveCriticalSection(FLock);
  end;
  for I := 0 to High(List) do
  begin
    S := List[I];
    SetEvent(S.StopEvent);
    if S.ProcHandle <> 0 then TerminateProcess(S.ProcHandle, 1);
    FreeSession(S);
  end;
end;

{ ---------------- diagnose ---------------- }

type
  TRtlOsVersionD = record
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

function RtlGetVersionD(Info: Pointer): LongInt; stdcall;
  external 'ntdll.dll' name 'RtlGetVersion';

function OsVersionStrD: String;
var Info: TRtlOsVersionD;
begin
  FillChar(Info, SizeOf(Info), 0);
  Info.dwOSVersionInfoSize := SizeOf(Info);
  if RtlGetVersionD(@Info) = 0 then
    Result := Format('%d.%d.%d', [Info.dwMajorVersion, Info.dwMinorVersion,
      Info.dwBuildNumber])
  else
    Result := '0.0.0';
end;

function ProcessIdToSessionIdLocal(Pid: DWORD; out SessionId: DWORD): BOOL;
  stdcall; external 'kernel32.dll' name 'ProcessIdToSessionId';

function WatchdogIsRunning: Boolean;
var
  MutexH: THandle;
  Res: DWORD;
begin
  MutexH := CreateMutex(nil, False, 'Local\Mrc.Agent.WatchdogPascal');
  if MutexH = 0 then Exit(False);
  Res := WaitForSingleObject(MutexH, 0);
  if Res = WAIT_OBJECT_0 then
  begin
    ReleaseMutex(MutexH);
    CloseHandle(MutexH);
    Exit(False);
  end;
  if Res = WAIT_ABANDONED then
  begin
    CloseHandle(MutexH);
    Exit(False);
  end;
  CloseHandle(MutexH);
  Result := True;
end;

procedure BClearHelperInfo(Pid: Integer; out Ver: String;
  out Modals: TStringList); forward;

procedure DiagnoseJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Root, Bridge, AutoUpd: TJSONObject;
  WindowsArr, JavaArr, JavaPidsArr, LogArr: TJSONArray;
  All: TWindowArray;
  I, J: Integer;
  JavaPids: TStringList;
  IsDup: Boolean;
  Entry: TJSONObject;
  JEntry: TJSONObject;
  HelperVer: String;
  Modals: TStringList;
  FirstJavaPid: Integer;
  SessId: DWORD;
  Interactive: Boolean;
  SL: TStringList;
  CfgObj: TJSONData;
  AttemptsPath: String;
  LogLines: TStringList;
  Ver: String;
  HJ: TJSONObject;
  MA: TJSONArray;
begin
  Root := TJSONObject.Create;
  Root.Elements['ok'] := TJSONBoolean.Create(True);
  Ver := PASCAL_VERSION;
  Root.Elements['version'] := TJSONString.Create(Ver);
  Root.Elements['uptimeSec'] :=
    TJSONInt64Number.Create(Int64(GetTickCount64) div 1000);
  Root.Elements['pid'] := TJSONInt64Number.Create(GetCurrentProcessId);
  Root.Elements['user'] := TJSONString.Create(UserNameStr);
  Root.Elements['machine'] := TJSONString.Create(MachineNameStr);
  Root.Elements['os'] :=
    TJSONString.Create('Windows_NT ' + OsVersionStrD);
  Root.Elements['dotnet'] := TJSONString.Create('free-pascal 3.2.2');
  Interactive := False;
  if ProcessIdToSessionIdLocal(GetCurrentProcessId, SessId) then
    Interactive := SessId <> 0;
  Root.Elements['interactive'] := TJSONBoolean.Create(Interactive);

  Bridge := TJSONObject.Create;
  Bridge.Elements['loaded'] := TJSONBoolean.Create(JabLoaded);
  Bridge.Elements['library'] := TJSONString.Create(JabLibraryPath);
  Root.Elements['bridge'] := Bridge;

  Root.Elements['awt'] := AwtStatusJson;

  AutoUpd := TJSONObject.Create;
  AutoUpd.Elements['present'] := TJSONBoolean.Create(False);
  AutoUpd.Elements['version'] := TJSONString.Create('');
  AutoUpd.Elements['attempts'] := TJSONInt64Number.Create(0);
  AttemptsPath := IncludeTrailingPathDelimiter(LocalDir) + 'auto-update-attempts.json';
  if FileExists(AttemptsPath) then
  begin
    SL := TStringList.Create;
    try
      SL.LoadFromFile(AttemptsPath);
      try
        CfgObj := GetJSON(SL.Text);
        try
          AutoUpd.Elements['present'] := TJSONBoolean.Create(True);
          AutoUpd.Elements['version'] :=
            TJSONString.Create(JS_Str(CfgObj, 'Version', ''));
          AutoUpd.Elements['attempts'] :=
            TJSONInt64Number.Create(JS_Int(CfgObj, 'Count', 0));
        finally
          CfgObj.Free;
        end;
      except
        // keep defaults (partial)
      end;
    finally
      SL.Free;
    end;
  end;
  Root.Elements['autoUpdate'] := AutoUpd;
  Root.Elements['watchdog'] := TJSONBoolean.Create(WatchdogIsRunning);
  Root.Elements['recording'] := RecordStatusObj;

  All := EnumAllWindows;
  WindowsArr := TJSONArray.Create;
  JavaArr := TJSONArray.Create;
  JavaPids := TStringList.Create;
  FirstJavaPid := 0;
  for I := 0 to High(All) do
  begin
    if not All[I].Visible then Continue;
    if (All[I].Width < 1) or (All[I].Height < 1) then Continue;
    if (All[I].Title = '') and
       (Copy(LowerCase(All[I].ClassName), 1, 6) <> 'sunawt') then Continue;
    Entry := TJSONObject.Create;
    Entry.Elements['hwnd'] := TJSONInt64Number.Create(All[I].Hwnd);
    Entry.Elements['pid'] := TJSONInt64Number.Create(All[I].Pid);
    Entry.Elements['process'] := TJSONString.Create(All[I].Process);
    Entry.Elements['class'] := TJSONString.Create(All[I].ClassName);
    Entry.Elements['title'] := TJSONString.Create(All[I].Title);
    Entry.Elements['java'] :=
      TJSONBoolean.Create(Copy(LowerCase(All[I].ClassName), 1, 6) = 'sunawt');
    WindowsArr.Add(Entry);
    if Copy(LowerCase(All[I].ClassName), 1, 6) = 'sunawt' then
    begin
      if FirstJavaPid = 0 then FirstJavaPid := All[I].Pid;
      IsDup := False;
      for J := 0 to JavaPids.Count - 1 do
        if JavaPids[J] = IntToStr(All[I].Pid) then IsDup := True;
      if not IsDup then JavaPids.Add(IntToStr(All[I].Pid));
      JEntry := TJSONObject.Create;
      JEntry.Elements['hwnd'] := TJSONInt64Number.Create(All[I].Hwnd);
      JEntry.Elements['title'] := TJSONString.Create(All[I].Title);
      JEntry.Elements['windowAlive'] :=
        TJSONBoolean.Create(JabTargetAlive(All[I].Hwnd));
      JEntry.Elements['bridgeAnswers'] := TJSONBoolean.Create(
        JabTargetAlive(All[I].Hwnd) and JabIsAvailable(All[I].Hwnd));
      if JabTargetAlive(All[I].Hwnd) and JabIsAvailable(All[I].Hwnd) then
        JEntry.Elements['note'] := TJSONString.Create('')
      else
        JEntry.Elements['note'] :=
          TJSONString.Create(JabDescribeFailure(All[I].Hwnd));
      JavaArr.Add(JEntry);
    end;
  end;
  Root.Elements['windows'] := WindowsArr;
  Root.Elements['java'] := JavaArr;
  JavaPidsArr := TJSONArray.Create;
  for I := 0 to JavaPids.Count - 1 do
    JavaPidsArr.Add(TJSONInt64Number.Create(StrToIntDef(JavaPids[I], 0)));
  Root.Elements['javaPids'] := JavaPidsArr;
  Root.Elements['javaMultipleInstances'] :=
    TJSONBoolean.Create(JavaPids.Count > 1);

  if JavaPids.Count > 0 then
  begin
    BClearHelperInfo(FirstJavaPid, HelperVer, Modals);
    HJ := TJSONObject.Create;
    HJ.Elements['version'] := TJSONString.Create(HelperVer);
    HJ.Elements['pid'] := TJSONInt64Number.Create(FirstJavaPid);
    MA := TJSONArray.Create;
    for I := 0 to Modals.Count - 1 do MA.Add(TJSONString.Create(Modals[I]));
    HJ.Elements['modalWindows'] := MA;
    Root.Elements['javaHelper'] := HJ;
    Modals.Free;
  end;
  JavaPids.Free;

  LogLines := LogTail(15);
  LogArr := TJSONArray.Create;
  for I := 0 to LogLines.Count - 1 do
    LogArr.Add(TJSONString.Create(LogLines[I]));
  LogLines.Free;
  Root.Elements['logTail'] := LogArr;
  Outc := OutcomeOk(Root);
end;

procedure BClearHelperInfo(Pid: Integer; out Ver: String;
  out Modals: TStringList);
begin
  Ver := '';
  Modals := TStringList.Create;
  AwtHelperInfo(Pid, Ver, Modals);
end;

initialization
  InitializeCriticalSection(RecLock);
  FillChar(OpenRec, SizeOf(OpenRec), 0);
  FillChar(SplitRec, SizeOf(SplitRec), 0);
finalization
  DeleteCriticalSection(RecLock);
end.
