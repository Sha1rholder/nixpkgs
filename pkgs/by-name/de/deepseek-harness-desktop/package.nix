{
  lib,
  stdenv,
  fetchFromGitHub,
  fetchPnpmDeps,
  pnpmConfigHook,
  nodejs_24,
  pnpm_11,
  electron_44,
  python3,
  bashInteractive,
  bubblewrap,
  copyDesktopItems,
  imagemagick,
  makeDesktopItem,
  makeShellWrapper,
  node-gyp,
  pkg-config,
  ripgrep,
  vips,
  xdg-user-dirs,
  xdg-utils,
  writeShellScript,
  nix-update-script,
  runCommand,
  testers,
  commandLineArgs ? "",
}:

let
  electron = electron_44;
  nodejs = nodejs_24;
  pnpm = pnpm_11;
  nodeArch =
    {
      x86_64 = "x64";
      aarch64 = "arm64";
    }
    .${stdenv.hostPlatform.parsed.cpu.name}
      or (throw "Unsupported architecture: ${stdenv.hostPlatform.system}");

  primaryPythonPackages = ps: [
    ps.et-xmlfile
    ps.lxml
    ps.numpy
    ps.openpyxl
    ps.pandas
    ps.pillow
    ps.pypdf
    ps.python-dateutil
    ps.python-docx
    ps.python-pptx
    ps.six
    ps.typing-extensions
    ps.tzdata
    ps.xlsxwriter
  ];

  primaryPython = python3.withPackages primaryPythonPackages;

  primaryPythonManifest = {
    et_xmlfile = python3.pkgs.et-xmlfile.version;
    lxml = python3.pkgs.lxml.version;
    numpy = python3.pkgs.numpy.version;
    openpyxl = python3.pkgs.openpyxl.version;
    pandas = python3.pkgs.pandas.version;
    Pillow = python3.pkgs.pillow.version;
    pypdf = python3.pkgs.pypdf.version;
    python-dateutil = python3.pkgs.python-dateutil.version;
    python-docx = python3.pkgs.python-docx.version;
    python-pptx = python3.pkgs.python-pptx.version;
    six = python3.pkgs.six.version;
    typing_extensions = python3.pkgs.typing-extensions.version;
    tzdata = python3.pkgs.tzdata.version;
    XlsxWriter = python3.pkgs.xlsxwriter.version;
  };

  # Minimal desktops may not initialize user-dirs.dirs. Respect existing
  # configurations, including an explicitly disabled Documents directory.
  # Remove this helper and the workspace controller patch once the packaged release
  # includes a fix for https://github.com/deepseek-ai/deepseek-harness/discussions/16218
  documentsDirectory = writeShellScript "dsh-documents-directory" ''
    if [[ -f "''${XDG_CONFIG_HOME:-$HOME/.config}/user-dirs.dirs" ]]; then
      exec ${lib.getExe' xdg-user-dirs "xdg-user-dir"} DOCUMENTS
    fi
    printf '%s\n' "$HOME/Documents"
  '';
in
stdenv.mkDerivation (finalAttrs: {
  pname = "deepseek-harness-desktop";
  version = "0.4.0-rc.1";

  strictDeps = true;
  __structuredAttrs = true;

  src = fetchFromGitHub {
    owner = "deepseek-ai";
    repo = "deepseek-harness";
    tag = "dsh-v${finalAttrs.version}";
    hash = "sha256-HO3T8easFdaiG8zrJf/dmZuGf5qa2Pk217PfV0ykZkM=";

    # Capture the commit hash at fetch time to avoid git build dependency
    leaveDotGit = true;
    postFetch = ''
      cd $out
      git rev-parse HEAD > .git-commit
      rm -rf .git
    '';
  };

  patches = [
    ./expose-internals-profile-resolution.patch
  ];

  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs) pname version src;
    inherit pnpm;
    fetcherVersion = 4;
    hash = "sha256-NsJdcUyez25Xjg4t12noUw13K8PWqdZptPJ71rhzSWk=";
  };

  env = {
    DSH_TYPESCRIPT_COMPILER = "typescript6";
    ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
    NODE_PATH = "${node-gyp}/lib/node_modules";
  };

  nativeBuildInputs = [
    copyDesktopItems
    imagemagick
    makeShellWrapper
    node-gyp
    nodejs
    pkg-config
    pnpm
    pnpmConfigHook
    python3
  ];

  buildInputs = [
    vips
  ];

  postPatch = ''
    # When launched via system Electron with ELECTRON_FORCE_IS_PACKAGED=1,
    # process.resourcesPath points to Electron's own resources directory rather
    # than the application's resources directory.
    substituteInPlace apps/desktop/src/main.ts apps/desktop/src/update-coordinator.ts \
      --replace-fail "process.resourcesPath" "join(app.getAppPath(), '..')"

    # Support running from an unpacked resources/app directory in addition to app.asar.
    substituteInPlace apps/desktop-host/src/cli.ts \
      --replace-fail "return basename(parent) === 'app.asar' ? parent : undefined" \
        "return basename(parent) === 'app.asar' || basename(parent) === 'app' ? parent : undefined"

    # The persistent PTY shell fails to start on NixOS because it defaults to /bin/bash.
    # Remove when https://github.com/deepseek-ai/deepseek-harness/discussions/1913 solved.
    substituteInPlace packages/terminal/terminal-bash/src/config.ts \
      --replace-fail "export const DEFAULT_BASH_SHELL = '/bin/bash'" \
        "export const DEFAULT_BASH_SHELL = '${lib.getExe bashInteractive}'"

    substituteInPlace packages/api/workspace-controller/src/default-directory.ts \
      --replace-fail "run('xdg-user-dir', ['DOCUMENTS']" \
        "run('${documentsDirectory}', []"

    # Use nixpkgs ripgrep instead of bundled @vscode/ripgrep binary.
    substituteInPlace packages/util/ripgrep/src/index.ts \
      --replace-fail "const dependency = (await import('@vscode/ripgrep')).rgPath" \
        "const dependency = '${lib.getExe ripgrep}'"

    # Use the immutable Nix store primary-runtime in place without copying into DSH_HOME.
    substituteInPlace packages/bundle/web-app/cordis.patch.yml \
      --replace-fail "        root: !!js dshHomePath('dsh-runtimes', 'dsh-primary-runtime')" ""
  '';

  buildPhase = ''
    runHook preBuild

    export HOME="$(mktemp -d)"
    export DSH_CLIENT_COMMIT_HASH="$(cat "$src/.git-commit")"
    export DSH_CLIENT_BUILD_PROFILE="official"

    # Build the complete monorepo artifacts (native-system flock addon, host/client
    # libraries, desktop shell bundles, web frontend, and staged CLI docs).
    pnpm exec tsx scripts/build.ts --scope artifacts --profile official --stage-dsh-docs

    # Compile landlock-run from C source for the host Linux architecture.
    mkdir -p "native/system/packages/linux-${nodeArch}/bin"
    "$CC" -std=c11 -Os -Wall -Wextra -Werror \
      -o "native/system/packages/linux-${nodeArch}/bin/landlock-run" \
      native/system/packages/entry/src/main.c

    # Rebuild sharp against nixpkgs libvips to avoid GLib symbol collisions with
    # Linux Electron (https://github.com/electron/electron/issues/46323) and avoid
    # bundled prebuilt libvips binaries.
    sharp_dir="$(realpath apps/desktop/node_modules/sharp)"
    (
      cd "$sharp_dir"
      npm_config_nodedir="${electron.headers}" \
      npm_config_build_from_source=true \
        node-gyp rebuild --directory=src
    )
    rm -rf node_modules/.pnpm/@img+sharp-linux-* node_modules/.pnpm/@img+sharp-libvips-linux-*

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    workspaceDir="$out/libexec/deepseek-harness-desktop"
    resourcesDir="$out/share/deepseek-harness-desktop/resources"
    appDir="$resourcesDir/app"
    dshDir="$appDir/dsh"
    runtimeDir="$resourcesDir/runtime"
    primaryDir="$runtimeDir/primary-runtime"

    mkdir -p "$workspaceDir" "$appDir" "$runtimeDir/bin" "$runtimeDir/cli/bin" \
      "$primaryDir/dependencies/node/bin" \
      "$primaryDir/dependencies/node/node_modules" \
      "$primaryDir/dependencies/python/bin" \
      "$primaryDir/dependencies/python/lib/python${python3.pythonVersion}" \
      "$out/bin"

    # Copy the built workspace into libexec, dropping build-only metadata and broken optional symlinks.
    cp -a . "$workspaceDir/"
    rm -f "$workspaceDir/.git-commit"
    find "$workspaceDir/node_modules/.pnpm" -type l ! -exec test -e {} \; -delete

    # Assemble the Electron application root under resources/app.
    cp -r apps/desktop/lib apps/desktop/renderer "$appDir/"
    node -e '
      const fs = require("node:fs");
      const pkg = JSON.parse(fs.readFileSync("apps/desktop/package.json", "utf8"));
      pkg.productName = "DeepSeek Harness";
      pkg.dshDesktopAppId = "com.deepseek.harness";
      pkg.dshDesktopUpdateChannel = "stable";
      pkg.dshBuildCommit = process.env.DSH_CLIENT_COMMIT_HASH;
      pkg.dshBuildDirty = false;
      fs.writeFileSync(process.argv[1], JSON.stringify(pkg, null, 2) + "\n");
    ' "$appDir/package.json"

    # Provide runtime dependencies imported directly by apps/desktop/lib/main.js.
    mkdir -p "$appDir/node_modules/@deepseek-ai"
    for dep in electron-updater semver ws; do
      ln -s "$workspaceDir/apps/desktop/node_modules/$dep" "$appDir/node_modules/$dep"
    done
    for dep in cordis dsh-api-gateway dsh-error; do
      ln -s "$workspaceDir/apps/desktop/node_modules/@deepseek-ai/$dep" "$appDir/node_modules/@deepseek-ai/$dep"
    done

    # Prepare primary-runtime using nixpkgs Python, Node.js 24, and pnpm 11.
    cat > "$primaryDir/dependencies/python/bin/python${python3.pythonVersion}" <<EOF
    #!${stdenv.shell}
    exec ${primaryPython}/bin/python3 "\$@"
    EOF
    chmod 0755 "$primaryDir/dependencies/python/bin/python${python3.pythonVersion}"
    ln -s "python${python3.pythonVersion}" "$primaryDir/dependencies/python/bin/python3"
    ln -s "python${python3.pythonVersion}" "$primaryDir/dependencies/python/bin/python"
    ln -s "${primaryPython}/${primaryPython.sitePackages}" \
      "$primaryDir/dependencies/python/lib/python${python3.pythonVersion}/site-packages"

    ln -s "${nodejs}/bin/node" "$primaryDir/dependencies/node/bin/node"
    echo "Reserved for bundled Node packages. pnpm uses its default installation directories." \
      > "$primaryDir/dependencies/node/node_modules/README.txt"
    ln -s "${pnpm}/libexec/pnpm" "$primaryDir/dependencies/pnpm"

    cat > "$primaryDir/runtime.json" <<'EOF'
    ${builtins.toJSON {
      desktopVersion = finalAttrs.version;
      platform = "linux";
      arch = nodeArch;
      python = python3.version;
      node = nodejs.version;
      pnpm = pnpm.version;
      pythonPackages = primaryPythonManifest;
    }}
    EOF

    # Prepare runtime support launchers (node shim, versions.json, and desktop CLI).
    install -Dm755 apps/desktop/scripts/node-bin/node "$runtimeDir/bin/node"
    install -Dm644 apps/desktop/lib/command-manager-entry.js "$runtimeDir/cli/command-manager.js"
    cat > "$runtimeDir/cli/bin/dsh" <<EOF
    #!${stdenv.shell}
    ELECTRON_RUN_AS_NODE=1 exec ${lib.getExe electron} --expose-internals "$dshDir/node_modules/@deepseek-ai/dsh-desktop-host/lib/cli.js" "\$@"
    EOF
    chmod 0755 "$runtimeDir/cli/bin/dsh"

    electronNodeVersion="$(ELECTRON_RUN_AS_NODE=1 ${lib.getExe electron} -p 'process.versions.node')"
    cat > "$runtimeDir/versions.json" <<EOF
    {
      "schemaVersion": 1,
      "node": "$electronNodeVersion",
      "pnpm": "${pnpm.version}"
    }
    EOF

    # Populate resources/app/dsh with the runtime view and desktop-runtime.json descriptor.
    ELECTRON_NODE_VERSION="$electronNodeVersion" \
    DSH_WORKSPACE_DIR="$workspaceDir" \
    DSH_RUNTIME_DIR="$dshDir" \
    DSH_TARGET_ARCH="${nodeArch}" \
    DSH_PNPM_VERSION="${pnpm.version}" \
      pnpm exec tsx -e '
        import { prepareDevelopmentProject } from "./apps/desktop/scripts/development-project.ts";
        import { DESKTOP_HOST_PROTOCOL_VERSION } from "./apps/desktop/src/host-protocol.ts";
        import { readFileSync } from "node:fs";
        import { join } from "node:path";

        const workspaceDir = process.env.DSH_WORKSPACE_DIR!;
        const dshDir = process.env.DSH_RUNTIME_DIR!;
        const arch = process.env.DSH_TARGET_ARCH!;
        const version = (JSON.parse(readFileSync("apps/desktop/package.json", "utf8")) as { version: string }).version;

        prepareDevelopmentProject({
          projectDir: dshDir,
          cliDir: join(workspaceDir, "apps", "cli"),
          hostDir: join(workspaceDir, "apps", "desktop-host"),
          dependencyDir: join(workspaceDir, "node_modules", ".pnpm", "node_modules"),
          release: {
            schemaVersion: 1,
            version,
            hostProtocolVersion: DESKTOP_HOST_PROTOCOL_VERSION,
            nodeVersion: process.env.ELECTRON_NODE_VERSION!,
            pnpmVersion: process.env.DSH_PNPM_VERSION!,
          },
          target: `linux-''${arch}` as "linux-x64",
        });
      '

    # Application icon for runtime window icon and desktop icon theme.
    iconSrc="apps/desktop/resources/icon-windows.png"
    install -Dm644 "$iconSrc" "$resourcesDir/icon.png"
    install -Dm644 "$iconSrc" "$out/share/icons/hicolor/1024x1024/apps/deepseek-harness.png"
    for size in 16 24 32 48 64 128 256 512; do
      mkdir -p "$out/share/icons/hicolor/''${size}x''${size}/apps"
      magick "$iconSrc" -resize "''${size}x''${size}" \
        "$out/share/icons/hicolor/''${size}x''${size}/apps/deepseek-harness.png"
    done

    makeShellWrapper ${lib.getExe electron} "$out/bin/deepseek-harness-desktop" \
      --set ELECTRON_FORCE_IS_PACKAGED 1 \
      --add-flags "$appDir" \
      --suffix PATH : ${
        lib.makeBinPath [
          bubblewrap
          xdg-utils
        ]
      } \
      --add-flags "\''${NIXOS_OZONE_WL:+\''${WAYLAND_DISPLAY:+--ozone-platform-hint=auto --enable-features=WaylandWindowDecorations --enable-wayland-ime=true --wayland-text-input-version=3}}" \
      ${lib.optionalString (commandLineArgs != "") "--add-flags ${lib.escapeShellArg commandLineArgs}"}

    runHook postInstall
  '';

  desktopItems = [
    (makeDesktopItem {
      name = "deepseek-harness";
      desktopName = "DeepSeek Harness";
      comment = finalAttrs.meta.description;
      exec = "deepseek-harness-desktop %U";
      icon = "deepseek-harness";
      categories = [ "Development" ];
      startupWMClass = "DeepSeek Harness";
      mimeTypes = [ "x-scheme-handler/dsh" ];
    })
  ];

  passthru = {
    updateScript = nix-update-script {
      # TODO: Drop after 1.0
      extraArgs = [
        "--version"
        "unstable"
      ];
    };
    tests = {
      cli-version = testers.testVersion {
        package = finalAttrs.finalPackage;
        command = "HOME=$TMPDIR ${finalAttrs.finalPackage}/share/deepseek-harness-desktop/resources/runtime/cli/bin/dsh --version";
      };
      runtime-payload = runCommand "${finalAttrs.pname}-runtime-payload" { } ''
        export HOME=$TMPDIR
        ELECTRON_RUN_AS_NODE=1 ${lib.getExe electron} --expose-internals \
          ${finalAttrs.finalPackage}/libexec/deepseek-harness-desktop/apps/desktop/tests/fixtures/runtime-payload-smoke.mjs \
          ${finalAttrs.finalPackage}/share/deepseek-harness-desktop/resources/app/dsh \
          ${finalAttrs.finalPackage}/share/deepseek-harness-desktop/resources/runtime
        touch "$out"
      '';
    };
  };

  meta = {
    description = "Desktop application for the DeepSeek Harness AI agent";
    longDescription = ''
      DeepSeek Harness Desktop is the official Electron desktop application for
      DeepSeek Harness (dsh), bundling the dsh runtime, web workspace UI, and
      supporting runtimes in a native desktop shell.
    '';
    homepage = "https://github.com/deepseek-ai/deepseek-harness";
    changelog = "https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v${finalAttrs.version}";
    license = lib.licenses.mit;
    mainProgram = "deepseek-harness-desktop";
    platforms = [
      "aarch64-linux"
      "x86_64-linux"
    ];
    maintainers = with lib.maintainers; [ Sha1rholder ];
  };
})
