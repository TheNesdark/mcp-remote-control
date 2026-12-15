{$mode objfpc}{$H+}
{ fs.list/read/write/hash jobs (mirror of Fs.cs). }
unit uFs;

interface

uses
  SysUtils, Classes, fpjson, uJobs;

procedure FsListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure FsReadJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure FsWriteJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure FsHashJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
procedure FsStatJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);

implementation

uses
  Windows, uJx;

const
  FsMaxChunk = 512 * 1024;
  FsDefaultChunk = 256 * 1024;

function FileEntry(const FullPath: String): TJSONObject;
var
  Attr: DWORD;
  IsDir: Boolean;
  Size: Int64;
  FD: TWin32FindDataW;
  H: THandle;
  IsLink: Boolean;
begin
  Attr := GetFileAttributesW(PWideChar(WideString(FullPath)));
  IsDir := (Attr <> INVALID_FILE_ATTRIBUTES) and ((Attr and FILE_ATTRIBUTE_DIRECTORY) <> 0);
  IsLink := (Attr <> INVALID_FILE_ATTRIBUTES) and ((Attr and FILE_ATTRIBUTE_REPARSE_POINT) <> 0);
  Result := TJSONObject.Create;
  Result.Elements['name'] := TJSONString.Create(ExtractFileName(FullPath));
  if IsDir then
    Result.Elements['type'] := TJSONString.Create('dir')
  else if IsLink then
    Result.Elements['type'] := TJSONString.Create('symlink')
  else
    Result.Elements['type'] := TJSONString.Create('file');
  if not IsDir then
  begin
    H := FindFirstFileW(PWideChar(WideString(FullPath)), FD);
    if H <> INVALID_HANDLE_VALUE then
    begin
      Size := (Int64(FD.nFileSizeHigh) shl 32) or FD.nFileSizeLow;
      FindClose(H);
      Result.Elements['size'] := TJSONInt64Number.Create(Size);
    end
    else
      Result.Elements['size'] := TJSONNull.Create;
  end
  else
    Result.Elements['size'] := TJSONNull.Create;
  Result.Elements['mtimeMs'] :=
    TJSONInt64Number.Create(UnixMsFromFileTime(FullPath));
end;

procedure FsListJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Target: String;
  FoundP: Boolean;
  Limit: Integer;
  SR: TSearchRec;
  Names: TStringList;
  Entries: TJSONArray;
  Root: TJSONObject;
  Meta: TJSONObject;
  Truncated: Boolean;
  I: Integer;
  Full: String;
begin
  Target := JS_StrOrNil(Params, 'path', FoundP);
  if (not FoundP) or (Target = '') then
  begin
    Outc := OutcomeFail('invalid fs.list params: path: Required');
    Exit;
  end;
  Limit := Integer(JS_Int(Params, 'limit', 1000));

  if not FileExists(Target) and not DirectoryExists(Target) then
  begin
    Outc := OutcomeFail(Format('ENOENT: no such file or directory ''%s''', [Target]));
    Exit;
  end;

  Entries := TJSONArray.Create;
  Root := TJSONObject.Create;
  Truncated := False;
  if FileExists(Target) and not DirectoryExists(Target) then
  begin
    Entries.Add(FileEntry(Target));
  end
  else
  begin
    Names := TStringList.Create;
    try
      if FindFirst(Target + '\*.*', faAnyFile, SR) = 0 then
      begin
        repeat
          if (SR.Name <> '.') and (SR.Name <> '..') then Names.Add(SR.Name);
        until FindNext(SR) <> 0;
        SysUtils.FindClose(SR);
      end;
      Names.Sort;
      Truncated := Names.Count > Limit;
      for I := 0 to Names.Count - 1 do
      begin
        if I >= Limit then Break;
        Full := IncludeTrailingPathDelimiter(Target) + Names[I];
        if FileExists(Full) or DirectoryExists(Full) then
          Entries.Add(FileEntry(Full));
      end;
    finally
      Names.Free;
    end;
  end;
  Root.Elements['path'] := TJSONString.Create(Target);
  Root.Elements['entries'] := Entries;
  Meta := TJSONObject.Create;
  Meta.Elements['count'] := TJSONInt64Number.Create(Entries.Count);
  Meta.Elements['truncated'] := TJSONBoolean.Create(Truncated);
  Ctx.StdoutJson(Root);
  Root.Free;
  Outc := OutcomeOk(Meta);
end;

procedure FsReadJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Path, B64: String;
  FoundP: Boolean;
  Offset, LengthR, Size, Take: Int64;
  FS: TFileStream;
  Buf: RawByteString;
  N: Integer;
  Eof: Boolean;
  Meta: TJSONObject;
  Sha: String;
begin
  Path := JS_StrOrNil(Params, 'path', FoundP);
  if (not FoundP) or (Path = '') then
  begin
    Outc := OutcomeFail('invalid fs.read params: path: Required');
    Exit;
  end;
  Offset := JS_Int(Params, 'offset', 0);
  LengthR := JS_Int(Params, 'length', FsDefaultChunk);
  if not FileExists(Path) then
  begin
    Outc := OutcomeFail(Format('ENOENT: no such file or directory ''%s''', [Path]));
    Exit;
  end;
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Size := FS.Size;
    Take := LengthR;
    if Offset + Take > Size then Take := Size - Offset;
    if Take < 0 then Take := 0;
    FS.Seek(Offset, soFromBeginning);
    SetLength(Buf, Take);
    N := 0;
    if Take > 0 then N := FS.Read(Buf[1], Take);
    SetLength(Buf, N);
  finally
    FS.Free;
  end;
  Eof := Offset + Length(Buf) >= Size;
  B64 := B64Encode(Buf);
  Ctx.Stdout(B64, 'base64');
  Meta := TJSONObject.Create;
  Meta.Elements['offset'] := TJSONInt64Number.Create(Offset);
  Meta.Elements['bytes'] := TJSONInt64Number.Create(Length(Buf));
  Meta.Elements['eof'] := TJSONBoolean.Create(Eof);
  Meta.Elements['size'] := TJSONInt64Number.Create(Size);
  if Eof then
  begin
    Sha := Sha256HexOfFile(Path);
    Meta.Elements['sha256'] := TJSONString.Create(Sha);
  end
  else
    Meta.Elements['sha256'] := TJSONNull.Create;
  Outc := OutcomeOk(Meta);
end;

function ValidB64(const S: String): Boolean;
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

procedure FsWriteJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Path, Data, Mode: String;
  FoundP: Boolean;
  Bytes: RawByteString;
  FS: TFileStream;
  Meta: TJSONObject;
  SizeAfter: Int64;
  Dir: String;
begin
  Path := JS_StrOrNil(Params, 'path', FoundP);
  if (not FoundP) or (Path = '') then
  begin
    Outc := OutcomeFail('invalid fs.write params: path: Required');
    Exit;
  end;
  Data := JS_Str(Params, 'data', '');
  Mode := JS_Str(Params, 'mode', 'overwrite');
  if not ValidB64(Data) then
  begin
    Outc := OutcomeFail('invalid base64 payload');
    Exit;
  end;
  Bytes := B64Decode(Data);
  if Length(Bytes) > FsMaxChunk then
  begin
    Outc := OutcomeFail(Format('chunk too large: %d bytes (max %d)',
      [Length(Bytes), FsMaxChunk]));
    Exit;
  end;
  if JS_BoolTrue(Params, 'mkdirs') then
  begin
    Dir := ExtractFileDir(Path);
    if Dir <> '' then ForceDirectories(Dir);
  end;
  if Mode = 'append' then
  begin
    if FileExists(Path) then
      FS := TFileStream.Create(Path, fmOpenWrite or fmShareDenyNone)
    else
      FS := TFileStream.Create(Path, fmCreate or fmShareDenyNone);
    FS.Seek(0, soFromEnd);
  end
  else
    FS := TFileStream.Create(Path, fmCreate or fmShareDenyNone);
  try
    if Length(Bytes) > 0 then FS.Write(Bytes[1], Length(Bytes));
    SizeAfter := FS.Size;
  finally
    FS.Free;
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['bytesWritten'] := TJSONInt64Number.Create(Length(Bytes));
  Meta.Elements['sizeAfter'] := TJSONInt64Number.Create(SizeAfter);
  Outc := OutcomeOk(Meta);
end;

procedure FsHashJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Path: String;
  FoundP: Boolean;
  Meta: TJSONObject;
  FS: TFileStream;
  Size: Int64;
begin
  Path := JS_StrOrNil(Params, 'path', FoundP);
  if (not FoundP) or (Path = '') then
  begin
    Outc := OutcomeFail('invalid fs.hash params: path: Required');
    Exit;
  end;
  if not FileExists(Path) then
  begin
    Outc := OutcomeFail(Format('ENOENT: no such file or directory ''%s''', [Path]));
    Exit;
  end;
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Size := FS.Size;
  finally
    FS.Free;
  end;
  Meta := TJSONObject.Create;
  Meta.Elements['sha256'] := TJSONString.Create(Sha256HexOfFile(Path));
  Meta.Elements['size'] := TJSONInt64Number.Create(Size);
  Outc := OutcomeOk(Meta);
end;

procedure FsStatJob(Params: TJSONData; Ctx: TJobContext; var Outc: TJobOutcome);
var
  Path: String;
  FoundP: Boolean;
  Entry, Meta: TJSONObject;
begin
  Path := JS_StrOrNil(Params, 'path', FoundP);
  if (not FoundP) or (Path = '') then
  begin
    Outc := OutcomeFail('invalid fs.stat params: path: Required');
    Exit;
  end;
  if not FileExists(Path) and not DirectoryExists(Path) then
  begin
    Outc := OutcomeFail(Format('ENOENT: no such file or directory ''%s''', [Path]));
    Exit;
  end;
  Entry := FileEntry(Path);
  Entry.Elements['path'] := TJSONString.Create(Path);
  Ctx.StdoutJson(Entry);
  Meta := TJSONObject.Create;
  Meta.Elements['exists'] := TJSONBoolean.Create(True);
  if Entry.IndexOfName('size') >= 0 then
    Meta.Elements['size'] := Entry.Elements['size'].Clone;
  Outc := OutcomeOk(Meta);
  Entry.Free;
end;

end.
