unit uLibX;

{-------------------------------------------------------------------------------
  Unit: uLibX
  Author: Calogiuri Enzo Antonio (ecalogiuri@gmail.com)
  Date: 2025-31-12
  License: GNU General Public License (GPL)

  Description: Adaptive context-based compression library using Golomb-Rice
  coding and MTF (Move-To-Front) statistical modeling.
-------------------------------------------------------------------------------}

{$mode ObjFPC}{$H+}
{$inline on}
{$optimization LEVEL3}
{$optimization REGVAR}
{$optimization PEEPHOLE}

interface

uses
  Classes, SysUtils;

const
  { Identification constant for the file format (X_MAGIC) }
  X_MAGIC                     = $5842494C;

type
  { Callback type for progress tracking during compression/decompression }
  TProgressCallback = procedure(Current, Total: PtrUint) of object;

  { File header structure containing the magic number and original file size }
  TXHeader = record
    Magic                     : UInt32;
    OriginalSize              : UInt64;
  end;

{ Initializes the compression tables and statistical models }
procedure InitX;

{ Compresses data and adds the TXHeader at the beginning }
function CompressWithHeader(InPtr: Pointer; InSize: PtrUint; OutPtr: Pointer; OnProgress: TProgressCallback = nil): Pointer;
{ Decompresses data by reading the TXHeader and verifying the magic number }
function DecompressWithHeader(InPtr: Pointer; InSize: PtrUint; OutPtr: Pointer; OnProgress: TProgressCallback = nil): Pointer;

implementation

const
  RESET_INTERVAL              = 256; // Interval to recalculate the optimal K parameter
  BIO_MODE_READ               = 0;   // Bit IO mode for reading
  BIO_MODE_WRITE              = 1;   // Bit IO mode for writing

type
  PUInt32                     = ^UInt32;

  { Context structure for MTF (Move-To-Front) and frequency tracking }
  TContext = record
    Freq                      : array [0..255] of PtrUint; // Frequency of each byte
    Sorted                    : array [0..255] of Byte;    // Bytes sorted by frequency
    Order                     : array [0..255] of Byte;    // Position of a byte in the sorted list
  end;

  { Bit-oriented I/O structure to handle bitstream operations }
  TBio = record
    Ptr                       : PUInt32;  // Current 32-bit word pointer
    EndPtr                    : Pointer;  // Limit of the buffer
    B                         : UInt32;   // Bit buffer (accumulator)
    C                         : PtrUInt;  // Bit counter/position
  end;

var
  Table                       : array [0..255] of TContext; // Context-based statistical model
  OptK                        : PtrUInt;                    // Adaptive Golomb-Rice parameter K
  SymbolSum, SymbolCount      : PtrUInt;                    // Counters for adaptive modeling

{ Initializes the Bit I/O structure }
procedure BioOpen(var Bio: TBio; Ptr: Pointer; EndP: Pointer; Mode: Byte); inline;
begin
  Bio.Ptr := PUint32(Ptr);
  Bio.EndPtr := EndP;

  if EndP <> nil then
    Dec(Bio.EndPtr, 3); // Safety margin to avoid overflow during 32-bit reads

  Bio.B := 0;
  Bio.C := (1 - (Mode and 1)) shl 5; // Initialize counter based on mode (Read: 32, Write: 0)
end;

{ Writes the current bit buffer to memory }
procedure BioFlushBuffer(var Bio: TBio); inline;
begin
  Bio.Ptr^ := Bio.B;
  Inc(Bio.Ptr);
  Bio.B := 0;
  Bio.C := 0;
end;

{ Fills the bit buffer from memory }
procedure BioReloadBuffer(var Bio: TBio); inline;
begin
  if Pointer(Bio.Ptr) < Bio.EndPtr then
  begin
    Bio.B := Bio.Ptr^;
    Inc(Bio.Ptr);
  end
  else
    Bio.B := $80000000; // End of stream marker

  Bio.C := 0;
end;

{ Writes N bits to the bitstream }
procedure BioWriteBits(var Bio: TBio; B: UInt32; N: PtrUint);
var M : PtrUint;
begin
  M := 32 - Bio.C;

  if N <= M then
  begin
    if N < 32 then
      B := B and ((UInt32(1) shl N) - 1);

    Bio.B := Bio.B or (B shl Bio.C);
    Bio.C := Bio.C + N;

    if Bio.C = 32 then
      BioFlushBuffer(Bio);
  end
  else
  begin
    Bio.B := Bio.B or (B shl Bio.C);
    BioFlushBuffer(Bio);

    N := N - M;
    B := B shr M;

    if N < 32 then
      Bio.B := B and ((UInt32(1) shl N) - 1)
    else
      Bio.B := B;

    Bio.C := N;
  end;
end;

{ Reads N bits from the bitstream }
function BioReadBits(var Bio: TBio; N: PtrUint): UInt32;
var S, Rem : PtrUint;
    W : UInt32;
begin
  if Bio.C = 32 then
    BioReloadBuffer(Bio);

  S := 32 - Bio.C;

  if S >= N then
  begin
    if N < 32 then
      W := Bio.B and ((UInt32(1) shl N) - 1)
    else
      W := Bio.B;

    Bio.B := Bio.B shr N;
    Bio.C := Bio.C + N;
    exit(W);
  end;

  W := Bio.B;
  BioReloadBuffer(Bio);

  Rem := N - S;
  W := W or ((Bio.B and ((UInt32(1) shl Rem) - 1)) shl S);

  Bio.B := Bio.B shr Rem;
  Bio.C := Rem;
  Result := W;
end;

{ Writes an integer using Unary coding (part of Golomb coding) }
procedure BioWriteUnary(var Bio: TBio; N: UInt32);
begin
  while N > 32 do
  begin
    BioWriteBits(Bio, 0, 32);
    Dec(N, 32);
  end;

  BioWriteBits(Bio, 0, N);
  Bio.B := Bio.B or (UInt32(1) shl Bio.C);
  Inc(Bio.C);

  if Bio.C = 32 then
    BioFlushBuffer(Bio);
end;

{ Reads an integer encoded with Unary coding }
function BioReadUnary(var Bio: TBio): UInt32;
var S : PtrUInt;
begin
  Result := 0;

  if Bio.C = 32 then
    BioReloadBuffer(Bio);

  while Bio.B = 0 do
  begin
    Inc(Result, 32 - Bio.C);
    BioReloadBuffer(Bio);
  end;

  S := BsfDWord(Bio.B); // Bit Scan Forward: find the first bit set to 1
  Inc(Result, S);
  Inc(S);

  Bio.B := Bio.B shr S;
  Bio.C := Bio.C + S;
end;

{ Initializes/Resets the model: sets initial frequencies and MTF order }
procedure InitX;
var P, I : Integer;
begin
  OptK := 3;
  SymbolSum := 0;
  SymbolCount := 0;

  for P := 0 to 255 do
    for I := 0 to 255 do
    begin
      Table[P].Sorted[I] := I;
      Table[P].Freq[I] := 0;
      Table[P].Order[I] := I;
    end;
end;

{ Updates byte frequency and re-sorts the MTF list to keep frequent symbols at the front }
procedure IncrementFrequency(var Context: TContext; C: Byte);
var Ic, Id : Byte;
    FreqC : PtrUint;
    Idx : Integer;
begin
  Ic := Context.Order[C];
  Inc(Context.Freq[C]);
  FreqC := Context.Freq[C];

  if Ic = 0 then exit;

  Idx := Ic - 1;
  if FreqC <= Context.Freq[Context.Sorted[Idx]] then exit;

  // Move the symbol up in the sorted list based on its new frequency
  repeat
    Dec(Idx);
  until (Idx < 0) or (FreqC <= Context.Freq[Context.Sorted[Idx]]);

  Inc(Idx);
  Id := Context.Sorted[Idx];
  Context.Sorted[Ic] := Id;
  Context.Sorted[Idx] := C;
  Context.Order[C] := Idx;
  Context.Order[Id] := Ic;
end;

{ Dynamically updates the K parameter for Golomb-Rice coding based on local data entropy }
procedure UpdateModel(Delta: UInt32);
var Ratio : PtrUint;
begin
  Inc(SymbolSum, Delta);
  Inc(SymbolCount);

  if SymbolCount = RESET_INTERVAL then
  begin
    Ratio := SymbolSum shr 8;

    if Ratio > 0 then
      OptK := BsrDWord(Ratio) // Bit Scan Reverse: find the most significant bit
    else
      OptK := 0;

    SymbolCount := 0;
    SymbolSum := 0;
  end;
end;

{ Core compression function using context-based Golomb-Rice encoding }
function CompressX(InPtr: Pointer; InSize: PtrUint; OutPtr: Pointer;
                    OnProgress: TProgressCallback = nil): Pointer;
var Bio : TBio;
    PIn, EndPtr : PByte;
    C, D : Byte;
    Ctx : ^TContext;
    CurrentOptK : PtrUint;
begin
  PIn := PByte(InPtr);
  EndPtr := PIn + InSize;
  Ctx := @Table[0];

  BioOpen(Bio, OutPtr, nil, BIO_MODE_WRITE);

  while PIn < EndPtr do
  begin
    C := PIn^;
    D := Ctx^.Order[C]; // Get the rank of the byte in current context
    CurrentOptK := OptK;

    // Encode rank D using Golomb-Rice
    BioWriteUnary(Bio, D shr CurrentOptK);
    BioWriteBits(Bio, D, CurrentOptK);

    IncrementFrequency(Ctx^, C);
    UpdateModel(D);

    if (Assigned(OnProgress)) and ((PtrUint(PIn) and $3FFFF) = 0) then
      OnProgress(PIn - PByte(InPtr), InSize);

    Ctx := @Table[C]; // Switch context based on the current byte
    Inc(PIn);
  end;

  // Write EOF marker (value 256, which is outside the byte range)
  CurrentOptK := OptK;
  BioWriteUnary(Bio, 256 shr CurrentOptK);
  BioWriteBits(Bio, 256, CurrentOptK);

  if Bio.C > 0 then
    BioFlushBuffer(Bio);

  if Assigned(OnProgress) then
    OnProgress(InSize, InSize);

  Result := Bio.Ptr;
end;

{ Adds the header and starts compression }
function CompressWithHeader(InPtr: Pointer; InSize: PtrUint; OutPtr: Pointer; OnProgress: TProgressCallback = nil): Pointer;
var HeaderPtr : ^TXHeader;
begin
  HeaderPtr := OutPtr;
  HeaderPtr^.Magic := X_MAGIC;
  HeaderPtr^.OriginalSize := InSize;

  Result := CompressX(InPtr, InSize, OutPtr + SizeOf(TXHeader), OnProgress);
end;

{ Core decompression function }
function DecompressX(InPtr: Pointer; InSize: PtrUint; OutPtr: Pointer;
                      OnProgress: TProgressCallback = nil): Pointer;
var Bio : TBio;
    POut : PByte;
    D : UInt32;
    C : Byte;
    Ctx : ^TContext;
    CurrentProcessed, CurrentOptK : PtrUint;
begin
  POut := PByte(OutPtr);
  Ctx := @Table[0];

  BioOpen(Bio, InPtr, InPtr + InSize, BIO_MODE_READ);

  while True do
  begin
    CurrentOptK := OptK;

    // Decode rank D
    D := (BioReadUnary(Bio) shl CurrentOptK) or BioReadBits(Bio, CurrentOptK);

    if D >= 256 then // Check for EOF marker
      Break;

    C := Ctx^.Sorted[D]; // Translate rank back to byte
    POut^ := C;

    IncrementFrequency(Ctx^, C);
    UpdateModel(D);

    Ctx := @Table[C]; // Switch context
    Inc(POut);

    if (Assigned(OnProgress)) and ((PtrUint(POut) and $3FFFF) = 0) then
    begin
      CurrentProcessed := POut - PByte(OutPtr);
      OnProgress(CurrentProcessed, 0);
    end;
  end;

  if Assigned(OnProgress) then
    OnProgress(POut - PByte(OutPtr), POut - PByte(OutPtr));

  Result := POut;
end;

{ Verifies header and starts decompression }
function DecompressWithHeader(InPtr: Pointer; InSize: PtrUint; OutPtr: Pointer; OnProgress: TProgressCallback = nil): Pointer;
var HeaderPtr : ^TXHeader;
begin
  HeaderPtr := InPtr;

  if HeaderPtr^.Magic <> X_MAGIC then
    // Message translated to English
    raise Exception.Create('Invalid file format: Missing Magic Number.');

  Result := DecompressX(InPtr + SizeOf(TXHeader), InSize - SizeOf(TXHeader), OutPtr, OnProgress);
end;

end.
