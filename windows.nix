# Windows (mingw-NATIVE) standalone perl: the same single-binary embedded-@INC
# design as Linux/darwin, but cross-compiled to x86_64-w64-mingw32. Windows has
# no memfd, so the VFS materialises each /zip ZIP entry to a temp file and
# delegates to perl's real win32_{open,stat,lstat,access}, intercepted the same
# way the native build does it: by renaming those references in the LLVM IR, the
# engine's stand-in for `ld --wrap`. The interpreter is a real win32-native perl:
# nixpkgs' perl-cross cross only goes part-way, so `winfix.sh` (postConfigure)
# overlays the win32 OS/ABI config and wires the win32 host layer (win32/*.c)
# into libperl.
#
# Pipeline mirrors the native `mk`: A (treePerl) installs lib/perl5 with @INC
# pinned to /zip and Config scrubbed of /nix; B (vfsPerl) relinks the same perl
# with the win32 interceptions + the dispatcher's main (self-EOF VFS, no
# blob object), dropping lib/perl5 on disk; withUnpinEmbed stages that tree + the
# applet scripts + sitecustomize.pl and packs perl.exe's single EOF ZIP (aliases
# and man included).
{ ulib, applets }:
pkgs:
let
  lib = pkgs.lib;
  cross = pkgs.pkgsCross.mingwW64;
  prefix = cross.stdenv.cc.targetPrefix;          # x86_64-w64-mingw32-
  bperl = "${pkgs.buildPackages.perl}/bin/perl";  # native perl runs the wf_*.pl helpers
  winSrc = ./src/win;

  # perl-cross probes its target objects with readelf/objdump, which the
  # engine ships only as the `llvm` multitool, and the objects are bitcode.
  ep = ulib.enginePerl {
    inherit pkgs;
    sp = cross;
    introspectName = "unpin-perl-win-bc-introspect";
  };

  # ---- the win32-native perl base: drop the cross coreutils-mingw postPatch
  # (bakes a broken ${coreutils}/bin/pwd into Cwd.pm), apply the win32 patches
  # (inc-macro VFS, and Time::HiRes/Errno keyed on the target), and run winfix
  # after perl-cross configure.
  mkWinPerl = { buildPhase ? null, extraPostInstall ? "" }:
    cross.perl.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [
        ./patches/ext-re-static-aux.patch
        ./patches/perldoc-no-pager-stdout.patch
        ./patches/perl-inc-macro-vfs-fixed-inc.patch
        ./patches/time-hires-win32-target-osname.patch
        ./patches/errno-win32-target-osname.patch
      ];
      # nixpkgs' cross postPatch minus its Cwd.pm /bin/pwd rewrite (Windows Cwd
      # uses Win32 APIs; the rewrite only dragged the failing coreutils-mingw
      # build). The rest stays: the cpp `-E -P` fix, and the CPAN distributions
      # nixpkgs bumps for CVEs (HTTP-Tiny, Compress-Raw-*, IO-Compress…), which
      # the other targets ship. Dropping the text is not enough, the coreutils
      # edge lives in the string context — same cut as flake.nix's
      # crossBasePostPatch.
      postPatch =
        let
          b = old.postPatch or "";
          plain = builtins.unsafeDiscardStringContext;
          cwd = plain ''
            substituteInPlace dist/PathTools/Cwd.pm \
              --replace "/bin/pwd" '${cross.coreutils}/bin/pwd'
          '';
        in
        assert lib.hasInfix cwd (plain b);
        builtins.appendContext
          (builtins.replaceStrings [ cwd ] [ "" ] (plain b))
          (lib.filterAttrs (k: _: !(lib.hasInfix "-coreutils-" k)) (builtins.getContext b));
      # perl-cross picks extensions from probes that link against the C library
      # alone. socket() lives in ws2_32 and mingw has no langinfo.h, so Socket and
      # I18N::Langinfo would be dropped although win32 perl builds both (Langinfo
      # via perl_langinfo.h). The values only gate extension selection: winfix's
      # config.gc overlay sets the real d_*/i_* afterwards. Sys::Syslog rides the
      # same d_socket gate but stays out: its Windows backend needs
      # Win32::EventLog, which is not core, and its Makefile.PL keys the win32
      # files on the build host's $^O.
      configureFlags = (old.configureFlags or [ ]) ++ [
        "-Dd_socket=define"
        "-Di_langinfo=define"
        "-Dd_nl_langinfo=define"
        "--disable-mod=Sys-Syslog"
      ];
      preConfigure = (old.preConfigure or "") + ''
        export READELF="${ep.bcIntrospect} readelf"
        export OBJDUMP="${ep.bcIntrospect} objdump"
      '';
      postConfigure = (old.postConfigure or "") + ''
        echo "=== unpin winfix (win32-native + /zip @INC) ==="
        NPERL=${bperl} bash ${winSrc}/winfix.sh ${winSrc}
        # nixpkgs' preConfigure rewrites this to use the dynamic system zlib
        # (-> a zlib1.dll import). Flip it back to the distribution default so
        # Compress::Raw::Zlib statically folds its bundled zlib-src instead,
        # keeping perl.exe a self-contained single binary (system DLLs only).
        sed -i -E 's#^BUILD_ZLIB.*#BUILD_ZLIB = True#; s#^(ZLIB_INCLUDE|ZLIB_LIB|INCLUDE|LIB)[[:space:]].*#\1 = ./zlib-src#' \
          ./cpan/Compress-Raw-Zlib/config.in
      '';
      postInstall = (old.postInstall or "") + scrubNix + extraPostInstall;
    } // lib.optionalAttrs (buildPhase != null) { inherit buildPhase; });

  # Strip /nix/store paths out of Config_heavy.pl/Config.pm before they reach the
  # embed (same regex as native). Runs in build A so the payload carries zero nix refs.
  scrubNix = ''
    find "$out"/lib/perl5 \( -name 'Config_heavy.pl' -o -name 'Config.pm' \) | while read -r f; do
      sed -i -E "s#/nix/store/[a-z0-9]{32}-[^ '\":]*#/unpin#g" "$f"
    done
  '';

  # ---- A: harvest build (installs lib/perl5; no VFS, no wraps) ----
  treePerl = mkWinPerl { };

  # ---- runtime stage for withUnpinEmbed: the @INC tree (<ver>/...) + applet
  # scripts (bin/<x>, shebang scrubbed to /zip/bin/perl so no /nix path leaks)
  # + sitecustomize.pl (<ver>/site_perl/...). The nix-lib embed packs it into
  # perl.exe's single EOF ZIP (zstd method 93 against the shared ".unpin/zdict"
  # dict it trains). The VFS strips the "/zip/" mount prefix on lookup, so ZIP
  # keys are root-relative. Same container layout as the Linux/darwin backends.
  winIncStage = ''
    cp -r ${treePerl}/lib/perl5/. "$__unpin_stage/"
    chmod -R u+w "$__unpin_stage"
    __ver=$(ls "$__unpin_stage" | grep -E '^[0-9]' | head -1)
    mkdir -p "$__unpin_stage/bin" "$__unpin_stage/$__ver/site_perl"
    for __a in ${lib.escapeShellArgs applets}; do
      sed '1s|^#!.*|#!/zip/bin/perl|' "${treePerl}/bin/$__a" > "$__unpin_stage/bin/$__a"
    done
    cp ${winSrc}/sitecustomize_win.pl "$__unpin_stage/$__ver/site_perl/sitecustomize.pl"
    find "$__unpin_stage" -type f \( -name '*.a' -o -name '*.h' -o -name '*.ld' \
      -o -path '*/CORE/*' \) -delete
    # scrub any residual /nix store path out of every staged text file (the
    # treePerl Config scrub runs upstream): the STORED shared dict would else
    # bake store-path hashes verbatim, retained by nix as spurious refs.
    grep -rlI '/nix/store/' "$__unpin_stage" 2>/dev/null | while read -r f; do
      sed -i -E "s#/nix/store/[a-z0-9]{32}-[^ '\":]*#/unpin#g" "$f"
    done
  '';

  vfsObj = cross.stdenv.mkDerivation {
    name = "perl-vfs-win-o";
    dontUnpack = true;
    buildPhase = ''
      $CC -O2 -std=gnu17 -DMINIZ_USE_ZSTD -DUNPIN_VFS_SELF -DUNPIN_VFS_DIRS -I${ulib.vfsCore} -c ${ulib.vfsCore}/vfs.c -o vfs.o
      $CC -O2 -std=gnu17 -DMINIZ_USE_ZSTD -I${ulib.vfsCore} -c ${ulib.vfsCore}/miniz.c -o miniz.o
      $CC -O2 -std=gnu17 -DMINIZ_USE_ZSTD -DUNPIN_ZSTD_VENDORED -I${ulib.vfsCore} -c ${ulib.vfsCore}/unpin_zstd.c -o unpin_zstd.o
    '';
    installPhase = ''mkdir -p $out; cp vfs.o miniz.o unpin_zstd.o $out/'';
  };

  dispatchObj = cross.stdenv.mkDerivation {
    name = "perl-dispatch-win-o";
    dontUnpack = true;
    # -D__wrap_main=main: the CRT's `main` reference is in a native object no IR
    # rewrite reaches, so the dispatcher takes the name and perlmain's own main
    # becomes __real_main in the IR (see the relink below).
    buildPhase = ''$CC -O2 -std=gnu17 -D__wrap_main=main -c ${winSrc}/dispatch_win.c -o dispatch.o'';
    installPhase = ''mkdir -p $out; cp dispatch.o $out/'';
  };

  # ---- B: embedded build. A normal `make` first (so XS link-lib probes and
  # ext.libs are generated cleanly — injecting our objects via NIX_LDFLAGS would
  # corrupt those probes and drop -lz/-lm). Then relink ONLY perl.exe with our
  # objects (vfs.o, miniz.o, unpin_zstd.o, dispatch.o; self-EOF, no blob object),
  # reusing the exact link the perl$x rule would run (captured with `make -n
  # perl`, so LDFLAGS/LIBS/static.list/ext.libs all match).
  #
  # The win32_* interceptions used to be `ld --wrap`. Under the engine every
  # object is bitcode and the multicall module replays this link with `ld.lld -r`,
  # which carries no --wrap flags, so the same binding is done in the IR: the
  # object that DEFINES a wrapped name renames it (and its own calls) to
  # __real_*, every other object points at __wrap_* — exactly what --wrap does,
  # since it never redirects a reference inside the defining object. vfs.c keeps
  # both spellings, so the shims are unchanged.
  vfsPerl = (mkWinPerl {
    extraPostInstall = dropAndAlias;
    buildPhase = ''
      runHook preBuild
      make -j$NIX_BUILD_CORES
      echo "=== unpin VFS relink of perl.exe ==="
      rm -f perl perl.exe
      relink=$(make -n perl | grep -E -- '-o perl ' | tail -1)
      test -n "$relink" || { echo "could not capture perl link command"; exit 1; }

      MT=${ep.multitool}
      ${ep.vfsShellFns}
      # opendir too: perldoc lists /zip directories.
      WRAPPED="win32_open win32_stat win32_lstat win32_access win32_opendir"

      # ld --wrap, in the IR. $2.. are the names to bind in bitcode object $1.
      irwrap() {
        local o="$1"; shift
        isbc "$o" || return 0
        local defs sedargs=() s
        defs=$($MT nm --defined-only "$o" 2>/dev/null | awk '{print $NF}')
        for s in "$@"; do
          if printf '%s\n' "$defs" | grep -qx "$s"; then
            sedargs+=(-e "s/@$s\\b/@__real_$s/g")
          else
            sedargs+=(-e "s/@$s\\b/@__wrap_$s/g")
          fi
        done
        $MT opt -S "$o" -o "$o.ll"
        sed -i "''${sedargs[@]}" "$o.ll"
        $MT opt "$o.ll" -o "$o"
        rm -f "$o.ll"
      }

      # Every bitcode member of every archive the link reads (libperl.a plus the
      # static XS archives in static.list): any of them can call win32_open.
      irwrapArchive() {
        local a; a=$(readlink -f "$1"); local d; d=$(mktemp -d)
        ( cd "$d" && $MT ar x "$a" )
        for o in "$d"/*; do [ -f "$o" ] || continue; irwrap "$o" $WRAPPED; done
        rm -f "$a" && $MT ar rcs "$a" "$d"/*
        rm -rf "$d"
      }
      for a in $(printf '%s\n' $relink | grep -E '\.a$'); do
        [ -f "$a" ] && irwrapArchive "$a"
      done
      for o in $(printf '%s\n' $relink | grep -E '\.o$'); do
        [ -f "$o" ] && irwrap "$o" $WRAPPED
      done
      # perlmain's main steps aside for the dispatcher's (see dispatchObj).
      if isbc perlmain.o; then
        $MT opt -S perlmain.o -o perlmain.ll
        sed -i -e 's/@main\b/@__real_main/g' perlmain.ll
        $MT opt perlmain.ll -o perlmain.o
        rm -f perlmain.ll
      fi

      OBJS="${vfsObj}/vfs.o ${vfsObj}/miniz.o ${vfsObj}/unpin_zstd.o ${dispatchObj}/dispatch.o"
      relink="''${relink/-o perl /-o perl $OBJS }"
      echo "RELINK: $relink"
      eval "$relink"
      test -f perl.exe || { echo "relink produced no perl.exe"; exit 1; }
      runHook postBuild
    '';
  }).overrideAttrs (o: {
    pname = "perl";
    meta = (cross.perl.meta or { }) // { mainProgram = "perl"; };
    # The relink takes these by path, so the license walk does not reach them.
    passthru = (o.passthru or { }) // { unpinComponents = [ vfsObj dispatchObj ]; };
  });

  # The @INC tree + applet scripts are embedded; ship none on disk. Drop the
  # /nix-shebanged standalone bin scripts and expose the applets as transient
  # symlinks to perl.exe — withAliases harvests their names into the ZIP's
  # `unpin/aliases` and then deletes them (the unpin installer recreates the
  # commands as .cmd wrappers on the target). dispatch.o keys on argv[0], so each
  # name runs its applet.
  dropAndAlias = ''
    rm -rf "$out/lib/perl5"
    find "$out/bin" -maxdepth 1 -type f ! -name 'perl.exe' ! -name 'perl5.*.exe' -delete
    for __a in ${lib.escapeShellArgs applets}; do
      ln -sf perl.exe "$out/bin/$__a"
    done
  '';
in
# The PRISTINE win32 VFS perl base + the embed spec consumed by
# mkStandaloneFlake's runtimeEmbed.windows → unpinEmbedWrap (the single embed
# path): @INC runtime tree + applet alias harvest (auto from the bin/ symlinks
# dropAndAlias leaves); man comes from mkStandaloneFlake's defaults (the
# version-locked nixpkgs perl man graft).
{
  base = vfsPerl;
  embed = {
    runtimeStage = winIncStage;
  };
}
