{
  lib,
  stdenv,
  rustPlatform,
  fetchurl,
  fetchFromGitHub,
  autoPatchelfHook,
  makeWrapper,
  writeShellApplication,
  nix,
  curl,
  jq,
  gnused,
  coreutils,
  libGL,
  libxkbcommon,
  wayland,
  libdecor,
  libX11,
  libXcursor,
  libXi,
  libXrandr,
  libXxf86vm,
  libxcb,
  libXext,
  libXrender,
  prebuilt ? false,
  cores ? 2,
}:
let
  version = "0.13.0";
  sourceHash = "sha256-hXFqh9OKWQ5jd+e9kI7ueGagIZv9VJ+x+OwTM67gv2I=";
  cargoHash = "sha256-1s80ZGietzHDv+NrQdSdYPzg9QWETyeoVwDHcvuLtlk=";

  prebuiltHashes = {
    x86_64-linux = "sha256-jls/8UMoyu1+onmEgBsIH7Tt9VBZJtF9STXXQW9fdB0=";
    aarch64-linux = "sha256-Z1hMFlplzv9rX4yGlHfqU4Q2aSCw0EnIL0O/+Rn9ql0=";
  };

  system = stdenv.hostPlatform.system;

  releaseArch =
    if system == "x86_64-linux" then
      "x86_64"
    else if system == "aarch64-linux" then
      "aarch64"
    else
      throw "m-flasher: unsupported system ${system}";

  prebuiltHash =
    prebuiltHashes.${system} or (throw "m-flasher: no prebuilt release for ${system}");

  sourceRepo = fetchFromGitHub {
    owner = "tidelands";
    repo = "m-flasher";
    tag = "v${version}";
    hash = sourceHash;
  };

  libraries = [
    stdenv.cc.cc.lib
    libGL
    libxkbcommon
    wayland
    libdecor
    libX11
    libXcursor
    libXi
    libXrandr
    libXxf86vm
    libxcb
    libXext
    libXrender
  ];

  updateScript = writeShellApplication {
    name = "update-m-flasher";
    runtimeInputs = [
      nix
      curl
      jq
      gnused
      coreutils
    ];
    text = ''
      repo_root=$(pwd)
      package_file=''${PACKAGE_FILE:-$repo_root/packages/m-flasher.nix}

      current_version=$(sed -n -E 's/^[[:space:]]*version = "([^"]*)";/\1/p' "$package_file" | head -n 1)

      if [[ $# -ge 1 ]]; then
        new_version=''${1#v}
      else
        tag=$(curl -fsSL https://api.github.com/repos/tidelands/m-flasher/releases/latest | jq -r '.tag_name')
        new_version=''${tag#v}
      fi

      if [[ -z "$new_version" || "$new_version" == "null" ]]; then
        echo "Failed to determine the latest m-flasher version" >&2
        exit 1
      fi

      if [[ "$new_version" == "$current_version" ]]; then
        echo "m-flasher is already at version $current_version"
        exit 0
      fi

      prefetch_sri() {
        local hash
        if [[ $1 == --unpack ]]; then
          shift
          hash=$(nix-prefetch-url --unpack --type sha256 "$1")
        else
          hash=$(nix-prefetch-url --type sha256 "$1")
        fi
        nix hash convert --hash-algo sha256 --to sri "$hash"
      }

      source_hash=$(prefetch_sri --unpack "https://github.com/tidelands/m-flasher/archive/refs/tags/v$new_version.tar.gz")
      x86_64_hash=$(prefetch_sri "https://github.com/tidelands/m-flasher/releases/download/v$new_version/m-flasher-$new_version-linux-x86_64.tar.gz")
      aarch64_hash=$(prefetch_sri "https://github.com/tidelands/m-flasher/releases/download/v$new_version/m-flasher-$new_version-linux-aarch64.tar.gz")

      tmp_file=$(mktemp "''${package_file}.XXXXXX")
      trap 'rm -f "$tmp_file"' EXIT
      cp "$package_file" "$tmp_file"

      replace_attr() {
        local name=$1 value=$2
        sed -i -E "s|^([[:space:]]*''${name}[[:space:]]*=[[:space:]]*\")[^\"]*(\";)|\1''${value}\2|" "$tmp_file"
        grep -Fq "$value" "$tmp_file" || {
          echo "Failed to update $name in $package_file" >&2
          exit 1
        }
      }

      replace_attr version "$new_version"
      replace_attr sourceHash "$source_hash"
      replace_attr cargoHash "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
      replace_attr x86_64-linux "$x86_64_hash"
      replace_attr aarch64-linux "$aarch64_hash"

      system=$(nix eval --impure --raw --expr 'builtins.currentSystem')
      expression="
        let
          flake = builtins.getFlake \"path:$repo_root\";
          pkgs = import flake.inputs.nixpkgs {
            system = \"$system\";
            config.allowUnfree = true;
          };
        in
        (pkgs.callPackage $tmp_file { prebuilt = false; }).m-flasher
      "

      set +e
      build_output=$(nix build --impure --no-link --max-jobs 1 --expr "$expression" 2>&1)
      build_status=$?
      set -e

      cargo_hash=$(printf '%s\n' "$build_output" | sed -n -E 's/.*got:[[:space:]]*(sha256-[^[:space:]]*).*/\1/p' | head -n 1)
      if [[ $build_status -eq 0 || -z "$cargo_hash" ]]; then
        printf '%s\n' "$build_output" >&2
        echo "Failed to determine cargoHash for m-flasher $new_version" >&2
        exit 1
      fi

      replace_attr cargoHash "$cargo_hash"
      chmod --reference="$package_file" "$tmp_file"
      mv "$tmp_file" "$package_file"
      trap - EXIT

      echo "Updated m-flasher to $new_version"
    '';
  };

  commonMeta = {
    description = "Firmware backup and flasher for M-VAVE FM-1 and SMK-37 synthesizers";
    homepage = "https://github.com/tidelands/m-flasher";
    changelog = "https://github.com/tidelands/m-flasher/releases/tag/v${version}";
    license = with lib.licenses; [
      mit
      ofl
    ];
    mainProgram = "m-flasher";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    maintainers = [ "ninjack-dev" ];
  };

  buildFromSource = { cores }:
    rustPlatform.buildRustPackage (finalAttrs: {
      pname = "m-flasher";
      inherit version;
      src = sourceRepo;
      inherit cargoHash;

      # Keep parallel rustc jobs bounded so builds do not starve the desktop.
      NIX_BUILD_CORES = toString cores;

      nativeBuildInputs = [ makeWrapper ];
      buildInputs = libraries;

      postInstall = ''
        install -Dm644 linux/70-m-flasher.rules \
          $out/lib/udev/rules.d/70-m-flasher.rules
      '';

      postFixup = ''
        wrapProgram $out/bin/m-flasher \
          --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath libraries}
      '';

      passthru.updateScript = lib.getExe updateScript;
      meta = commonMeta;
    });

  buildPrebuilt = stdenv.mkDerivation (finalAttrs: {
    pname = "m-flasher";
    inherit version;

    src = fetchurl {
      url = "https://github.com/tidelands/m-flasher/releases/download/v${finalAttrs.version}/m-flasher-${finalAttrs.version}-linux-${releaseArch}.tar.gz";
      hash = prebuiltHash;
    };

    nativeBuildInputs = [
      autoPatchelfHook
      makeWrapper
    ];
    buildInputs = libraries;

    installPhase = ''
      runHook preInstall

      install -Dm755 m-flasher $out/bin/m-flasher
      install -Dm644 70-m-flasher.rules $out/lib/udev/rules.d/70-m-flasher.rules
      install -Dm644 m-flasher.png \
        $out/share/icons/hicolor/256x256/apps/io.github.jvitkauskas.m-flasher.png

      install -Dm644 ${sourceRepo}/linux/package/modules-load.conf \
        $out/lib/modules-load.d/m-flasher.conf
      install -Dm644 ${sourceRepo}/linux/package/io.github.jvitkauskas.m-flasher.desktop \
        $out/share/applications/io.github.jvitkauskas.m-flasher.desktop
      install -Dm644 ${sourceRepo}/linux/package/io.github.jvitkauskas.m-flasher.metainfo.xml \
        $out/share/metainfo/io.github.jvitkauskas.m-flasher.metainfo.xml
      install -Dm644 ${sourceRepo}/linux/package/m-flasher.1 \
        $out/share/man/man1/m-flasher.1
      install -Dm644 ${sourceRepo}/README.md $out/share/doc/m-flasher/README.md
      install -Dm644 ${sourceRepo}/LICENSE $out/share/licenses/m-flasher/LICENSE

      runHook postInstall
    '';

    postFixup = ''
      wrapProgram $out/bin/m-flasher \
        --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath libraries}
    '';

    passthru.updateScript = lib.getExe updateScript;
    meta = commonMeta // {
      sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    };
  });

  mkMFlusher = args:
    if args.prebuilt then
      buildPrebuilt
    else
      buildFromSource { inherit (args) cores; };
in
{
  m-flasher = lib.makeOverridable mkMFlusher {
    inherit prebuilt cores;
  };
}
