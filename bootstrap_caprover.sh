#!/usr/bin/env bash
set -euo pipefail

# =========================================================
# Rocky Linux: devユーザー作成 + Docker/Swarm + CapRover 起動
#   - 何度実行してもOKな idempotent 設計
#   - Rocky 8/9 系想定（CentOS Streamでもほぼ動作）
#
# オプション:
#   --username NAME                追加する一般ユーザー名（必須推奨）
#   --ssh-pubkey "KEY"            上記ユーザーの ~/.ssh/authorized_keys に追記
#   --advertise-addr IP           Swarm の advertise-addr 固定（未指定なら自動検出）
#   --disable-selinux             SELinux を permissive/disabled に（再起動要注意）
#   --no-disable-selinux          SELinux を変更しない（デフォルト）
#   --swap SIZE                   例: 4G / 0 でスキップ
#   --passwordless-sudo           パスワードなし sudo 設定（デフォルト）
#   --no-passwordless-sudo        パスワードあり sudo
#
# 例:
#   ./bootstrap_caprover.sh --username devuser \
#     --ssh-pubkey "ssh-ed25519 AAAA... user@host" \
#     --disable-selinux --swap 4G
# =========================================================

USERNAME=""
SSHPUBKEY=""
ADVERTISE_ADDR=""
DISABLE_SELINUX=false
PASSWORDLESS_SUDO=true
SWAP_SIZE="0"

log(){ echo -e "\033[1;32m[+] $*\033[0m"; }
warn(){ echo -e "\033[1;33m[!] $*\033[0m"; }
err(){ echo -e "\033[1;31m[-] $*\033[0m" >&2; }

require_root(){
  if [[ $EUID -ne 0 ]]; then
    err "root で実行してください（sudo でも可）"
    exit 1
  fi
}

detect_primary_ip(){
  if [[ -n "${ADVERTISE_ADDR}" ]]; then
    echo "${ADVERTISE_ADDR}"
    return
  fi
  # 1) ip route 経由でデフォルト経路のIFからIP取得
  local dev
  dev="$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')"
  if [[ -n "${dev:-}" ]]; then
    ip -4 -o addr show dev "$dev" | awk '{print $4}' | cut -d/ -f1 | head -n1
    return
  fi
  # 2) hostname -I の先頭
  hostname -I 2>/dev/null | awk '{print $1}'
}

parse_args(){
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --username)
        USERNAME="${2:-}"; shift 2;;
      --ssh-pubkey)
        SSHPUBKEY="${2:-}"; shift 2;;
      --advertise-addr)
        ADVERTISE_ADDR="${2:-}"; shift 2;;
      --disable-selinux)
        DISABLE_SELINUX=true; shift;;
      --no-disable-selinux)
        DISABLE_SELINUX=false; shift;;
      --swap)
        SWAP_SIZE="${2:-0}"; shift 2;;
      --passwordless-sudo)
        PASSWORDLESS_SUDO=true; shift;;
      --no-passwordless-sudo)
        PASSWORDLESS_SUDO=false; shift;;
      *)
        err "未知の引数: $1"
        exit 1;;
    esac
  done
}

ensure_rocky(){
  if ! grep -qiE 'rocky|centos|red hat' /etc/os-release; then
    warn "Rocky/CentOS/RHEL 系でない可能性があります。続行します。"
  fi
}

system_update_and_tools(){
  log "システム更新 & 基本ツール"
  dnf -y update || true
  dnf -y install epel-release || true
  dnf -y install curl wget git firewalld dnf-plugins-core || true
}

remove_podman(){
  if rpm -q podman >/dev/null 2>&1; then
    log "Podman/Buildah 削除（Docker競合回避）"
    dnf -y remove podman buildah || true
  else
    log "Podman は入っていません（OK）"
  fi
}

install_docker(){
  if ! dnf repolist | grep -q docker-ce; then
    log "Docker CE リポ追加"
    dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
  fi
  if ! command -v docker >/dev/null 2>&1; then
    log "Docker CE インストール"
    dnf -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
  else
    log "Docker 既にインストール済み（OK）"
    systemctl enable --now docker
  fi
  docker version >/dev/null
}

install_node_npm(){
  if ! node -v >/dev/null 2>&1 || ! node -v | grep -qE '^v?20\.'; then
    log "Node.js 20.x リポ追加 & Node インストール"
    curl -fsSL https://rpm.nodesource.com/setup_20.x | bash -
    dnf -y install nodejs
  else
    log "Node.js は v20 系が入っています（OK）"
  fi
}

configure_selinux(){
  if $DISABLE_SELINUX; then
    local CURRENT
    CURRENT="$(getenforce || true)"
    if [[ "$CURRENT" != "Disabled" ]]; then
      log "SELinux を一時的に Permissive 化"
      setenforce 0 || true
      if grep -q '^SELINUX=enforcing' /etc/selinux/config; then
        log "SELinux を永続的に disabled へ変更（再起動後有効）"
        sed -i 's/^SELINUX=enforcing/SELINUX=disabled/' /etc/selinux/config
      fi
    else
      log "SELinux は既に Disabled（OK）"
    fi
  else
    log "SELinux 設定は変更しません"
  fi
}

configure_firewalld(){
  log "firewalld 起動 & CapRover/Swarm ポート開放"
  systemctl enable --now firewalld

  local ports=(
    80/tcp 443/tcp 3000/tcp 996/tcp
    7946/tcp 7946/udp 4789/udp
    2377/tcp 2376/tcp
  )
  for p in "${ports[@]}"; do
    if ! firewall-cmd --list-ports | grep -qw "$p"; then
      firewall-cmd --permanent --add-port="$p"
    fi
  done
  firewall-cmd --reload
  log "開放ポート: $(firewall-cmd --list-ports)"
}

create_swap(){
  if [[ "$SWAP_SIZE" == "0" ]]; then
    log "スワップ作成はスキップ"
    return
  fi
  if swapon --show | grep -q '/swapfile'; then
    log "スワップファイルは既に存在（OK）"
    return
  fi
  log "スワップ ${SWAP_SIZE} を作成"
  fallocate -l "$SWAP_SIZE" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=$(( ${SWAP_SIZE%G} * 1024 )) status=progress
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  if ! grep -q '^/swapfile' /etc/fstab; then
    echo '/swapfile swap swap defaults 0 0' >> /etc/fstab
  fi
}

ensure_user(){
  if [[ -z "$USERNAME" ]]; then
    warn "--username が未指定のためユーザー作成はスキップ"
    return
  fi

  if id "$USERNAME" >/dev/null 2>&1; then
    log "ユーザー $USERNAME は既に存在（OK）"
  else
    log "ユーザー $USERNAME を作成"
    useradd -m -s /bin/bash "$USERNAME"
    # 一時パスワード（ログイン後変更推奨）
    echo "$USERNAME:$(openssl rand -base64 12)" | chpasswd
  fi

  # SSH 公開鍵登録
  if [[ -n "$SSHPUBKEY" ]]; then
    local sshdir="/home/$USERNAME/.ssh"
    mkdir -p "$sshdir"
    chmod 700 "$sshdir"
    touch "$sshdir/authorized_keys"
    chmod 600 "$sshdir/authorized_keys"
    if ! grep -qF "$SSHPUBKEY" "$sshdir/authorized_keys"; then
      echo "$SSHPUBKEY" >> "$sshdir/authorized_keys"
      log "authorized_keys に公開鍵を追加"
    else
      log "公開鍵は既に登録済み（OK）"
    fi
    chown -R "$USERNAME:$USERNAME" "$sshdir"
  fi

  # wheel（sudo） & docker グループ付与
  usermod -aG wheel "$USERNAME" || true
  if ! getent group docker >/dev/null; then
    groupadd docker
  fi
  usermod -aG docker "$USERNAME" || true

  # パスワード無し sudo
  local sudo_file="/etc/sudoers.d/90-$USERNAME-nopasswd"
  if $PASSWORDLESS_SUDO; then
    if [[ ! -f "$sudo_file" ]]; then
      echo "$USERNAME ALL=(ALL) NOPASSWD:ALL" > "$sudo_file"
      chmod 440 "$sudo_file"
      log "パスワード無し sudo を設定"
    else
      log "パスワード無し sudo は既に設定（OK）"
    fi
  else
    if [[ -f "$sudo_file" ]]; then
      rm -f "$sudo_file"
      log "パスワード無し sudo を無効化"
    fi
  fi
}

init_swarm(){
  local status
  status="$(docker info --format '{{.Swarm.LocalNodeState}}' || true)"
  if [[ "$status" == "inactive" || -z "$status" ]]; then
    local ip
    ip="$(detect_primary_ip)"
    if [[ -z "$ip" ]]; then
      err "Swarm の advertise-addr を検出できませんでした。--advertise-addr で指定してください。"
      exit 1
    fi
    log "Docker Swarm を初期化 (advertise-addr: $ip)"
    docker swarm init --advertise-addr "$ip" >/dev/null
  else
    log "Swarm は既に初期化済み（状態: $status）"
  fi
}

install_caprover_cli(){
  if ! command -v caprover >/dev/null 2>&1; then
    log "CapRover CLI をグローバルインストール"
    npm i -g caprover@latest
  else
    log "CapRover CLI は既にインストール済み（OK）"
  fi
}

run_caprover_bootstrap(){
  # 既に captain-captain サービスが居るか判定（Swarm）
  if docker service ls --format '{{.Name}}' | grep -q '^captain-captain$'; then
    log "CapRover（captain-captain）は既に起動済み（OK）"
    return
  fi

  # 既存コンテナの残骸チェック
  if docker ps -a --format '{{.Image}} {{.Names}}' | grep -q 'caprover/caprover'; then
    log "既存の CapRover コンテナを削除（クリーンアップ）"
    docker ps -a --filter "ancestor=caprover/caprover" -q | xargs -r docker rm -f
  fi

  log "CapRover 初期ブート コンテナ起動（Swarm 化のトリガー）"
  docker run -d \
    --name caprover_bootstrap \
    -p 80:80 -p 443:443 -p 3000:3000 \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v /captain:/captain \
    caprover/caprover:latest

  # captain-captain サービスが立ち上がるまで待機（最大 3 分）
  log "CapRover の Swarm サービス起動を待っています..."
  SECS=0
  until docker service ls --format '{{.Name}}' | grep -q '^captain-captain$'; do
    sleep 5
    SECS=$((SECS+5))
    if (( SECS >= 180 )); then
      warn "待機タイムアウト。ログ確認を推奨: docker logs caprover_bootstrap"
      break
    fi
  done

  # ブートストラップ用コンテナは不要になれば停止・削除（安全のため残しても可）
  if docker ps --format '{{.Names}}' | grep -q '^caprover_bootstrap$'; then
    docker rm -f caprover_bootstrap >/dev/null 2>&1 || true
  fi

  log "CapRover の初期起動処理 完了（captain-captain が見つかればOK）"
}

main(){
  require_root
  parse_args "$@"
  ensure_rocky

  system_update_and_tools
  remove_podman
  install_docker
  install_node_npm
  configure_selinux
  configure_firewalld
  create_swap
  ensure_user
  init_swarm
  install_caprover_cli
  run_caprover_bootstrap

  local ip
  ip="$(detect_primary_ip)"
  cat <<EOF

========================================================
  セットアップ完了！

  ▼ 次のステップ
    1) ブラウザで http://${ip}:3000 にアクセスし初期設定
       （あるいは CLI で）
         caprover serversetup

    2) DNS を用意できたらダッシュボードで root ドメインを設定
       → Let's Encrypt で自動証明書化可（80/443 必須）

  ▼ ユーザー情報
    - 作成ユーザー: ${USERNAME:-<未作成>}
    - SSH 公開鍵   : ${SSHPUBKEY:+登録済み}{${SSHPUBKEY:-未指定}}

  ※ SELinux を disabled に切り替えた場合は再起動で完全反映。
========================================================
EOF
}

main "$@"
