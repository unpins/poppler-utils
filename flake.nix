{
  description = "poppler-utils (pdfinfo, pdftotext, pdftoppm, …) as a single self-contained binary";

  nixConfig = {
    extra-substituters = [ "https://unpins.cachix.org" ];
    extra-trusted-public-keys = [ "unpins.cachix.org-1:DDaShjbZ8VvcqxeTcAU3kV9vxZQBlyb7V/uLBHfTynI=" ];
  };

  inputs.unpins-lib.url = "github:unpins/nix-lib";

  # poppler's 12 CLI utilities folded into one argv[0]-dispatching binary by the
  # engine's bitcode self-fold, built fully static for 6 Linux arches + Windows
  # + 2 macOS. The base poppler config (./poppler.nix) turns off only the
  # static-incompatible bits (NSS/GPGME signatures) and the unused glib/cpp
  # bindings; curl URL-loading is kept. The CMap/encoding data (poppler-data)
  # rides in the binary's runtime ZIP (./poppler-data-vfs.patch).
  outputs = { self, unpins-lib }:
    let
      ulib = unpins-lib.lib;
      data = {
        root = "/__unpins_poppler__";
        # On Windows vfs.c matches this by strstr, so a backslashed path still
        # resolves.
        marker = "__unpins_poppler__";
        # Arch-independent: the build platform's copy serves every target.
        tree = pkgs: pkgs.buildPackages.runCommand "poppler-data-tree" { } ''
          mkdir -p $out
          cp -r ${pkgs.buildPackages.poppler_data}/share/poppler/{nameToUnicode,cidToUnicode,unicodeMap,cMap} $out/
        '';
      };
      stage = pkgs: base: {
        runtimeStage = ''
          cp -a ${data.tree pkgs}/. "$__unpin_stage/"
          chmod -R u+w "$__unpin_stage"
        '';
      };
    in
    ulib.mkStandaloneFlake {
      inherit self;
      name = "poppler-utils";
      # poppler's utils use `-v` for version (a bare `--version` is parsed as a
      # filename), so smoke on `-v` -> "pdfinfo version <x.y.z>".
      smoke = [ "--unpin-program=pdfinfo" "-v" ];
      smokePattern = "version 2[0-9]\\.";

      # Engine + bitcode self-fold on every target: build poppler-utils with the
      # unpin-llvm engine (→ libc++) and self-fold the 12 pdf* utils into one
      # binary. C++ → requires.cxx.
      engine = "unpin-llvm";
      multicall = {
        windows = true;
        programs = [
          { name = "pdfattach"; }
          { name = "pdfdetach"; }
          { name = "pdffonts"; }
          { name = "pdfimages"; }
          { name = "pdfinfo"; }
          { name = "pdfseparate"; }
          { name = "pdftocairo"; }
          { name = "pdftohtml"; }
          { name = "pdftoppm"; }
          { name = "pdftops"; }
          { name = "pdftotext"; }
          { name = "pdfunite"; }
        ];
        requires.cxx = true;
        runtimeDataRoot = data.tree;
        # The 12 utils share one libpoppler; folding per program gave each of
        # them its own copy. Fold the shared archives once instead.
        foldSharedArchives = true;
        # The `.exe` still names the on-disk poppler-data tree even though it
        # reads the embedded one — a path that exists on no Windows machine, and
        # 6 MB of closure behind a 13 MB binary. (Linux and macOS do not
        # reference it at all; this only ever fires on the mingw artifact. It
        # belongs to `multicall`, not the flake's top level: the mega path reads
        # `multicall.removeReferences` and ignores the outer one.)
        removeReferences = [ "poppler-data" ];
        # darwin: the bitcode self-fold relinks the 12 utils from the captured
        # link inputs, but the capture records only `-l`/`-L` (not `-framework`),
        # so the Quartz frameworks cairo-quartz-font.c.o references (CGContext*,
        # CoreText) must be named here for the final fold link too — same list
        # poppler.nix's per-util NIX_LDFLAGS carries. darwin-only in effect (the
        # fold gates `-framework` on isDarwinHost); a no-op on Linux/Windows.
        requires.frameworks = [
          "ApplicationServices"
          "CoreGraphics"
          "CoreText"
          "CoreFoundation"
          # curl's darwin proxy resolver (SCDynamicStoreCopyProxies) +
          # CoreServices, which its per-util link names via libcurl's deps.
          "CoreServices"
          "SystemConfiguration"
        ];
      };

      # The utils are C++; the engine links its own libc++ statically on every
      # target (requires.cxx above).
      #
      # On macOS the cairo/text-render chain needs nix-lib's cross-within-darwin
      # fixes (glib/fontconfig/graphite2) plus the local cairo override below.
      build = pkgs:
        let
          host = pkgs.stdenv.hostPlatform;
          # darwin-x86_64 on CI (arm64 runner) and the local aarch64 check (Intel
          # Mac) are crosses; that path needs cairo's ipc fix (below).
          isCrossDarwin = host.isDarwin
            && !(pkgs.stdenv.buildPlatform.canExecute host);
        in
        # pkgsStatic already builds with the engine stdenv set-wide; the self-fold
        # packs the 12 utils into one binary. Only the per-platform dep fixes
        # below differ.
        let
          sp = pkgs.pkgsStatic.extend (final: prev: {
            poppler-utils = prev.poppler-utils.overrideAttrs (o: {
              # Upstream's ctest tests belong to the glib/cpp/Qt bindings, all
              # off here: the suite finds no tests.
              doCheck = false;
              # So check the one thing that is ours and that `-v` cannot see:
              # a PDF that needs the CMap/encoding tree must still extract with
              # the tree read from the binary. The runtime ZIP is attached after
              # the fold, so pdftotext gets one here, as unpinEmbedWrap would.
              # Two files, written here rather than shipped, because poppler
              # reconstructs a missing xref — the second one names a predefined
              # CMap (UniJIS-UCS2-H) with no embedded font, so its text can only
              # come out if the embedded tree is reachable.
              doInstallCheck = pkgs.stdenv.buildPlatform.canExecute
                pkgs.pkgsStatic.stdenv.hostPlatform;
              nativeInstallCheckInputs = [ pkgs.buildPackages.zip ];
              installCheckPhase = ''
                runHook preInstallCheck
                ( cd ${data.tree pkgs} && zip -q -r -X "$OLDPWD/data.zip" . )
                cat "$out/bin/pdftotext" data.zip > pdftotext
                chmod +x pdftotext
                zip -q -A pdftotext
                cat > ascii.pdf <<"PDFEOF"
%PDF-1.4
1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj
4 0 obj << /Length 46 >>
stream
BT /F1 12 Tf 10 50 Td (embedded data ok) Tj ET
endstream
endobj
5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj
trailer << /Size 6 /Root 1 0 R >>
%%EOF
PDFEOF
                cat > cjk.pdf <<"PDFEOF"
%PDF-1.4
1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 120] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj
4 0 obj << /Length 43 >>
stream
BT /F1 20 Tf 20 60 Td <65E5672C8A9E> Tj ET
endstream
endobj
5 0 obj << /Type /Font /Subtype /Type0 /BaseFont /KozMinPr6N-Regular /Encoding /UniJIS-UCS2-H /DescendantFonts [6 0 R] >> endobj
6 0 obj << /Type /Font /Subtype /CIDFontType0 /BaseFont /KozMinPr6N-Regular /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> /FontDescriptor 7 0 R /DW 1000 >> endobj
7 0 obj << /Type /FontDescriptor /FontName /KozMinPr6N-Regular /Flags 4 /FontBBox [-437 -340 1147 1317] /ItalicAngle 0 /Ascent 1317 /Descent -349 /CapHeight 742 /StemV 80 >> endobj
trailer << /Size 8 /Root 1 0 R >>
%%EOF
PDFEOF
                # Into files, not a pipe: `grep -q` closes the pipe on its
                # first match, pdftotext dies of SIGPIPE, and pipefail then
                # fails the phase with nothing printed.
                ./pdftotext ascii.pdf - > ascii.out
                ./pdftotext cjk.pdf -   > cjk.out
                cat ascii.out cjk.out
                grep -q "embedded data ok" ascii.out
                grep -q "$(printf '\346\227\245\346\234\254\350\252\236')" cjk.out
                # TIFF output: the file must open with a TIFF byte-order mark.
                "$out/bin/pdftoppm" -tiff -r 20 ascii.pdf page
                case "$(head -c 4 page-1.tif | od -An -tx1 | tr -d ' ')" in
                  49492a00|4d4d002a) ;;
                  *) echo "page-1.tif is not a TIFF"; exit 1 ;;
                esac
                runHook postInstallCheck
              '';
            });

            # poppler's ENABLE_BOOST (Splash perf, `boost::container::small_vector`)
            # is HEADER-ONLY: cmake links `Boost::boost`, the header INTERFACE target
            # (include dirs, no library), so NO boost archive is ever referenced.
            # Don't build the static-musl boost at all — its whole ~30-lib compile
            # would be discarded, and it ships libboost_stacktrace_from_exception.a
            # (a deliberate __cxa_allocate_exception INTERPOSER) which the self-fold's
            # multicallExternalDepDirs would glob from `lib/*.a` and force-link →
            # `duplicate symbol` vs libc++abi. Hand poppler the build platform's
            # headers and cmake config ONLY: no archive for the glob to find (the
            # build boost's libboost_exception.a and libboost_test_exec_monitor.a
            # are x86_64 and break a cross link), and on a cross no target boost,
            # which would be a full build on a cross gcc for headers that are the
            # same everywhere.
            boost = let b = pkgs.buildPackages.boost; in
              pkgs.buildPackages.runCommand "boost-headers-${b.version}" { } ''
                mkdir -p $out/lib/cmake
                ln -s ${b.dev}/include $out/include
                ln -s ${b.dev}/lib/cmake/{Boost,boost_headers,BoostDetectToolset}-* $out/lib/cmake/
              '';
          } // (if host.isDarwin then {
            # darwin: the cairo/text-render chain needs nix-lib's cross-within-
            # darwin fixes (glib/graphite2/fontconfig — same set rsvg-convert/ffmpeg
            # use; each short-circuits to prev off the cross-darwin path).
            glib       = ulib.nativeFixes.glib       prev;
            graphite2  = ulib.nativeFixes.graphite2  prev;
            fontconfig = ulib.nativeFixes.fontconfig prev;
            # poppler renders to cairo's image/pdf/ps/svg surfaces, never the X11
            # (xlib) surface — and macOS has no X server — so drop cairo's xlib/xcb
            # backends on darwin. This removes libX11/libxcb from the closure
            # entirely (they otherwise build X11 host tools like makekeys, which the
            # engine mislinks through ld.lld instead of ld64.lld). libcairo.a keeps
            # every surface poppler uses.
            #
            # `x11Support=false;xcbSupport=false` drops libX11/libxcb from cairo's
            # buildInputs (not just its meson backends) — load-bearing: libX11's
            # configure runs a `cpp -undef` probe that aborts under the engine's
            # clang ("defines unix … I don't know what to do"), so it must not enter
            # the closure at all.
            #
            # Native darwin: that override alone is enough — no cross meson-file,
            # so nixpkgs cairo's `ipc_rmid_deferred_release` lookup (which throws
            # on darwin, absent from its kernel map) is never evaluated. A darwin
            # cross (isCrossDarwin) DOES cross-eval it, so there
            # also REPLACE mesonFlags with a fresh list (never read the throwing
            # original) — cairo.nix's reconstruction, but xlib/xcb OFF to match the
            # override — with the ipc value forced to 'false'. The [host_machine]
            # cross-file is re-added by the meson setup hook (as in cairo.nix).
            cairo =
              let base = prev.cairo.override { x11Support = false; xcbSupport = false; };
              in
              if !isCrossDarwin then base
              else base.overrideAttrs (_: {
                mesonFlags = [
                  "-Dgtk_doc=true"
                  "-Dsymbol-lookup=disabled"
                  "-Dspectre=disabled"
                  "-Dglib=enabled"
                  "-Dtests=disabled"
                  "-Dxlib=disabled"
                  "-Dxcb=disabled"
                  "-Ddefault_library=static"
                  "-Ddefault_both_libraries=static"
                  "--cross-file=${builtins.toFile "cairo-darwin-ipc.conf" ''
                    [properties]
                    ipc_rmid_deferred_release = 'false'
                  ''}"
                ];
              });
          } else {
            # Linux cross fixes (no-ops / not pulled on darwin):
            # pixman (pulled by cairo) builds a test/ suite; on i686 its matrix-test
            # uses `__float128`, whose soft-float builtins (__floatditf/__divtf3/…)
            # the engine's compiler-rt/musl bitcode doesn't provide, so ld.lld fails
            # undefined. poppler links only libpixman-1.a; disable the tests.
            # (pixman's meson also does a cc.sizeof('long') probe that meson RUNS,
            # breaking the armv7l CI cross where the aarch64 runner can't execute
            # the armv7l binary. nix-lib fixes that for every meson package at
            # once — it pins meson's build-machine cc on the two host cpus where
            # meson can mislabel the builder — so there is nothing to add here,
            # and no per-package list to keep in sync any more.)
            pixman = prev.pixman.overrideAttrs (o: {
              mesonFlags = (o.mesonFlags or [ ]) ++ [ "-Dtests=disabled" ];
            });
          }));
        in
        import ./poppler.nix { inherit pkgs ulib sp data; };

      runtimeEmbed = { native = stage; windows = stage; };

      # mingw: the old hand-rolled fold needed -static-libgcc/-static-libstdc++
      # to keep the runtime DLLs out and -fuse-ld=lld -no-pie to steer the
      # combined PE link away from binutils 2.44 (which drops cxx11 COMDAT
      # members). None of it survives the move: the engine links libc++ from the
      # unpin sysroot with no libstdc++/libgcc at all, and always through lld.
      windowsBuild = pkgs:
        let
          # Header-only boost, for the two reasons the native scope spells out
          # above — except here the interposer bites harder: a mingw boost is
          # `.a`-only, so libboost_stacktrace_from_exception.a cannot hide behind
          # a `.so` the way it does on the native (glibc) set.
          sp = (ulib.mingwStaticCross pkgs).extend (_final: _prev: {
            boost = pkgs.boost;
          });
        in
        import ./poppler.nix { inherit pkgs ulib sp data; };
    };
}
