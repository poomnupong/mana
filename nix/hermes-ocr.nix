{
  lib,
  stdenv,
  swift,
  swiftpm,
}:

stdenv.mkDerivation {
  pname = "hermes-macos-ocr";
  version = "0.1.0";

  src = ../packages/hermes-macos-ocr;

  nativeBuildInputs = [
    swift
    swiftpm
  ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    swift build --disable-sandbox --scratch-path "$TMPDIR/swiftpm" \
      -c release --product PaladinOCR

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    install -Dm755 "$TMPDIR/swiftpm/release/PaladinOCR" \
      "$out/bin/PaladinOCR"

    runHook postInstall
  '';

  meta = with lib; {
    description = "Apple Vision OCR HTTP service for Hermes";
    platforms = platforms.darwin;
    mainProgram = "PaladinOCR";
  };
}
