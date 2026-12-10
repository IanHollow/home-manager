{ config, ... }:
{
  xdg = {
    enable = true;
    configHome = "${config.home.homeDirectory}/custom-config";
    stateHome = "${config.home.homeDirectory}/custom-state";
  };
  targets.darwin.defaultBrowser.applicationPath = "/Applications/Browser.app";

  nmt.script = ''
    request='home-files/Library/Application Support/Home Manager/default-browser.json'
    assertFileContains "$request" '/Applications/Browser.app'
    assertFileContains activate '/Library/Application Support/Home Manager/default-browser.json'
  '';
}
