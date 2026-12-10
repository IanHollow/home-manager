{
  lib,
  stdenv,
  swift,
  writeText,
}:

let
  info = import ./default-browser-info.nix;
  executable = info.CFBundleExecutable;
  bundleName = "${info.CFBundleName}.app";
  infoPlist = writeText "Info.plist" (lib.generators.toPlist { escape = true; } info);
  inherit (stdenv.hostPlatform) darwinArch darwinMinVersion;
in
stdenv.mkDerivation {
  name = executable;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./browser-activation.swift
      ./browser-offer.swift
      ./default-browser.swift
    ];
  };

  strictDeps = true;
  nativeBuildInputs = [ swift ];
  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    swiftc -target ${darwinArch}-apple-macosx${darwinMinVersion} \
      -parse-as-library -swift-version 6 -warnings-as-errors -O \
      ./*.swift -o ${executable}

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    bundle="Applications/${bundleName}"
    install -Dm644 ${infoPlist} "$out/$bundle/Contents/Info.plist"
    install -Dm755 ${executable} "$out/$bundle/Contents/MacOS/${executable}"
    mkdir -p "$out/bin"
    ln -s "../$bundle/Contents/MacOS/${executable}" "$out/bin/${executable}"

    runHook postInstall
  '';

  meta = {
    description = "Home Manager activation helper for the macOS default browser";
    license = lib.licenses.mit;
    platforms = lib.platforms.darwin;
    mainProgram = executable;
    mainDarwinApp = bundleName;
  };
}
