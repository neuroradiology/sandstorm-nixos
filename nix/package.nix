{ lib
, stdenv
, fetchurl
, xz
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "sandstorm";

  # Sandstorm releases are identified by a build number, e.g.
  # https://dl.sandstorm.org/sandstorm-314.tar.xz
  # The current build for the dev channel is what install.sandstorm.org
  # resolves: https://install.sandstorm.org/dev?from=0&type=install_v2
  version = "314";

  # Kept separately because the NixOS module needs it to name the version
  # directory the launcher runs from (`<installDir>/sandstorm-<build>`).
  sandstormBuild = 314;

  src = fetchurl {
    url = "https://dl.sandstorm.org/sandstorm-${finalAttrs.version}.tar.xz";
    hash = "sha256-s38aV5JbTLhmu3ZW18TwnNjefHoe8e6YIGVvIaxvEFg=";
  };

  nativeBuildInputs = [ xz ];

  dontConfigure = true;
  dontBuild = true;

  # The bundle is a prebuilt chroot: it ships its own copy of glibc, its own
  # node, mongod, etc., and Sandstorm re-executes everything inside it. Any
  # fixup (patchShebangs, patchelf, strip) would break the image.
  dontFixup = true;
  dontStrip = true;

  unpackPhase = ''
    runHook preUnpack
    mkdir sandstorm
    tar -xJf "$src" -C sandstorm --strip-components=1
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall
    if [ ! -x sandstorm/sandstorm ]; then
      echo "sandstorm: unexpected bundle layout (no ./sandstorm launcher found)" >&2
      echo "The upstream tarball layout must have changed; please check the fetch." >&2
      exit 1
    fi
    mkdir -p "$out"
    cp -a sandstorm/. "$out/"
    runHook postInstall
  '';

  meta = {
    description = "Sandstorm Personal Cloud Server (self-hosted web app platform)";
    longDescription = ''
      Sandstorm is a self-hostable web app platform. This derivation unpacks the
      official, self-contained Sandstorm bundle (the same tarball that
      install.sandstorm.org downloads) unmodified. It is meant to be installed by
      the `services.sandstorm` NixOS module or by `nix run .#install`.
    '';
    homepage = "https://sandstorm.org";
    downloadPage = "https://dl.sandstorm.org/";
    license = lib.licenses.asl20; # Apache License 2.0
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "sandstorm";
  };
})
