{
  lib,
  stdenv,
  python3,
  ffmpeg,
  makeWrapper,
}:

stdenv.mkDerivation {
  pname = "mana-encode-worker";
  version = "1.0.0";

  src = ../packages/encode-worker;

  nativeBuildInputs = [ makeWrapper ];

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall

    install -Dm755 encode_worker.py "$out/bin/mana-encode-worker"
    wrapProgram "$out/bin/mana-encode-worker" \
      --prefix PATH : ${lib.makeBinPath [ python3 ffmpeg ]} \
      --set MANA_FFMPEG ${ffmpeg}/bin/ffmpeg \
      --set MANA_FFPROBE ${ffmpeg}/bin/ffprobe

    runHook postInstall
  '';

  doCheck = true;
  checkPhase = ''
    runHook preCheck

    ${python3}/bin/python3 -m unittest discover \
      -s tests -p 'test_*.py'

    runHook postCheck
  '';

  meta = with lib; {
    description = "Paladin encode worker for macOS VideoToolbox";
    platforms = [ "aarch64-darwin" ];
    mainProgram = "mana-encode-worker";
  };
}
