#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# this script copies cert recorded in INFO file from src to des.
# 兼容 python2.7 / python3，DSM 7 上由调用方优先选择 python3
# 注意：上面的 coding 声明必须保留在前两行，否则 python2 遇到中文注释会直接 SyntaxError
#
# 退出码：
#   0  全部部署成功；目标目录不存在的第三方套件(isPkg=True)视为未安装，跳过
#   1  INFO 读取失败、源证书缺失或为空、核心系统服务(isPkg=False)目录缺失、
#      任一目标目录复制失败、或服务列表非空但没有任何一个目标目录存在

from __future__ import print_function

import io
import json
import os
import shutil
import stat
import sys

CERT_FILES = [
    'cert.pem',
    'privkey.pem',
    'fullchain.pem'
]

OPTIONAL_CHAIN_FILE = 'chain.pem'

CERT_BASE_PATH = '/usr/syno/etc/certificate'
PKG_CERT_BASE_PATH = '/usr/local/etc/certificate'


def safe_print(msg):
    try:
        print(msg)
    except UnicodeEncodeError:
        enc = getattr(sys.stdout, 'encoding', None) or 'utf-8'
        if sys.version_info[0] < 3:
            print(msg.encode(enc, 'replace'))
        else:
            print(msg.encode(enc, 'replace').decode(enc, 'replace'))


def is_nonempty_file(path):
    return os.path.isfile(path) and os.path.getsize(path) > 0


def is_safe_segment(val):
    if not val or not isinstance(val, (str, type(u''))):
        return False
    if val in ('.', '..'):
        return False
    if '/' in val or '\\' in val or '\x00' in val:
        return False
    return True


def atomic_replace(src, dst):
    if hasattr(os, 'replace'):
        os.replace(src, dst)
    else:
        os.rename(src, dst)


def stage_file(src, des, tmp):
    shutil.copy2(src, tmp)
    # 若目标文件已存在，保留其原有权限位与属主（避免原子替换改变非 root 服务权限）
    if os.path.exists(des):
        st = os.stat(des)
        os.chmod(tmp, stat.S_IMODE(st.st_mode))
        if hasattr(os, 'chown'):
            try:
                os.chown(tmp, st.st_uid, st.st_gid)
            except OSError:
                pass


def cleanup_tmps(staged_ops):
    for _, tmp, _ in staged_ops:
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except OSError:
            pass


def main():
    if len(sys.argv) < 2:
        safe_print('[ERR] usage: crt_cp.py <archive_dir_name>')
        return 1

    src_dir_name = sys.argv[1]
    if not is_safe_segment(src_dir_name):
        safe_print('[ERR] invalid archive_dir_name: %r' % (src_dir_name,))
        return 1

    archive_path = os.path.join(CERT_BASE_PATH, '_archive')
    info_file_path = os.path.join(archive_path, 'INFO')

    try:
        with io.open(info_file_path, 'r', encoding='utf-8-sig') as f:
            info = json.load(f)
        services = info[src_dir_name]['services']
        if not isinstance(services, list):
            raise TypeError('services is not a list')
    except Exception as e:
        safe_print('[ERR] load INFO file %s fail: %s' % (info_file_path, e))
        return 1

    cp_from_dir = os.path.join(archive_path, src_dir_name)
    missing = [name for name in CERT_FILES
               if not is_nonempty_file(os.path.join(cp_from_dir, name))]
    if missing:
        safe_print('[ERR] source cert file missing or empty in %s: %s'
                   % (cp_from_dir, ', '.join(missing)))
        return 1

    has_src_chain = is_nonempty_file(
        os.path.join(cp_from_dir, OPTIONAL_CHAIN_FILE))

    if not services:
        # 证书没有绑定任何服务不算失败，后续 reload / Plex 导出照常进行
        safe_print('[WRN] no service is bound to certificate %s, nothing to deploy'
                   % src_dir_name)
        return 0

    pid = os.getpid()
    staged_services = []  # list of (display_name, [(src, tmp, des), ...])
    all_staged_ops = []   # flat list for cleanup on failure
    skipped = 0
    failed = 0

    # Phase 1: 校验全部服务条目并将证书暂存到各目标目录的临时文件；
    # 任一失败时清理临时文件且不触碰任何现有生效证书，避免半更新状态。
    for service in services:
        try:
            if not isinstance(service, dict):
                raise TypeError('service entry is not a dict')
            subscriber = service['subscriber']
            svc_name = service['service']
            is_pkg = bool(service['isPkg'])
            display_name = service.get('display_name') or svc_name
        except (KeyError, TypeError) as e:
            failed += 1
            safe_print('[ERR] malformed service entry %r: %s' % (service, e))
            continue

        if not is_safe_segment(subscriber) or not is_safe_segment(svc_name):
            failed += 1
            safe_print('[ERR] unsafe service path components in %r' % (service,))
            continue

        base = PKG_CERT_BASE_PATH if is_pkg else CERT_BASE_PATH
        base_norm = os.path.normpath(base)
        cp_to_dir = os.path.normpath(os.path.join(base_norm, subscriber, svc_name))
        if not cp_to_dir.startswith(base_norm + os.sep):
            failed += 1
            safe_print('[ERR] target dir escapes base path: %s' % cp_to_dir)
            continue

        if not os.path.isdir(cp_to_dir):
            if is_pkg:
                # 第三方套件目标目录不存在通常表示套件未安装，跳过
                skipped += 1
                safe_print('[WRN] skip %s: target dir %s not found'
                           % (display_name, cp_to_dir))
            else:
                # 核心系统服务（如 system/default）目录不存在不能静默跳过
                failed += 1
                safe_print('[ERR] required system service dir %s not found for %s'
                           % (cp_to_dir, display_name))
            continue

        files_to_copy = list(CERT_FILES)
        if has_src_chain and os.path.isfile(
                os.path.join(cp_to_dir, OPTIONAL_CHAIN_FILE)):
            files_to_copy.append(OPTIONAL_CHAIN_FILE)

        svc_ops = []
        ok = True
        for name in files_to_copy:
            src = os.path.join(cp_from_dir, name)
            des = os.path.join(cp_to_dir, name)
            tmp = os.path.join(cp_to_dir, '.%s.tmp.%d' % (name, pid))
            try:
                stage_file(src, des, tmp)
                svc_ops.append((src, tmp, des))
                all_staged_ops.append((src, tmp, des))
            except Exception as e:
                ok = False
                safe_print('[ERR] stage copy from %s to %s fail: %s'
                           % (src, tmp, e))
                break

        if ok:
            staged_services.append((display_name, svc_ops))
        else:
            failed += 1

    if failed > 0:
        cleanup_tmps(all_staged_ops)
        safe_print('deploy summary: 0 deployed, %d skipped, %d failed (rolled back staged files)'
                   % (skipped, failed))
        safe_print('[ERR] some services failed staging; no existing service certs were modified')
        return 1

    if not staged_services:
        cleanup_tmps(all_staged_ops)
        safe_print('deploy summary: 0 deployed, %d skipped, 0 failed' % skipped)
        safe_print('[ERR] none of the %d service target dirs exists' % len(services))
        return 1

    # Phase 2: 全部暂存成功，原子替换所有目标证书
    deployed = 0
    for display_name, svc_ops in staged_services:
        safe_print('Copy cert for %s' % display_name)
        ok = True
        for _, tmp, des in svc_ops:
            try:
                atomic_replace(tmp, des)
            except Exception as e:
                ok = False
                safe_print('[ERR] atomic replace %s -> %s fail: %s'
                           % (tmp, des, e))
        if ok:
            deployed += 1
        else:
            failed += 1

    cleanup_tmps(all_staged_ops)
    safe_print('deploy summary: %d deployed, %d skipped, %d failed'
               % (deployed, skipped, failed))

    if failed > 0:
        safe_print('[ERR] some existing service dirs were not updated cleanly')
        return 1

    return 0


if __name__ == '__main__':
    sys.exit(main())
