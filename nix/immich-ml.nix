{ lib, pkgs }:

let
  immich = pkgs.immich.overrideAttrs (previous: rec {
    version = "3.4.2";
    src = pkgs.fetchFromGitHub {
      owner = "immich-app";
      repo = "immich";
      rev = "b6b4b80df113656bfa4872cab31c7319e89438a9";
      sha256 = "0msvk3ymgc9ib741p1vjv2jb2k6208amdpl2miciyqvgs85mxxzg";
    };
  });
  machineLearning = pkgs.immich-machine-learning.override {
    inherit immich;
  };
  pillow = pkgs.python3.pkgs.pillow.overrideAttrs (previous: rec {
    version = "13.0.0";
    src = pkgs.fetchurl {
      url = "https://github.com/python-pillow/pillow/archive/refs/tags/${version}.tar.gz";
      hash = "sha256-7fWbomoh6m1+ajdV/hOaVyl3BFkcQROtRw2smsLMr14=";
    };
  });
  pillowJxlPlugin = pkgs.python3.pkgs.pillow-jxl-plugin.override {
    inherit pillow;
  };
  rapidocr = pkgs.python3.pkgs.rapidocr.override {
    inherit pillow;
  };
in
machineLearning.overrideAttrs (previous:
let
  darwinImmichModel =
    previous.passthru.immich-model.overrideAttrs (model: {
      src = pkgs.fetchFromGitHub {
        owner = "immich-app";
        repo = "ml-models";
        rev = "a1eeff2c2118d76067efecf4cc4630998eac519a";
        sha256 = "0kaw2fdgnlgfhqi3jjrgzxw799503174514aisj00h5a3i1px8mb";
      };
      meta = model.meta // {
        platforms = lib.platforms.darwin;
      };
    });
  runtimeDependencies =
    builtins.filter (
      dependency:
      let
        pname = dependency.pname or dependency.name or "";
      in
      pname != "immich-model"
      && pname != "pillow"
      && pname != "rapidocr"
    ) (previous.passthru.dependencies or previous.dependencies or [])
    ++ [
      darwinImmichModel
      pillow
      pillowJxlPlugin
      rapidocr
      pkgs.python3.pkgs.onnxruntime
    ];
in
{
  # The upstream package currently patches Linux OpenCL/OpenVINO paths.
  # Darwin uses the CPU ONNX Runtime wheel with CoreML in this override.
  postPatch = "";

  dependencies = runtimeDependencies;
  nativeCheckInputs = (previous.nativeCheckInputs or []) ++ [
    pillow
    pillowJxlPlugin
    pkgs.python3.pkgs.onnxruntime
  ];

  passthru = previous.passthru // {
    dependencies = runtimeDependencies;
    immich-model = darwinImmichModel;
  };

  postInstall = ''
    cp -r ann "$out/${pkgs.python3.sitePackages}/"
    pythonPath="$out/${pkgs.python3.sitePackages}:${pkgs.python3.pkgs.makePythonPath runtimeDependencies}"

    makeWrapper ${pkgs.python3.interpreter} "$out/bin/immich-ml-python" \
      --prefix PYTHONPATH : "$pythonPath"

    makeWrapper ${pkgs.python3.interpreter} "$out/bin/immich-ml-server" \
      --prefix PYTHONPATH : "$pythonPath" \
      --add-flags "-m uvicorn immich_ml.main:app --no-access-log --timeout-graceful-shutdown 10"
  '';

  meta = previous.meta // {
    description = "${previous.meta.description} (Darwin CoreML override)";
    platforms = lib.platforms.darwin;
    mainProgram = "immich-ml-server";
  };
})
