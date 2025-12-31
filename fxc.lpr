program fxc;

{-------------------------------------------------------------------------------
  Program: fxc (FX Compressor)
  Author: Calogiuri Enzo Antonio (ecalogiuri@gmail.com)
  Date: 2025-31-12
  License: GNU General Public License (GPL)

  Description: Command-line utility for multi-layer adaptive compression.
-------------------------------------------------------------------------------}

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes, SysUtils, CustApp, uLibX;

type

  { TFXCompressor }

  TFXCompressor = class(TCustomApplication)
  private
    FMaxLayers  : Integer; // Maximum recursive compression attempts
    FForce      : Boolean; // Overwrite flag (placeholder for logic)
    FMode       : (mCompress, mDecompress); // Current operation mode

    { Visualizes a progress bar in the terminal }
    procedure ShowProgress(Current, Total: PtrUint);

    { Allocates memory and loads the file content into the first layer }
    procedure LoadLayer(Stream: TStream; var LayerData: PByte; var LayerSize: PtrUint);

    { Recursively compresses data as long as the size decreases, up to FMaxLayers }
    function MultiCompress(CurrentLayer: Integer; var Layers: array of Pointer;
                           var Sizes: array of PtrUint): Integer;

    { Recursively reverses the compression process across all stored layers }
    procedure MultiDecompress(CurrentLayer: Integer; var Layers: array of Pointer;
                              var Sizes: array of PtrUint);

  protected
    procedure DoRun; override;
  public
    constructor Create(TheOwner: TComponent); override;
    destructor Destroy; override;
    procedure WriteHelp; virtual;
  end;

{ TFXCompressor implementation }

procedure TFXCompressor.ShowProgress(Current, Total: PtrUint);
const
  BarWidth = 40;
var
  Percent, Filled, I : Integer;
begin
  if Total = 0 then Exit;

  Percent := (Current * 100) div Total;
  Filled := (Current * BarWidth) div Total;

  write(#13); // Carriage return to overwrite the line
  write('[');

  for I := 1 to BarWidth do
    if I <= Filled then
      write('=')
    else
      write(' ');

  write(Format('] %3d%%', [Percent]));
end;

procedure TFXCompressor.LoadLayer(Stream: TStream;
  var LayerData: PByte; var LayerSize: PtrUint);
begin
  LayerSize := Stream.Size;
  GetMem(LayerData, LayerSize);
  Stream.Position := 0;
  Stream.ReadBuffer(LayerData^, LayerSize);

  Writeln(StdErr, Format('Input size: %u bytes', [LayerSize]));
end;

function TFXCompressor.MultiCompress(CurrentLayer: Integer;
  var Layers: array of Pointer; var Sizes: array of PtrUint): Integer;
var
  NextLayer : Integer;
  OutBuffer : PByte;
  EndPtr    : Pointer;
begin
  NextLayer := CurrentLayer + 1;

  // Stop if layer limit reached (max 255)
  if (NextLayer > 255) or (NextLayer > FMaxLayers) then
    Exit(CurrentLayer);

  // Allocate buffer with safety margin
  GetMem(OutBuffer, Sizes[CurrentLayer] * 8 + 4096);
  Layers[NextLayer] := OutBuffer;

  InitX; // Reset the statistical model for the new layer

  // Compress using the library with header inclusion
  EndPtr := CompressWithHeader(Layers[CurrentLayer], Sizes[CurrentLayer], Layers[NextLayer], @ShowProgress);
  Sizes[NextLayer] := PByte(EndPtr) - PByte(Layers[NextLayer]);

  writeln(StdErr); // New line after progress bar

  // If compression was effective, try another layer, otherwise discard
  if (Sizes[NextLayer] < Sizes[CurrentLayer]) then
    Result := MultiCompress(NextLayer, Layers, Sizes)
  else
  begin
    FreeMem(Layers[NextLayer]);
    Layers[NextLayer] := nil;
    Result := CurrentLayer;
  end;
end;

procedure TFXCompressor.MultiDecompress(CurrentLayer: Integer;
  var Layers: array of Pointer; var Sizes: array of PtrUint);
var
  PrevLayer : Integer;
  EndPtr    : Pointer;
  HeaderPtr : ^TXHeader;
begin
  if CurrentLayer = 0 then Exit;

  PrevLayer := CurrentLayer - 1;
  HeaderPtr := Layers[CurrentLayer];

  // Validate Magic Number before attempting decompression
  if HeaderPtr^.Magic <> X_MAGIC then
    raise Exception.Create(Format('Layer %d: Invalid Magic Number.', [CurrentLayer]));

  // Allocate exact memory required based on header information
  GetMem(Layers[PrevLayer], PtrUint(HeaderPtr^.OriginalSize));

  InitX;

  try
    EndPtr := DecompressWithHeader(Layers[CurrentLayer], Sizes[CurrentLayer], Layers[PrevLayer], @ShowProgress);
    Sizes[PrevLayer] := PByte(EndPtr) - PByte(Layers[PrevLayer]);

    // Free the processed layer to save memory during recursion
    FreeMem(Layers[CurrentLayer]);
    Layers[CurrentLayer] := nil;

    writeln(StdErr);
    writeln(StdErr, Format('Layer %d decompressed: %u bytes', [CurrentLayer, Sizes[PrevLayer]]));

    // Recursively decompress until Layer 0
    MultiDecompress(PrevLayer, Layers, Sizes);
  except
    on E: Exception do
    begin
      writeln(StdErr, 'Error during decompression at layer ', CurrentLayer, ': ', E.Message);
      raise;
    end;
  end;
end;

procedure TFXCompressor.DoRun;
var
  InFile, OutFile, CurrentArg : String;
  IStream, OStream            : TFileStream;
  Layers                      : Array[0..255] of Pointer;
  Sizes                       : Array[0..255] of PtrUint;
  FinalJ, I, NonOptCount      : Integer;
  HeaderByte                  : Byte;
  NonOptParams                : Array of String;
begin
  if HasOption('h', 'help') then
  begin
    WriteHelp;
    Terminate;
    Exit;
  end;

  // Default configuration
  FMaxLayers := 1;
  FForce := False;
  FMode := mCompress;
  OStream := nil;

  // Auto-switch to decompression if the binary name contains 'unx'
  if Pos('unx', LowerCase(ExtractFileName(ParamStr(0)))) > 0 then
    FMode := mDecompress;

  SetLength(NonOptParams, 0);

  // Manual argument parsing
  for I := 1 to ParamCount do
  begin
    CurrentArg := ParamStr(I);
    if (Length(CurrentArg) > 1) and (CurrentArg[1] = '-') then
    begin
      case CurrentArg[2] of
        '0': FMaxLayers := 0;
        '1': FMaxLayers := 1;
        '9': FMaxLayers := 255;
        'd': FMode := mDecompress;
        'z': FMode := mCompress;
        'f': FForce := True;
        'h': begin WriteHelp; Terminate; Exit; end;
      end;
    end
    else
    begin
      SetLength(NonOptParams, Length(NonOptParams) + 1);
      NonOptParams[High(NonOptParams)] := CurrentArg;
    end;
  end;

  NonOptCount := Length(NonOptParams);
  if NonOptCount < 1 then
  begin
    WriteHelp;
    Terminate;
    Exit;
  end;

  InFile := NonOptParams[0];

  // Set default output filename if not provided
  if NonOptCount >= 2 then
    OutFile := NonOptParams[1]
  else
  begin
    if FMode = mCompress then
      OutFile := InFile + '.x'
    else
      OutFile := ChangeFileExt(InFile, '');
  end;

  if FileExists(OutFile) and not FForce then
  Begin
    writeln(StdErr, 'Error: Output file "', OutFile, '" already exists.');
    writeln(StdErr, 'Use the -f argument to overwrite it.');
    Terminate;
    Exit;
  end;

  FillChar(Layers, SizeOf(Layers), 0);

  try
    IStream := TFileStream.Create(InFile, fmOpenRead or fmShareDenyWrite);
    try
      if FMode = mCompress then
      begin
        writeln(StdErr, 'Compressing ', InFile, ' to ', OutFile, '...');
        LoadLayer(IStream, PByte(Layers[0]), Sizes[0]);

        if FMaxLayers = 0 then
          FinalJ := 0
        else
          FinalJ := MultiCompress(0, Layers, Sizes);

        OStream := TFileStream.Create(OutFile, fmCreate);
        HeaderByte := FinalJ; // First byte of file indicates number of layers

        OStream.WriteByte(HeaderByte);
        OStream.WriteBuffer(Layers[FinalJ]^, Sizes[FinalJ]);

        writeln(StdErr, Format('Compression finished. Layers: %d, Final size: %u bytes', [FinalJ, Sizes[FinalJ]]));
      end
      else
      begin
        writeln(StdErr, 'Decompressing ', InFile, '...');

        HeaderByte := IStream.ReadByte; // Read layer count
        FinalJ := HeaderByte;
        Sizes[FinalJ] := IStream.Size - 1;

        GetMem(Layers[FinalJ], Sizes[FinalJ]);
        IStream.ReadBuffer(Layers[FinalJ]^, Sizes[FinalJ]);

        MultiDecompress(FinalJ, Layers, Sizes);

        OStream := TFileStream.Create(OutFile, fmCreate);
        OStream.WriteBuffer(Layers[0]^, Sizes[0]);

        writeln(StdErr, Format('Decompression finished. Recovered size: %u bytes', [Sizes[0]]));
      end;
    finally
      IStream.Free;
      if Assigned(OStream) then OStream.Free;
    end;
  except
    on E: Exception do writeln(StdErr, 'Fatal Error: ', E.Message);
  end;

  // Cleanup memory for all layers
  for I := 0 to 255 do
    if Layers[I] <> nil then
      FreeMem(Layers[I]);

  Terminate;
end;

constructor TFXCompressor.Create(TheOwner: TComponent);
begin
  inherited Create(TheOwner);
  StopOnException:=True;
end;

destructor TFXCompressor.Destroy;
begin
  inherited Destroy;
end;

procedure TFXCompressor.WriteHelp;
begin
  writeln('FXC - Adaptive Context Compressor');
  writeln('Author: Calogiuri Enzo Antonio (ecalogiuri@gmail.com)');
  writeln('License: GNU GPL');
  writeln('--------------------------------------------------');
  writeln('Usage: ', ExeName, ' [arguments] [input-file] [output-file]');
  writeln;
  writeln('Arguments:');
  writeln('  -0        : Store only (no compression)');
  writeln('  -1        : Fast compression (single pass, default)');
  writeln('  -9        : Maximum compression (recursive multi-pass)');
  writeln('  -d        : Decompress mode');
  writeln('  -z        : Compress mode (default)');
  writeln('  -f        : Force overwrite of existing output files');
  writeln('  -h        : Display this help message');
  writeln;
  writeln('Examples:');
  writeln('  1. Compress a file with default settings:');
  writeln('     ', ExeName, ' myfile.dat');
  writeln;
  writeln('  2. Maximum compression with custom output name:');
  writeln('     ', ExeName, ' -9 database.db archive.x');
  writeln;
  writeln('  3. Decompress a file:');
  writeln('     ', ExeName, ' -d archive.x restored.db');
  writeln;
  writeln('  4. Overwrite existing file during compression:');
  writeln('     ', ExeName, ' -f -z myfile.dat archive.x');
  writeln;
  writeln('Notes:');
  writeln('  Multi-pass (-9) will keep compressing until the file stops');
  writeln('  shrinking or reaches the 255-layer limit.');
end;

var
  Application: TFXCompressor;
begin
  Application:=TFXCompressor.Create(nil);
  Application.Title:='fxc';
  Application.Run;
  Application.Free;
end.
