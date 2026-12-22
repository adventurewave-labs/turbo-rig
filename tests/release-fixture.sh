#!/usr/bin/env bash
# Map GitHub downloads to a local archive. Optional arguments supply the
# already verified archive and checksum for the container integration test.
set -euo pipefail
src=$(cd "$(dirname "$0")/.." && pwd -P)
work="${FIXTURE:?fixture directory required}"
mkdir -p "$work/bin"
python3 - "$src" "$@" <<'PY'
import hashlib, json, os, sys, tarfile
from pathlib import Path
root = Path(os.environ['FIXTURE'])
src = Path(sys.argv[1])
pin = os.environ['PIN']
assert json.loads((src/"src/turbo-rig/devcontainer-feature.json").read_text())["options"]["version"]["default"] == pin
name = "turbo-rig-" + pin + ".tar.gz"
if len(sys.argv) == 4:
    (root/"1").symlink_to(sys.argv[2])
    (root/"2").symlink_to(sys.argv[3])
else:
    assert len(sys.argv) == 2
    with tarfile.open(root/"1", "w:gz") as archive:
        archive.add(src, arcname="turbo-rig")
    digest = hashlib.sha256((root/"1").read_bytes()).hexdigest()
    (root/"2").write_text(digest + "  " + name + "\n")
(root/pin).write_text(json.dumps(dict(tag_name=pin, assets=[
    dict(name=name, id=1), dict(name=name+".sha256", id=2)])))
PY
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
dest=/dev/stdout
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift; dest=$1 ;;
    https://api.github.com/repos/adventurewave-labs/turbo-rig/releases/tags/"$PIN") file=$PIN ;;
    https://api.github.com/repos/adventurewave-labs/turbo-rig/releases/assets/[12]) file=$(basename "$1") ;;
  esac
  shift
done
cat "$FIXTURE/$file" > "$dest"
STUB
chmod +x "$work/bin/curl"
