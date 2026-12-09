{ stdenvNoCC, fetchurl }:

stdenvNoCC.mkDerivation rec {
  pname = "splash";
  version = "1.8.0";

  src = fetchurl {
    url = "https://github.com/incoai/splash/releases/download/${version}/splash-${version}-arm64-macos26.tar.gz";
    sha256 = "b7c16546f663a8ba40270951248db0ee7c72ec482f644fa574cac30e80a9255a";
  };

  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin" "$out/libexec/splash"
    cp -R . "$out/libexec/splash/"
    cat > "$out/bin/splash" <<EOF
    #!/bin/sh
    export PYTHONDONTWRITEBYTECODE=1
    exec "$out/libexec/splash/python/bin/python3" -s -u "$out/libexec/splash/install/launcher.py" "\$@"
    EOF
    chmod +x "$out/bin/splash"
    runHook postInstall
  '';

  meta = {
    description = "Standalone Apple Silicon inference server (requires macOS 26.4 or later)";
    homepage = "https://github.com/incoai/splash";
    platforms = [ "aarch64-darwin" ];
    mainProgram = "splash";
  };
}
