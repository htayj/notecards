{ pkgs, notecardsBin, revision }:

let
  uid = "10001";
  gid = "10001";
  # Tiny POSIX entrypoint wrapper: if NOTECARDS_SYNC_FROM_DIR is set (e.g., a
  # Kubernetes ConfigMap mount containing ..data symlinks), dereference-copy it
  # into a local directory before exec'ing /bin/notecards so notecards' strict
  # lstat symlink guard stays intact.
  entrypoint = pkgs.writeShellScriptBin "notecards-entrypoint" ''
    set -eu
    legacy_root=
    private_dir() {
      dir=''${1%/}
      if [ -L "$dir" ] || [ -z "$dir" ]; then
        echo 'notecards entrypoint: refusing unsafe data or state directory' >&2
        exit 1
      fi
      (umask 077; mkdir -p -- "$dir")
      chmod 0700 -- "$dir"
    }
    init_git() (
      data=$1
      case "''${NOTECARDS_GIT_AUTOCOMMIT:-}" in 1|true) ;; *) exit 0 ;; esac
      git_data() { ${pkgs.gitMinimal}/bin/git -C "$data" -c "safe.directory=$data" "$@"; }
      if [ -L "$data/.git" ]; then
        echo "notecards entrypoint: warning: refusing symlinked Git directory in $data" >&2
        exit 0
      fi
      if [ -e "$data/.git" ] && git_data rev-parse -q --verify HEAD >/dev/null 2>&1; then exit 0; fi
      if [ ! -e "$data/.gitignore" ] && [ ! -L "$data/.gitignore" ]; then
        printf '%s\n' '.nc-*.tmp' '.notefile-seed.*' > "$data/.gitignore"
      fi
      if [ -e "$data/.git" ]; then git_data init; else git_data init -b main; fi
      git_data add -- .
      git_data \
        -c "user.name=''${NOTECARDS_GIT_AUTHOR_NAME-NoteCards}" \
        -c "user.email=''${NOTECARDS_GIT_AUTHOR_EMAIL-notecards@local}" \
        -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -m 'notecards: seed NoteFile' -- .
    )
    if [ -n "''${NOTECARDS_STATE_DIR:-}" ]; then private_dir "$NOTECARDS_STATE_DIR"; fi
    if [ -n "''${NOTECARDS_SYNC_FROM_DIR:-}" ] && [ -n "''${NOTECARDS_SYNC_TO_DIR:-}" ]; then
      if [ -n "''${NOTECARDS_DATA_DIR:-}" ]; then
        echo 'notecards entrypoint: warning: NOTECARDS_SYNC_FROM_DIR and NOTECARDS_SYNC_TO_DIR take precedence over NOTECARDS_DATA_DIR' >&2
      fi
      rm -rf "$NOTECARDS_SYNC_TO_DIR"
      mkdir -p "$NOTECARDS_SYNC_TO_DIR"
      cp -rL "$NOTECARDS_SYNC_FROM_DIR"/. "$NOTECARDS_SYNC_TO_DIR"/
      legacy_root=$NOTECARDS_SYNC_TO_DIR
    elif [ -n "''${NOTECARDS_DATA_DIR:-}" ]; then
      private_dir "$NOTECARDS_DATA_DIR"
      data=$(cd -- "$NOTECARDS_DATA_DIR" && pwd -P)
      multi=false
      if [ ! -f "$data/.notefile.yaml" ]; then
        if [ -n "''${NOTECARDS_DEFAULT_NOTEFILE:-}" ]; then multi=true; fi
        for arg do
          case "$arg" in --data-dir|--data-dir=*|--default-notefile|--default-notefile=*) multi=true ;; esac
        done
        for child in "$data"/*; do
          if [ -d "$child" ] && [ ! -L "$child" ] && [ -f "$child/.notefile.yaml" ] && [ ! -L "$child/.notefile.yaml" ]; then
            multi=true
            init_git "$child"
          fi
        done
      fi
      if [ "$multi" = true ] && [ -n "''${NOTECARDS_SEED_DIR:-}" ]; then
        echo 'notecards entrypoint: warning: ignoring NOTECARDS_SEED_DIR in multi-NoteFile mode; seed an individual child instead' >&2
      elif [ ! -f "$data/.notefile.yaml" ] && [ -n "''${NOTECARDS_SEED_DIR:-}" ]; then
        # Make earlier partial copies writable before retrying. Never chmod .git.
        make_seed_writable() {
          ${pkgs.findutils}/bin/find "$data" -mindepth 1 -maxdepth 1 ! -name .git ! -type l \
            -exec ${pkgs.coreutils}/bin/chmod -R u+rwX -- {} +
        }
        make_seed_writable
        ${pkgs.findutils}/bin/find -H "$NOTECARDS_SEED_DIR" -mindepth 1 -maxdepth 1 \
          ! -name '..*' ! -name .notefile.yaml ! -name .git \
          -exec ${pkgs.coreutils}/bin/cp -rL --no-preserve=mode -t "$data" -- {} +
        make_seed_writable
        # Publish the marker last so partial seed copies can be retried.
        marker=$(mktemp "$data/.notefile-seed.XXXXXX")
        trap 'rm -f "$marker"' EXIT
        cp -L --no-preserve=mode -- "$NOTECARDS_SEED_DIR/.notefile.yaml" "$marker"
        chmod u+rw -- "$marker"
        mv -f -- "$marker" "$data/.notefile.yaml"
        trap - EXIT
      fi
      if [ -f "$data/.notefile.yaml" ] && [ ! -L "$data/.notefile.yaml" ]; then
        init_git "$data"
        legacy_root=$data
      fi
    fi
    if [ -n "$legacy_root" ] && [ "''${1:-}" = serve ]; then
      has_root=false
      for arg do
        case "$arg" in --root|--root=*) has_root=true ;; esac
      done
      if [ "$has_root" = false ]; then set -- "$@" --root "$legacy_root"; fi
    fi
    exec ${notecardsBin}/bin/notecards "$@"
  '';
in
pkgs.dockerTools.buildLayeredImage {
  name = "notecards";
  tag = "latest";

  contents = [
    pkgs.coreutils
    pkgs.gitMinimal
    notecardsBin
    entrypoint
  ];

  extraCommands = ''
    mkdir -p etc tmp
    chmod 1777 tmp
    printf 'root:x:0:0:root:/root:/sbin/nologin\nnotecards:x:${uid}:${gid}:NoteCards:/tmp:/sbin/nologin\n' > etc/passwd
    printf 'root:x:0:\nnotecards:x:${gid}:\n' > etc/group
  '';

  config = {
    Entrypoint = [ "${entrypoint}/bin/notecards-entrypoint" ];
    User = "${uid}:${gid}";
    WorkingDir = "/tmp";
    Env = [
      "HOME=/tmp"
      "XDG_CACHE_HOME=/tmp/nc-cache"
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
    ];
    ExposedPorts = { "7071/tcp" = { }; };
    Labels = { "org.opencontainers.image.revision" = revision; };
  };
}
