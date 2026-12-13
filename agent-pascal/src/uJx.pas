{$mode objfpc}{$H+}
{ JSON helpers over fpjson with the strict readers of the C# agent
  (Fs.ReadString/ReadInt/ReadBool: JSON types only, no coercion), plus
  SHA-256 and base64 without external units. }
unit uJx;

interface

uses
  SysUtils, Classes, math, fpjson, jsonparser;

function JObj(const Data: TJSONData): TJSONObject;
function JGet(const Data: TJSONData; const Name: String): TJSONData;
function JHas(const Data: TJSONData; const Name: String): Boolean;
function JS_Str(const Data: TJSONData; const Name, Def: String): String;
function JS_StrOrNil(const Data: TJSONData; const Name: String;
  out Found: Boolean): String;
function JS_Int(const Data: TJSONData; const Name: String; Def: Int64): Int64;
function JS_IntOrNil(const Data: TJSONData; const Name: String;
  out Found: Boolean): Int64;
function JS_BoolTrue(const Data: TJSONData; const Name: String): Boolean;
function JS_BoolOr(const Data: TJSONData; const Name: String; Def: Boolean): Boolean;
function JS_StrList(const Data: TJSONData; const Name: String): TStringList;
function JIsObj(const Data: TJSONData): Boolean;
function JArr(const Data: TJSONData; const Name: String): TJSONArray;

function NowUtcMs: Int64;
function NowIso: String;
function JsonEscape(const S: String): String;

{ SHA-256 }
function Sha256HexOf(const Data: RawByteString): String;
function Sha256HexOfFile(const Path: String): String;

{ base64 }
function B64Encode(const Data: RawByteString): String;
function B64Decode(const S: String): RawByteString;
function B64EncodeFileChunk(const Bytes: array of Byte): String;

function UnixMsFromFileTime(const Path: String): Int64;
function WideToAcp(const WS: WideString): String;
function JsonSerialize(Data: TJSONData): UTF8String;
function IfThenB(B: Boolean): String;
function JsonEscapeUtf8(const S: RawByteString): RawByteString;
function JsonDecodeUnicodeEscapes(const Data: RawByteString): RawByteString;
function ParseJSONText(const Data: RawByteString): TJSONData;
function ToAcpInternal(const S: String): String;
function AcpToWide(const S: RawByteString): WideString;

implementation

uses
  Windows, uLog;

function JObj(const Data: TJSONData): TJSONObject;
begin
  if Data is TJSONObject then Result := TJSONObject(Data) else Result := nil;
end;

function JGet(const Data: TJSONData; const Name: String): TJSONData;
var O: TJSONObject;
begin
  Result := nil;
  O := JObj(Data);
  if (O <> nil) and (O.IndexOfName(Name) >= 0) then Result := O.Elements[Name];
end;

function JHas(const Data: TJSONData; const Name: String): Boolean;
begin
  Result := JGet(Data, Name) <> nil;
end;

function JIsObj(const Data: TJSONData): Boolean;
begin
  Result := Data is TJSONObject;
end;

function JArr(const Data: TJSONData; const Name: String): TJSONArray;
var V: TJSONData;
begin
  Result := nil;
  V := JGet(Data, Name);
  if V is TJSONArray then Result := TJSONArray(V);
end;

function IsValidUtf8(const Data: RawByteString): Boolean; forward;

function ToAcpInternal(const S: String): String;
var
  Raw: RawByteString;
  W: WideString;
  Need: Integer;
begin
  Raw := RawByteString(S);
  Result := S;
  if Raw = '' then Exit;
  if not IsValidUtf8(Raw) then Exit;
  // Bytes are valid UTF-8 (AsString on win64 returns UTF-8 bytes tagged as
  // CP_ACP String): decode to Wide and re-encode as CP_ACP internal form.
  Need := MultiByteToWideChar(65001, 0, PAnsiChar(Raw), Length(Raw), nil, 0);
  if Need <= 0 then Exit;
  SetLength(W, Need);
  MultiByteToWideChar(65001, 0, PAnsiChar(Raw), Length(Raw), PWideChar(W), Need);
  Result := WideToAcp(W);
end;

function StrValueOf(V: TJSONData): String;
begin
  // TJSONString.Value (UnicodeString) is the stable read path: AsString on
  // win64 fpjson is stateful (CP_ACP vs UTF-8 bytes depending on clone /
  // serialization history) and lossy for some histories.
  if V is TJSONString then
    Result := WideToAcp(TJSONString(V).Value)
  else
    Result := ToAcpInternal(V.AsString);
end;

function JS_StrOrNil(const Data: TJSONData; const Name: String;
  out Found: Boolean): String;
var V: TJSONData;
begin
  Found := False;
  Result := '';
  V := JGet(Data, Name);
  if (V <> nil) and (V.JSONType = jtString) then
  begin
    Found := True;
    Result := ToAcpInternal(V.AsString);
  end;
end;

function JS_Str(const Data: TJSONData; const Name, Def: String): String;
var F: Boolean;
begin
  Result := JS_StrOrNil(Data, Name, F);
  if not F then Result := Def;
end;

function JS_IntOrNil(const Data: TJSONData; const Name: String;
  out Found: Boolean): Int64;
var V: TJSONData;
begin
  Found := False;
  Result := 0;
  V := JGet(Data, Name);
  if V = nil then Exit;
  // C# TryGetInt32: a JSON non-integer number (1.5, 1e3 token with fraction)
  // does not count. fpjson keeps floats in TJSONFloatNumber.
  if (V is TJSONIntegerNumber) or (V is TJSONInt64Number) or (V is TJSONQWordNumber) then
  begin
    Found := True;
    Result := V.AsInt64;
  end;
end;

function JS_Int(const Data: TJSONData; const Name: String; Def: Int64): Int64;
var F: Boolean;
begin
  Result := JS_IntOrNil(Data, Name, F);
  if not F then Result := Def;
end;

function JS_BoolTrue(const Data: TJSONData; const Name: String): Boolean;
var V: TJSONData;
begin
  V := JGet(Data, Name);
  Result := (V <> nil) and (V.JSONType = jtBoolean) and V.AsBoolean;
end;

function JS_BoolOr(const Data: TJSONData; const Name: String; Def: Boolean): Boolean;
var V: TJSONData;
begin
  V := JGet(Data, Name);
  if (V = nil) or (V.JSONType <> jtBoolean) then Exit(Def);
  Result := V.AsBoolean;
end;

function JS_StrList(const Data: TJSONData; const Name: String): TStringList;
var
  V: TJSONData;
  I: Integer;
  Arr: TJSONArray;
begin
  Result := TStringList.Create;
  V := JGet(Data, Name);
  if V = nil then Exit;
  if V.JSONType = jtString then
    Result.Add(ToAcpInternal(V.AsString))
  else if V.JSONType = jtArray then
  begin
    Arr := TJSONArray(V);
    for I := 0 to Arr.Count - 1 do
      if Arr[I].JSONType = jtString then Result.Add(ToAcpInternal(Arr[I].AsString));
  end;
end;

function NowUtcMs: Int64;
var
  FT: FILETIME;
  IT: Int64 absolute FT;
begin
  GetSystemTimeAsFileTime(FT);
  IT := Int64(FT.dwLowDateTime) or (Int64(FT.dwHighDateTime) shl 32);
  Result := (IT div 10000) - 11644473600000;
end;

function NowIso: String;
begin
  Result := FormatDateTime('yyyy"-"mm"-"dd"T"hh:nn:ss.zzz"Z"', SysUtils.Now);
end;

function JsonEscape(const S: String): String;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    case C of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #8: Result := Result + '\b';
      #9: Result := Result + '\t';
      #10: Result := Result + '\n';
      #12: Result := Result + '\f';
      #13: Result := Result + '\r';
    else
      if Ord(C) < $20 then
        Result := Result + Format('\u%.4x', [Ord(C)])
      else
        Result := Result + C;
    end;
  end;
end;

{ ---------------- SHA-256 ---------------- }

type
  TSha256 = record
    State: array[0..7] of LongWord;
    Buf: array[0..63] of Byte;
    BufLen: Integer;
    TotalLen: Int64;
  end;

const
  K256: array[0..63] of LongWord = (
    $428a2f98,$71374491,$b5c0fbcf,$e9b5dba5,$3956c25b,$59f111f1,$923f82a4,$ab1c5ed5,
    $d807aa98,$12835b01,$243185be,$550c7dc3,$72be5d74,$80deb1fe,$9bdc06a7,$c19bf174,
    $e49b69c1,$efbe4786,$0fc19dc6,$240ca1cc,$2de92c6f,$4a7484aa,$5cb0a9dc,$76f988da,
    $983e5152,$a831c66d,$b00327c8,$bf597fc7,$c6e00bf3,$d5a79147,$06ca6351,$14292967,
    $27b70a85,$2e1b2138,$4d2c6dfc,$53380d13,$650a7354,$766a0abb,$81c2c92e,$92722c85,
    $a2bfe8a1,$a81a664b,$c24b8b70,$c76c51a3,$d192e819,$d6990624,$f40e3585,$106aa070,
    $19a4c116,$1e376c08,$2748774c,$34b0bcb5,$391c0cb3,$4ed8aa4a,$5b9cca4f,$682e6ff3,
    $748f82ee,$78a5636f,$84c87814,$8cc70208,$90befffa,$a4506ceb,$bef9a3f7,$c67178f2);

function Ror32(X, N: LongWord): LongWord;
begin
  Result := (X shr N) or (X shl (32 - N));
end;

procedure Sha256_Init(var C: TSha256);
const
  H0: array[0..7] of LongWord = (
    $6a09e667,$bb67ae85,$3c6ef372,$a54ff53a,$510e527f,$9b05688c,$1f83d9ab,$5be0cd19);
begin
  C.State := H0;
  C.BufLen := 0;
  C.TotalLen := 0;
end;

procedure Sha256_Block(var C: TSha256; const P: PByte);
var
  W: array[0..63] of LongWord;
  I: Integer;
  A,B,Cc,D,E,F,G,H,T1,T2: LongWord;
begin
  for I := 0 to 15 do
    W[I] := (LongWord(P[I*4]) shl 24) or (LongWord(P[I*4+1]) shl 16) or
            (LongWord(P[I*4+2]) shl 8) or LongWord(P[I*4+3]);
  for I := 16 to 63 do
  begin
    T1 := Ror32(W[I-15],7) xor Ror32(W[I-15],18) xor (W[I-15] shr 3);
    T2 := Ror32(W[I-2],17) xor Ror32(W[I-2],19) xor (W[I-2] shr 10);
    W[I] := W[I-16] + T1 + W[I-7] + T2;
  end;
  A:=C.State[0]; B:=C.State[1]; Cc:=C.State[2]; D:=C.State[3];
  E:=C.State[4]; F:=C.State[5]; G:=C.State[6]; H:=C.State[7];
  for I := 0 to 63 do
  begin
    T1 := H + (Ror32(E,6) xor Ror32(E,11) xor Ror32(E,25)) +
          ((E and F) xor ((not E) and G)) + K256[I] + W[I];
    T2 := (Ror32(A,2) xor Ror32(A,13) xor Ror32(A,22)) +
          ((A and B) xor (A and Cc) xor (B and Cc));
    H:=G; G:=F; F:=E; E:=D+T1; D:=Cc; Cc:=B; B:=A; A:=T1+T2;
  end;
  C.State[0]+=A; C.State[1]+=B; C.State[2]+=Cc; C.State[3]+=D;
  C.State[4]+=E; C.State[5]+=F; C.State[6]+=G; C.State[7]+=H;
end;

procedure Sha256_Update(var C: TSha256; const Data: RawByteString);
var
  I, Take: Integer;
  P: PByte;
begin
  I := 1;
  C.TotalLen := C.TotalLen + Length(Data);
  P := PByte(Data);
  if C.BufLen > 0 then
  begin
    Take := 64 - C.BufLen;
    if Take > Length(Data) then Take := Length(Data);
    Move(P^, C.Buf[C.BufLen], Take);
    C.BufLen := C.BufLen + Take;
    Inc(P, Take);
    Inc(I, Take);
    if C.BufLen = 64 then
    begin
      Sha256_Block(C, @C.Buf[0]);
      C.BufLen := 0;
    end;
  end;
  while I + 63 <= Length(Data) do
  begin
    Sha256_Block(C, P);
    Inc(P, 64);
    Inc(I, 64);
  end;
  if I <= Length(Data) then
  begin
    C.BufLen := Length(Data) - I + 1;
    Move(P^, C.Buf[0], C.BufLen);
  end;
end;

procedure Sha256_Final(var C: TSha256; out Digest: array of Byte);
var
  BitLen: Int64;
  PadLen, I: Integer;
  LenBytes: array[0..7] of Byte;
begin
  BitLen := C.TotalLen * 8;
  for I := 0 to 7 do LenBytes[I] := Byte((BitLen shr (56 - I*8)) and $FF);
  C.Buf[C.BufLen] := $80;
  Inc(C.BufLen);
  if C.BufLen > 56 then
  begin
    while C.BufLen < 64 do begin C.Buf[C.BufLen] := 0; Inc(C.BufLen); end;
    Sha256_Block(C, @C.Buf[0]);
    C.BufLen := 0;
  end;
  while C.BufLen < 56 do begin C.Buf[C.BufLen] := 0; Inc(C.BufLen); end;
  Move(LenBytes[0], C.Buf[56], 8);
  Sha256_Block(C, @C.Buf[0]);
  PadLen := 0;
  for I := 0 to 7 do
  begin
    Digest[I*4]   := Byte(C.State[I] shr 24);
    Digest[I*4+1] := Byte(C.State[I] shr 16);
    Digest[I*4+2] := Byte(C.State[I] shr 8);
    Digest[I*4+3] := Byte(C.State[I]);
  end;
end;

function HexOf(const Digest: array of Byte): String;
const HexD: array[0..15] of Char = '0123456789abcdef';
var I: Integer;
begin
  Result := '';
  for I := 0 to High(Digest) do
    Result := Result + HexD[Digest[I] shr 4] + HexD[Digest[I] and 15];
end;

function Sha256HexOf(const Data: RawByteString): String;
var
  C: TSha256;
  D: array[0..31] of Byte;
begin
  Sha256_Init(C);
  if Length(Data) > 0 then Sha256_Update(C, Data);
  Sha256_Final(C, D);
  Result := HexOf(D);
end;

function Sha256HexOfFile(const Path: String): String;
var
  C: TSha256;
  D: array[0..31] of Byte;
  FS: TFileStream;
  Buf: array[0..32767] of Byte;
  N: Integer;
  Chunk: RawByteString;
begin
  Sha256_Init(C);
  FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    repeat
      N := FS.Read(Buf, SizeOf(Buf));
      if N > 0 then
      begin
        SetString(Chunk, PAnsiChar(@Buf[0]), N);
        Sha256_Update(C, Chunk);
      end;
    until N = 0;
  finally
    FS.Free;
  end;
  Sha256_Final(C, D);
  Result := HexOf(D);
end;

{ ---------------- base64 ---------------- }

const
  B64Chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function B64Encode(const Data: RawByteString): String;
var
  I, J, N: Integer;
  B0,B1,B2, Triple: Integer;
begin
  Result := '';
  I := 1;
  while I <= Length(Data) do
  begin
    N := Length(Data) - I + 1;
    if N > 3 then N := 3;
    B0 := Ord(Data[I]);
    B1 := 0; B2 := 0;
    if N >= 2 then B1 := Ord(Data[I+1]);
    if N >= 3 then B2 := Ord(Data[I+2]);
    Triple := (B0 shl 16) or (B1 shl 8) or B2;
    Result := Result + B64Chars[(Triple shr 18 and 63) + 1];
    Result := Result + B64Chars[(Triple shr 12 and 63) + 1];
    if N >= 2 then Result := Result + B64Chars[(Triple shr 6 and 63) + 1] else Result := Result + '=';
    if N >= 3 then Result := Result + B64Chars[(Triple and 63) + 1] else Result := Result + '=';
    Inc(I, 3);
    J := 0;
  end;
end;

function B64Val(C: Char): Integer;
begin
  case C of
    'A'..'Z': Result := Ord(C) - Ord('A');
    'a'..'z': Result := Ord(C) - Ord('a') + 26;
    '0'..'9': Result := Ord(C) - Ord('0') + 52;
    '+': Result := 62;
    '/': Result := 63;
  else
    Result := -1;
  end;
end;

function B64Decode(const S: String): RawByteString;
var
  Acc: Integer;
  AccBits: Integer;
  I, V: Integer;
begin
  Result := '';
  Acc := 0;
  AccBits := 0;
  for I := 1 to Length(S) do
  begin
    V := B64Val(S[I]);
    if V < 0 then Continue; // whitespace / padding
    Acc := (Acc shl 6) or V;
    Inc(AccBits, 6);
    if AccBits >= 8 then
    begin
      Dec(AccBits, 8);
      Result := Result + Char(Byte((Acc shr AccBits) and $FF));
    end;
  end;
end;

function B64EncodeFileChunk(const Bytes: array of Byte): String;
var
  Raw: RawByteString;
begin
  SetString(Raw, PAnsiChar(@Bytes[0]), Length(Bytes));
  Result := B64Encode(Raw);
end;

function IsValidUtf8(const Data: RawByteString): Boolean;
var
  I, Need, J: Integer;
  B, B2: Byte;
  Cp: Cardinal;
  OkSeq: Boolean;
begin
  Result := True;
  I := 1;
  while I <= Length(Data) do
  begin
    B := Ord(Data[I]);
    if B < $80 then
    begin
      Inc(I);
      Continue;
    end;
    Need := 0;
    Cp := 0;
    if (B >= $C2) and (B <= $DF) then
    begin
      Need := 1;
      Cp := B and $1F;
    end
    else if (B >= $E0) and (B <= $EF) then
    begin
      Need := 2;
      Cp := B and $0F;
    end
    else if (B >= $F0) and (B <= $F4) then
    begin
      Need := 3;
      Cp := B and $07;
    end;
    OkSeq := Need > 0;
    if OkSeq then
    begin
      if I + Need > Length(Data) then
        OkSeq := False
      else
        for J := 1 to Need do
        begin
          B2 := Ord(Data[I + J]);
          if (B2 < $80) or (B2 > $BF) then
          begin
            OkSeq := False;
            Break;
          end;
          Cp := (Cp shl 6) or (B2 and $3F);
        end;
    end;
    if OkSeq then
    begin
      if (Need = 2) and (Cp < $800) then OkSeq := False
      else if (Need = 2) and (Cp >= $D800) and (Cp <= $DFFF) then OkSeq := False
      else if (Need = 3) and (Cp < $10000) then OkSeq := False
      else if Cp > $10FFFF then OkSeq := False;
    end;
    if not OkSeq then Exit(False);
    Inc(I, Need + 1);
  end;
end;

function JsonEscapeUtf8(const S: RawByteString): RawByteString;
var
  U: RawByteString;
  Ms: TMemoryStream;
  I: Integer;
  B: Byte;
  Hex: String;
begin
  // Input may be CP_ACP (fresh fpjson extraction) or UTF-8 (after Clone);
  // convert only when it is not already valid UTF-8.
  if IsValidUtf8(S) then
    U := S
  else
    U := RawByteString(UTF8Encode(AcpToWide(S)));

  Ms := TMemoryStream.Create;
  try
    for I := 1 to Length(U) do
    begin
      B := Ord(U[I]);
      case B of
        34: Ms.Write('\"', 2);
        92: Ms.Write('\\\\', 2);
        8: Ms.Write('\b', 2);
        9: Ms.Write('\t', 2);
        10: Ms.Write('\n', 2);
        12: Ms.Write('\f', 2);
        13: Ms.Write('\r', 2);
      else
        if B < $20 then
        begin
          Hex := Format('\u%.4x', [B]);
          Ms.Write(Hex[1], Length(Hex));
        end
        else
          Ms.Write(U[I], 1);
      end;
    end;
    Ms.Position := 0;
    SetLength(Result, Ms.Size);
    if Ms.Size > 0 then Ms.Read(Result[1], Ms.Size);
  finally
    Ms.Free;
  end;
end;

function IfThenB(B: Boolean): String;
begin
  if B then Result := 'true' else Result := 'false';
end;

function JsonSerialize(Data: TJSONData): UTF8String;
var
  Buf: RawByteString;

  procedure Ser(D: TJSONData);
  var
    O2: TJSONObject;
    A2: TJSONArray;
    J: Integer;
    K: String;
  begin
    if D = nil then
    begin
      Buf := Buf + 'null';
      Exit;
    end;
    case D.JSONType of
      jtString:
        Buf := Buf + '"' + JsonEscapeUtf8(RawByteString(UTF8Encode(TJSONString(D).Value))) + '"';
      jtNumber:
        Buf := Buf + RawByteString(D.AsString);
      jtBoolean:
        Buf := Buf + RawByteString(IfThenB(D.AsBoolean));
      jtNull:
        Buf := Buf + 'null';
      jtArray:
      begin
        A2 := TJSONArray(D);
        Buf := Buf + '[';
        for J := 0 to A2.Count - 1 do
        begin
          if J > 0 then Buf := Buf + ',';
          Ser(A2[J]);
        end;
        Buf := Buf + ']';
      end;
      jtObject:
      begin
        O2 := TJSONObject(D);
        Buf := Buf + '{';
        for J := 0 to O2.Count - 1 do
        begin
          if J > 0 then Buf := Buf + ',';
          K := O2.Names[J];
          Buf := Buf + '"' + JsonEscapeUtf8(RawByteString(K)) + '":';
          Ser(O2.Elements[K]);
        end;
        Buf := Buf + '}';
      end;
    else
      Buf := Buf + 'null';
    end;
  end;

begin
  Buf := '';
  Ser(Data);
  Result := UTF8String(Buf);
end;

function HexVal(C: Byte): Integer;
begin
  case C of
    48..57: Result := C - 48;
    65..70: Result := C - 55;
    97..102: Result := C - 87;
  else
    Result := -1;
  end;
end;

procedure AppendUtf8(var Out: RawByteString; Cp: Cardinal);
begin
  if Cp < $80 then
    Out := Out + Char(Cp)
  else if Cp < $800 then
  begin
    Out := Out + Char($C0 or (Cp shr 6));
    Out := Out + Char($80 or (Cp and $3F));
  end
  else if Cp < $10000 then
  begin
    Out := Out + Char($E0 or (Cp shr 12));
    Out := Out + Char($80 or ((Cp shr 6) and $3F));
    Out := Out + Char($80 or (Cp and $3F));
  end
  else
  begin
    Out := Out + Char($F0 or (Cp shr 18));
    Out := Out + Char($80 or ((Cp shr 12) and $3F));
    Out := Out + Char($80 or ((Cp shr 6) and $3F));
    Out := Out + Char($80 or (Cp and $3F));
  end;
end;

function JsonDecodeUnicodeEscapes(const Data: RawByteString): RawByteString;
var
  I, Cp, Hi, Lo, D: Integer;
  B: Byte;
begin
  Result := '';
  I := 1;
  while I <= Length(Data) do
  begin
    B := Ord(Data[I]);
    if (B = 92) and (I + 5 <= Length(Data)) and (Data[I + 1] = 'u') then
    begin
      Cp := 0;
      D := 0;
      while D < 4 do
      begin
        Inc(D);
        Hi := HexVal(Ord(Data[I + 1 + D]));
        if Hi < 0 then
        begin
          Cp := -1;
          Break;
        end;
        Cp := (Cp shl 4) or Hi;
      end;
      if Cp >= 0 then
      begin
        Inc(I, 6);
        if (Cp >= $D800) and (Cp <= $DBFF) and (I + 5 <= Length(Data)) and
           (Data[I] = Char(92)) and (Data[I + 1] = 'u') then
        begin
          Lo := 0;
          D := 0;
          while D < 4 do
          begin
            Inc(D);
            Hi := HexVal(Ord(Data[I + 1 + D]));
            if Hi < 0 then
            begin
              Lo := -1;
              Break;
            end;
            Lo := (Lo shl 4) or Hi;
          end;
          if (Lo >= $DC00) and (Lo <= $DFFF) then
          begin
            Cp := $10000 + ((Cp - $D800) shl 10) + (Lo - $DC00);
            Inc(I, 6);
          end;
        end;
        AppendUtf8(Result, Cardinal(Cp));
        Continue;
      end;
    end;
    if (B = 92) and (I < Length(Data)) then
    begin
      Result := Result + Data[I] + Data[I + 1];
      Inc(I, 2);
      Continue;
    end;
    Result := Result + Data[I];
    Inc(I);
  end;
end;

function ParseJSONText(const Data: RawByteString): TJSONData;
begin
  // External JSON (hub, CDP, Java helper) may carry \uXXXX escapes for
  // non-ASCII; the win64 fpjson parser turns those into '?' lossily, so
  // decode them to UTF-8 bytes first (the parser then reads them as
  // Latin-1 chars, which ToAcpInternal/JS_Str normalize back to CP_ACP).
  Result := GetJSON(String(JsonDecodeUnicodeEscapes(Data)));
end;

function WideToAcp(const WS: WideString): String;
var
  Need: Integer;
begin
  Result := '';
  if WS = '' then Exit;
  { Explicit 1252, not CP_ACP (0): on machines with the UTF-8 system
    codepage enabled, CP_ACP is 65001 and the internal CP1252 contract
    of this codebase (JsonSerialize, TJSONString creation from Ansi)
    breaks into mojibake. }
  Need := WideCharToMultiByte(1252, 0, PWideChar(WS), Length(WS), nil, 0, nil, nil);
  if Need <= 0 then Exit;
  SetLength(Result, Need);
  WideCharToMultiByte(1252, 0, PWideChar(WS), Length(WS), PAnsiChar(Result), Need, nil, nil);
end;

function AcpToWide(const S: RawByteString): WideString;
var
  Need: Integer;
begin
  Result := '';
  if S = '' then Exit;
  Need := MultiByteToWideChar(1252, 0, PAnsiChar(S), Length(S), nil, 0);
  if Need <= 0 then Exit;
  SetLength(Result, Need);
  MultiByteToWideChar(1252, 0, PAnsiChar(S), Length(S), PWideChar(Result), Need);
end;

function UnixMsFromFileTime(const Path: String): Int64;
var
  H: THandle;
  FT: FILETIME;
  IT: Int64 absolute FT;
begin
  Result := 0;
  H := CreateFile(PChar(Path), GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if H = INVALID_HANDLE_VALUE then Exit;
  try
    if GetFileTime(H, nil, nil, @FT) then
    begin
      IT := Int64(FT.dwLowDateTime) or (Int64(FT.dwHighDateTime) shl 32);
      Result := (IT div 10000) - 11644473600000;
    end;
  finally
    CloseHandle(H);
  end;
end;

end.
