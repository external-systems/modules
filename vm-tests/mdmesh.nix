# hostSpec.services.mdmesh, offline: the release images come from the
# store (pinned by the same digests as the module's defaults), the
# certificate from pebble (the ACME test server) over HTTP-01. An
# internet client reaches https://mdmesh.example.test through nginx and
# MDMesh's edge; the database is seeded once, with a first admin
# password, and not again on a restart. The node is named `server`, as
# the API container's alias is: the alias must win (no host /etc/hosts).
{inputs, ...}: let
  domain = "mdmesh.example.test";
  # dockerTools.pullImage arguments (nix-prefetch-docker, amd64).
  pulled = {
    postgres = {
      imageName = "docker.io/library/postgres";
      imageDigest = "sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328";
      hash = "sha256-h0FHspb5ysKYP31BBL/EInOjhQRIcXST1cKz6zos0Gk=";
      finalImageTag = "18.7-trixie";
    };
    server = {
      imageName = "ghcr.io/mdmesh-app/mdmesh-server";
      imageDigest = "sha256:3913dc66beff4ea3719ce60c9d3d100dcab6c84aa9a24b443b9e46d7dd91a998";
      hash = "sha256-clJwc3dTDU82D3mU3emFQGNQnb2W6RI2ftLB360muXg=";
      finalImageTag = "0.6.4";
    };
    supervisor = {
      imageName = "ghcr.io/mdmesh-app/mdmesh-supervisor";
      imageDigest = "sha256:d984b46da6a2eb251fb31fc213e23d06fcfceda4def72073ff6467258624c645";
      hash = "sha256-/+bglTB+/eZPQ4zLVyaWeHndGlvIGDpeFzjiHyBiZck=";
      finalImageTag = "0.6.4";
    };
    web = {
      imageName = "ghcr.io/mdmesh-app/mdmesh-web";
      imageDigest = "sha256:7c5a46d09f99302bb1b73e3ac2cadb3feb13c18b38218b82312707472830c612";
      hash = "sha256-1jS8LroiC2E2zG1i9VO3AOV8USHSjr+ntkDKpFIonoo=";
      finalImageTag = "0.6.4";
    };
  };
in {
  nodes = {
    # Pebble at https://acme.test; resolves every node's ACME domains.
    acme = {imports = ["${inputs.nixpkgs}/nixos/tests/common/acme/server"];};

    server = {
      lib,
      pkgs,
      ...
    }: {
      # security.acme against pebble, trusting its API certificate.
      imports = ["${inputs.nixpkgs}/nixos/tests/common/acme/client"];
      environment.systemPackages = [pkgs.curl];
      hostSpec.services.mdmesh = {
        enable = true;
        inherit domain;
        # A stand-in APK with its checksum, as android-apk's package has.
        apks = [
          (pkgs.runCommand "test-apk" {} ''
            mkdir $out
            echo "not really an apk" > $out/test.apk
            (cd $out && sha256sum test.apk > test.apk.sha256)
          '')
        ];
      };
      # No registry in the VM: load each image from the store, by the
      # tag it is loaded under (a loaded archive has no registry digest).
      virtualisation = {
        oci-containers.containers = lib.mapAttrs' (name: image:
          lib.nameValuePair "mdmesh-${name}" {
            image = lib.mkForce "${image.imageName}:${image.finalImageTag}";
            imageFile = pkgs.dockerTools.pullImage (image // {finalImageName = image.imageName;});
          })
        pulled;
        memorySize = 4096;
        cores = 2;
        diskSize = 8192;
      };
    };

    internet = {
      nodes,
      pkgs,
      ...
    }: {
      environment.systemPackages = [pkgs.curl];
      # Trusts pebble's API certificate, to fetch its root at runtime.
      security.pki.certificateFiles = [nodes.acme.test-support.acme.caCert];
      networking.hosts.${nodes.server.networking.primaryIPAddress} = [domain];
    };
  };

  globalTimeout = 2400;

  testScript = {nodes, ...}: ''
    domain = "${domain}"
    root = "/tmp/pebble-root.pem"

    def https(path):
        return f"curl -sf --cacert {root} https://{domain}{path}"

    start_all()
    acme.wait_for_unit("pebble.service", timeout=300)

    with subtest("the containers start and the database is seeded"):
        server.wait_for_unit("mdmesh-seed.service", timeout=1200)
        for name in ["postgres", "server", "supervisor", "web"]:
            server.succeed(f"podman inspect -f '{{{{.State.Running}}}}' mdmesh-{name} | grep -x true >/dev/null")
        server.succeed("test -s /var/lib/mdmesh/admin-password")
        server.succeed("stat -c %a /var/lib/mdmesh/admin-password | grep -x 600 >/dev/null")
        server.succeed("stat -c %a /var/lib/mdmesh/secrets.env | grep -x 600 >/dev/null")
        settings = server.succeed("podman exec mdmesh-postgres psql -U mdmesh -d mdmesh -qAt -c 'SELECT count(*) FROM settings'").strip()
        assert settings == "1", f"settings rows: {settings}"
        # postgres and the supervisor publish no host port; the edge only
        # on loopback (netavark forwards it, no listening socket).
        server.fail("ss -ltnH | grep -E ':(5432|9000) '")
        server.wait_until_succeeds("curl -sf --max-time 5 http://127.0.0.1:8090/healthz | grep -x ok >/dev/null", timeout=300)
        internet.fail("curl -sf --max-time 5 http://${nodes.server.networking.primaryIPAddress}:8090/healthz")

    with subtest("nginx gets its certificate over HTTP-01"):
        internet.wait_until_succeeds(f"curl -sf https://acme.test:15000/roots/0 -o {root}", timeout=300)
        server.wait_until_succeeds(
            f"journalctl -u acme-order-renew-{domain}.service | grep 'Server responded with a certificate' >/dev/null",
            timeout=300,
        )

    with subtest("the console and API answer through nginx and MDMesh's edge"):
        internet.wait_until_succeeds(f"{https('/healthz')} | grep -x ok >/dev/null", timeout=300)
        internet.succeed(f"{https('/healthz/supervisor')} | grep -x ok >/dev/null")
        internet.succeed(f"{https('/')} | grep -i '<html' >/dev/null")
        # HTTP redirects to HTTPS; HSTS from the edge (it believes nginx's
        # X-Forwarded-Proto only from a trusted proxy).
        internet.succeed(f"curl -sI http://{domain}/ | grep -i '^location: https://' >/dev/null")
        internet.succeed(f"curl -sI --cacert {root} https://{domain}/ | grep -i '^strict-transport-security' >/dev/null")

    with subtest("nginx serves the listed APKs and their checksums"):
        internet.succeed(f"{https('/apks/test.apk')} -o /tmp/test.apk")
        internet.succeed("grep -x 'not really an apk' /tmp/test.apk")
        internet.succeed(f"{https('/apks/test.apk.sha256')} | sed 's|test.apk|/tmp/test.apk|' | sha256sum -c")
        headers = internet.succeed(f"curl -sI --cacert {root} https://{domain}/apks/test.apk")
        assert "application/vnd.android.package-archive" in headers, headers
        assert "no-cache" in headers, headers
        # No directory listing, and an unknown file is a 404 from nginx.
        internet.fail(f"{https('/apks/')}")
        internet.fail(f"{https('/apks/missing.apk')}")

    with subtest("a restart keeps the data and does not seed again"):
        password = server.succeed("cat /var/lib/mdmesh/admin-password")
        server.succeed("systemctl restart podman-mdmesh-server.service")
        server.wait_for_unit("mdmesh-seed.service", timeout=600)
        server.wait_until_succeeds("journalctl -u mdmesh-seed.service | grep 'database already seeded' >/dev/null", timeout=600)
        assert server.succeed("cat /var/lib/mdmesh/admin-password") == password
        internet.wait_until_succeeds(f"{https('/healthz')} | grep -x ok >/dev/null", timeout=300)
  '';
}
