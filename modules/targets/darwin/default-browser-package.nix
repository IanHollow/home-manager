{
  lib,
  runCommandCC,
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
runCommandCC executable
  {
    nativeBuildInputs = [ swift ];
    meta = {
      platforms = lib.platforms.darwin;
      mainProgram = executable;
      mainDarwinApp = bundleName;
    };
  }
  ''
    contents="$out/Applications/${bundleName}/Contents"
    mkdir -p "$out/bin" "$contents/MacOS"
    cp ${infoPlist} "$contents/Info.plist"
    swiftc -target ${darwinArch}-apple-macosx${darwinMinVersion} \
      -parse-as-library -swift-version 6 -warnings-as-errors -O \
      ${./default-browser.swift} ${./browser-offer.swift} ${./browser-activation.swift} \
      -o "$contents/MacOS/${executable}"
    ln -s "../Applications/${bundleName}/Contents/MacOS/${executable}" "$out/bin/${executable}"
  ''
