"""Refresh embedded copies without adding dependencies to downloaded managers."""
import argparse
from pathlib import Path

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--check', action='store_true')
args = parser.parse_args()


def sync(source, target, begin, end, target_end=None):
    def span(text, last):
        if text.count(begin) != 1 or text.count(last) != 1:
            raise SystemExit(f'non-unique markers: {begin} / {last}')
        return text.index(begin), text.index(last, text.index(begin))

    src = (root / source).read_text()
    dst = (root / target).read_text()
    a, b = span(src, end)
    i, j = span(dst, target_end or end)
    updated = dst[:i] + src[a:b].rstrip() + '\n' + dst[j:]
    if updated != dst:
        if args.check:
            raise SystemExit(f'{target} out of sync: run python3 tools/sync.py')
        (root / target).write_text(updated)


cf = 'cloudflared-manager.sh'
reset = 'cloudflared-reset-all.sh'
sync('singbox-manager.sh', cf, '# BEGIN shared maintenance', '# END shared maintenance')
sync(cf, reset, '\ncert_is_valid() {', '\nlogin_cf() {', '\nconfirm_reset() {')
sync(cf, reset, '\narch_info() {', '\ninstall_dependencies() {')
sync(cf, reset, '\nCLOUDFLARED_VERSION=', '\nCF_DIR=', '\nCF_BIN=')
