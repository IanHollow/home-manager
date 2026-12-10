{
  pkgs,
  realPkgs,
  ...
}:
let
  package = pkgs.runCommand "test-browser" { meta.mainDarwinApp = "Test Browser (Beta).app"; } ''
    mkdir -p "$out/Applications/Test Browser (Beta).app"
  '';
  offerTests =
    realPkgs.runCommandCC "default-browser-offer-tests" { nativeBuildInputs = [ realPkgs.swift ]; }
      ''
        mkdir -p "$out/bin"
        swiftc -target ${realPkgs.stdenv.hostPlatform.darwinArch}-apple-macosx${realPkgs.stdenv.hostPlatform.darwinMinVersion} \
          -parse-as-library -swift-version 6 -warnings-as-errors \
          ${../../../../modules/targets/darwin/default-browser/browser-offer.swift} \
          ${../../../../modules/targets/darwin/default-browser/browser-state.swift} ${./offer.swift} \
          -o "$out/bin/offer-tests"
      '';
in
{
  home.stateVersion = "25.11";
  xdg.enable = false;
  home.packages = [ package ];
  targets.darwin.copyApps.directory = "Applications/Managed";
  targets.darwin.defaultBrowser = { inherit package; };

  nmt.script = ''
    request='home-files/Library/Application Support/Home Manager/default-browser.json'
    assertFileExists "$request"
    assertFileContains "$request" 'Applications/Managed/Test Browser (Beta).app'

    assertFileContains activate ' --dispatch '
    assertFileContains activate 'Home Manager Default Browser.app'
    assertFileContains activate '/Library/Application Support/Home Manager/default-browser.json'

    ${offerTests}/bin/offer-tests
  '';
}
