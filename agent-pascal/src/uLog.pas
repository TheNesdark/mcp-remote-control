{$mode objfpc}{$H+}
unit uLog;

interface

uses
  SysUtils, Classes, StrUtils;

type
  TLogLevel = (llDebug, llInfo, llWarn, llError);

procedure LogSetLevel(const LevelName: String);
procedure LogSetFile(const Path: String);
function  LogFilePath: String;
procedure LogWrite(Level: TLogLevel; const Msg: String; const FieldsJson: String = '');
procedure LogDebug(const Msg: String; const FieldsJson: String = '');
procedure LogInfo(const Msg: String; const FieldsJson: String = '');
procedure LogWarn(const Msg: String; const FieldsJson: String = '');
procedure LogError(const Msg: String; const FieldsJson: String = '');
function  LogTail(Count: Integer): TStringList;

implementation

uses
  Windows;

var
  GLock: TRTLCriticalSection;
  GLevel: TLogLevel = llInfo;
  GFile: String = '';
const
  MaxLogBytes = 5 * 1024 * 1024;

procedure LogSetLevel(const LevelName: String);
var S: String;
begin
  S := LowerCase(LevelName);
  if S = 'debug' then GLevel := llDebug
  else if (S = 'warn') or (S = 'warning') then GLevel := llWarn
  else if S = 'error' then GLevel := llError
  else GLevel := llInfo;
end;

procedure LogSetFile(const Path: String);
begin
  if Path = '' then GFile := '' else GFile := Path;
end;

function LogFilePath: String;
begin
  Result := GFile;
end;

function LevelName(L: TLogLevel): String;
begin
  case L of
    llDebug: Result := 'DEBUG';
    llInfo:  Result := 'INFO';
    llWarn:  Result := 'WARN';
  else Result := 'ERROR';
  end;
end;

procedure RotateLocked;
var
  F: TFileStream;
  Prev: String;
begin
  try
    if not FileExists(GFile) then Exit;
    F := TFileStream.Create(GFile, fmOpenRead or fmShareDenyNone);
    try
      if F.Size < MaxLogBytes then Exit;
    finally
      F.Free;
    end;
    Prev := GFile + '.1';
    if FileExists(Prev) then DeleteFile(PChar(Prev));
    RenameFile(GFile, Prev);
  except
    // best effort
  end;
end;

procedure AppendFileLocked(const Line: String);
var
  Dir: String;
  FS: TFileStream;
  Bytes: RawByteString;
begin
  try
    Dir := ExtractFileDir(GFile);
    if (Dir <> '') and not DirectoryExists(Dir) then ForceDirectories(Dir);
    RotateLocked;
    Bytes := Line + #13#10;
    if FileExists(GFile) then
      FS := TFileStream.Create(GFile, fmOpenWrite or fmShareDenyNone)
    else
      FS := TFileStream.Create(GFile, fmCreate or fmShareDenyNone);
    try
      FS.Seek(0, soFromEnd);
      FS.Write(PChar(Bytes)^, Length(Bytes));
    finally
      FS.Free;
    end;
  except
    // logging must never take the agent down
  end;
end;

procedure LogWrite(Level: TLogLevel; const Msg: String; const FieldsJson: String);
var
  Line: String;
  Now: TDateTime;
begin
  if Level < GLevel then Exit;
  Now := SysUtils.Now;
  Line := FormatDateTime('yyyy"-"mm"-"dd"T"hh:nn:ss.zzz"Z"', Now) + ' ' +
          PadRight(LevelName(Level), 5) + ' ' + Msg;
  if FieldsJson <> '' then Line := Line + ' ' + FieldsJson;
  EnterCriticalSection(GLock);
  try
    try
      WriteLn(ErrOutput, Line);
    except
      // no console (windowed subsystem): the file sink still gets it
    end;
    if GFile <> '' then AppendFileLocked(Line);
  finally
    LeaveCriticalSection(GLock);
  end;
end;

procedure LogDebug(const Msg: String; const FieldsJson: String);
begin LogWrite(llDebug, Msg, FieldsJson); end;
procedure LogInfo(const Msg: String; const FieldsJson: String);
begin LogWrite(llInfo, Msg, FieldsJson); end;
procedure LogWarn(const Msg: String; const FieldsJson: String);
begin LogWrite(llWarn, Msg, FieldsJson); end;
procedure LogError(const Msg: String; const FieldsJson: String);
begin LogWrite(llError, Msg, FieldsJson); end;

function LogTail(Count: Integer): TStringList;
var
  Lines: TStringList;
  I, Take: Integer;
begin
  Result := TStringList.Create;
  Lines := TStringList.Create;
  try
    if (GFile <> '') and FileExists(GFile) then
    begin
      try
        Lines.LoadFromFile(GFile);
        Take := Count;
        if Lines.Count < Take then Take := Lines.Count;
        for I := Lines.Count - Take to Lines.Count - 1 do
          Result.Add(Lines[I]);
      except
        Result.Clear;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

initialization
  InitializeCriticalSection(GLock);
finalization
  DeleteCriticalSection(GLock);
end.
