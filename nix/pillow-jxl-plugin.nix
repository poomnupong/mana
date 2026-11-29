{
  lib,
  buildPythonPackage,
  fetchPypi,
  rustPlatform,
  maturin,
  cmake,
  packaging,
  pillow,
}:

buildPythonPackage (finalAttrs: {
  pname = "pillow-jxl-plugin";
  version = "1.3.8";
  pyproject = true;

  src = fetchPypi {
    pname = "pillow_jxl_plugin";
    inherit (finalAttrs) version;
    hash = "sha256-RDD9d1eJl0IHnFSKfSU31tY88PHTIxgAlbwPbwPZ1Po=";
  };

  build-system = [ maturin ];

  nativeBuildInputs = with rustPlatform; [
    cargoSetupHook
    maturinBuildHook
    cmake
  ];

  dontUseCmakeConfigure = true;

  cargoDeps = rustPlatform.fetchCargoVendor {
    inherit (finalAttrs) src;
    hash = "sha256-IiVTlKtKkfZnRXme7QFA5MS8PPiL8+riOYOEoNaHHXc=";
  };

  dependencies = [
    packaging
    pillow
  ];

  doCheck = false;
  pythonImportsCheck = [ "pillow_jxl" ];

  meta = {
    description = "Pillow plugin for JPEG XL images";
    homepage = "https://github.com/Isotr0py/pillow-jpegxl-plugin";
    license = lib.licenses.gpl3Plus;
  };
})
