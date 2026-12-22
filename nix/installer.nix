# `sandstorm-install`: the imperative counterpart to the NixOS module, for
# machines that have Nix but are not running NixOS (Debian, Ubuntu, Fedora, ...).
#
# It performs what upstream's `curl https://install.sandstorm.org | bash` does,
# minus the prompts and minus the downloading: the bundle comes from the Nix
# store, the config is written from flags, and the systemd unit is generated.
{ lib
, writeShellScriptBin
, sandstorm
}:

writeShellScriptBin "sandstorm-install" ''
  set -euo pipefail

  bundle=${lib.escapeShellArg "${sandstorm}"}
  VERSION_DIR_NAME=${lib.escapeShellArg "sandstorm-${toString (sandstorm.sandstormBuild or sandstorm.version)}"}

  DIR=/opt/sandstorm
  PORT=6080
  BIND_IP=127.0.0.1
  BASE_URL=
  SERVER_USER=sandstorm
  USE_SYSTEMD=yes

  # On by default, matching upstream.
  ALLOW_DEV_ACCOUNTS=true

  usage() {
    cat <<'EOF'
  Usage: sudo sandstorm-install [options]

    -d DIR     install directory (default: /opt/sandstorm)
    -p PORT    HTTP port (default: 6080)
    -b URL     base URL users will visit, e.g. https://sandstorm.example.com
    -e         listen on all interfaces instead of 127.0.0.1
    -u USER    unprivileged account to run Sandstorm as (default: sandstorm)
    -n         do not install or start a systemd unit
    -P         disable the passwordless "Alice"/"Bob" dev accounts
    -h         show this help

  Everything (config, bundles, mongo, grains) lives under DIR, in DIR/var.
  Docs: https://docs.sandstorm.org/en/latest/install/
  EOF
  }

  die() { echo "sandstorm-install: $*" >&2; exit 1; }

  while getopts ":d:p:b:eu:nPh" opt; do
    case "$opt" in
      d) DIR=$OPTARG ;;
      p) PORT=$OPTARG ;;
      b) BASE_URL=$OPTARG ;;
      e) BIND_IP=0.0.0.0 ;;
      u) SERVER_USER=$OPTARG ;;
      n) USE_SYSTEMD=no ;;
      P) ALLOW_DEV_ACCOUNTS=false ;;
      h) usage; exit 0 ;;
      *) usage >&2; exit 1 ;;
    esac
  done

  [ "$(id -u)" = 0 ] || die "must be run as root (try: sudo $(basename "$0"))"
  [ "$SERVER_USER" != root ] || die "Sandstorm refuses to run as root; pick another -u"

  case "$DIR" in
    /|/nix|/nix/store|"") die "refusing to install into '$DIR'" ;;
    /*) ;;
    *) die "install directory must be an absolute path" ;;
  esac

  [ -n "$BASE_URL" ] || BASE_URL="http://localhost:$PORT"
  case "$BASE_URL" in
    http://*|https://*) ;;
    *) die "base URL must start with http:// or https://" ;;
  esac

  # ---------------------------------------------------------------- account
  if ! id -u "$SERVER_USER" >/dev/null 2>&1; then
    echo "Creating service user $SERVER_USER"
    groupadd --system "$SERVER_USER" 2>/dev/null || true
    NOLOGIN=$(command -v nologin || echo /bin/false)
    useradd --system --gid "$SERVER_USER" --no-create-home \
            --home-dir "$DIR" --shell "$NOLOGIN" "$SERVER_USER"
  fi
  GROUP=$(id -gn "$SERVER_USER")

  # ---------------------------------------------------------------- bundle
  mkdir -p "$DIR"
  VERSION_DIR="$DIR/$VERSION_DIR_NAME"

  if [ ! -x "$VERSION_DIR/sandstorm" ]; then
    echo "Installing Sandstorm bundle into $VERSION_DIR"
    STAGING="$DIR/.sandstorm-staging.$$"
    rm -rf "$STAGING"
    mkdir -p "$STAGING"
    cp -a "$bundle/." "$STAGING/"
    rm -rf "$VERSION_DIR"
    mv "$STAGING" "$VERSION_DIR"
  fi

  ln -sfn "$VERSION_DIR_NAME" "$DIR/latest"
  ln -sfn latest/sandstorm "$DIR/sandstorm"

  # ---------------------------------------------------------------- state
  mkdir -p "$DIR/var/log" "$DIR/var/pid" "$DIR/var/mongo" \
           "$DIR/var/sandstorm/apps" "$DIR/var/sandstorm/grains" \
           "$DIR/var/sandstorm/downloads" "$DIR/tmp"

  chown "root:$GROUP" "$DIR/var" "$DIR/var/log" "$DIR/var/pid" "$DIR/var/mongo" \
        "$DIR/var/sandstorm" "$DIR/var/sandstorm/apps" "$DIR/var/sandstorm/grains" \
        "$DIR/var/sandstorm/downloads" "$DIR/tmp"
  chmod 0770 "$DIR/var/log" "$DIR/var/pid" "$DIR/var/mongo" "$DIR/var/sandstorm" \
        "$DIR/var/sandstorm/apps" "$DIR/var/sandstorm/grains" "$DIR/var/sandstorm/downloads"
  chmod 1770 "$DIR/tmp"

  # Fresh installs of a MongoDB 7 bundle should initialise on MongoDB 7 instead
  # of running the 2.6 -> 7 migration. Only safe when the data dir is empty:
  # a directory left behind by a legacy (2.6) install must be left alone.
  if [ -x "$VERSION_DIR/bin/mongod7" ] && [ ! -e "$DIR/var/mongo/version" ] \
     && [ -z "$(ls -A "$DIR/var/mongo")" ]; then
    echo 7 > "$DIR/var/mongo/version"
    chown "$SERVER_USER:$GROUP" "$DIR/var/mongo/version"
  fi

  # ---------------------------------------------------------------- config
  # WILDCARD_HOST has to carry the port when it is not the default for the
  # scheme: Sandstorm builds each grain's iframe URL and its frame-src CSP rule
  # from this value verbatim, so a wildcard without the port sends browsers to
  # port 80 and the app never loads. Upstream's install.sh does the same.
  SCHEME=${BASE_URL%%://*}
  HOSTPORT=${BASE_URL#*://}
  HOSTPORT=${HOSTPORT%%/*}
  HOST=${HOSTPORT%:*}
  PORTPART=
  case "$HOSTPORT" in
    *:*) PORTPART=":${HOSTPORT##*:}" ;;
  esac
  case "$SCHEME:$PORTPART" in
    http::80|https::443) PORTPART= ;;
  esac
  if [ -z "$PORTPART" ] && [ "$PORT" != 80 ]; then
    echo "WARNING: base URL $BASE_URL has no port, but Sandstorm listens on $PORT." >&2
    echo "         Include the port (e.g. -b http://host:$PORT) or apps will not load." >&2
  fi
  WILDCARD_HOST="*.$HOST$PORTPART"

  cat > "$DIR/sandstorm.conf" <<EOF
  SERVER_USER=$SERVER_USER
  PORT=$PORT
  MONGO_PORT=6081
  BIND_IP=$BIND_IP
  BASE_URL=$BASE_URL
  WILDCARD_HOST=$WILDCARD_HOST
  SMTP_LISTEN_PORT=30025
  UPDATE_CHANNEL=none
  ALLOW_DEV_ACCOUNTS=$ALLOW_DEV_ACCOUNTS
  EOF
  chown root:root "$DIR/sandstorm.conf"
  chmod 0644 "$DIR/sandstorm.conf"

  # ---------------------------------------------------------------- service
  if [ "$USE_SYSTEMD" = yes ] && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/sandstorm.service <<EOF
  [Unit]
  Description=Sandstorm personal cloud server
  Requires=local-fs.target remote-fs.target
  Wants=network-online.target
  After=network-online.target local-fs.target remote-fs.target

  [Service]
  Type=forking
  ExecStart=$DIR/sandstorm start
  ExecStop=$DIR/sandstorm stop
  Restart=always
  RestartSec=10
  KillMode=control-group
  LimitNOFILE=65536
  Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
  ProtectSystem=strict
  ProtectHome=true
  ReadWritePaths=$DIR

  [Install]
  WantedBy=multi-user.target
  EOF
    systemctl daemon-reload
    systemctl enable sandstorm.service
    systemctl restart sandstorm.service
  else
    echo "Not touching systemd. Start Sandstorm with: $DIR/sandstorm start"
  fi

  # ---------------------------------------------------------------- success
  echo
  echo "Sandstorm is installed in $DIR."
  if [ "$ALLOW_DEV_ACCOUNTS" = true ]; then
    echo "Visit $BASE_URL/ and log in as Alice (dev accounts are enabled)."
  else
    echo "Create your admin account with:"
    echo
    echo "  $DIR/sandstorm admin-token"
    echo
    echo "then open the printed $BASE_URL/setup/token/... URL within 15 minutes."
  fi
  echo
  echo "Commands: $DIR/sandstorm {start,stop,status,admin-token,backup,restart}"
''
