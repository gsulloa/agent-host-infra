#!/usr/bin/env python3
"""Build fake release assets for linux amd64 plus a matching versions file.

Usage: make_assets.py ASSET_DIR VERSIONS_FILE LOCK_FILE
The assets only contain tiny shell scripts; hashes are real so that the
installer's verification is exercised.
"""
import hashlib
import io
import sys
import tarfile
import zipfile
from pathlib import Path

assets, versions, lock = (Path(a) for a in sys.argv[1:4])
assets.mkdir(parents=True, exist_ok=True)

V = {'TERRAFORM': '1.11.4', 'TFLINT': '0.66.0', 'TRIVY': '0.77.0',
     'SHELLCHECK': '0.12.0', 'SHFMT': '3.15.0', 'GITLEAKS': '8.30.1',
     'BATS': '1.14.0', 'UV': '0.14.0', 'CHECKOV': '3.4.19'}
script = b'#!/bin/sh\necho fake tool\n'
uv_script = Path(__file__).with_name('uv').read_bytes()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_zip(name, member, data):
    with zipfile.ZipFile(assets / name, 'w') as z:
        z.writestr(member, data)


def write_tgz(name, members):
    with tarfile.open(assets / name, 'w:gz') as t:
        for member, data in members.items():
            info = tarfile.TarInfo(member)
            info.size = len(data)
            info.mode = 0o755
            t.addfile(info, io.BytesIO(data))


write_zip(f"terraform_{V['TERRAFORM']}_linux_amd64.zip", 'terraform', script)
write_zip('tflint_linux_amd64.zip', 'tflint', script)
write_tgz(f"trivy_{V['TRIVY']}_Linux-64bit.tar.gz", {'trivy': script, 'README.md': b'x'})
write_tgz(f"shellcheck-v{V['SHELLCHECK']}.linux.x86_64.tar.gz",
          {f"shellcheck-v{V['SHELLCHECK']}/shellcheck": script})
(assets / f"shfmt_v{V['SHFMT']}_linux_amd64").write_bytes(script)
write_tgz(f"gitleaks_{V['GITLEAKS']}_linux_x64.tar.gz", {'gitleaks': script})
root = f"bats-core-{V['BATS']}"
write_tgz(f"v{V['BATS']}.tar.gz", {f'{root}/bin/bats': script,
                                     f'{root}/libexec/bats-core/bats': script,
                                     f'{root}/lib/bats-core/helper.bash': b'# helper\n'})
write_tgz('uv-x86_64-unknown-linux-gnu.tar.gz', {'uv-x86_64-unknown-linux-gnu/uv': uv_script})

lock.write_text(f"checkov=={V['CHECKOV']} \\\n    --hash=sha256:{'a' * 64}\n")

lines = [f'GATE_{k}_VERSION={v}' for k, v in V.items()]
lines.append('GATE_CHECKOV_PYTHON=3.12')
files = {
    'TERRAFORM': f"terraform_{V['TERRAFORM']}_linux_amd64.zip",
    'TFLINT': 'tflint_linux_amd64.zip',
    'TRIVY': f"trivy_{V['TRIVY']}_Linux-64bit.tar.gz",
    'SHELLCHECK': f"shellcheck-v{V['SHELLCHECK']}.linux.x86_64.tar.gz",
    'SHFMT': f"shfmt_v{V['SHFMT']}_linux_amd64",
    'GITLEAKS': f"gitleaks_{V['GITLEAKS']}_linux_x64.tar.gz",
    'UV': 'uv-x86_64-unknown-linux-gnu.tar.gz',
}
for tool, name in files.items():
    for plat in ('LINUX_AMD64', 'LINUX_ARM64', 'DARWIN_ARM64'):
        # Only the linux amd64 assets exist; the others are never fetched here.
        digest = sha(assets / name) if plat == 'LINUX_AMD64' else '0' * 64
        lines.append(f'GATE_{tool}_SHA256_{plat}={digest}')
lines.append(f"GATE_BATS_SHA256={sha(assets / (f'v' + V['BATS'] + '.tar.gz'))}")
versions.write_text('\n'.join(lines) + '\n')
