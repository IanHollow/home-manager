{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.targets.darwin.defaultBrowser;
  enabled = cfg.package != null || cfg.applicationPath != null;
  appName =
    if cfg.applicationName != null then cfg.applicationName else cfg.package.meta.mainDarwinApp or null;
  validName = appName != null && builtins.match "[^/]+[.]app" appName != null;
  inherit (config.targets.darwin) copyApps linkApps;
  installer = if copyApps.enable then copyApps else linkApps;
  inferred = cfg.applicationPath == null;
  source =
    if cfg.package != null && validName then
      "${lib.getOutput "out" cfg.package}/Applications/${appName}"
    else
      null;
  destination =
    if inferred then
      "${config.home.homeDirectory}/${installer.directory}/${
        if validName then appName else "invalid.app"
      }"
    else
      cfg.applicationPath;
  activeRequest = "${config.xdg.configHome}/home-manager/default-browser.json";
  state = "${config.xdg.stateHome}/home-manager/default-browser";
  request = pkgs.writeText "home-manager-default-browser.json" (
    builtins.toJSON {
      inherit source destination;
      revision = cfg.requestRevision;
    }
  );
  worker =
    pkgs.runCommandCC "home-manager-default-browser"
      {
        nativeBuildInputs = [ pkgs.swift ];
        meta.platforms = lib.platforms.darwin;
      }
      ''
        mkdir -p "$out/bin"
        swiftc -target ${pkgs.stdenv.hostPlatform.darwinArch}-apple-macosx${pkgs.stdenv.hostPlatform.darwinMinVersion} \
          -parse-as-library -swift-version 6 -warnings-as-errors -O ${./default-browser.swift} ${./browser-offer.swift} \
          -o "$out/bin/home-manager-default-browser"
      '';
in
{
  options.targets.darwin.defaultBrowser = {
    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = ''
        Package supplying the browser. For an inferred destination, install
        this package through the enabled Home Manager app installer. The
        package's `meta.mainDarwinApp` supplies the bundle filename.
      '';
    };
    applicationName = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Top-level app bundle filename within the package's Applications
        directory. Overrides `meta.mainDarwinApp`.
      '';
    };
    applicationPath = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/Applications/Firefox.app";
      description = ''
        Absolute path to the installed browser. Overrides the destination
        inferred from the package and Home Manager app installer.
      '';
    };
    requestRevision = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = ''
        Increase to ask macOS to offer the configured browser again.
        Package upgrades do not reset this request.
      '';
    };
  };

  config = lib.mkIf enabled {
    assertions = [
      (lib.hm.assertions.assertPlatform "targets.darwin.defaultBrowser" pkgs lib.platforms.darwin)
      {
        assertion = cfg.package == null || validName;
        message = "targets.darwin.defaultBrowser.package needs meta.mainDarwinApp or an explicit applicationName ending in .app.";
      }
      {
        assertion = cfg.applicationName == null || cfg.package != null;
        message = "targets.darwin.defaultBrowser.applicationName requires package.";
      }
      {
        assertion = inferred || (lib.hasPrefix "/" destination && lib.hasSuffix ".app" destination);
        message = "targets.darwin.defaultBrowser.applicationPath must be an absolute .app path.";
      }
      {
        assertion = !inferred || (copyApps.enable || linkApps.enable);
        message = "targets.darwin.defaultBrowser requires copyApps, linkApps, or an explicit applicationPath.";
      }
      {
        assertion =
          !inferred
          || lib.any (
            package: toString (lib.getOutput "out" package) == toString (lib.getOutput "out" cfg.package)
          ) config.home.packages;
        message = "targets.darwin.defaultBrowser.package must be in home.packages when inferring its installed path.";
      }
    ];

    home.file.${activeRequest}.source = request;
    home.activation.defaultBrowserReady =
      lib.hm.dag.entryBetween [ "setupLaunchAgents" ]
        (
          [
            "linkGeneration"
            "installPackages"
            "reconcileDarwinApplications"
          ]
          ++ lib.optional copyApps.enable "copyApps"
        )
        ''
          run mkdir -p -m 700 ${lib.escapeShellArg state}
          run ln -sfnT ${lib.escapeShellArg request} ${lib.escapeShellArg (state + "/ready.json")}
        '';

    launchd.agents.home-manager-default-browser = {
      enable = true;
      domain = "gui-deferred";
      config = {
        ProgramArguments = [
          "${worker}/bin/home-manager-default-browser"
          activeRequest
          state
          "${request}"
        ];
        LimitLoadToSessionType = [ "Aqua" ];
        RunAtLoad = true;
        StandardErrorPath = "${state}/agent.log";
      };
    };
  };
}
