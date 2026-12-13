{$mode objfpc}{$H+}
{ Minimal RFC 6455 WebSocket client over Winsock (plain ws:// only).
  Used for the hub link and for CDP: masked client frames, fragmented
  message reassembly, ping->pong, close code/reason capture.
  Resolution uses gethostbyname (IPv4), which is all the hub/CDP need. }
unit uWs;

interface

uses
  SysUtils, Classes, WinSock2;

type
  TWsClient = class
  private
    FSocket: TSocket;
    FBuffer: RawByteString;
    FBufPos: Integer;
    FSendLock: TRTLCriticalSection;
    FOpen: Boolean;
    FCloseCode: Integer;
    FCloseReason: String;
    FLastError: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Connect(const Url: String);
    procedure Close;
    function IsOpen: Boolean;
    function CloseCode: Integer;
    function CloseReason: String;
    function IfThenB(B: Boolean): String;
    function LastErrorCode: Integer;
    procedure SendText(const S: RawByteString);
    function ReceiveMessage(out Msg: String): Boolean;
    procedure SendRaw(const Data: RawByteString);
  end;

function WsParseUrl(const Url: String; out Host: String; out Port: Integer;
  out Path: String): Boolean;
function NormalizeAgentUrl(const Raw: String): String;
{ One-shot plain HTTP GET (CDP /json/version probe). Body returned. }
function HttpGet(const Host: String; Port: Integer; const Path: String;
  TimeoutMs: Integer; out Status: Integer): String;
function Utf8Sanitize(const Data: RawByteString): RawByteString;

implementation

uses
  Windows, uJx, uLog;

var
  WSAOk: Boolean = False;

procedure EnsureWSA;
var W: WSAData;
begin
  if WSAOk then Exit;
  if WSAStartup($0202, W) = 0 then WSAOk := True;
end;

function PtrToRaw(P: Pointer; N: Integer): RawByteString;
begin
  SetString(Result, PAnsiChar(P), N);
end;

function RandomMask: LongWord;
begin
  Result := LongWord(GetTickCount64) xor (LongWord(GetCurrentProcessId) shl 13);
end;

function WsParseUrl(const Url: String; out Host: String; out Port: Integer;
  out Path: String): Boolean;
var
  Rest, HostPort: String;
  P: Integer;
begin
  Host := ''; Port := 80; Path := '/';
  Result := False;
  Rest := Url;
  if Copy(Rest, 1, 5) = 'ws://' then
    Rest := Copy(Rest, 6, MaxInt)
  else if Copy(Rest, 1, 6) = 'wss://' then
    Rest := Copy(Rest, 7, MaxInt)
  else
    Exit;
  P := Pos('/', Rest);
  if P > 0 then
  begin
    HostPort := Copy(Rest, 1, P - 1);
    Path := Copy(Rest, P, MaxInt);
  end
  else
    HostPort := Rest;
  P := Pos(':', HostPort);
  if P > 0 then
  begin
    Host := Copy(HostPort, 1, P - 1);
    Port := StrToIntDef(Copy(HostPort, P + 1, MaxInt), 80);
  end
  else
    Host := HostPort;
  Result := Host <> '';
end;

function NormalizeAgentUrl(const Raw: String): String;
var
  Host: String;
  Port: Integer;
  Path_: String;
  Scheme: String;
begin
  Result := Raw;
  if Copy(Raw, 1, 6) = 'wss://' then Scheme := 'wss://'
  else if Copy(Raw, 1, 5) = 'ws://' then Scheme := 'ws://'
  else Exit;
  if WsParseUrl(Raw, Host, Port, Path_) then
  begin
    if (Path_ = '') or (Path_ = '/') then
      Result := Scheme + Host + ':' + IntToStr(Port) + '/agent';
  end;
end;

constructor TWsClient.Create;
begin
  inherited Create;
  EnsureWSA;
  FSocket := INVALID_SOCKET;
  FBuffer := '';
  FBufPos := 1;
  InitializeCriticalSection(FSendLock);
  FOpen := False;
  FCloseCode := 0;
end;

destructor TWsClient.Destroy;
begin
  Close;
  DeleteCriticalSection(FSendLock);
  inherited Destroy;
end;

function TWsClient.IsOpen: Boolean;
begin
  Result := FOpen;
end;

function TWsClient.CloseCode: Integer;
begin
  Result := FCloseCode;
end;

function TWsClient.CloseReason: String;
begin
  Result := FCloseReason;
end;

function TWsClient.IfThenB(B: Boolean): String;
begin
  if B then Result := 'true' else Result := 'false';
end;

function TWsClient.LastErrorCode: Integer;
begin
  Result := FLastError;
end;

procedure TWsClient.Close;
begin
  if FSocket <> INVALID_SOCKET then
  begin
    try Shutdown(FSocket, SD_BOTH); except end;
    try closesocket(FSocket); except end;
    FSocket := INVALID_SOCKET;
  end;
  FOpen := False;
end;

function FillBuffer(Self_: TWsClient): Integer;
var
  Chunk: array[0..65535] of Byte;
  N: Integer;
begin
  N := recv(Self_.FSocket, Chunk, SizeOf(Chunk), 0);
  if N <= 0 then
  begin
    Self_.FLastError := WSAGetLastError;
    Exit(0);
  end;
  if Self_.FBufPos > 1 then
  begin
    Self_.FBuffer := Copy(Self_.FBuffer, Self_.FBufPos, MaxInt);
    Self_.FBufPos := 1;
  end;
  Self_.FBuffer := Self_.FBuffer + PtrToRaw(@Chunk[0], N);
  Result := N;
end;

procedure TWsClient.SendRaw(const Data: RawByteString);
var Sent, N: Integer;
begin
  Sent := 0;
  while Sent < Length(Data) do
  begin
    N := send(FSocket, Data[Sent + 1], Length(Data) - Sent, 0);
    if N <= 0 then raise Exception.Create('socket send failed');
    Inc(Sent, N);
  end;
end;

function ResolveIPv4(const Host: String; Port: Integer;
  out Addr: TSockAddrIn): Boolean;
var HE: PHostEnt;
begin
  EnsureWSA;
  HE := gethostbyname(PChar(Host));
  if HE = nil then Exit(False);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Port);
  Addr.sin_addr.S_addr := PInAddr(HE^.h_addr_list^)^.S_addr;
  Result := True;
end;

procedure TWsClient.Connect(const Url: String);
var
  Host: String;
  Port: Integer;
  Path_: String;
  Addr: TSockAddrIn;
  KeyBytes: RawByteString;
  KeyB64: String;
  Req: String;
  Resp: RawByteString;
  Code: Integer;
  I, N: Integer;
begin
  Close;
  FCloseCode := 0;
  FCloseReason := '';
  FBuffer := '';
  FBufPos := 1;
  if Copy(LowerCase(Url), 1, 6) = 'wss://' then
    raise Exception.Create('wss:// is not supported by the Pascal agent build (use ws://)');
  if not WsParseUrl(Url, Host, Port, Path_) then
    raise Exception.Create('invalid websocket url: ' + Url);
  if not ResolveIPv4(Host, Port, Addr) then
    raise Exception.Create('cannot resolve host: ' + Host);
  FSocket := socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if FSocket = INVALID_SOCKET then
    raise Exception.Create('cannot create socket');
  if WinSock2.connect(FSocket, Addr, SizeOf(Addr)) <> 0 then
  begin
    closesocket(FSocket);
    FSocket := INVALID_SOCKET;
    raise Exception.Create('cannot connect to ' + Host + ':' + IntToStr(Port));
  end;

  SetString(KeyBytes, PAnsiChar('0123456789abcdef'), 16);
  for I := 1 to 16 do KeyBytes[I] := Char(Random(256));
  KeyB64 := B64Encode(KeyBytes);
  Req := 'GET ' + Path_ + ' HTTP/1.1'#13#10 +
         'Host: ' + Host + ':' + IntToStr(Port) + #13#10 +
         'Upgrade: websocket'#13#10 +
         'Connection: Upgrade'#13#10 +
         'Sec-WebSocket-Key: ' + KeyB64 + #13#10 +
         'Sec-WebSocket-Version: 13'#13#10#13#10;
  SendRaw(RawByteString(Req));
  while Pos(#13#10#13#10, FBuffer) = 0 do
  begin
    N := FillBuffer(Self);
    if N <= 0 then raise Exception.Create('websocket handshake closed');
    if Length(FBuffer) > 65536 then raise Exception.Create('websocket handshake too large');
  end;
  Resp := Copy(FBuffer, 1, Pos(#13#10#13#10, FBuffer) + 3);
  Code := StrToIntDef(Copy(Resp, 10, 3), 0);
  if Code <> 101 then
  begin
    Close;
    raise Exception.Create('websocket handshake rejected (HTTP ' + IntToStr(Code) + ')');
  end;
  I := Pos(#13#10#13#10, FBuffer);
  FBuffer := Copy(FBuffer, I + 4, MaxInt);
  FBufPos := 1;
  FOpen := True;
end;

function Utf8Sanitize(const Data: RawByteString): RawByteString;
var
  I, Need, J: Integer;
  B, B2: Byte;
  Cp: Cardinal;
  OkSeq: Boolean;
begin
  Result := '';
  I := 1;
  while I <= Length(Data) do
  begin
    B := Ord(Data[I]);
    if B < $80 then
    begin
      Result := Result + Data[I];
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
    if OkSeq then
    begin
      Result := Result + Copy(Data, I, Need + 1);
      Inc(I, Need + 1);
    end
    else
    begin
      Result := Result + #$EF#$BF#$BD;
      Inc(I);
    end;
  end;
end;

procedure TWsClient.SendText(const S: RawByteString);
var
  Payload: RawByteString;
  Frame: RawByteString;
  Mask: LongWord;
  MaskBytes: array[0..3] of Byte;
  I: Integer;
  Len: Cardinal;
  PP: Integer;
  HX: String;
  II: Integer;
  HX2: String;
  II2: Integer;
begin
  if not FOpen then raise Exception.Create('websocket not open');
  Payload := Utf8Sanitize(S);

  Len := Length(Payload);
  Mask := RandomMask;
  MaskBytes[0] := Byte(Mask shr 24);
  MaskBytes[1] := Byte(Mask shr 16);
  MaskBytes[2] := Byte(Mask shr 8);
  MaskBytes[3] := Byte(Mask);
  Frame := Char($81);
  if Len < 126 then
    Frame := Frame + Char($80 or Len)
  else if Len <= 65535 then
    Frame := Frame + Char($80 or 126) + Char((Len shr 8) and $FF) + Char(Len and $FF)
  else
    Frame := Frame + Char($80 or 127) +
      Char(Byte((Int64(Len) shr 56) and $FF)) + Char(Byte((Int64(Len) shr 48) and $FF)) +
      Char(Byte((Int64(Len) shr 40) and $FF)) + Char(Byte((Int64(Len) shr 32) and $FF)) +
      Char(Byte((Len shr 24) and $FF)) + Char(Byte((Len shr 16) and $FF)) +
      Char(Byte((Len shr 8) and $FF)) + Char(Len and $FF);
  Frame := Frame + PtrToRaw(@MaskBytes[0], 4);
  for I := 1 to Len do
    Payload[I] := Char(Ord(Payload[I]) xor MaskBytes[(I - 1) mod 4]);
  Frame := Frame + Payload;
  EnterCriticalSection(FSendLock);
  try
    SendRaw(Frame);
  finally
    LeaveCriticalSection(FSendLock);
  end;
end;

function ReadExact(Self_: TWsClient; Count: Integer; out Data: RawByteString): Boolean;
begin
  Data := '';
  while Length(Self_.FBuffer) - Self_.FBufPos + 1 < Count do
  begin
    if FillBuffer(Self_) <= 0 then Exit(False);
  end;
  Data := Copy(Self_.FBuffer, Self_.FBufPos, Count);
  Inc(Self_.FBufPos, Count);
  if Self_.FBufPos > Length(Self_.FBuffer) then
  begin
    Self_.FBuffer := '';
    Self_.FBufPos := 1;
  end;
  Result := True;
end;

procedure SendPong(Self_: TWsClient; const Payload: RawByteString);
var
  Frame: RawByteString;
  Mask: array[0..3] of Byte;
  M: LongWord;
  I: Integer;
  P: RawByteString;
begin
  M := RandomMask;
  Mask[0] := Byte(M shr 24); Mask[1] := Byte(M shr 16);
  Mask[2] := Byte(M shr 8); Mask[3] := Byte(M);
  P := Payload;
  for I := 1 to Length(P) do P[I] := Char(Ord(P[I]) xor Mask[(I - 1) mod 4]);
  Frame := Char($8A) + Char($80 or Length(P)) + PtrToRaw(@Mask[0], 4) + P;
  EnterCriticalSection(Self_.FSendLock);
  try
    try Self_.SendRaw(Frame); except end;
  finally
    LeaveCriticalSection(Self_.FSendLock);
  end;
end;

function TWsClient.ReceiveMessage(out Msg: String): Boolean;
var
  Hdr: RawByteString;
  B1, B2: Byte;
  Fin: Boolean;
  Opcode: Integer;
  Len: Int64;
  Ext: RawByteString;
  I: Integer;
  Payload: RawByteString;
  Assembled: RawByteString;
  Masked: Boolean;
  MaskBytes: array[0..3] of Byte;
  Mk: RawByteString;
begin
  Msg := '';
  Assembled := '';
  repeat
    if not ReadExact(Self, 2, Hdr) then Exit(False);
    B1 := Ord(Hdr[1]);
    B2 := Ord(Hdr[2]);
    Fin := (B1 and $80) <> 0;
    Opcode := B1 and $0F;
    Masked := (B2 and $80) <> 0;
    Len := B2 and $7F;
    if Len = 126 then
    begin
      if not ReadExact(Self, 2, Ext) then Exit(False);
      Len := (Ord(Ext[1]) shl 8) or Ord(Ext[2]);
    end
    else if Len = 127 then
    begin
      if not ReadExact(Self, 8, Ext) then Exit(False);
      Len := 0;
      for I := 1 to 8 do Len := (Len shl 8) or Ord(Ext[I]);
    end;
    if Masked then
    begin
      if not ReadExact(Self, 4, Mk) then Exit(False);
      for I := 0 to 3 do MaskBytes[I] := Ord(Mk[I + 1]);
    end;
    if Len > 64 * 1024 * 1024 then
    begin
      Exit(False);
    end;
    Payload := '';
    if Len > 0 then
    begin
      if not ReadExact(Self, Integer(Len), Payload) then Exit(False);
      if Masked then
        for I := 1 to Length(Payload) do
          Payload[I] := Char(Ord(Payload[I]) xor MaskBytes[(I - 1) mod 4]);
    end;
    case Opcode of
      0, 1, 2: Assembled := Assembled + Payload;
      9: begin SendPong(Self, Payload); Assembled := ''; end;
      10: ;
      8:
      begin
        if Length(Payload) >= 2 then
        begin
          FCloseCode := (Ord(Payload[1]) shl 8) or Ord(Payload[2]);
          FCloseReason := Copy(Payload, 3, MaxInt);
        end;
        FOpen := False;
        Exit(False);
      end;
    end;
  until Fin;
  Msg := String(Assembled);
  Result := True;
end;

function TcpConnect(const Host: String; Port: Integer;
  TimeoutMs: Integer): TSocket;
var
  Addr: TSockAddrIn;
  S: TSocket;
  Flags: LongWord;
  FD: TFDSet;
  TV: timeval;
begin
  Result := INVALID_SOCKET;
  if not ResolveIPv4(Host, Port, Addr) then Exit;
  S := socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if S = INVALID_SOCKET then Exit;
  Flags := 1;
  ioctlsocket(S, FIONBIO, Flags);
  if WinSock2.connect(S, Addr, SizeOf(Addr)) = 0 then
  begin
    Flags := 0;
    ioctlsocket(S, FIONBIO, Flags);
    Result := S;
    Exit;
  end;
  FillChar(FD, SizeOf(FD), 0);
  FD.fd_count := 1;
  FD.fd_array[0] := S;
  FillChar(TV, SizeOf(TV), 0);
  TV.tv_sec := TimeoutMs div 1000;
  TV.tv_usec := (TimeoutMs mod 1000) * 1000;
  if WinSock2.select(0, nil, @FD, nil, @TV) > 0 then
  begin
    Flags := 0;
    ioctlsocket(S, FIONBIO, Flags);
    Result := S;
    Exit;
  end;
  closesocket(S);
end;

function ContentLengthOf(const Head: String): Integer;
var
  Lines: TStringList;
  I, P: Integer;
  L: String;
begin
  Result := -1;
  Lines := TStringList.Create;
  try
    Lines.Text := Head;
    for I := 0 to Lines.Count - 1 do
    begin
      L := Lines[I];
      if Copy(LowerCase(L), 1, 15) = 'content-length:' then
      begin
        P := Pos(':', L);
        if P > 0 then Exit(StrToIntDef(Trim(Copy(L, P + 1, MaxInt)), -1));
      end;
    end;
  finally
    Lines.Free;
  end;
end;

function HttpGet(const Host: String; Port: Integer; const Path: String;
  TimeoutMs: Integer; out Status: Integer): String;
var
  S: TSocket;
  Req: RawByteString;
  Resp: RawByteString;
  Buf: array[0..16383] of Byte;
  N, Sent, BodyPos, CL: Integer;
  Head: String;
begin
  Status := 0;
  Result := '';
  S := TcpConnect(Host, Port, TimeoutMs);
  if S = INVALID_SOCKET then Exit;
  try
    Req := RawByteString('GET ' + Path + ' HTTP/1.1'#13#10 +
           'Host: ' + Host + ':' + IntToStr(Port) + #13#10 +
           'Connection: close'#13#10#13#10);
    Sent := 0;
    while Sent < Length(Req) do
    begin
      N := send(S, Req[Sent + 1], Length(Req) - Sent, 0);
      if N <= 0 then Exit;
      Inc(Sent, N);
    end;
    { Bound every recv: some servers (Chrome's DevTools listener answers
      /json/version with 404 and keeps the socket open) never close after
      the response, so recv-until-close would hang forever. }
    setsockopt(S, SOL_SOCKET, SO_RCVTIMEO, PChar(@TimeoutMs), SizeOf(TimeoutMs));
    Resp := '';
    repeat
      N := recv(S, Buf, SizeOf(Buf), 0);
      if N > 0 then Resp := Resp + PtrToRaw(@Buf[0], N);
      if N > 0 then
      begin
        BodyPos := Pos(#13#10#13#10, Resp);
        if BodyPos > 0 then
        begin
          Head := Copy(Resp, 1, BodyPos - 1);
          CL := ContentLengthOf(Head);
          if (CL >= 0) and (Length(Resp) - (BodyPos + 3) >= CL) then Break;
        end;
      end;
    until N <= 0;
  finally
    closesocket(S);
  end;
  BodyPos := Pos(#13#10#13#10, Resp);
  if BodyPos = 0 then Exit;
  Head := Copy(Resp, 1, BodyPos - 1);
  Status := StrToIntDef(Copy(Head, 10, 3), 0);
  Result := String(Copy(Resp, BodyPos + 4, MaxInt));
end;

end.
