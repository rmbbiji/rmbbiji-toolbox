#!/usr/bin/env bash
# 给当前服务器安装 rmbbiji 的 GitHub 公钥，并确保 sshd 真的允许公钥认证。
#
# 用法（目标服务器上执行）：
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/rmbbiji/rmbbiji-toolbox/main/install_rmbbiji_github_rsa_key.sh)"
#
# 可选环境变量：
#   GITHUB_KEYS_URL=https://github.com/rmbbiji.keys   公钥来源
#   DISABLE_PASSWORD_AUTH=1                          装完公钥后同时关闭密码登录（务必先确认密钥能登）
set -euo pipefail

github_keys_url="${GITHUB_KEYS_URL:-https://github.com/rmbbiji.keys}"
ts="$(date +%Y%m%d%H%M%S)"

info() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

sshd_bin="$(command -v sshd 2>/dev/null || true)"
if [[ -z "$sshd_bin" && -x /usr/sbin/sshd ]]; then
  sshd_bin=/usr/sbin/sshd
fi

fetch_keys() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$github_keys_url"
    return
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -qO- "$github_keys_url"
    return
  fi
  die "curl or wget is required"
}

# ---------- 1. 取公钥 ----------
all_keys="$(fetch_keys)" || die "拉取 $github_keys_url 失败"

# 优先 ssh-rsa（与 ~/.ssh/default 对应），没有就退回第一把 ed25519/ecdsa
key="$(printf '%s\n' "$all_keys" | awk '/^ssh-rsa / { print; exit }')"
if [[ -z "$key" ]]; then
  key="$(printf '%s\n' "$all_keys" | awk '/^(ssh-ed25519|ecdsa-sha2-nistp256) / { print; exit }')"
  if [[ -n "$key" ]]; then
    warn "未找到 ssh-rsa 公钥，改用其他类型公钥"
  fi
fi
if [[ -z "$key" ]]; then
  die "在 $github_keys_url 中未找到可用公钥"
fi

# ---------- 2. 写入 authorized_keys ----------
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
touch "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"

if grep -qxF "$key" "$HOME/.ssh/authorized_keys"; then
  info "公钥已存在于 $HOME/.ssh/authorized_keys"
else
  printf '%s\n' "$key" >> "$HOME/.ssh/authorized_keys"
  info "已安装公钥到 $HOME/.ssh/authorized_keys"
fi

# ---------- 3. 确保 sshd 允许公钥认证 ----------
# 只把公钥写进 authorized_keys 是不够的：sshd 若配置了 PubkeyAuthentication no，
# 认证阶段只会提供 password，客户端连尝试公钥的机会都没有。
reload_sshd() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl cat ssh.service >/dev/null 2>&1 && systemctl reload ssh 2>/dev/null; then
      return 0
    fi
    if systemctl cat sshd.service >/dev/null 2>&1 && systemctl reload sshd 2>/dev/null; then
      return 0
    fi
  fi
  if command -v service >/dev/null 2>&1 && service ssh reload >/dev/null 2>&1; then
    return 0
  fi
  if [[ -f /run/sshd.pid ]] && kill -HUP "$(cat /run/sshd.pid)" 2>/dev/null; then
    return 0
  fi
  return 1
}

effective_pubkey() {
  "$sshd_bin" -T 2>/dev/null | awk '$1=="pubkeyauthentication"{print $2; exit}'
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  warn "非 root 运行，跳过 sshd 配置检查。若密钥仍不能登录，请以 root 重跑本脚本。"
elif [[ -z "$sshd_bin" || ! -x "$sshd_bin" ]]; then
  warn "未找到 sshd，跳过 sshd 配置检查。"
elif [[ "$(effective_pubkey)" == "yes" ]]; then
  info "sshd 已启用 PubkeyAuthentication，无需改动"
else
  info "sshd 当前禁止公钥认证，正在开启..."

  # 生效位置可能是 sshd_config.d/*.conf 里的覆盖项，也可能是主配置
  override_files=""
  for f in /etc/ssh/sshd_config.d/*.conf; do
    [[ -e "$f" ]] || continue
    if grep -qiE '^[[:space:]]*PubkeyAuthentication[[:space:]]+no' "$f"; then
      override_files="$override_files $f"
    fi
  done

  if [[ -n "$override_files" ]]; then
    for f in $override_files; do
      cp -a "$f" "$f.bak.$ts"
      sed -i -E 's/^[[:space:]]*PubkeyAuthentication[[:space:]]+no/PubkeyAuthentication yes/I' "$f"
      info "已修改 $f（备份 $(basename "$f").bak.$ts）"
    done
  else
    main=/etc/ssh/sshd_config
    [[ -f "$main" ]] || die "$main 不存在"
    cp -a "$main" "$main.bak.$ts"
    if grep -qiE '^[[:space:]]*PubkeyAuthentication' "$main"; then
      sed -i -E 's/^[[:space:]]*PubkeyAuthentication[[:space:]]+no/PubkeyAuthentication yes/I' "$main"
      info "已修改 $main 中的 PubkeyAuthentication（备份 sshd_config.bak.$ts）"
    else
      printf '\nPubkeyAuthentication yes\n' >> "$main"
      info "已向 $main 追加 PubkeyAuthentication yes（备份 sshd_config.bak.$ts）"
    fi
  fi

  if [[ "${DISABLE_PASSWORD_AUTH:-0}" == "1" ]]; then
    main=/etc/ssh/sshd_config
    if grep -qiE '^[[:space:]]*PasswordAuthentication' "$main"; then
      sed -i -E 's/^[[:space:]]*PasswordAuthentication[[:space:]]+(yes|no)/PasswordAuthentication no/I' "$main"
    else
      printf 'PasswordAuthentication no\n' >> "$main"
    fi
    info "已关闭 PasswordAuthentication（请先用密钥验证能登录，再断开当前会话）"
  fi

  # 配置有语法错误时 sshd 会拒绝重载，必须回滚，不留坏配置
  if ! "$sshd_bin" -t 2>&1; then
    for b in /etc/ssh/sshd_config.bak."$ts" /etc/ssh/sshd_config.d/*.bak."$ts"; do
      [[ -e "$b" ]] || continue
      cp -a "$b" "${b%.bak."$ts"}"
      info "配置校验失败，已回滚 $b"
    done
    die "sshd 配置校验失败，已回滚，请手工检查"
  fi

  if reload_sshd; then
    info "sshd 已重载"
  else
    die "sshd 重载失败，请手工执行 systemctl reload ssh"
  fi

  if [[ "$(effective_pubkey)" == "yes" ]]; then
    info "校验通过：PubkeyAuthentication=yes"
  else
    warn "重载后 PubkeyAuthentication 仍非 yes，请检查是否有更低优先级的覆盖配置"
  fi
fi

cat <<'TIP'

完成。客户端侧还需注意两点：
1) 私钥必须是新格式（-----BEGIN OPENSSH PRIVATE KEY-----）。旧式 PEM
   （-----BEGIN RSA PRIVATE KEY-----）在 OpenSSH 10+/OpenSSL 3.5 会报
   "identity file ... type -1" 而无法加载，转换命令：
       cp ~/.ssh/default ~/.ssh/default.pem.bak
       ssh-keygen -p -N "" -P "" -f ~/.ssh/default
       ssh-keygen -y -f ~/.ssh/default > ~/.ssh/default.pub
2) 验证方式：ssh -o PreferredAuthentications=publickey <host> true
   看到 using "publickey" 才算真免密；仍提示输密码说明服务端还没放行。
TIP
