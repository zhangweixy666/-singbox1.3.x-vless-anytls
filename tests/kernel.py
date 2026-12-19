"""Check the actual shell generator with a verified release; no listeners or accounts."""
from pathlib import Path
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import uuid

from upgrade import manager, transaction


def check(root):
    work = Path(root)
    version = re.search(r'^VERSION="([\d.]+)"', manager, re.M)[1]
    if len(sys.argv) == 2:
        core = Path(sys.argv[1]).resolve()
    else:
        platform = 'amd64_glibc'
        expected = re.search(r'^SB_SHA256_' + platform + r'=([a-f0-9]{64})$', manager, re.M)[1]
        url = ('https://github.com/SagerNet/sing-box/releases/download/v' + version +
               '/sing-box-' + version + '-linux-' + platform.replace('_', '-') + '.tar.gz')
        core = transaction.fetch(work, url, expected, '15', '240')
    assert transaction.run(core, 'version').splitlines()[0] == 'sing-box version ' + version
    pem = transaction.run(core, 'generate', 'tls-keypair', 'example.test')
    for name, kind in [('cert', 'CERTIFICATE'), ('key', '(?:EC |RSA |)PRIVATE KEY')]:
        block = re.search(r'-----BEGIN ' + kind + r'-----.*?-----END ' + kind + r'-----', pem, re.S)
        (work / name).write_text(block[0] + '\n')
    script = work / 'generate.sh'
    script.write_text(manager.rsplit('\nmain "$@"', 1)[0] + '''
defaults
BIN=$1
CFG_DIR=$2
LOG_DIR=$2
LOG=$2/log
CERT=$2/cert
KEY=$2/key
REALITY_DIR=$2/reality
REALITY_SHORT_ID=$3
shift 3
for pair in "$@"; do set_param "${pair%%=*}" "${pair#*=}"; done
reality_keys
generate_config "$CFG_DIR/config.json"
''')
    names = ['ANYTLS', 'TUIC', 'HY2', 'VLESS_WS', 'VMESS_WS', 'REALITY']
    tags = ['anytls-in', 'tuic-in', 'hy2-in', 'ws-in', 'vmess-in', 'reality-in']
    args = ['sh', script, core, work, secrets.token_hex(8)]
    for name in names:
        args.extend([name + '_UUID=' + str(uuid.uuid4()), name + '_PASSWORD=' + secrets.token_hex(16)])
    for index in range(1, 65):
        selected = [i for i in range(6) if min(index, 63) & (1 << i)]
        env = dict(os.environ, WS_LOCAL_ONLY='0' if index == 64 else '1')
        subprocess.run(args + [names[i] + '=1' for i in selected], env=env, check=True, timeout=20)
        cfg = json.loads((work / 'config.json').read_text())
        inbound = cfg['inbounds']
        assert sorted(i['tag'] for i in inbound) == sorted(tags[i] for i in selected)
        for item in inbound:
            if 'transport' in item:
                assert item['listen'] == ('::' if index == 64 else '127.0.0.1')
    print('PASS', version, '64 real-core checks')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as root:
        check(root)
