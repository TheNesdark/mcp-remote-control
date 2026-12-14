{$mode objfpc}{$H+}
{ GDI capture into an RGB pixel buffer + BMP/PNG/JPEG encoding through
  fpimage. Shared by the screenshot job, CUA screenshots, recording and
  the GDI stream fallback. }
unit uShot;

interface

uses
  SysUtils, Classes, Windows, fpjson, uJobs;

type
  TPixBuf = record
    W: Integer;
    H: Integer;
    RGB: RawByteString; // top-down rows, R,G,B per pixel
  end;

function CaptureVirtualScreen: TPixBuf;
function CaptureWindowPix(HWND: HWND): TPixBuf;
function CaptureRectPix(X, Y, W, H: Integer): TPixBuf;
function PixToBmp(const Pix: TPixBuf): RawByteString;
function EncodePix(const Pix: TPixBuf; const Format: String;
  Quality: Integer): RawByteString;
function ResizePix(const Pix: TPixBuf; NewW: Integer): TPixBuf;
function SavePixFile(const Pix: TPixBuf; const Path, Format: String;
  Quality: Integer): Boolean;
function VirtualRect(out X, Y, W, H: Integer): Boolean;
function PixFromImageBytes(const Bytes: RawByteString): TPixBuf;

procedure ScreenshotJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  uJx, fpimage, fpreadbmp, fpreadpng, fpreadjpeg, fpwritepng, fpwritejpeg;

function PrintWindow(hWnd: HWND; hdcBlt: HDC; nFlags: UINT): BOOL; stdcall;
  external 'user32.dll' name 'PrintWindow';

function VirtualRect(out X, Y, W, H: Integer): Boolean;
begin
  X := GetSystemMetrics(SM_XVIRTUALSCREEN);
  Y := GetSystemMetrics(SM_YVIRTUALSCREEN);
  W := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  H := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  Result := (W > 0) and (H > 0);
end;

function DibToPix(HDC: HDC; HBitmap: HBITMAP; W, H: Integer): TPixBuf;
var
  BI: TBitmapInfo;
  Bits: RawByteString;
  Got: Integer;
  X, Y: Integer;
  SrcRow: Integer;
  DstOfs, SrcOfs: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.W := W;
  Result.H := H;
  FillChar(BI, SizeOf(BI), 0);
  BI.bmiHeader.biSize := SizeOf(TBitmapInfoHeader);
  BI.bmiHeader.biWidth := W;
  BI.bmiHeader.biHeight := -H; // top-down
  BI.bmiHeader.biPlanes := 1;
  BI.bmiHeader.biBitCount := 32;
  BI.bmiHeader.biCompression := BI_RGB;
  SetLength(Bits, W * H * 4);
  Got := GetDIBits(HDC, HBitmap, 0, H, @Bits[1], BI, DIB_RGB_COLORS);
  if Got = 0 then Exit;
  SetLength(Result.RGB, W * H * 3);
  for Y := 0 to H - 1 do
  begin
    SrcRow := Y;
    DstOfs := Y * W * 3 + 1;
    SrcOfs := SrcRow * W * 4 + 1;
    for X := 0 to W - 1 do
    begin
      Result.RGB[DstOfs] := Bits[SrcOfs + 2];     // R
      Result.RGB[DstOfs + 1] := Bits[SrcOfs + 1]; // G
      Result.RGB[DstOfs + 2] := Bits[SrcOfs];     // B
      Inc(DstOfs, 3);
      Inc(SrcOfs, 4);
    end;
  end;
end;

function CaptureRectPix(X, Y, W, H: Integer): TPixBuf;
var
  SrcDC, MemDC: HDC;
  HBmp: HBITMAP;
  OldBmp: HGDIOBJ;
begin
  FillChar(Result, SizeOf(Result), 0);
  if (W <= 0) or (H <= 0) then Exit;
  SrcDC := GetDC(0);
  MemDC := CreateCompatibleDC(SrcDC);
  HBmp := CreateCompatibleBitmap(SrcDC, W, H);
  OldBmp := SelectObject(MemDC, HBmp);
  try
    if not BitBlt(MemDC, 0, 0, W, H, SrcDC, X, Y, SRCCOPY) then
    begin
      Result.W := W; Result.H := H;
      SetLength(Result.RGB, W * H * 3);
      Exit;
    end;
    Result := DibToPix(MemDC, HBmp, W, H);
  finally
    SelectObject(MemDC, OldBmp);
    DeleteObject(HBmp);
    DeleteDC(MemDC);
    ReleaseDC(0, SrcDC);
  end;
end;

function CaptureVirtualScreen: TPixBuf;
var X, Y, W, H: Integer;
begin
  if VirtualRect(X, Y, W, H) then
    Result := CaptureRectPix(X, Y, W, H)
  else
  begin
    FillChar(Result, SizeOf(Result), 0);
  end;
end;

function CaptureWindowPix(HWND: HWND): TPixBuf;
var
  R: TRect;
  W, H: Integer;
  SrcDC, MemDC: HDC;
  HBmp: HBITMAP;
  OldBmp: HGDIOBJ;
  Done: Boolean;
begin
  FillChar(Result, SizeOf(Result), 0);
  if not GetWindowRect(HWND, R) then
    raise Exception.Create('GetWindowRect failed');
  W := R.Right - R.Left;
  H := R.Bottom - R.Top;
  if (W <= 0) or (H <= 0) then Exit;
  SrcDC := GetDC(0);
  MemDC := CreateCompatibleDC(SrcDC);
  HBmp := CreateCompatibleBitmap(SrcDC, W, H);
  OldBmp := SelectObject(MemDC, HBmp);
  try
    Done := PrintWindow(HWND, MemDC, 0);
    if not Done then
      BitBlt(MemDC, 0, 0, W, H, SrcDC, R.Left, R.Top, SRCCOPY);
    Result := DibToPix(MemDC, HBmp, W, H);
  finally
    SelectObject(MemDC, OldBmp);
    DeleteObject(HBmp);
    DeleteDC(MemDC);
    ReleaseDC(0, SrcDC);
  end;
end;

function PixToBmp(const Pix: TPixBuf): RawByteString;
var
  RowStride: Integer;
  ImgSize: Integer;
  FileSize: Integer;
  FH: TBitmapFileHeader;
  IH: TBitmapInfoHeader;
  X, Y: Integer;
  SrcOfs, DstOfs: Integer;
  Bmp: RawByteString;
begin
  RowStride := ((Pix.W * 3 + 3) div 4) * 4;
  ImgSize := RowStride * Pix.H;
  FileSize := SizeOf(FH) + SizeOf(IH) + ImgSize;
  FillChar(FH, SizeOf(FH), 0);
  FH.bfType := $4D42; // 'BM'
  FH.bfSize := FileSize;
  FH.bfOffBits := SizeOf(FH) + SizeOf(IH);
  FillChar(IH, SizeOf(IH), 0);
  IH.biSize := SizeOf(IH);
  IH.biWidth := Pix.W;
  IH.biHeight := Pix.H; // positive = bottom-up
  IH.biPlanes := 1;
  IH.biBitCount := 24;
  IH.biCompression := BI_RGB;
  IH.biSizeImage := ImgSize;
  SetLength(Bmp, FileSize);
  Move(FH, Bmp[1], SizeOf(FH));
  Move(IH, Bmp[1 + SizeOf(FH)], SizeOf(IH));
  for Y := 0 to Pix.H - 1 do
  begin
    // BMP rows are bottom-up: file row Y holds image row H-1-Y
    SrcOfs := (Pix.H - 1 - Y) * Pix.W * 3 + 1;
    DstOfs := SizeOf(FH) + SizeOf(IH) + Y * RowStride + 1;
    for X := 0 to Pix.W - 1 do
    begin
      Bmp[DstOfs] := Pix.RGB[SrcOfs + 2];     // B
      Bmp[DstOfs + 1] := Pix.RGB[SrcOfs + 1]; // G
      Bmp[DstOfs + 2] := Pix.RGB[SrcOfs];     // R
      Inc(SrcOfs, 3);
      Inc(DstOfs, 3);
    end;
  end;
  Result := Bmp;
end;

function EncodePix(const Pix: TPixBuf; const Format: String;
  Quality: Integer): RawByteString;
var
  Bmp: RawByteString;
  MsIn, MsOut: TMemoryStream;
  Img: TFPMemoryImage;
  Reader: TFPReaderBMP;
  WriterPng: TFPWriterPNG;
  WriterJpg: TFPWriterJPEG;
begin
  Result := '';
  Bmp := PixToBmp(Pix);
  MsIn := TMemoryStream.Create;
  MsOut := TMemoryStream.Create;
  Img := TFPMemoryImage.Create(0, 0);
  Reader := TFPReaderBMP.Create;
  try
    MsIn.Write(Bmp[1], Length(Bmp));
    MsIn.Position := 0;
    Img.LoadFromStream(MsIn, Reader);
    if Format = 'jpeg' then
    begin
      WriterJpg := TFPWriterJPEG.Create;
      try
        WriterJpg.CompressionQuality := Quality;
        Img.SaveToStream(MsOut, WriterJpg);
      finally
        WriterJpg.Free;
      end;
    end
    else
    begin
      WriterPng := TFPWriterPNG.Create;
      try
        Img.SaveToStream(MsOut, WriterPng);
      finally
        WriterPng.Free;
      end;
    end;
    MsOut.Position := 0;
    SetLength(Result, MsOut.Size);
    if MsOut.Size > 0 then MsOut.Read(Result[1], MsOut.Size);
  finally
    Reader.Free;
    Img.Free;
    MsIn.Free;
    MsOut.Free;
  end;
end;

function SavePixFile(const Pix: TPixBuf; const Path, Format: String;
  Quality: Integer): Boolean;
var
  Bytes: RawByteString;
  FS: TFileStream;
begin
  Result := False;
  try
    Bytes := EncodePix(Pix, Format, Quality);
    FS := TFileStream.Create(Path, fmCreate or fmShareDenyNone);
    try
      if Length(Bytes) > 0 then FS.Write(Bytes[1], Length(Bytes));
    finally
      FS.Free;
    end;
    Result := True;
  except
    Result := False;
  end;
end;

function ResizePix(const Pix: TPixBuf; NewW: Integer): TPixBuf;
var
  NewH, X, Y, SX0, SX1, SY0, SY1: Integer;
  FX, FY, TX, TY: Double;
  C00, C10, C01, C11: Integer;
  R, G, B: Double;
  DstOfs, SrcOfs: Integer;
  function Ch(Ofs: Integer): Integer;
  begin
    Result := Ord(Pix.RGB[Ofs]);
  end;
begin
  FillChar(Result, SizeOf(Result), 0);
  if (Pix.W <= 0) or (Pix.H <= 0) or (NewW >= Pix.W) then
  begin
    Result := Pix;
    Exit;
  end;
  NewH := Pix.H * NewW div Pix.W;
  if NewH < 2 then NewH := 2;
  Result.W := NewW;
  Result.H := NewH;
  SetLength(Result.RGB, NewW * NewH * 3);
  for Y := 0 to NewH - 1 do
  begin
    FY := (Y + 0.5) * Pix.H / NewH - 0.5;
    if FY < 0 then FY := 0;
    if FY > Pix.H - 1 then FY := Pix.H - 1;
    SY0 := Trunc(FY);
    SY1 := SY0 + 1;
    if SY1 > Pix.H - 1 then SY1 := Pix.H - 1;
    TY := FY - SY0;
    for X := 0 to NewW - 1 do
    begin
      FX := (X + 0.5) * Pix.W / NewW - 0.5;
      if FX < 0 then FX := 0;
      if FX > Pix.W - 1 then FX := Pix.W - 1;
      SX0 := Trunc(FX);
      SX1 := SX0 + 1;
      if SX1 > Pix.W - 1 then SX1 := Pix.W - 1;
      TX := FX - SX0;
      DstOfs := (Y * NewW + X) * 3 + 1;
      SrcOfs := (SY0 * Pix.W + SX0) * 3 + 1;
      C00 := SrcOfs;
      C10 := (SY0 * Pix.W + SX1) * 3 + 1;
      C01 := (SY1 * Pix.W + SX0) * 3 + 1;
      C11 := (SY1 * Pix.W + SX1) * 3 + 1;
      R := (Ch(C00) * (1 - TX) + Ch(C10) * TX) * (1 - TY) +
           (Ch(C01) * (1 - TX) + Ch(C11) * TX) * TY;
      G := (Ch(C00 + 1) * (1 - TX) + Ch(C10 + 1) * TX) * (1 - TY) +
           (Ch(C01 + 1) * (1 - TX) + Ch(C11 + 1) * TX) * TY;
      B := (Ch(C00 + 2) * (1 - TX) + Ch(C10 + 2) * TX) * (1 - TY) +
           (Ch(C01 + 2) * (1 - TX) + Ch(C11 + 2) * TX) * TY;
      Result.RGB[DstOfs] := Char(Byte(Round(R)));
      Result.RGB[DstOfs + 1] := Char(Byte(Round(G)));
      Result.RGB[DstOfs + 2] := Char(Byte(Round(B)));
    end;
  end;
end;


{ ---- GDI+ decoding (handles palette PNGs and other formats fpimage
  rejects). Loaded dynamically; falls back to fpimage below. ---- }

type
  TGdiplusStartupInput = record
    GdiplusVersion: Cardinal;
    DebugEventCallback: Pointer;
    SuppressBackgroundThread: BOOL;
    SuppressExternalCodecs: BOOL;
  end;

  TBitmapDataRec = record
    Width: Cardinal;
    Height: Integer;
    Stride: Integer;
    PixelFormat: Integer;
    Scan0: Pointer;
    Reserved: PtrUInt;
  end;

  TRectF = record
    X, Y, Width, Height: Single;
  end;

  TRectI = record
    X, Y, Width, Height: Integer;
  end;

var
  GDll: HMODULE = 0;
  GStartupToken: PtrUInt = 0;
  GReady: Boolean = False;
  GProcStartup, GProcCreate, GProcW, GProcH: Pointer;
  GProcLock, GProcUnlock, GProcDispose, GProcStream: Pointer;

type
  TFnStartup = function(out Token: PtrUInt; Input: Pointer; Output: Pointer): Integer; stdcall;
  TFnCreateBmp = function(Stream: Pointer; out Bitmap: Pointer): Integer; stdcall;
  TFnDim = function(Image: Pointer; out Dim: Cardinal): Integer; stdcall;
  TFnLock = function(Bitmap: Pointer; Rect: Pointer; Flags: Cardinal;
    PixelFormat: Integer; out LockedBitmap: TBitmapDataRec): Integer; stdcall;
  TFnUnlock = function(Bitmap: Pointer; LockedBitmap: Pointer): Integer; stdcall;
  TFnDispose = function(Image: Pointer): Integer; stdcall;
  TFnMemStream = function(Init: PByte; Len: Cardinal): Pointer; stdcall;
  TFnIUnknownRelease = function(Self: Pointer): Cardinal; stdcall;

function GdiPlusInit: Boolean;
var
  Input: TGdiplusStartupInput;
  Lib2: HMODULE;
begin
  Result := False;
  if GReady then Exit(True);
  GDll := LoadLibrary('gdiplus.dll');
  if GDll = 0 then Exit;
  Lib2 := GetModuleHandle('shlwapi.dll');
  if Lib2 = 0 then Lib2 := LoadLibrary('shlwapi.dll');
  GProcStartup := GetProcAddress(GDll, PChar('GdiplusStartup'));
  GProcCreate := GetProcAddress(GDll, PChar('GdipCreateBitmapFromStream'));
  GProcW := GetProcAddress(GDll, PChar('GdipGetImageWidth'));
  GProcH := GetProcAddress(GDll, PChar('GdipGetImageHeight'));
  GProcLock := GetProcAddress(GDll, PChar('GdipBitmapLockBits'));
  GProcUnlock := GetProcAddress(GDll, PChar('GdipBitmapUnlockBits'));
  GProcDispose := GetProcAddress(GDll, PChar('GdipDisposeImage'));
  if Lib2 <> 0 then
    GProcStream := GetProcAddress(Lib2, PChar('SHCreateMemStream'));
  if (GProcStartup = nil) or (GProcCreate = nil) or (GProcW = nil) or
     (GProcH = nil) or (GProcLock = nil) or (GProcUnlock = nil) or
     (GProcDispose = nil) or (GProcStream = nil) then Exit(False);
  FillChar(Input, SizeOf(Input), 0);
  Input.GdiplusVersion := 1;
  if TFnStartup(GProcStartup)(GStartupToken, @Input, nil) <> 0 then Exit(False);
  GReady := True;
  Result := True;
end;

function GdiPlusDecode(const Bytes: RawByteString; out Pix: TPixBuf): Boolean;
var
  Stream: Pointer;
  Bitmap: Pointer;
  W, H: Cardinal;
  Locked: TBitmapDataRec;
  Rect: TRectI;
  X, Y: Integer;
  RowPtr, P: PByte;
  Ofs: Integer;
  AbsStride, RowIdx: Integer;
  Rel: TFnIUnknownRelease;
  Vtbl: Pointer;
begin
  Result := False;
  FillChar(Pix, SizeOf(Pix), 0);
  if not GdiPlusInit then Exit;
  Stream := TFnMemStream(GProcStream)(PByte(@Bytes[1]), Length(Bytes));
  if Stream = nil then Exit;
  try
    if TFnCreateBmp(GProcCreate)(Stream, Bitmap) <> 0 then Exit;
    try
      if TFnDim(GProcW)(Bitmap, W) <> 0 then Exit;
      if TFnDim(GProcH)(Bitmap, H) <> 0 then Exit;
      if (W = 0) or (H = 0) then Exit;
      Rect.X := 0; Rect.Y := 0;
      Rect.Width := Integer(W); Rect.Height := Integer(H);
      FillChar(Locked, SizeOf(Locked), 0);
      { ImageLockModeRead = 1, PixelFormat32bppRGB = 0x00022009 }
      if TFnLock(GProcLock)(Bitmap, @Rect, 1, $00022009, Locked) <> 0 then Exit;
      try
        Pix.W := Integer(W);
        Pix.H := Integer(H);
        SetLength(Pix.RGB, Integer(W) * Integer(H) * 3);
        AbsStride := Locked.Stride;
        if AbsStride < 0 then AbsStride := -AbsStride;
        for Y := 0 to Integer(H) - 1 do
        begin
          if Locked.Height < 0 then
            RowIdx := Integer(H) - 1 - Y
          else
            RowIdx := Y;
          RowPtr := PByte(PtrUInt(Locked.Scan0) + PtrUInt(RowIdx * AbsStride));
          P := RowPtr;
          for X := 0 to Integer(W) - 1 do
          begin
            Ofs := (Y * Integer(W) + X) * 3 + 1;
            Pix.RGB[Ofs] := Char(P[2]);     { R }
            Pix.RGB[Ofs + 1] := Char(P[1]); { G }
            Pix.RGB[Ofs + 2] := Char(P[0]); { B }
            Inc(P, 4);
          end;
        end;
      finally
        TFnUnlock(GProcUnlock)(Bitmap, @Locked);
      end;
      Result := True;
    finally
      TFnDispose(GProcDispose)(Bitmap);
    end;
  finally
    Vtbl := PPointer(Stream)^;
    Rel := TFnIUnknownRelease(PPointer(Vtbl)[2]);
    Rel(Stream);
  end;
end;

function PixFromImageBytes(const Bytes: RawByteString): TPixBuf;
var
  Img: TFPMemoryImage;
  Ms: TMemoryStream;
  Reader: TFPCustomImageReader;
  X, Y: Integer;
  Col: TFPColor;
  Ofs: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  if GdiPlusDecode(Bytes, Result) then Exit;
  Img := TFPMemoryImage.Create(0, 0);
  Ms := TMemoryStream.Create;
  try
    Ms.Write(Bytes[1], Length(Bytes));
    Ms.Position := 0;
    Reader := nil;
    if (Length(Bytes) >= 8) and (Bytes[1] = #137) and (Bytes[2] = 'P') then
      Reader := TFPReaderPNG.Create;
    if Reader <> nil then
    begin
      try
        Img.LoadFromStream(Ms, Reader);
      except
        Reader.Free;
        Reader := nil;
      end;
    end;
    if Reader = nil then
    begin
      Ms.Position := 0;
      Reader := TFPReaderJPEG.Create;
      try
        Img.LoadFromStream(Ms, Reader);
      except
        Reader.Free;
        Reader := TFPReaderBMP.Create;
        Ms.Position := 0;
        Img.LoadFromStream(Ms, Reader);
      end;
    end;
    Reader.Free;
    Result.W := Img.Width;
    Result.H := Img.Height;
    SetLength(Result.RGB, Result.W * Result.H * 3);
    for Y := 0 to Result.H - 1 do
      for X := 0 to Result.W - 1 do
      begin
        Col := Img.Colors[X, Y];
        Ofs := (Y * Result.W + X) * 3 + 1;
        Result.RGB[Ofs] := Char(Byte(Col.Red shr 8));
        Result.RGB[Ofs + 1] := Char(Byte(Col.Green shr 8));
        Result.RGB[Ofs + 2] := Char(Byte(Col.Blue shr 8));
      end;
  finally
    Img.Free;
    Ms.Free;
  end;
end;

function EnumDisplayMonitors(dc: HDC; clip: PRect; proc: Pointer;
  data: LPARAM): BOOL; stdcall;
  external 'user32.dll' name 'EnumDisplayMonitors';
function GetMonitorInfoW(hMon: HMONITOR; info: Pointer): BOOL; stdcall;
  external 'user32.dll' name 'GetMonitorInfoW';

type
  TMonitorInfoExW = record
    cbSize: Cardinal;
    rcMonitor: TRect;
    rcWork: TRect;
    dwFlags: Cardinal;
    szDevice: array[0..31] of WideChar;
  end;
  TMonitorRects = array of TRect;

function MonitorEnumProc(hMon: HMONITOR; dc: HDC; rect: PRect;
  data: LPARAM): BOOL; stdcall;
var
  MI: TMonitorInfoExW;
  List: ^TMonitorRects;
begin
  Result := True;
  List := Pointer(data);
  if List = nil then Exit;
  FillChar(MI, SizeOf(MI), 0);
  MI.cbSize := SizeOf(MI);
  if GetMonitorInfoW(hMon, @MI) then
  begin
    SetLength(List^, Length(List^) + 1);
    List^[High(List^)] := MI.rcMonitor;
  end;
end;

procedure ScreenshotJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Format: String;
  Quality: Integer;
  MonIdx: Integer;
  Rects: TMonitorRects;
  Pix: TPixBuf;
  Bytes: RawByteString;
  B64: String;
  I: Integer;
  Meta: TJSONObject;
const
  ChunkChars = 256 * 1024;
begin
  Format := LowerCase(JS_Str(Params, 'format', 'png'));
  if (Format <> 'png') and (Format <> 'jpeg') then Format := 'png';
  Quality := Integer(JS_Int(Params, 'quality', 80));
  if Quality < 1 then Quality := 1;
  if Quality > 100 then Quality := 100;
  MonIdx := Integer(JS_Int(Params, 'monitor', 0));
  try
    if MonIdx > 0 then
    begin
      SetLength(Rects, 0);
      EnumDisplayMonitors(0, nil, @MonitorEnumProc, LPARAM(@Rects));
      if (MonIdx < 1) or (MonIdx > Length(Rects)) then
        raise Exception.Create('monitor ' + IntToStr(MonIdx) +
          ' out of range (' + IntToStr(Length(Rects)) + ' monitors)');
      Pix := CaptureRectPix(Rects[MonIdx - 1].Left, Rects[MonIdx - 1].Top,
        Rects[MonIdx - 1].Right - Rects[MonIdx - 1].Left,
        Rects[MonIdx - 1].Bottom - Rects[MonIdx - 1].Top);
    end
    else
      Pix := CaptureVirtualScreen;
    if (Pix.W <= 0) or (Pix.H <= 0) then
      raise Exception.Create('the capture produced no data');
    Bytes := EncodePix(Pix, Format, Quality);
  except
    on E: Exception do
    begin
      Outc := OutcomeFail('screenshot failed: ' + E.Message);
      Exit;
    end;
  end;
  if Length(Bytes) = 0 then
  begin
    Outc := OutcomeFail('screenshot failed: the capture produced no data');
    Exit;
  end;
  if Length(Bytes) > 20 * 1024 * 1024 then
  begin
    Outc := OutcomeFail('screenshot too large (' + IntToStr(Length(Bytes)) +
      ' bytes, max ' + IntToStr(20 * 1024 * 1024) + ')');
    Exit;
  end;
  B64 := B64Encode(Bytes);
  I := 1;
  while I <= Length(B64) do
  begin
    Ctx.Stdout(Copy(B64, I, ChunkChars), 'base64');
    Inc(I, ChunkChars);
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['format'] := TJSONString.Create(Format);
  Meta.Elements['bytes'] := TJSONInt64Number.Create(Length(Bytes));
  Meta.Elements['sha256'] := TJSONString.Create(Sha256HexOf(Bytes));
  Meta.Elements['width'] := TJSONInt64Number.Create(Pix.W);
  Meta.Elements['height'] := TJSONInt64Number.Create(Pix.H);
  if MonIdx > 0 then
  begin
    Meta.Elements['monitor'] := TJSONInt64Number.Create(MonIdx);
    Meta.Elements['monitors'] := TJSONInt64Number.Create(Length(Rects));
  end;
  Outc := OutcomeOk(Meta);
end;

end.
