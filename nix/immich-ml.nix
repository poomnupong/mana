{ lib, pkgs }:

let
  python = pkgs.python313;
  pythonPackages = python.pkgs;
  onnxNative = pkgs.onnx.overrideAttrs (previous: {
    version = "1.23.2";
    src = pkgs.fetchFromGitHub {
      owner = "onnx";
      repo = "onnx";
      tag = "v1.23.2";
      sha256 = "0nwabhnygiass3hrz0wqr9ndf2npqphv60v86zbb0h979y21d3z6";
    };
    nativeBuildInputs = previous.nativeBuildInputs ++ [
      pythonPackages.scikit-build-core
    ];
    postPatch = (previous.postPatch or "") + ''
      substituteInPlace pyproject.toml \
        --replace-fail '"protobuf==6.31.1"' '"protobuf>=6.31.1"'
    '';
    postInstall = ''
      mkdir -p "$out"
    '';
  });
  onnxPython = (pythonPackages.onnx.override {
    onnx = onnxNative;
  }).overrideAttrs (previous: {
    doCheck = false;
    enabledTestPaths = [ ];
  });
  onnxIr = pythonPackages.onnx-ir.override {
    onnx = onnxPython;
  };
  onnxScriptBase = pythonPackages.onnxscript.override {
    onnx = onnxPython;
    onnx-ir = onnxIr;
  };
  onnxScript = onnxScriptBase.overridePythonAttrs (previous: {
    doCheck = false;
  });
  onnxRuntime = pythonPackages.buildPythonPackage rec {
    pname = "onnxruntime";
    version = "1.31.0";
    format = "wheel";

    src = pkgs.fetchurl {
      url = "https://files.pythonhosted.org/packages/e0/2b/117f94d73a3bac4276c285c47e384e1b3ea67b191aa4c7592df9d3f4a136/onnxruntime-${version}-cp313-cp313-macosx_14_0_arm64.whl";
      hash = "sha256-C6AqRKy2IDBANU2aHxYOPzekP+rHuwXKo+DqVF7+1QU=";
    };

    dependencies = with pythonPackages; [
      coloredlogs
      flatbuffers
      numpy
      packaging
      protobuf
    ];

    pythonImportsCheck = [ "onnxruntime" ];
    doCheck = false;

    meta = with lib; {
      description = "ONNX Runtime 1.31.0 with Darwin CoreML";
      homepage = "https://onnxruntime.ai/";
      license = licenses.mit;
      platforms = [ "aarch64-darwin" ];
    };
  };
  immichSource = pkgs.fetchFromGitHub {
    owner = "immich-app";
    repo = "immich";
    rev = "b6b4b80df113656bfa4872cab31c7319e89438a9";
    sha256 = "0msvk3ymgc9ib741p1vjv2jb2k6208amdpl2miciyqvgs85mxxzg";
  };
  pillowJxlPlugin = pythonPackages.callPackage ./pillow-jxl-plugin.nix { };
  rapidocr = pythonPackages.callPackage ./rapidocr.nix {
    pillow = pythonPackages.pillow;
    onnxruntime = onnxRuntime;
  };
  immichModel = pythonPackages.buildPythonPackage {
    pname = "immich-model";
    version = "0.2.0";
    pyproject = true;

    src = pkgs.fetchFromGitHub {
      owner = "immich-app";
      repo = "ml-models";
      rev = "a1eeff2c2118d76067efecf4cc4630998eac519a";
      sha256 = "0kaw2fdgnlgfhqi3jjrgzxw799503174514aisj00h5a3i1px8mb";
    };

    build-system = [ pythonPackages.hatchling ];

    dependencies = with pythonPackages; [
      numpy
      onnxPython
      onnxIr
      onnxScript
      safetensors
    ];

    pythonImportsCheck = [ "immich_model" ];
    doCheck = false;

    meta = with lib; {
      description = "Immich machine-learning model runtime";
      license = licenses.agpl3Only;
      platforms = platforms.darwin;
    };
  };
  immichDependencies =
    (with pythonPackages; [
      fastapi
      gunicorn
      huggingface-hub
      immichModel
      numpy
      onnxPython
      onnxRuntime
      opencv-python-headless
      orjson
      pillow
      pydantic
      pydantic-settings
      python-multipart
      rich
      tokenizers
      uvicorn
    ])
    ++ [
      pillowJxlPlugin
      rapidocr
    ]
    ++ pythonPackages.uvicorn.optional-dependencies.standard;
in
pythonPackages.buildPythonApplication {
  pname = "immich-machine-learning";
  version = "3.4.2";
  src = "${immichSource}/machine-learning";
  pyproject = true;

  build-system = [ pythonPackages.hatchling ];

  dependencies = immichDependencies;

  nativeCheckInputs = with pythonPackages; [
    httpx
    pytest-asyncio
    pytest-mock
    pytestCheckHook
  ];

  postInstall = ''
    cp -r ann "$out/${python.sitePackages}/"
    pythonPath="$out/${python.sitePackages}:${pythonPackages.makePythonPath immichDependencies}"

    makeWrapper ${python.interpreter} "$out/bin/immich-ml-python" \
      --prefix PYTHONPATH : "$pythonPath"

    makeWrapper ${python.interpreter} "$out/bin/immich-ml-server" \
      --prefix PYTHONPATH : "$pythonPath" \
      --add-flags "-m uvicorn immich_ml.main:app --no-access-log --timeout-graceful-shutdown 10"
  '';

  meta = with lib; {
    description = "Immich 3.4.2 machine-learning service with Darwin CoreML";
    license = licenses.agpl3Only;
    platforms = platforms.darwin;
    mainProgram = "immich-ml-server";
  };
}
