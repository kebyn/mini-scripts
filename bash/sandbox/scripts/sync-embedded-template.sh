#!/usr/bin/env bash
# Check or sync the embedded user-data template inside sandbox.sh from user-data.yaml.tmpl.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX="${SCRIPT_DIR}/../sandbox.sh"
TEMPLATE="${SCRIPT_DIR}/../user-data.yaml.tmpl"
CHECK_ONLY=0

usage() {
    cat <<'EOF'
Usage:
  scripts/sync-embedded-template.sh [--check] [--sandbox PATH] [--template PATH]

Syncs write_embedded_user_data() inside sandbox.sh from user-data.yaml.tmpl.
  --check          Verify byte-for-byte parity without modifying sandbox.sh
  --sandbox PATH   Path to sandbox.sh (default: ../sandbox.sh)
  --template PATH  Path to user-data.yaml.tmpl (default: ../user-data.yaml.tmpl)
  -h, --help       Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)    CHECK_ONLY=1; shift ;;
        --sandbox)  SANDBOX="${2:?missing value for --sandbox}"; shift 2 ;;
        --template) TEMPLATE="${2:?missing value for --template}"; shift 2 ;;
        -h|--help)  usage; exit 0 ;;
        *) printf 'sync-embedded-template: error: unknown option: %s\n' "$1" >&2; exit 1 ;;
    esac
done

[ -f "$SANDBOX" ] || { printf 'sync-embedded-template: error: sandbox not found: %s\n' "$SANDBOX" >&2; exit 1; }
[ -f "$TEMPLATE" ] || { printf 'sync-embedded-template: error: template not found: %s\n' "$TEMPLATE" >&2; exit 1; }

python3 - "$SANDBOX" "$TEMPLATE" "$CHECK_ONLY" <<'PY'
import difflib
import os
import pathlib
import sys
import tempfile

sandbox_path = pathlib.Path(sys.argv[1])
template_path = pathlib.Path(sys.argv[2])
check_only = sys.argv[3] == "1"

sandbox_text = sandbox_path.read_text()
template_text = template_path.read_text()

if any(line == "EOF" for line in template_text.splitlines()):
    print(
        "sync-embedded-template: error: template contains a standalone 'EOF' line which would break the heredoc in sandbox.sh",
        file=sys.stderr,
    )
    sys.exit(1)

start_marker = "write_embedded_user_data() {\n    cat <<'EOF'\n"
end_marker = "\nEOF\n}"

s_idx = sandbox_text.find(start_marker)
if s_idx < 0:
    print("sync-embedded-template: error: could not find write_embedded_user_data() heredoc start", file=sys.stderr)
    sys.exit(1)
body_start = s_idx + len(start_marker)
body_end = sandbox_text.find(end_marker, body_start)
if body_end < 0:
    print("sync-embedded-template: error: could not find write_embedded_user_data() heredoc end", file=sys.stderr)
    sys.exit(1)

current_body = sandbox_text[body_start:body_end] + "\n"
if current_body == template_text:
    print("sync-embedded-template: embedded template is up to date")
    sys.exit(0)

if check_only:
    diff = difflib.unified_diff(
        template_text.splitlines(keepends=True),
        current_body.splitlines(keepends=True),
        fromfile=str(template_path),
        tofile=f"{sandbox_path}:write_embedded_user_data",
    )
    sys.stderr.writelines(diff)
    print("sync-embedded-template: error: embedded template differs from template file", file=sys.stderr)
    sys.exit(1)

new_body = template_text[:-1] if template_text.endswith("\n") else template_text
updated = sandbox_text[:body_start] + new_body + sandbox_text[body_end:]
mode = sandbox_path.stat().st_mode & 0o777
fd, tmp_name = tempfile.mkstemp(dir=sandbox_path.parent, prefix=".sync-tmpl.")
try:
    with os.fdopen(fd, "w") as fh:
        fh.write(updated)
    os.chmod(tmp_name, mode)
    os.replace(tmp_name, sandbox_path)
except Exception:
    if os.path.exists(tmp_name):
        os.unlink(tmp_name)
    raise
print(f"sync-embedded-template: updated {sandbox_path} from {template_path}")
PY
