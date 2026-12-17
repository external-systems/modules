# hostSpec.networking.tailscale.operatorFollowsSession: the tray makes
# the session's user the Tailscale operator. tailscaled takes one
# operator; each normal user may set only themselves, without a password,
# and then runs tailscale without sudo. Offline: tailscaled runs logged
# out, which is enough for the LocalAPI permission check.
_: {
  nodes.machine = {
    hostSpec.networking.tailscale = {
      enable = true;
      systray = true;
    };
    users.users = {
      alice.isNormalUser = true;
      bob.isNormalUser = true;
    };
  };

  testScript = ''
    machine.wait_for_unit("tailscaled.service")

    # the store path, as the tray unit runs it (sudo matches the path);
    # bin/tailscale is a link to tailscaled, so resolve the directory only
    ts = machine.succeed("echo $(dirname $(readlink -f $(command -v tailscale)))/tailscale").strip()

    def as_user(user, cmd):
        return machine.execute(f"su - {user} -c '{cmd.replace('TS', ts)}' 2>&1")

    with subtest("a user is no operator by default"):
        rc, out = as_user("alice", "tailscale set --accept-routes=false")
        assert rc != 0, out

    with subtest("a user makes only themselves the operator"):
        rc, out = as_user("alice", "sudo -n TS set --operator=bob")
        assert rc != 0, f"alice set bob: {out}"
        rc, out = as_user("alice", "sudo -n TS set --accept-routes=true")
        assert rc != 0, f"alice ran another command: {out}"
        rc, out = as_user("alice", "sudo -n TS set --operator=alice")
        assert rc == 0, out

    with subtest("the operator runs tailscale without sudo; the last user holds it"):
        rc, out = as_user("alice", "tailscale set --accept-routes=false")
        assert rc == 0, out
        rc, out = as_user("bob", "sudo -n TS set --operator=bob")
        assert rc == 0, out
        rc, out = as_user("alice", "tailscale set --accept-routes=false")
        assert rc != 0, f"alice still operator: {out}"
        rc, out = as_user("bob", "tailscale set --accept-routes=false")
        assert rc == 0, out

    with subtest("the tray sets it at session start"):
        pre = machine.succeed("cat /etc/systemd/user/tailscale-systray.service")
        assert "set --operator=%u" in pre, pre
  '';
}
