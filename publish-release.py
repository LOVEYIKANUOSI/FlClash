"""Dawn 客户端发版（替代被卡巴斯基误删的 publish-windows.ps1）。

流程：上传 dist 安装包到 45 下载站 → 校验远端 sha256 → 面板登记 + 发布 → 回读清单。

用法（在 C:\\v2node\\flclash-rebrand 下）：
  py -3 publish-release.py --version 0.9.22 --code 2026121410 --notes "更新弹窗只显示版本号"
  py -3 publish-release.py --version 0.9.22 --code 2026121410 --skip-upload   # 只做面板
  py -3 publish-release.py --version 0.9.22 --code 2026121410 --skip-panel    # 只传 45

如需面板直接读本地文件（不走 45），加 --local-file 参数。
"""
import argparse
import hashlib
import os
import sys

import paramiko

HOST45 = "45.14.113.154"
HOST70 = "70.39.180.218"
KEY45 = os.path.expanduser("~/.ssh/key_45")
KEY70 = os.path.expanduser("~/.ssh/panel_key")
REMOTE_ROOT = "/www/wwwroot/update.000000.help"
DOWNLOAD_DOMAIN = "update.000000.help"
CONTAINER = "wyx-v2board-app-a"


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def ssh_client(key_path, host):
    cli = paramiko.SSHClient()
    cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    cli.connect(host, username="root", pkey=paramiko.Ed25519Key.from_private_key_file(key_path),
                timeout=20, look_for_keys=False, allow_agent=False)
    return cli


def run(cli, cmd, timeout=600, quiet=False):
    _, out, err = cli.exec_command(cmd, timeout=timeout)
    o = out.read().decode("utf-8", "replace")
    e = err.read().decode("utf-8", "replace")
    rc = out.channel.recv_exit_status()
    if not quiet:
        print(f"$ {cmd}\n{o}{e}".rstrip())
    if rc != 0:
        raise RuntimeError(f"命令失败 rc={rc}: {cmd}\n{e}")
    return o


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", required=True)
    ap.add_argument("--code", type=int, required=True)
    ap.add_argument("--notes", default="")
    ap.add_argument("--channel", default="stable")
    ap.add_argument("--optional", action="store_true", help="不强制更新")
    ap.add_argument("--skip-upload", action="store_true")
    ap.add_argument("--skip-panel", action="store_true")
    ap.add_argument("--local-file", action="store_true", help="面板直接用本地文件（不经 45 下载）")
    args = ap.parse_args()

    root = os.path.dirname(os.path.abspath(__file__))
    setup_path = os.path.join(root, "dist", f"Clash-{args.version}-x64-setup.exe")
    if not os.path.isfile(setup_path):
        print(f"安装包不存在：{setup_path}（先运行 build + package-windows.ps1）")
        return 1
    size = os.path.getsize(setup_path)
    sha = sha256_file(setup_path)
    url = f"https://{DOWNLOAD_DOMAIN}/clash/{args.version}/Clash-{args.version}-x64-setup.exe"
    print(f"=== {args.version} ({args.code}) {size} 字节 sha256={sha}\n=== {url}")

    if not args.skip_upload:
        cli = ssh_client(KEY45, HOST45)
        try:
            remote_dir = f"{REMOTE_ROOT}/clash/{args.version}"
            run(cli, f"mkdir -p '{remote_dir}'")
            sftp = cli.open_sftp()
            sftp.put(setup_path, f"/tmp/clash-publish-{args.version}.exe")
            sftp.close()
            run(cli, f"mv '/tmp/clash-publish-{args.version}.exe' '{remote_dir}/Clash-{args.version}-x64-setup.exe'"
                     f" && chown -R www:www '{remote_dir}' && chmod -R 755 '{remote_dir}'"
                     f" && sha256sum '{remote_dir}/Clash-{args.version}-x64-setup.exe'")
            remote_sha = run(cli, f"sha256sum '{remote_dir}/Clash-{args.version}-x64-setup.exe' | cut -d' ' -f1",
                             quiet=True).strip()
            if remote_sha != sha:
                print(f"远端 sha256 不一致：local={sha} remote={remote_sha}")
                return 1
            print("远端 sha256 校验通过")
        finally:
            cli.close()

    if not args.skip_panel:
        cli = ssh_client(KEY70, HOST70)
        try:
            if args.local_file:
                sftp = cli.open_sftp()
                sftp.put(setup_path, f"/tmp/clash-panel-{args.version}.exe")
                sftp.close()
                run(cli, f"docker cp /tmp/clash-panel-{args.version}.exe {CONTAINER}:/tmp/Clash-{args.version}.exe")
            else:
                run(cli, f"curl -fL --retry 3 -o /tmp/clash-panel-{args.version}.exe '{url}'")
                run(cli, f"docker cp /tmp/clash-panel-{args.version}.exe {CONTAINER}:/tmp/Clash-{args.version}.exe")
            notes_esc = args.notes.replace("'", "'\\''")
            optional_flag = " --optional" if args.optional else ""
            run(cli, f"docker exec {CONTAINER} php artisan client:update:add "
                     f"/tmp/Clash-{args.version}.exe '{url}' {args.version} {args.code} "
                     f"--notes='{notes_esc}'{optional_flag} --publish")
            run(cli, f"docker exec {CONTAINER} rm -f /tmp/Clash-{args.version}.exe")
            run(cli, "docker exec wyx-v2board-mysql sh -c "
                     "'mysql -uroot -p\"$MYSQL_ROOT_PASSWORD\" wyx_v2board -N -e \"SELECT id,status,version_name,version_code,file_name,file_size,sha256 FROM v2_client_update ORDER BY id DESC LIMIT 2;\"'")
        finally:
            cli.close()
    print("DONE")
    return 0


if __name__ == "__main__":
    sys.exit(main())
