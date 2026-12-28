#!/usr/bin/env bash
# Run as root. Optionally put --public[=IPv4] or --loopback before the source.
# Installs and upgrades default to public IPv4 HTTPS. Use --loopback to keep a host private.
#   bash install.sh owner/repo [vX.Y.Z]    install or upgrade from a GitHub release
#   bash install.sh --local DIRECTORY      install or upgrade from a local package
#   bash install.sh --uninstall [--purge]  remove the service and program; --purge also deletes data and the user
set -euo pipefail
fail() { echo "ExitLink: $*" >&2; exit 1; }
[[ $(uname -s) == Linux ]] || fail '需要 Linux 且必须使用 systemd。'
base=/opt/exitlink
cli=/usr/local/bin/exitlink
lock_install() {
    # The socket worker already holds this same open file description across the installer handoff.
    if [[ ! /proc/self/fd/9 -ef /run/exitlink-install.lock ]]; then exec 9>/run/exitlink-install.lock; fi
    flock -n 9 || fail '另一个 ExitLink 安装进程正在运行，请稍后再试。'
}
remove_update_socket() {
    if [[ -f /etc/systemd/system/exitlink-update.socket ]]; then
        systemctl disable --now exitlink-update.socket
        rm -f /etc/systemd/system/exitlink-update.socket /etc/systemd/system/exitlink-update@.service
        systemctl daemon-reload
    fi
    rm -f /run/exitlink-update.status
}
uninstall() {
    [[ $EUID -eq 0 ]] || fail '卸载需要 root 权限。'
    command -v systemctl >/dev/null || fail '找不到 systemctl'
    if command -v flock >/dev/null; then lock_install; fi
    remove_update_socket
    systemctl disable --now exitlink.service 2>/dev/null || true
    rm -f /etc/systemd/system/exitlink.service
    systemctl daemon-reload
    systemctl reset-failed exitlink.service 2>/dev/null || true
    if [[ -L $cli && $(readlink "$cli") == "$base"/* ]]; then rm -f -- "$cli"; fi
    rm -rf -- "$base/current" "$base"/.current.* "$base/releases" "$base/install-source"
    if [[ $1 != purge ]]; then
        echo "ExitLink 已卸载。数据和 exitlink 用户已保留；如需连数据一起删除，请重新执行 --uninstall --purge（会删除 $base/data）。"
        return
    fi
    rm -rf -- "$base/data"
    rmdir -- "$base" 2>/dev/null || true
    if id -u exitlink >/dev/null 2>&1 && ! userdel exitlink; then
        echo 'ExitLink: 无法删除 exitlink 用户，请手动处理。' >&2
    fi
    if getent group exitlink >/dev/null && ! groupdel exitlink; then
        echo 'ExitLink: 无法删除 exitlink 用户组，请手动处理。' >&2
    fi
    echo 'ExitLink 及其数据已全部删除。'
}
if [[ ${1:-} == --uninstall ]]; then
    [[ $# -eq 1 || ($# -eq 2 && $2 == --purge) ]] || fail '用法：bash install.sh --uninstall [--purge]'
    uninstall "${2:+purge}"
    exit 0
fi
# Only a literal address can become a certificate SAN or be printed in an administrator URL.
valid_ip() {
    local part
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local octets=("${BASH_REMATCH[@]:1}")
    for part in "${octets[@]}"; do
        [[ $part == 0 || $part != 0* ]] && ((part <= 255)) || return 1
    done
    ((octets[0] > 0 && octets[0] != 127 && octets[0] < 224))
}
public_ip() {
    valid_ip "$1" || return 1
    case $1 in
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|169.254.*|100.6[4-9].*|100.[7-9]?.*|100.1[01]?.*|100.12[0-7].*) return 1 ;;
    esac
}
# The server-side SSH address is only a hint for choosing the panel IP.
read -r _ _ ssh_host _ <<< "${SSH_CONNECTION:-}"
detect_ip() {
    local addr addresses=()
    read -ra addresses < <(hostname -I 2>/dev/null) || true
    # Prefer the interface the administrator connected to on multihomed hosts.
    if public_ip "$ssh_host" && [[ " ${addresses[*]} " == *" $ssh_host "* ]]; then
        echo "$ssh_host"
        return
    fi
    for addr in "${addresses[@]}"; do
        public_ip "$addr" || continue
        echo "$addr"
        return
    done
    # NAT: the egress IP is a hint, never a bind target. Offline installation must still work.
    if addr=$(curl --noproxy '*' -4fsS --max-time 4 --max-filesize 64 https://api.ipify.org 2>/dev/null) && public_ip "$addr"; then
        echo "$addr"
    else
        echo auto
    fi
}
# Called by the unprivileged service on subsequent starts. Prefer the previous interface if still present.
if [[ ${1:-} == --detect-ip ]]; then
    ssh_host=${2:-}
    detect_ip
    exit 0
fi
acme=yes
if [[ ${1:-} == --self-signed ]]; then acme=no; shift; fi
panel=auto
case ${1:-} in
    --loopback) panel=loopback; shift ;;
    --public) panel=auto; shift ;;
    --public=*) panel=${1#*=}; valid_ip "$panel" || fail '--public= 后面需要跟一个合法的 IPv4 地址'; shift ;;
esac
case $(uname -m) in
    x86_64) arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) fail '仅支持 x86_64 和 aarch64 架构。' ;;
esac
[[ $# -ge 1 && $# -le 2 ]] || fail '用法：bash install.sh [--self-signed] [--public[=IPv4] | --loopback] (owner/repo [vX.Y.Z] | --local 目录) | --uninstall [--purge]'
if [[ $1 == --local ]]; then
    [[ $# -eq 2 && -d $2 ]] || fail '缺少本地安装包目录（--local 后面要跟目录路径）。'
else
    [[ $1 =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$ ]] || fail '第一个参数请写 owner/repo，例如 lkxkk7680-eng/exitlink2。'
    [[ $# -eq 1 || $2 =~ ^v[0-9][0-9A-Za-z.-]*$ ]] || fail '版本号格式不对，应形如 v1.1.0。'
fi
[[ $EUID -eq 0 ]] || fail '请用 root 运行，例如 sudo bash install.sh ...。'
if [[ ! -d /run/systemd/system ]] || ! command -v systemctl >/dev/null; then fail 'systemd 没有在运行，本安装方式需要 systemd。'; fi

# Packages bundle the .NET runtime and Xray, so .NET itself is never installed. The runtime still needs libstdc++,
# libgcc_s and OpenSSL (loaded at run time), outbound TLS needs CA certificates, and this script needs the tools below.
missing_dependencies() {
    local cmd ldconfig libs
    for cmd in curl tar gzip sha256sum install useradd runuser flock; do
        command -v "$cmd" >/dev/null || echo "$cmd"
    done
    ldconfig=$(command -v ldconfig || echo /sbin/ldconfig)
    if [[ -x $ldconfig ]] && libs=$("$ldconfig" -p 2>/dev/null); then
        [[ $libs == *'libstdc++.so.6 '* ]] || echo libstdc++
        [[ $libs == *'libgcc_s.so.1 '* ]] || echo libgcc
        [[ $libs =~ libssl\.so\.(3|1\.1)[[:space:]] ]] || echo openssl
    fi
    [[ -s /etc/ssl/certs/ca-certificates.crt || -s /etc/pki/tls/certs/ca-bundle.crt || -s /etc/ssl/ca-bundle.pem ]] ||
        echo ca-certificates
}
package_for() {
    case $1:$2 in
        *:sha256sum | *:install) echo coreutils ;;
        *:runuser | *:flock) echo util-linux ;;
        apt-get:useradd) echo passwd ;;
        zypper:useradd) echo shadow ;;
        *:useradd) echo shadow-utils ;;
        apt-get:libstdc++ | zypper:libstdc++) echo libstdc++6 ;;
        apt-get:libgcc) echo libgcc-s1 ;;
        zypper:libgcc) echo libgcc_s1 ;;
        dnf:openssl | yum:openssl) echo openssl-libs ;;
        # curl, tar, gzip, ca-certificates, libgcc and libstdc++ on dnf/yum; apt and zypper pull libssl with openssl.
        *) echo "$2" ;;
    esac
}
ensure_dependencies() {
    local missing manager='' packages=() item package
    mapfile -t missing < <(missing_dependencies)
    ((${#missing[@]})) || return 0
    for item in apt-get dnf yum zypper; do
        if command -v "$item" >/dev/null; then manager=$item; break; fi
    done
    [[ -n $manager ]] || fail "Missing ${missing[*]}. Install them with the system package manager, then rerun."
    for item in "${missing[@]}"; do
        package=$(package_for "$manager" "$item")
        [[ " ${packages[*]} " == *" $package "* ]] || packages+=("$package")
    done
    echo "ExitLink: 正在用 $manager 安装缺少的依赖：${packages[*]}"
    case $manager in
        apt-get)
            DEBIAN_FRONTEND=noninteractive apt-get -q -o DPkg::Lock::Timeout=120 update &&
                DEBIAN_FRONTEND=noninteractive apt-get -q -y -o DPkg::Lock::Timeout=120 install --no-install-recommends "${packages[@]}"
            ;;
        dnf | yum) "$manager" -y install "${packages[@]}" ;;
        zypper) zypper --non-interactive install --no-recommends "${packages[@]}" ;;
    esac || fail "Could not install ${packages[*]}. Install them manually, then rerun."
    mapfile -t missing < <(missing_dependencies)
    ((${#missing[@]} == 0)) || fail "Still missing after installation: ${missing[*]}"
}
ensure_dependencies
lock_install

# Re-detect on upgrades too. An old loopback installation is not an implicit opt-out.
dynamic=no
if [[ $panel == auto ]]; then dynamic=yes; panel=$(detect_ip); fi
if [[ $panel != loopback ]]; then
    echo '面板 HTTPS 会监听所有 IPv4 网卡，请只把 5080 端口放行给可信的管理 IP。'
    echo '访问 http://IP:5080 会自动跳转到 HTTPS；如果 80 端口空闲，不带端口访问也会跳转。'
    if [[ $acme == yes ]]; then
        echo "将自动为公网 IP 申请证书：本次安装视为接受 Let's Encrypt 订户协议（https://letsencrypt.org/repository/）。"
        echo '公网 IP 会出现在证书透明度日志中；不希望公开请改用 --self-signed（自签证书）。'
        echo '请放行入方向 TCP 80 用于证书签发和续期；80 已被占用时改用 443。安装脚本不会自动修改防火墙。'
    fi
fi

name="exitlink-linux-$arch.tar.gz"
work=$(mktemp -d /tmp/exitlink.XXXXXXXX)
trap '[[ "$work" = /tmp/exitlink.* ]] && rm -rf -- "$work"' EXIT
if [[ $1 == --local ]]; then
    cp -- "$2/$name" "$2/$name.sha256" "$work/"
else
    path=latest/download
    if [[ $# -eq 2 ]]; then path="download/$2"; fi
    for file in "$name" "$name.sha256"; do
        curl --proto '=https' --proto-redir '=https' --fail -sSL --retry 3 \
            "https://github.com/$1/releases/$path/$file" -o "$work/$file"
    done
fi
cd "$work"
read -r digest _ < "$name.sha256"
[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail '校验文件格式不正确。'
printf '%s  %s\n' "$digest" "$name" | sha256sum --check -
install -d -m 755 "$base" "$base/releases"
release=$(mktemp -d "$base/releases/build.XXXXXXXX")
tar -xzf "$name" -C "$release" --no-same-owner
chmod 755 "$release"
# Leave the running version and a fresh host untouched when the package is rejected.
reject() {
    rm -rf -- "$release"
    rmdir -- "$base/releases" "$base" 2>/dev/null || true
    fail "$@"
}
[[ -x $release/ExitLink.Web && -x $release/tools/xray/xray && -x $release/exitlink-server && -x $release/exitlink-cli ]] ||
    reject 'Invalid package layout.'
# Older release archives predate the socket and can still be installed by explicit tag.
if [[ $1 != --local && -f $release/exitlink-update.socket && -f $release/exitlink-update@.service ]]; then
    if [[ $# == 2 && $(cat "$release/VERSION") != "$2" ]]; then reject 'Package version does not match release.'; fi
    printf '%s\n' "$1" > "$release/update-repo"
    chmod 644 "$release/update-repo"
fi
if [[ $panel != loopback ]]; then
    printf '%s\n' "$panel" > "$release/panel-address"
    chmod 644 "$release/panel-address"
    if [[ $dynamic == yes ]]; then touch "$release/panel-dynamic"; fi
    if [[ $acme == yes ]]; then touch "$release/panel-acme"; fi
fi
# Load-check the .NET host and runtime libraries before stopping the running version. A failure here usually means
# glibc is too old. Optional libraries (LTTng tracing, Kerberos) are skipped; OpenSSL was checked above.
if command -v ldd >/dev/null; then
    problems=$(cd "$release" && ldd ExitLink.Web libhostfxr.so libhostpolicy.so libcoreclr.so libclrjit.so libSystem.Native.so \
        libSystem.Security.Cryptography.Native.OpenSsl.so libe_sqlite3.so 2>&1 | grep 'not found' || true)
    [[ -z $problems ]] || reject "The bundled .NET runtime cannot run on this system, usually because glibc is too old." \
        "请使用较新的发行版，例如 Debian 12 或 Ubuntu 22.04。"$'\n'"$problems"
fi
if ! id -u exitlink >/dev/null 2>&1; then
    useradd --system --user-group --home-dir "$base/data" --shell /usr/sbin/nologin exitlink
fi
[[ $(id -u exitlink) != 0 && $(id -gn exitlink) == exitlink ]] || reject '需要一个专用的非 root 用户 exitlink 及其同名用户组。'
install -d -m 700 -o exitlink -g exitlink "$base/data"
if [[ $panel != loopback ]]; then
    echo '初始化之前请把 5080 只放行给可信管理员：第一个完成初始化的人将成为面板管理员。'
fi
previous=$(readlink "$base/current" || true)
activate() {
    # Stop before daemon-reload so systemd uses the previous release's ExecStopPost, not the new one.
    if [[ -f $base/current/exitlink.nft && -f /etc/systemd/system/exitlink.service ]]; then
        systemctl stop exitlink.service || return 1
    fi
    ln -s "$1" "$base/.current.$$" || return 1
    mv -Tf "$base/.current.$$" "$base/current" || return 1
    install -m 644 "$1/exitlink.service" /etc/systemd/system/exitlink.service || return 1
    systemctl daemon-reload || return 1
    systemctl enable exitlink.service || return 1
    systemctl restart exitlink.service
}
healthy() {
    for _ in {1..30}; do
        if systemctl is-active --quiet exitlink.service && [[ -s $base/data/panel.crt ]] &&
            curl --noproxy '*' -fs -m 2 --cacert "$base/data/panel.crt" https://127.0.0.1:5080/login -o /dev/null; then return 0; fi
        sleep 1
    done
    return 1
}
if ! activate "$release" || ! healthy; then
    if [[ $previous = "$base"/releases/* && -d $previous ]]; then
        echo '新版本没有正常启动，正在回退到上一个版本。' >&2
        if activate "$previous"; then rm -rf -- "$release"; fi
    fi
    fail '请查看 journalctl -u exitlink.service 的日志。数据没有被删除。'
fi
cd "$release"
# Keep the running release and the previous one for rollback. Each release bundles .NET and Xray.
for dir in "$base"/releases/build.*; do
    [[ -d $dir && $dir != "$release" && $dir != "$previous" ]] || continue
    rm -rf -- "$dir"
done
# `exitlink update` reinstalls from the same repository; local packages are upgraded with --local again.
if [[ $1 == --local ]]; then
    rm -f -- "$base/install-source"
else
    printf '%s\n' "$1" > "$base/install-source"
fi
if [[ $1 != --local && -f $release/update-repo ]]; then
    install -m 644 "$release/exitlink-update.socket" "$release/exitlink-update@.service" /etc/systemd/system/
    systemctl daemon-reload
    systemctl enable --now exitlink-update.socket || echo 'ExitLink: 网页面板升级功能不可用，请检查 exitlink-update.socket。' >&2
else
    remove_update_socket
fi
# The management command follows the current release. Never replace a command installed by something else.
if [[ (! -e $cli && ! -L $cli) || (-L $cli && $(readlink "$cli") == "$base"/*) ]]; then
    mkdir -p -- "${cli%/*}"
    ln -sfn "$base/current/exitlink-cli" "$cli"
    manage="sudo exitlink"
else
    echo "ExitLink: $cli 已存在且未被改动。" >&2
    manage="sudo $base/current/exitlink-cli"
fi
version=
if [[ -r $release/VERSION ]]; then read -r version < "$release/VERSION" || true; fi
echo "ExitLink ${version:-(未知版本)} 已启动。管理命令：$manage"
url=https://127.0.0.1:5080
if [[ $panel != loopback ]]; then
    if [[ $panel == auto ]]; then
        echo '未能自动识别公网 IPv4。请把下面的 IP 换成你的服务器 IP，或加 --public=IPv4 重新运行，以便签发匹配的证书。'
        panel='<SERVER-IP>'
    fi
    url="https://$panel:5080"
    echo '面板 HTTPS 地址：请核对 IP（NAT 环境尤其注意）。5080 只放行可信管理 IP；10085 不要对外开放。'
    show_fallback=yes
    if [[ $acme == yes ]]; then
        # Wait briefly for initial issuance, never make reachability or installation depend on the CA.
        for _ in {1..15}; do
            if [[ -f /run/exitlink/cert-status ]] &&
                runuser -u exitlink -- grep -Eq '^(ready|retry|skipped) ' /run/exitlink/cert-status; then break; fi
            sleep 1
        done
        "$release/exitlink-cli" cert status || true
        echo "查看证书状态：$manage cert status"
        if runuser -u exitlink -- grep -Eq '^(ready|retry|requesting) [0-9]' /run/exitlink/cert-status 2>/dev/null; then
            show_fallback=no
        else
            echo "请等受信任证书生效后再登录。确认 TCP 80（80 被占用则 443）可从公网访问后，用 $manage cert retry 重试。"
        fi
    fi
    if [[ $show_fallback == yes ]] && command -v openssl >/dev/null; then
        echo '下面是本机自签（回退）证书的指纹，不是公网 CA 证书：'
        openssl x509 -in "$base/data/panel.crt" -noout -fingerprint -sha256 || echo '登录前请先核对服务器证书。'
    fi
else
    echo '仅本机模式：请用 SSH 端口转发或 HTTPS 反向代理访问；以后升级仍要带 --loopback 以保持私有。'
fi
echo "ExitLink: $url"
echo '首次安装：现在就可以打开面板，完成管理员初始化向导。'
