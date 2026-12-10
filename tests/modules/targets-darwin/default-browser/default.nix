{
  pkgs,
  realPkgs,
  ...
}:
let
  package = pkgs.runCommand "test-browser" { meta.mainDarwinApp = "Test Browser (Beta).app"; } ''
    mkdir -p "$out/Applications/Test Browser (Beta).app"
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

    ${realPkgs.swift}/bin/swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
      ${../../../../modules/targets/darwin/browser-offer.swift} ${./offer.swift} -o offer-tests
    ./offer-tests
  '';
}
