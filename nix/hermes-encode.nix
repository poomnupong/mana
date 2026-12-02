{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  ffmpeg,
  coreutils,
}:

stdenvNoCC.mkDerivation {
  pname = "hermes-macos-encode";
  version = "0.1.0";
  src = ../packages/hermes-macos-encode;
  nativeBuildInputs = [ makeWrapper ];

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    ${python3.interpreter} -m unittest discover -s tests -p 'test_*.py'
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    makeWrapper ${python3.interpreter} "$out/bin/mana-hermes-encode" \
      --add-flags "$src/hermes_encode.py" \
      --set-default HERMES_ENCODE_FFMPEG ${ffmpeg}/bin/ffmpeg \
      --set-default HERMES_ENCODE_NICE ${coreutils}/bin/nice
    runHook postInstall
  '';

  meta = with lib; {
    description = "Stateless macOS FFmpeg encode appliance for Hermes";
    platforms = platforms.darwin;
    mainProgram = "mana-hermes-encode";
  };
}
