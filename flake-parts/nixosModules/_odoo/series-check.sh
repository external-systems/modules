# shellcheck shell=bash disable=SC2034,SC2154
# A fragment: hostSpec.services.odoo (odoo.nix, mkScript) sets prog, instances,
# golden_root and snapshot_root and puts lib.sh first; the built script is
# linted whole again by writeShellApplication.
# odoo-series-check NAME: runs as root first in odoo-NAME's pre-start.
# `-u all` updates a database within one Odoo series (19.0 to a newer
# 19.0) but cannot carry it to another (19.0 to 20.0): that needs Odoo's
# upgrade service. These are test databases, so a new series starts over:
# the database, its files and the reset copy go, and the next pre-start
# step creates the database again.
yes=false
name=$1
unit=$(field "$name" unit)
state=$(field "$name" stateDir)
db_exists "$unit" || exit 0

# The series the database was made with: base's version, as 19.0.1.3.
# Empty when Odoo never initialized it (the empty database PostgreSQL
# creates for the instance).
db_version=$(runuser -u postgres -- psql -qtA -d "$unit" -c \
  "SELECT latest_version FROM ir_module_module WHERE name = 'base'" 2>/dev/null || true)
[ -n "$db_version" ] || exit 0
db_series=$(cut -d. -f1-2 <<<"$db_version")

# The package's series: "Odoo Server 20.0-20261206" -> 20.0.
code_series=$(env -u ODOO_RC "$(field "$name" odoo)" --version | sed -nE 's/^Odoo Server ([0-9]+\.[0-9]+).*/\1/p')
[ -n "$code_series" ] || die "cannot read the Odoo version of $unit"
[ "$db_series" = "$code_series" ] && exit 0

echo "pre-start: Odoo $code_series cannot update a $db_series database; creating $unit again (test data is lost)"
drop_golden "$name"
drop_db "$unit"
sql -c "CREATE DATABASE \"$unit\" OWNER \"$unit\""
if [ -d "$state" ]; then
  find "$state" -mindepth 1 -delete
fi
