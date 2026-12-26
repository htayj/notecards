{
  description = "Xerox PARC NoteCards-inspired Git-native prose & hypertext memory layer for Cartulary";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/3ec636362e1816bc2f0888fa0fa2c69f1bc9e504";

  outputs = { self, nixpkgs, ... }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
      perSystem = system:
        let
      pkgs = nixpkgs.legacyPackages.${system};
      lisp = pkgs.sbcl.withPackages (ps: with ps; [
        sqlite
        jzon
        dexador
        cl-base64
        cl-ppcre
        alexandria
        fiveam
        ironclad
        hunchentoot
        bordeaux-threads
        local-time
      ]);
      mallet = pkgs.callPackage ./nix/mallet.nix { };
      hasMallet = system == "x86_64-linux";
      tools = [
        lisp
        pkgs.sqlite
        (pkgs.lib.getBin pkgs.curl)
        (pkgs.lib.getBin pkgs.jq)
        pkgs.cacert
        pkgs.git
        pkgs.nodejs
        pkgs.binutils
      ] ++ pkgs.lib.optional hasMallet mallet;
      notecardsBin = pkgs.stdenv.mkDerivation {
        pname = "notecards";
        version = "0.3.0";
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [ ./notecards.asd ./src ];
        };
        nativeBuildInputs = [ lisp pkgs.makeWrapper ];
        dontStrip = true;
        buildPhase = ''
          export HOME="$TMPDIR"
          export XDG_CACHE_HOME="$TMPDIR/cache"
          mkdir -p "$XDG_CACHE_HOME" build
          ${lisp}/bin/sbcl --non-interactive \
            --eval '(require :asdf)' \
            --eval "(push #P\"$PWD/\" asdf:*central-registry*)" \
            --eval '(handler-bind ((warning (function muffle-warning)))
                      ;; As in scripts/test.sh, load third-party dependencies separately.
                      (asdf:load-asd (merge-pathnames "notecards.asd" (first asdf:*central-registry*)))
                      (dolist (system (asdf:system-depends-on (asdf:find-system "notecards")))
                        (asdf:load-system system)))' \
            --eval '(asdf:load-system "notecards")' \
            --eval '(sb-ext:save-lisp-and-die "build/notecards" :toplevel (function notecards.main:entry-point) :executable t :save-runtime-options t :compression nil)'
        '';
        installPhase = ''
          mkdir -p "$out/bin"
          cp build/notecards "$out/bin/notecards"
          chmod +x "$out/bin/notecards"
          wrapProgram "$out/bin/notecards" \
            --prefix LD_LIBRARY_PATH : "${pkgs.lib.makeLibraryPath [ pkgs.sqlite pkgs.openssl ]}" \
            --prefix PATH : "${pkgs.lib.makeBinPath [ pkgs.gitMinimal ]}" \
            --set-default SSL_CERT_FILE "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        '';
      };
        in {
          packages = {
            notecards = notecardsBin;
            image = import ./deploy/nix/image.nix {
              inherit pkgs notecardsBin;
              revision = self.rev or self.dirtyRev or "unknown";
            };
            default = notecardsBin;
          } // pkgs.lib.optionalAttrs hasMallet { inherit mallet; };
          devShells.default = pkgs.mkShell { packages = tools; };
        };
    in {
      packages = forAllSystems (system: (perSystem system).packages);
      devShells = forAllSystems (system: (perSystem system).devShells);
    };
}
