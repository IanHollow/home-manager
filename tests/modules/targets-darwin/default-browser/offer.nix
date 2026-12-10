{ lib, realPkgs, ... }:

let
  src = ../../../../modules/targets/darwin/default-browser;
  executable = "default-browser-offer-tests";
  offerTests =
    realPkgs.runCommandCC executable
      {
        nativeBuildInputs = [ realPkgs.swift ];
        meta.mainProgram = executable;
      }
      ''
        mkdir -p "$out/bin"
        swiftc -target ${realPkgs.stdenv.hostPlatform.swift.triple} \
          -parse-as-library -swift-version 6 -warnings-as-errors \
          ${src + "/browser-offer.swift"} ${src + "/browser-state.swift"} ${./offer.swift} \
          -o "$out/bin/${executable}"
      '';
in
{
  nmt.script = ''
    ${lib.getExe offerTests}
  '';
}
