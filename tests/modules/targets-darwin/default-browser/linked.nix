{ config, pkgs, ... }:

let
  bundleName = "Test Browser.app";
  package = pkgs.runCommand "linked-test-browser" { meta.mainDarwinApp = bundleName; } ''
    mkdir -p "$out/Applications/${bundleName}"
  '';
  expected = pkgs.writeText "expected-linked-browser.json" (
    builtins.toJSON {
      destination = "${config.home.homeDirectory}/Applications/Linked/${bundleName}";
      source = "${package}/Applications/${bundleName}";
    }
  );
in
{
  home.stateVersion = "24.11";
  home.packages = [ package ];
  targets.darwin.linkApps.directory = "Applications/Linked";
  targets.darwin.defaultBrowser = { inherit package; };

  nmt.script = ''
    assertFileContent 'home-files/Library/Application Support/Home Manager/default-browser.json' ${expected}
  '';
}
