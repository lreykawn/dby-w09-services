#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""在设备上读 fscrypt 上下文：mode / flags / 描述符 / nonce"""
import os
import struct
import sys

PATHS = [
    '/mnt/dby/media/0/Documents/妇产科学知识点.docx',
    '/mnt/dby/media/0/Documents',
    '/mnt/dby/media/.s1/payload.bin',
    '/mnt/dby/media/.dbyn1/payload.bin',
]

FLAGS = {
    0x01: 'PAD_1',
    0x02: 'PAD_2',
    0x04: 'DIRECT_KEY',
    0x08: 'IV_INO_LBLK_64',
    0x10: 'IV_INO_LBLK_32',
    0x20: 'USR_HASHED_INO',
}


def show(p):
    print('=' * 70)
    print(p)
    try:
        names = os.listxattr(p)
    except OSError as e:
        print('  listxattr 失败：', e)
        return
    print('  xattrs:', names)
    for n in names:
        try:
            v = os.getxattr(p, n)
        except OSError as e:
            print('   %s: 读失败 %s' % (n, e))
            continue
        print('   %s (%d): %s' % (n, len(v), v.hex(' ')))
        # fscrypt_context_v1 解析
        if len(v) >= 28 and v[0] == 1:
            ver, cmode, fmode, flags = v[0], v[1], v[2], v[3]
            desc = v[4:12]
            nonce = v[12:28]
            print('     -> v%d contents_mode=%d filenames_mode=%d flags=%#04x %s'
                  % (ver, cmode, fmode, flags,
                     ','.join(FLAGS.get(b, hex(b)) for b in [1 << i for i in range(8)] if flags & (1 << i))))
            print('     -> descriptor=%s  nonce=%s' % (desc.hex(), nonce.hex()))
        elif len(v) >= 24 and v[0] == 2:
            print('     -> v2: mode=%d flags=%#x' % (v[1], v[2]))


for p in PATHS:
    show(p)

# 再来一发 ioctl 拿 policy（不含 nonce，但 flags 一致）
print('=' * 70)
print('FS_IOC_GET_ENCRYPTION_POLICY')
import fcntl
FS_IOC_GET_ENCRYPTION_POLICY = 0x800c6613
for p in PATHS:
    try:
        fd = os.open(p, os.O_RDONLY)
    except OSError as e:
        print('  open fail', p, e)
        continue
    buf = bytearray(12)
    try:
        fcntl.ioctl(fd, FS_IOC_GET_ENCRYPTION_POLICY, buf, True)
        ver, cmode, fmode, flags = buf[0], buf[1], buf[2], buf[3]
        print('  %-60s v%d cmode=%d fmode=%d flags=%#x desc=%s'
              % (p[-58:], ver, cmode, fmode, flags, buf[4:12].hex()))
    except OSError as e:
        print('  %-60s ioctl 失败 %s' % (p[-58:], e))
    finally:
        os.close(fd)
