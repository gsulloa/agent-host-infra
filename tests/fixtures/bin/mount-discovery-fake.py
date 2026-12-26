#!/usr/bin/env python3
"""Hermetic block topology and effect journal for mount-data.bats."""
import json
import os
import pathlib
import sys

cmd = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
base = pathlib.Path(os.environ['TEST_TMP'])
scenario = os.environ.get('DISK_SCENARIO', 'blank')
marker = base / 'formatted'
with (base / 'journal').open('a') as f:
    f.write(json.dumps([cmd] + args) + '\n')


def disk(name, ident, **kw):
    return dict(name='/dev/' + name, **{'maj:min': ident}, size=100 * 1024**3,
                type='disk', fstype=None, label=None, uuid=None,
                mountpoints=[None], **kw)


if cmd == 'lsblk':
    root = disk('root', '259:0')
    if scenario != 'whole-root':
        root['children'] = [dict(name='/dev/root1', **{'maj:min': '259:1'},
                                 type='part', size=100 * 1024**3, fstype='ext4',
                                 label=None, uuid='root-uuid', mountpoints=['/'])]
    else:
        root.update(fstype='ext4', uuid='root-uuid', mountpoints=['/'])
    data = disk('data', '259:2')
    nodes = [root]
    count = int((base / 'sleeps').read_text()) if (base / 'sleeps').exists() else 0
    if scenario != 'missing' and (scenario != 'delayed' or count >= 2):
        nodes.append(data)
    if scenario in ('label', 'mounted', 'wrong-mount', 'duplicate-label', 'mount-failure', 'wrong-result') or marker.exists():
        data.update(fstype='ext4', label='agent-host-data', uuid='data-uuid')
    if scenario == 'children':
        data['children'] = [dict(name='/dev/data1', **{'maj:min': '259:3'}, type='part',
                                 fstype=None, label=None, uuid=None, mountpoints=[None])]
    if scenario in ('mounted', 'busy'):
        data['mountpoints'] = [os.environ['AGENT_HOST_DATA_MOUNTPOINT'] if scenario == 'mounted' else '/elsewhere']
    if scenario == 'signature':
        data['fstype'] = 'xfs'
    if scenario in ('root-label', 'alias-root'):
        root['children'][0].update(label='agent-host-data', uuid='root-uuid')
        if scenario == 'alias-root':
            root['children'][0]['name'] = '/dev/disk/by-label/agent-host-data'
    if scenario == 'multiple':
        nodes.append(disk('extra', '259:4'))
    if scenario == 'duplicate-label':
        extra = disk('extra', '259:4')
        extra.update(label='agent-host-data', fstype='ext4', uuid='other-uuid')
        nodes.append(extra)
    if scenario == 'bad-mountpoints':
        del data['mountpoints']
    if scenario == 'bad-json':
        print('{}')
    elif scenario == 'discovery-error':
        sys.exit(1)
    else:
        print(json.dumps({'blockdevices': nodes}))
elif cmd == 'findmnt':
    if args[-1] == '/':
        if scenario == 'unknown-root':
            sys.exit(1)
        print('259:0' if scenario == 'whole-root' else '259:1')
    else:
        print('259:1' if scenario in ('wrong-mount', 'wrong-result') else '259:2')
elif cmd == 'mountpoint':
    sys.exit(0 if scenario in ('mounted', 'wrong-mount') else 1)
elif cmd == 'blkid':
    counter = base / 'probes'
    probes = int(counter.read_text()) + 1 if counter.exists() else 1
    counter.write_text(str(probes))
    if scenario == 'signature-race' and probes > 1:
        print('PTTYPE=gpt')
        sys.exit(0)
    if scenario == 'probe-error':
        sys.exit(4)
    if scenario in ('label', 'mounted', 'wrong-mount', 'duplicate-label', 'mount-failure', 'wrong-result') or marker.exists():
        uuid = 'other-uuid' if (base / 'resized').exists() and os.environ.get('RESIZE_SCENARIO') == 'uuid-change' else 'data-uuid'
        print(uuid if 'UUID' in args else 'DEVNAME=/dev/data\nTYPE=ext4\nLABEL=agent-host-data\nUUID=' + uuid)
    elif scenario == 'hidden-signature':
        print('PTTYPE=gpt')
    else:
        sys.exit(2)
elif cmd == 'sleep':
    path = base / 'sleeps'
    path.write_text(str(int(path.read_text()) + 1 if path.exists() else 1))
elif cmd == 'dumpe2fs':
    resize = os.environ.get('RESIZE_SCENARIO', '')
    if resize == 'bad-dump':
        print('garbage')
    else:
        gb = 100 if (base / 'resized').exists() else int(os.environ.get('FAKE_FS_GB', '100'))
        print('Filesystem volume name:   agent-host-data\nBlock count:              %d\nBlock size:               4096' % (gb * 262144))
elif cmd == 'resize2fs':
    resize = os.environ.get('RESIZE_SCENARIO', '')
    if resize == 'fail':
        sys.exit(1)
    if resize != 'no-grow':
        (base / 'resized').touch()
elif cmd == 'mkfs.ext4':
    marker.touch()
elif cmd == 'mount' and scenario == 'mount-failure':
    sys.exit(1)
elif cmd == 'id':
    sys.exit(1)
elif cmd not in ('mount', 'systemctl', 'chown'):
    sys.exit('unexpected fake command: ' + cmd)
