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
  # Older Nixpkgs releases can supply the bundle name without the library helper.
  getDarwinApp =
    lib.getDarwinApp' or (package: name: "${lib.getOutput "out" package}/Applications/${name}");
  source = if cfg.package != null && validName then getDarwinApp cfg.package appName else null;
  destination =
    if inferred && validName then
      "${config.home.homeDirectory}/${installer.directory}/${appName}"
    else
      cfg.applicationPath;
  # Keep the consent receipt at the same location when XDG settings change.
  supportDirectory = "${config.home.homeDirectory}/Library/Application Support/Home Manager";
  activeRequest = "${supportDirectory}/default-browser.json";
  state = "${supportDirectory}/default-browser";
  appNameForWorker = "Home Manager Default Browser.app";
  infoPlist = pkgs.writeText "Info.plist" (import ./default-browser-info.nix lib);
  request = pkgs.writeText "home-manager-default-browser.json" (
    builtins.toJSON {
      inherit source destination;
    }
  );
  worker =
    pkgs.runCommandCC "home-manager-default-browser"
      {
        nativeBuildInputs = [ pkgs.swift ];
        meta = {
          platforms = lib.platforms.darwin;
          mainProgram = "home-manager-default-browser";
        };
      }
      ''
        contents="$out/libexec/${appNameForWorker}/Contents"
        mkdir -p "$out/bin" "$contents/MacOS"
        cp ${infoPlist} "$contents/Info.plist"
        swiftc -target ${pkgs.stdenv.hostPlatform.darwinArch}-apple-macosx${pkgs.stdenv.hostPlatform.darwinMinVersion} \
          -parse-as-library -swift-version 6 -warnings-as-errors -O ${./default-browser.swift} ${./browser-offer.swift} \
          -o "$contents/MacOS/home-manager-default-browser"
        ln -s "../libexec/${appNameForWorker}/Contents/MacOS/home-manager-default-browser" "$out/bin/home-manager-default-browser"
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
      lib.hm.dag.entryAfter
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
          run ln -sfnT ${
            lib.escapeShellArgs [
              request
              "${state}/ready.json"
            ]
          }
          if ! run ${
            lib.escapeShellArgs [
              (lib.getExe worker)
              "--dispatch"
              "${worker}/libexec/${appNameForWorker}"
              activeRequest
              state
              request
            ]
          }; then
            warnEcho "Could not start the macOS default browser check"
          fi
        '';
  };
}
