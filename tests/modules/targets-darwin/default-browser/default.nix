{
  config,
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
  home.packages = [ package ];
  targets.darwin.copyApps.directory = "Applications/Managed";
  targets.darwin.defaultBrowser = {
    inherit package;
    requestRevision = 4;
  };

  nmt.script = ''
    assertFileExists home-files/.config/home-manager/default-browser.json
    assertFileContains home-files/.config/home-manager/default-browser.json 'Applications/Managed/Test Browser (Beta).app'
    assertFileContains home-files/.config/home-manager/default-browser.json '"revision":4'

    agent=LaunchAgents/org.nix-community.home.home-manager-default-browser.plist
    assertFileExists "$agent"
    assertFileContains "$agent" '<key>RunAtLoad</key>'
    assertFileContains "$agent" '<string>Aqua</string>'
    assertFileContent LaunchAgentDomains/org.nix-community.home.home-manager-default-browser.domain \
      ${builtins.toFile "expected-domain" "gui-deferred\n"}

    ${realPkgs.swift}/bin/swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
      ${../../../../modules/targets/darwin/browser-offer.swift} ${./offer.swift} -o offer-tests
    ./offer-tests
    status=0
    ${builtins.head config.launchd.agents.home-manager-default-browser.config.ProgramArguments} \
      > usage.log 2>&1 || status=$?
    if [ "$status" -ne 2 ]; then
      cat usage.log
      exit 1
    fi
    assertFileContains usage.log 'usage: home-manager-default-browser'
  '';
}
