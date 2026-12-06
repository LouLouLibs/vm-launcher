# OCI image of a guest's tool set, for hosts that run containers (Apptainer
# under Slurm) instead of microVMs (#18).
#
# `mkImage { tools; rPackages ? []; extraModules ? []; }` resolves each tool
# name the way the guest does, `pkgs.${name}`, through the same NixOS module
# evaluation as `mkGuest`. So a site's `nixpkgs.overlays` in `extraModules`
# apply unchanged, and a name means the same package in the image as in the
# microVM. Only the guest's `pkgs` is used; nothing of its system closure is
# built.
#
# The image is built where Nix is (the site's CI) and pushed to a registry;
# the cluster only runs `apptainer pull docker://...`.
{ lib, mkGuest, vmLauncherPkg }:
{ name ? "vm-launcher-tools"
, tag ? "latest"
, tools
, rPackages ? [ ]
, extraModules ? [ ]
}:
let
  pkgs = (mkGuest { inherit extraModules; }).pkgs;

  toolPkgs = map (n: pkgs.${n}) (lib.unique tools);

  # Same wrapper as the guest's policy.r.packages: bare R has no library path.
  rWithPkgs = pkgs.rWrapper.override {
    packages = map (n: pkgs.rPackages.${n}) rPackages;
  };

  # Just the proxy binary. The launcher package lists its OCaml libraries
  # as propagatedBuildInputs, which would pull every one of them (with
  # -dev and -doc outputs) into the image although the executable is
  # linked statically against them; a copy keeps only what it references
  # at run time (libc, gmp, libev, ...).
  egressProxy = pkgs.runCommand "vm-egress-proxy" { } ''
    install -Dm755 ${vmLauncherPkg}/bin/vm-egress-proxy $out/bin/vm-egress-proxy
  '';

  # Always present, whatever the policy lists: a shell, coreutils, the CA
  # bundle, and vm-egress-proxy (the apptainer backend runs it on the host
  # side of the cage from this same image, so its version matches).
  #
  # Plus what any NixOS system (so the microVM guest) has whatever the policy
  # says: archives, diff, curl, file, hostname. grep/find/awk are left to
  # the policy (rg, fd, mlr/xan are the usual picks).
  base = with pkgs; [
    bashInteractive coreutils cacert egressProxy
    diffutils gnutar gzip xz unzip curl file hostname
  ];

  # nix-ld, as the guest enables it: a loader at the standard path, so
  # generic-Linux binaries (uv's python-build-standalone CPython, prebuilt
  # wheels' helpers, juliaup's Julia) start. NIX_LD / NIX_LD_LIBRARY_PATH in
  # Env point it at the real glibc loader and the same libraries as the guest.
  nixLdRoot = pkgs.runCommand "nix-ld-root" { } ''
    mkdir -p $out/lib64
    ln -s ${pkgs.nix-ld}/libexec/nix-ld $out/lib64/ld-linux-x86-64.so.2
  '';
  nixLdLibs = pkgs.buildEnv {
    name = "nix-ld-libs";
    paths = with pkgs; [ stdenv.cc.cc.lib zlib openssl.out curl.out ];
    ignoreCollisions = true;
    pathsToLink = [ "/lib" ];
    extraPrefix = "/share/nix-ld";
  };

  # fontconfig with a font and a config: without them ImageMagick cannot
  # draw text ("unable to read font"). The cache goes under $HOME/.cache.
  fontsConf = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
  # ImageMagick's default font is Helvetica, which its own type maps send to
  # Ghostscript font files that are not here ("unable to read font `'"), so a
  # bare `-annotate` or `montage -label` fails. Map Helvetica to DejaVu Sans.
  magickConfig = pkgs.writeTextDir "type.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <typemap>
      <type name="Helvetica" fullname="DejaVu Sans" family="Helvetica" foundry="DejaVu"
        weight="400" style="normal" stretch="normal" format="truetype"
        glyphs="${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSans.ttf"/>
    </typemap>
  '';

  # One merged /bin and /share. Collisions between tools (two packages
  # shipping the same helper) are not an error here, as on the guest PATH.
  root = pkgs.buildEnv {
    name = "${name}-root";
    paths = base ++ [ nixLdLibs ] ++ toolPkgs ++ lib.optional (rPackages != [ ]) rWithPkgs;
    pathsToLink = [ "/bin" "/share" ];
    ignoreCollisions = true;
  };

  caBundle = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
in
pkgs.dockerTools.buildLayeredImage {
  inherit name tag;
  contents = [
    root
    nixLdRoot
    pkgs.dockerTools.usrBinEnv       # /usr/bin/env, for `#!/usr/bin/env` scripts
    pkgs.dockerTools.caCertificates  # /etc/ssl/certs
    pkgs.dockerTools.fakeNss         # /etc/passwd, /etc/group (Apptainer overlays its own)
  ];
  # /work is the bind target for the project share; /tmp must exist and be
  # world-writable for tools that ignore $TMPDIR.
  #
  # fakeNss's /etc/passwd and /etc/group are symlinks into the store; Apptainer
  # only appends the running user to a regular file ("passwd file doesn't
  # exist in container"), and without that entry whoami, ssh and anything else
  # that looks the user up fail. Make them real files.
  extraCommands = ''
    mkdir -p work tmp
    chmod 1777 tmp
    for f in etc/passwd etc/group; do
      if [ -L "$f" ]; then
        cp --remove-destination "$(readlink -f "$f")" "$f"
        chmod 644 "$f"
      fi
    done
  '';
  config = {
    Cmd = [ "/bin/bash" ];
    WorkingDir = "/work";
    Env = [
      "PATH=/bin:/usr/bin"
      "SSL_CERT_FILE=${caBundle}"
      "NIX_SSL_CERT_FILE=${caBundle}"
      "CURL_CA_BUNDLE=${caBundle}"
      "REQUESTS_CA_BUNDLE=${caBundle}"
      "NIX_LD=${pkgs.stdenv.cc.bintools.dynamicLinker}"
      "NIX_LD_LIBRARY_PATH=/share/nix-ld/lib"
      "FONTCONFIG_FILE=${fontsConf}"
      "MAGICK_CONFIGURE_PATH=${magickConfig}"
    ];
  };
  # Large tool sets (TeX, Julia) share most store paths between rebuilds;
  # many layers keep a re-pull to the paths that changed.
  maxLayers = 100;
}
