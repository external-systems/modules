{lib, ...}: {
  # ------ NixOS Modules ------ #
  # MDMesh (github.com/MDMesh-app/MDMesh, Android MDM) for testing and
  # demos, never production: upstream's published, signed container
  # images behind the host's nginx, at https://<domain> with a Let's
  # Encrypt certificate (HTTP-01). No backups: the data is disposable.
  #
  # Upstream's Docker stack in its "behind your own proxy" mode
  # (docker-compose.yml + docker-compose.proxy.yml), one container per
  # compose service on one container network, under the names upstream's
  # Caddyfile and server expect:
  #   mdmesh-postgres    alias postgres    PostgreSQL 18, volume mdmesh-pgdata
  #   mdmesh-server      alias server      the API (Tomcat), volume mdmesh-data
  #   mdmesh-supervisor  alias supervisor  the agent APK mirror (/files/agent.apk)
  #   mdmesh-web                           MDMesh's own edge (Caddy + console),
  #                                        published on 127.0.0.1:port only
  # nginx (80/443) -> 127.0.0.1:port -> the edge -> server and supervisor.
  # With `apks`, nginx also serves those packages' APKs from the store at
  # https://<domain>/apks/, for the console's "Use a link" (no upload).
  #
  # Kept out on purpose: the supervisor's one-click updates and rollbacks
  # (APPLY_SUPPORTED=0, no container socket); updates are an image bump
  # here. Cloudflare Tunnel, SMTP and the access log stay off.
  #
  # Start: mdmesh-setup (secrets on first start, the network) -> the
  # containers -> mdmesh-seed. Upstream's setup.sh seeds a new database
  # with psql, not the server: mdmesh-seed does the same once the server
  # has finished its own start (/opt/mdmesh/initialized.txt says OK),
  # then runs upstream's repairs (post_seed.sql) on every start.
  #
  # State:
  #   /var/lib/mdmesh/secrets.env     DB password, hash secret (0600, first start)
  #   /var/lib/mdmesh/admin-password  the first admin password (0600); the
  #                                   console makes admin change it at first login
  #   volumes mdmesh-*                database, files, the edge's data
  # mdmesh-reset deletes all of it and starts a fresh instance.
  flake.nixosModules.mdmesh = {
    config,
    pkgs,
    ...
  }: let
    cfg = config.hostSpec.services.mdmesh;
    inherit (config.virtualisation.oci-containers) backend;
    cli = lib.getExe (
      if backend == "docker"
      then config.virtualisation.docker.package
      else config.virtualisation.podman.package
    );
    stateDir = "/var/lib/mdmesh";
    network = "mdmesh";
    baseUrl = "https://${cfg.domain}";
    containers = ["postgres" "server" "supervisor" "web"];
    unitOf = name: "${config.virtualisation.oci-containers.containers."mdmesh-${name}".serviceName}.service";
    containerUnits = map unitOf containers;
    volumes = ["mdmesh-pgdata" "mdmesh-data" "mdmesh-caddy-data" "mdmesh-caddy-config" "mdmesh-backups"];

    # The seed SQL of the release the images come from; setup.sh runs these.
    sql = {
      init = pkgs.fetchurl {
        url = "https://raw.githubusercontent.com/MDMesh-app/MDMesh/v${cfg.version}/install/sql/hmdm_init.en.sql";
        hash = "sha256-aNg/PMc7pliCi06FeVEbsnqj63Jrf5HGmC3tLSEy6mU=";
      };
      postSeed = pkgs.fetchurl {
        url = "https://raw.githubusercontent.com/MDMesh-app/MDMesh/v${cfg.version}/install/sql/post_seed.sql";
        hash = "sha256-6lWy2fP8tqXeWVH/7SoJ9L2zKpYqUB0dRqsog2/dD6w=";
      };
    };

    # Every container: the network and its alias. podman copies the
    # host's /etc/hosts into containers, where a host name like `server`
    # would shadow the alias: names come from the network's DNS only.
    common = alias: {
      networks = [network];
      extraOptions =
        lib.optional (alias != null) "--network-alias=${alias}"
        ++ lib.optional (backend == "podman") "--no-hosts";
    };

    setup = pkgs.writeShellApplication {
      name = "mdmesh-setup";
      runtimeInputs = [pkgs.coreutils pkgs.openssl];
      text = ''
        install -d -m 0700 ${stateDir}
        if [ ! -s ${stateDir}/secrets.env ]; then
          umask 077
          db=$(openssl rand -hex 24)
          printf 'DB_PASSWORD=%s\nPOSTGRES_PASSWORD=%s\nHASH_SECRET=%s\n' \
            "$db" "$db" "$(openssl rand -hex 24)" > ${stateDir}/secrets.env.tmp
          mv ${stateDir}/secrets.env.tmp ${stateDir}/secrets.env
        fi
        ${cli} network inspect ${network} >/dev/null 2>&1 || ${cli} network create ${network}
      '';
    };

    # setup.sh's seed (install/lib/db.sh mdm_db_state, mdm_seed,
    # mdm_post_seed) with the container CLI in place of docker compose.
    seed = pkgs.writeShellApplication {
      name = "mdmesh-seed";
      runtimeInputs = [pkgs.coreutils pkgs.gawk pkgs.gnused pkgs.openssl];
      text = ''
        psql() { ${cli} exec -i mdmesh-postgres psql -U mdmesh -d mdmesh -v ON_ERROR_STOP=1 -qAt "$@"; }

        # The server writes initialized.txt when its own start is over.
        for _ in $(seq 600); do
          ${cli} exec mdmesh-server test -s /opt/mdmesh/initialized.txt 2>/dev/null && break
          sleep 1
        done
        result=$(${cli} exec mdmesh-server cat /opt/mdmesh/initialized.txt 2>/dev/null || true)
        if [ "$result" != OK ]; then
          echo "the server did not start: initialized.txt says: ''${result:-nothing}" >&2
          exit 1
        fi

        # Only the seed writes the settings row (Liquibase makes the admin user).
        state=$(psql -c "SELECT (SELECT count(*) FROM settings)||'/'||(SELECT count(*) FROM devices)" | tr -d '[:space:]')
        case "$state" in
          0/0)
            echo "new database: seeding settings and admin"
            password=$(openssl rand -hex 12)
            token=$(openssl rand -hex 16)
            # The server's password hash: sha1(upper(md5(password)) + salt).
            md5=$(printf '%s' "$password" | md5sum | awk '{print toupper($1)}')
            hash=$(printf '%s%s' "$md5" '5YdSYHyg2U' | sha1sum | awk '{print $1}')
            sed 's/_ADMIN_EMAIL_/admin@${cfg.domain}/g' ${sql.init} | psql --single-transaction
            # On stdin, never argv: hex only, so plain quoting is safe.
            {
              printf '\\set h %s\n\\set t %s\n' "'$hash'" "'$token'"
              echo "UPDATE users SET password=:'h', passwordreset=true, passwordresettoken=:'t' WHERE login='admin';"
            } | psql
            umask 077
            printf '%s\n' "$password" > ${stateDir}/admin-password
            echo "admin's first password is in ${stateDir}/admin-password"
            ;;
          0/*)
            echo "the database has devices but no settings row: not seeding (mdmesh-reset starts over)" >&2
            exit 1
            ;;
          *) echo "database already seeded" ;;
        esac
        psql < ${sql.postSeed}
      '';
    };

    reset = pkgs.writeShellApplication {
      name = "mdmesh-reset";
      runtimeInputs = [pkgs.coreutils pkgs.systemd];
      text = ''
        if [ "''${1:-}" != --yes ]; then
          echo "usage: mdmesh-reset --yes   deletes every MDMesh device, user and file on this machine" >&2
          exit 2
        fi
        systemctl stop mdmesh-seed.service ${lib.concatStringsSep " " containerUnits}
        ${cli} volume rm -f ${lib.concatStringsSep " " volumes}
        rm -f ${stateDir}/secrets.env ${stateDir}/admin-password
        systemctl restart mdmesh-setup.service
        systemctl start ${lib.concatStringsSep " " containerUnits} mdmesh-seed.service
        echo "fresh MDMesh at ${baseUrl}: user admin, password in ${stateDir}/admin-password"
      '';
    };

    # Every *.apk at the top of each `apks` package, with the *.apk.sha256
    # next to it when the package has one. Two packages giving the same
    # file name, or a package with no APK, fail the build here rather
    # than serve the wrong file.
    apkDir = pkgs.runCommand "mdmesh-apks" {} ''
      mkdir $out
      for pkg in ${lib.escapeShellArgs cfg.apks}; do
        found=
        for f in "$pkg"/*.apk "$pkg"/*.apk.sha256; do
          [ -e "$f" ] || continue
          name=$(basename "$f")
          if [ -e "$out/$name" ]; then
            echo "hostSpec.services.mdmesh.apks: $name comes from two packages" >&2
            exit 1
          fi
          ln -s "$f" "$out/$name"
          case $name in *.apk) found=1 ;; esac
        done
        if [ -z "$found" ]; then
          echo "hostSpec.services.mdmesh.apks: no *.apk at the top of $pkg" >&2
          exit 1
        fi
      done
    '';
  in {
    options.hostSpec.services.mdmesh = {
      enable = lib.mkEnableOption "an MDMesh test instance (containers behind nginx, no backups)";

      domain = lib.mkOption {
        type = lib.types.str;
        example = "mdmesh.example.org";
        description = ''
          Public name of the console and the device API. nginx gets its
          Let's Encrypt certificate over HTTP-01, so its DNS record must
          point here and port 80 must be reachable. It is also the
          server's BASE_URL, which the enrollment QR carries: changing it
          later breaks enrolled devices.
        '';
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8090;
        description = "Port of MDMesh's edge on 127.0.0.1, which nginx proxies to.";
      };

      version = lib.mkOption {
        type = lib.types.str;
        default = "0.6.4";
        description = ''
          The MDMesh release the images are: the supervisor reports it, and
          the seed SQL is fetched from its tag. Change it together with
          `images` (and the SQL hashes in this module).
        '';
      };

      images = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        # Upstream's release images, by index digest (multi-arch);
        # postgres as upstream's docker-compose.yml pins it.
        default = {
          postgres = "docker.io/library/postgres:18.7-trixie@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328";
          server = "ghcr.io/mdmesh-app/mdmesh-server:0.6.4@sha256:3913dc66beff4ea3719ce60c9d3d100dcab6c84aa9a24b443b9e46d7dd91a998";
          supervisor = "ghcr.io/mdmesh-app/mdmesh-supervisor:0.6.4@sha256:d984b46da6a2eb251fb31fc213e23d06fcfceda4def72073ff6467258624c645";
          web = "ghcr.io/mdmesh-app/mdmesh-web:0.6.4@sha256:7c5a46d09f99302bb1b73e3ac2cadb3feb13c18b38218b82312707472830c612";
        };
        description = "Container image of each part (postgres, server, supervisor, web), pinned by digest.";
      };

      javaOptions = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "-Xmx1g";
        description = "Extra JVM options for the server (upstream's SERVER_JAVA_OPTS).";
      };

      apks = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [];
        example = lib.literalExpression "[inputs.android-apk.packages.x86_64-linux.apk]";
        description = ''
          Packages whose APKs nginx serves read-only from the Nix store at
          `https://<domain>/apks/<file>.apk`, for the console's Apps >
          Custom APK > Use a link. Each package's top-level `*.apk` files
          are served under their own names, with a `*.apk.sha256` beside
          them when the package has one (the checksum the console asks
          for). Anyone who knows a URL can download it: list only APKs
          that may be public. No directory listing.
        '';
      };
    };

    config = lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = lib.all (name: cfg.images ? ${name}) containers;
          message = "hostSpec.services.mdmesh.images needs an image for each of: ${lib.concatStringsSep ", " containers}";
        }
        {
          assertion = config.security.acme.defaults.email != null;
          message = "hostSpec.services.mdmesh needs security.acme.defaults.email (and acceptTerms) for its Let's Encrypt certificate";
        }
      ];

      environment.systemPackages = [reset];

      virtualisation.oci-containers.containers = {
        mdmesh-postgres =
          common "postgres"
          // {
            image = cfg.images.postgres;
            environment = {
              POSTGRES_DB = "mdmesh";
              POSTGRES_USER = "mdmesh";
            };
            environmentFiles = ["${stateDir}/secrets.env"];
            volumes = ["mdmesh-pgdata:/var/lib/postgresql"];
          };

        mdmesh-server =
          common "server"
          // {
            image = cfg.images.server;
            dependsOn = ["mdmesh-postgres"];
            environment = {
              DB_HOST = "postgres";
              DB_PORT = "5432";
              DB_NAME = "mdmesh";
              DB_USER = "mdmesh";
              BASE_URL = baseUrl;
              SECURE_ENROLLMENT = "0";
              LEGACY_DEVICE_API = "0";
              JAVA_OPTS = cfg.javaOptions;
            };
            environmentFiles = ["${stateDir}/secrets.env"];
            volumes = ["mdmesh-data:/opt/mdmesh"];
          };

        mdmesh-supervisor =
          common "supervisor"
          // {
            image = cfg.images.supervisor;
            environment = {
              # Polls releases for the verified agent APK it serves.
              GITHUB_REPO = "MDMesh-app/MDMesh";
              UPDATE_CHANNEL = "stable";
              CURRENT_VERSION = cfg.version;
              APPLY_SUPPORTED = "0";
              AUTO_UPDATE = "0";
            };
            volumes = ["mdmesh-backups:/backups"];
          };

        mdmesh-web =
          common null
          // {
            image = cfg.images.web;
            dependsOn = ["mdmesh-server" "mdmesh-supervisor"];
            ports = ["127.0.0.1:${toString cfg.port}:8080"];
            # docker-compose.proxy.yml: `host` trusts nginx on this machine
            # (the container's gateway) for X-Forwarded-For/-Proto.
            environment = {
              MDMESH_EXPOSURE = "proxy";
              SITE_ADDRESS = ":8080";
              BASE_URL = baseUrl;
              EDGE_TRUSTED_PROXIES = "host";
              TRUSTED_PROXIES = "";
              MDMESH_ORIGIN_TLS = "0";
              EDGE_BIND = "127.0.0.1:${toString cfg.port}";
              COMPOSE_PROFILES = "";
              EDGE_ACCESS_LOG = "0";
            };
            volumes = [
              "mdmesh-caddy-data:/data"
              "mdmesh-caddy-config:/config"
            ];
          };
      };

      systemd.services = lib.mkMerge [
        (lib.genAttrs (map (u: lib.removeSuffix ".service" u) containerUnits) (_: {
          requires = ["mdmesh-setup.service"];
          after = ["mdmesh-setup.service"];
        }))
        {
          # Started means ready: the server's first start needs the
          # database (upstream waits on the healthcheck).
          ${lib.removeSuffix ".service" (unitOf "postgres")}.postStart = ''
            for _ in $(seq 120); do
              ${cli} exec mdmesh-postgres pg_isready -U mdmesh -d mdmesh >/dev/null 2>&1 && exit 0
              sleep 1
            done
            echo "postgres did not get ready" >&2
            exit 1
          '';

          mdmesh-setup = {
            description = "MDMesh: secrets and container network";
            wants = ["network-online.target"];
            after = ["network-online.target"] ++ lib.optional (backend == "docker") "docker.service";
            requires = lib.optional (backend == "docker") "docker.service";
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = lib.getExe setup;
            };
          };

          mdmesh-seed = {
            description = "MDMesh: seed a new database, run the repairs";
            wantedBy = ["multi-user.target"];
            requires = [(unitOf "server") (unitOf "postgres")];
            after = [(unitOf "server") (unitOf "postgres")];
            partOf = [(unitOf "server")];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = lib.getExe seed;
              TimeoutStartSec = "15min";
            };
          };
        }
      ];

      services.nginx = {
        enable = true;
        recommendedTlsSettings = lib.mkDefault true;
        # docs/proxies/nginx.conf upstream: every path unchanged, the wake
        # socket (/agent/ws) idle up to an hour, 500 MB APK uploads.
        virtualHosts.${cfg.domain} = {
          enableACME = true;
          forceSSL = true;
          extraConfig = "client_max_body_size 600m;";
          locations = {
            "/" = {
              proxyPass = "http://127.0.0.1:${toString cfg.port}";
              proxyWebsockets = true;
              recommendedProxySettings = true;
              extraConfig = ''
                proxy_request_buffering off;
                proxy_read_timeout 3600s;
                proxy_send_timeout 3600s;
              '';
            };
            # MDMesh's edge has no /apks/ route, so nothing upstream is hidden.
            "/apks/" = lib.mkIf (cfg.apks != []) {
              alias = "${apkDir}/";
              extraConfig = ''
                types {
                  application/vnd.android.package-archive apk;
                  text/plain sha256;
                }
                default_type application/octet-stream;
                # A new build keeps its file name: always revalidate.
                add_header Cache-Control "no-cache" always;
              '';
            };
          };
        };
      };

      networking.firewall.allowedTCPPorts = [80 443];
    };
  };
}
