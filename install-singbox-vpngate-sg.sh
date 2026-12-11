#!/bin/bash
# ============================================================
#  SG 自主版一键安装: sing-box + VPN Gate 家宽隧道 (不依赖悉尼)
#  架构: 设备 --vless+Reality(8443/tcp) 或 tuic(2443/udp)--> SG
#        --> SG 本机 OpenVPN --> VPN Gate 日本家宽出口 (全自动轮换)
#  用法: root 下 bash install-singbox-vpngate-sg.sh
#  覆盖变量: VLESS_PORT=xxxx TUIC_PORT=xxxx
#  本脚本零内嵌凭据 (所有密钥运行时生成) → 可放公开仓库
# ============================================================
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
trap 'echo "!! 脚本在第 $LINENO 行失败(退出码$?) — 把以上完整输出截图反馈"' ERR

SB_VERSION=1.14.9
BIN=/usr/local/bin/sing-box-ai
CFGDIR=/etc/sing-box-ai
VG=/opt/vpngate

[ "$(id -u)" = 0 ] || { echo "请用 root 运行"; exit 1; }
ARCH=$(uname -m); case "$ARCH" in x86_64) SBARCH=amd64;; aarch64) SBARCH=arm64;; *) echo "不支持 $ARCH"; exit 1;; esac

echo "== [1/8] 依赖 (sing-box + openvpn) =="
if command -v openvpn >/dev/null; then
  echo "OpenVPN 已安装: $(openvpn --version 2>/dev/null | head -1)"
else
  echo "未发现 OpenVPN, 正在安装..."
  apt-get update -qq 2>&1 | tail -1 || true
  apt-get install -y openvpn 2>&1 | tail -2 || { echo "!! OpenVPN 安装失败(apt 报错见上), 请先手动: apt-get install -y openvpn"; exit 1; }
  openvpn --version 2>/dev/null | head -1 || { echo "!! OpenVPN 安装后仍不可用"; exit 1; }
fi
FOUND=""
for c in /usr/local/bin/sing-box-ai /usr/local/bin/sing-box /usr/bin/sing-box /usr/local/sbin/sing-box /usr/sbin/sing-box; do
  [ -x "$c" ] && "$c" version >/dev/null 2>&1 && { FOUND="$c"; break; }
done
[ -z "$FOUND" ] && FOUND=$(command -v sing-box 2>/dev/null || true)
USE_EXIST=0
if [ -n "$FOUND" ]; then
  V=$("$FOUND" version 2>/dev/null | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  MAJ=${V%%.*}; MID=$(echo "$V" | cut -d. -f2)
  if [ "$MAJ" = 1 ] && [ "$MID" -ge 12 ]; then
    BIN="$FOUND"; USE_EXIST=1
    echo "使用现有 sing-box: $FOUND (v$V)"
  else
    echo "现有 sing-box v$V 过旧(需>=1.12), 另装 v$SB_VERSION 到 $BIN"
  fi
fi
if [ "$USE_EXIST" = 0 ]; then
  T=$(mktemp -d)
  for i in 1 2 3; do
    curl -fsSL --retry 2 --connect-timeout 20 \
      -o "$T/sb.tgz" "https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/sing-box-${SB_VERSION}-linux-${SBARCH}.tar.gz" \
      && { tar -xzf "$T/sb.tgz" -C "$T" && install -m755 "$T/sing-box-${SB_VERSION}-linux-${SBARCH}/sing-box" "$BIN" && break; } \
      || { echo "下载失败(第${i}次), 重试..."; sleep 3; }
  done
  rm -rf "$T"
  "$BIN" version >/dev/null 2>&1 || { echo "sing-box 安装失败, 检查网络后重跑"; exit 1; }
fi
"$BIN" version | head -1

echo "== [2/8] 端口选择 =="
VPORT=${VLESS_PORT:-8443}
for p in 8443 2053 2087 2083 2086 2096; do ss -tln | grep -q ":$p " || { VPORT=$p; break; }; done
TPORT=${TUIC_PORT:-2443}
for p in 2443 2444 2445 2446; do ss -uln | grep -q ":$p " || { TPORT=$p; break; }; done
SPORT=39090
for p in 39090 39095 39096 39097; do ss -tln | grep -q ":$p " || { SPORT=$p; break; }; done
echo "vless+Reality: $VPORT/tcp   tuic: $TPORT/udp   本地socks: $SPORT/tcp"

echo "== [3/8] 生成凭据 =="
KP=$("$BIN" generate reality-keypair)
PRIV=$(echo "$KP" | grep PrivateKey | awk '{print $2}'); PUB=$(echo "$KP" | grep PublicKey | awk '{print $2}')
VUUID=$("$BIN" generate uuid); SID=$(openssl rand -hex 4)
TUUID=$("$BIN" generate uuid); TPASS=$(openssl rand -hex 8)
SNI=www.microsoft.com; TSNI=addons.mozilla.org
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -keyout /tmp/tk.pem -out /tmp/tc.pem -days 3650 -nodes -subj "/CN=$TSNI" 2>/dev/null

echo "== [4/8] sing-box 配置 + 服务 =="
mkdir -p "$CFGDIR"
[ -f "$CFGDIR/config.json" ] && cp "$CFGDIR/config.json" "$CFGDIR/config.json.bak"
python3 - "$VPORT" "$TPORT" "$PRIV" "$VUUID" "$SID" "$TUUID" "$TPASS" "$SPORT" <<'PY'
import sys, json
vport, tport, priv, vuuid, sid, tuuid, tpass, sport = sys.argv[1:9]
cfg = {
  "log": {"level": "warn", "timestamp": True},
  "dns": {"servers": [
      {"tag": "vgate-dns", "type": "https", "server": "1.1.1.1", "detour": "vgate"},
      {"tag": "sys-dns", "type": "udp", "server": "1.1.1.1"}],
    "final": "vgate-dns"},
  "inbounds": [
    {"type": "vless", "tag": "vless-in", "listen": "0.0.0.0", "listen_port": int(vport),
     "users": [{"name": "pc1", "uuid": vuuid, "flow": "xtls-rprx-vision"}],
     "tls": {"enabled": True, "server_name": "www.microsoft.com",
             "reality": {"enabled": True, "handshake": {"server": "www.microsoft.com", "server_port": 443},
                         "private_key": priv, "short_id": [sid]}}},
    {"type": "tuic", "tag": "tuic-in", "listen": "0.0.0.0", "listen_port": int(tport),
     "users": [{"uuid": tuuid, "password": tpass}], "congestion_control": "bbr",
     "tls": {"enabled": True, "server_name": "addons.mozilla.org", "alpn": ["h3"],
             "certificate": open('/tmp/tc.pem').read(), "key": open('/tmp/tk.pem').read()}},
    {"type": "socks", "tag": "local-in", "listen": "127.0.0.1", "listen_port": int(sport)}
  ],
  "outbounds": [{"tag": "vgate", "type": "direct", "routing_mark": 1},
                {"tag": "direct", "type": "direct"}],
  "route": {"rules": [], "final": "vgate",
            "default_domain_resolver": {"server": "sys-dns"}}
}
json.dump(cfg, open('/etc/sing-box-ai/config.json', 'w'), indent=2, ensure_ascii=False)
print('config written')
PY
rm -f /tmp/tc.pem /tmp/tk.pem
cat > /etc/systemd/system/sing-box-ai.service <<EOF
[Unit]
Description=sing-box (vless+tuic -> local vpngate home-broadband tunnel)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$BIN run -c $CFGDIR/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOF
[ -f /etc/systemd/system/sing-box-ai.service ] && cp /etc/systemd/system/sing-box-ai.service /etc/systemd/system/sing-box-ai.service.bak
systemctl daemon-reload
systemctl enable sing-box-ai >/dev/null 2>&1
"$BIN" check -c "$CFGDIR/config.json" || { echo "!! 配置校验失败:"; "$BIN" check -c "$CFGDIR/config.json" 2>&1 | tail -3; exit 1; }
systemctl restart sing-box-ai || { echo "!! sing-box-ai 启动失败, 最近日志:"; journalctl -u sing-box-ai -n 6 --no-pager 2>/dev/null | tail -6; exit 1; }
echo "sing-box-ai: active" 

echo "== [5/8] VPN Gate 自动轮换系统 ($VG) =="
mkdir -p "$VG"
cat > "$VG/up.sh" <<'EOF'
#!/bin/bash
ip rule show | grep -q "fwmark 0x1 lookup 100" || ip rule add fwmark 0x1 table 100
ip route replace default table 100 dev "$1"
exit 0
EOF
chmod +x "$VG/up.sh"
printf 'vpn\nvpn\n' > "$VG/auth.txt"

cat > "$VG/rotate.sh" <<'ROTATE'
#!/bin/bash
# VPN Gate 隧道轮换 (自包含: 抓取->评分->TCP预筛->逐个试->固化systemd)
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DIR=/opt/vpngate; CONF=/etc/openvpn/vgate.conf; STATUS=$DIR/status.json
PROXY="socks5h://127.0.0.1:39090"
exec 9>/run/vgate-rotate.lock
flock -n 9 || { echo ">> another rotate running"; exit 0; }
systemctl stop openvpn-vgate 2>/dev/null
pkill -9 openvpn 2>/dev/null; sleep 1
ip link del tun-vgate 2>/dev/null
rm -f "$DIR"/meta_*.txt
python3 - <<'PY'
import json, re, socket, base64, urllib.request
from concurrent.futures import ThreadPoolExecutor
req = urllib.request.Request("https://www.vpngate.net/api/iphone/", headers={"User-Agent": "curl/8"})
data = urllib.request.urlopen(req, timeout=40).read().decode(errors="ignore")
hdr, cands = None, []
for ln in data.splitlines():
    p = ln.split(",")
    if hdr is None:
        if p and p[0] == "#HostName": hdr = p
        continue
    if not ln or p[0].startswith("#") or len(p) < 15: continue
    try:
        c = dict(zip(hdr, p))
        ovpn = base64.b64decode(c["OpenVPN_ConfigData_Base64"]).decode(errors="ignore")
        cands.append({"country": c.get("CountryLong", "").strip(),
                      "speed": int(c.get("Speed", "0") or 0), "ovpn": ovpn})
    except Exception: continue
PREF = {"United States": 0, "Canada": 1, "United Kingdom": 2, "Germany": 3, "France": 4,
        "Netherlands": 5, "Japan": 6, "Korea": 7, "Singapore": 8, "Australia": 9}
cands.sort(key=lambda c: (PREF.get(c["country"], 99), -c["speed"]))
def probe(c):
    cfg = c["ovpn"].replace("\r", "")
    m = re.search(r"^remote\s+(\S+)\s+(\d+)", cfg, re.M)
    if not m: return None
    try:
        s = socket.create_connection((m.group(1), int(m.group(2))), timeout=3); s.close()
        return (c, m.group(1), int(m.group(2)))
    except Exception: return None
with ThreadPoolExecutor(max_workers=10) as ex:
    ok = [r for r in ex.map(probe, cands) if r]
print("tcp reachable: %d / %d" % (len(ok), len(cands)))
for i, (c, ip, port) in enumerate(ok):
    cfg = c["ovpn"].replace("\r", "")
    has = bool(re.search(r"<cert>", cfg))
    open("/opt/vpngate/meta_%02d.txt" % i, "w").write("%s %s %d %s\n" % (c["country"], ip, port, "cert" if has else "nocert"))
    open("/opt/vpngate/node_%02d.conf" % i, "w").write(cfg)
PY
N=$(ls "$DIR"/meta_*.txt 2>/dev/null | wc -l)
[ "$N" -gt 0 ] || { echo NO_CANDIDATES; exit 1; }
for IDX in $(seq 0 $((N-1))); do
  F=$(printf '%s/node_%02d.conf' "$DIR" "$IDX")
  META=$(cat $(printf '%s/meta_%02d.txt' "$DIR" "$IDX") 2>/dev/null); [ -z "$META" ] && continue
  COUNTRY=$(echo "$META" | cut -d' ' -f1); NODEIP=$(echo "$META" | cut -d' ' -f2)
  PORT=$(echo "$META" | cut -d' ' -f3); CERTMODE=$(echo "$META" | cut -d' ' -f4)
  REMOTELINE=$(grep -m1 -E '^remote ' "$F" | tr -d '\r'); [ -z "$REMOTELINE" ] && REMOTELINE="remote $NODEIP $PORT"
  {
    echo "client"; echo "dev tun-vgate"; echo "proto tcp"; echo "$REMOTELINE"
    echo "resolv-retry infinite"; echo "nobind"; echo "route-nopull"
    echo "script-security 2"; echo "up $DIR/up.sh"; echo "cipher AES-256-CBC"; echo "verb 3"
    [ "$CERTMODE" = "nocert" ] && { echo "auth-user-pass $DIR/auth.txt"; echo "auth-nocache"; }
    echo ""
  } > "$CONF"
  awk '/<ca>/,/<\/ca>/' "$F" >> "$CONF"
  awk '/<cert>/,/<\/cert>/' "$F" >> "$CONF"
  awk '/<key>/,/<\/key>/' "$F" >> "$CONF"
  awk '/<tls-auth>/,/<\/tls-auth>/' "$F" >> "$CONF"
  grep -q '<ca>' "$CONF" || continue
  echo ">> trying $COUNTRY $NODEIP:$PORT ($CERTMODE)"
  pkill -9 openvpn 2>/dev/null; sleep 1; ip link del tun-vgate 2>/dev/null
  timeout 45 openvpn --config "$CONF" > /tmp/ovtmp.log 2>&1 &
  OVPID=$!
  UP=0
  for T in 15 25 35; do sleep $(( T==15 ? 15 : 10 )); ip link show tun-vgate >/dev/null 2>&1 && { UP=1; break; }; done
  if [ "$UP" = "1" ]; then
    EXITIP=$(curl -fsS --max-time 12 -x "$PROXY" https://claude.ai/cdn-cgi/trace 2>/dev/null | grep -oP '(?<=^ip=).*')
    MYIP=$(curl -fsS --max-time 8 http://ipinfo.io/ip 2>/dev/null || echo '')
    if [ -n "$EXITIP" ] && [ "$EXITIP" != "$MYIP" ]; then
      echo ">> OK exit=$EXITIP ($COUNTRY)"
      kill "$OVPID" 2>/dev/null; sleep 2; pkill -9 openvpn 2>/dev/null; sleep 1
      cat > /etc/systemd/system/openvpn-vgate.service <<EOF
[Unit]
Description=VPN Gate home-broadband tunnel (auto-rotate)
After=network-online.target
[Service]
ExecStart=/usr/sbin/openvpn --config $CONF
Restart=on-failure
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF
      systemctl daemon-reload && systemctl enable --now openvpn-vgate
      sleep 14
      if ip link show tun-vgate >/dev/null 2>&1; then
        ip rule show | grep -q "fwmark 0x1 lookup 100" || ip rule add fwmark 0x1 table 100
        ip route replace default table 100 dev tun-vgate 2>/dev/null
      fi
      python3 -c "
import json, datetime
json.dump({'country':'$COUNTRY','node_ip':'$NODEIP','port':'$PORT','exit_ip':'$EXITIP','since':datetime.datetime.utcnow().isoformat()}, open('$STATUS','w'), indent=1)"
      exit 0
    fi
    echo ">> tunnel up, exit test failed"
    kill "$OVPID" 2>/dev/null; sleep 2; pkill -9 openvpn 2>/dev/null
  else
    kill "$OVPID" 2>/dev/null; sleep 3
    echo ">> handshake failed"
  fi
done
echo NO_WORKING_NODE; exit 1
ROTATE
chmod +x "$VG/rotate.sh"
sed -i "s/127.0.0.1:39090/127.0.0.1:$SPORT/g" "$VG/rotate.sh" 2>/dev/null || true

cat > "$VG/health.sh" <<'HEALTH'
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
[ -f /opt/vpngate/rotate.log ] && [ "$(stat -c%s /opt/vpngate/rotate.log 2>/dev/null || echo 0)" -gt 5242880 ] && \
  tail -c 262144 /opt/vpngate/rotate.log > /opt/vpngate/.r && mv /opt/vpngate/.r /opt/vpngate/rotate.log
chk() { curl -fsS --max-time 15 -x socks5h://127.0.0.1:39090 https://claude.ai/cdn-cgi/trace 2>/dev/null | grep -oP '(?<=^ip=).*'; }
MYIP=$(curl -fsS --max-time 8 http://ipinfo.io/ip 2>/dev/null || echo '')
E=$(chk)
if [ -z "$E" ] || [ "$E" = "$MYIP" ]; then sleep 30; E=$(chk); fi
if [ -n "$E" ] && [ "$E" != "$MYIP" ]; then
  ip rule show | grep -q "fwmark 0x1 lookup 100" || ip rule add fwmark 0x1 table 100
  ip route replace default table 100 dev tun-vgate 2>/dev/null
  echo "$(date '+%m-%d %H:%M') HEALTHY exit=$E" >> /opt/vpngate/health.log
else
  echo "$(date '+%m-%d %H:%M') UNHEALTHY exit=$E, rotating" >> /opt/vpngate/health.log
  bash /opt/vpngate/rotate.sh >> /opt/vpngate/rotate.log 2>&1
fi
HEALTH
chmod +x "$VG/health.sh"
sed -i "s/127.0.0.1:39090/127.0.0.1:$SPORT/g" "$VG/health.sh" 2>/dev/null || true

echo "== [6/8] 防火墙 =="
iptables -C INPUT -p tcp --dport "$VPORT" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$VPORT" -j ACCEPT
iptables -C INPUT -p udp --dport "$TPORT" -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport "$TPORT" -j ACCEPT
command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save || true
echo "提醒: Oracle 安全列表需放行 ${VPORT}/TCP + ${TPORT}/UDP"

echo "== [7/8] 首次轮换挑家宽节点 (约 3-10 分钟) =="
bash "$VG/rotate.sh" || echo "!! 首轮未选到节点 — health.sh(cron) 会持续自动重试"
printf '*/5 * * * * root /opt/vpngate/health.sh\n' > /etc/cron.d/vpngate-health
chmod 644 /etc/cron.d/vpngate-health

echo "== [8/8] 端到端自测 =="
sleep 2
MYIP=$(curl -fsS --max-time 8 http://ipinfo.io/ip 2>/dev/null || echo '?')
PUBIP="$MYIP"
mkv() { cat <<EOF
{"log":{"level":"warn"},
 "inbounds":[{"type":"socks","tag":"t-in","listen":"127.0.0.1","listen_port":39092}],
 "outbounds":[{"type":"vless","tag":"t-out","server":"127.0.0.1","server_port":$VPORT,
  "uuid":"$VUUID","flow":"xtls-rprx-vision",
  "tls":{"enabled":true,"server_name":"$SNI","utls":{"enabled":true,"fingerprint":"chrome"},
   "reality":{"enabled":true,"public_key":"$PUB","short_id":"$SID"}}}]}
EOF
}
T=$(mktemp -d); mkv > "$T/v.json"
"$BIN" run -c "$T/v.json" >/dev/null 2>&1 & VP=$!
sleep 4
VEXIT=$(curl -fsS --max-time 20 -x socks5h://127.0.0.1:39092 http://ipinfo.io/ip 2>/dev/null || echo '')
kill "$VP" 2>/dev/null || true; rm -rf "$T"
STATUS=$(cat "$VG/status.json" 2>/dev/null || echo '{}')
echo "---------------------------------------------"
echo "SG 本机 IP:   $PUBIP"
echo "vless 出口:   ${VEXIT:-FAIL}  (应=日本家宽 IP, ≠本机 IP)"
echo "家宽节点:     $STATUS"
[ -n "$VEXIT" ] && [ "$VEXIT" != "$PUBIP" ] && echo ">> ✓ 自主全隧道就绪" || echo ">> ✗ 未验证通过 (隧道可能在轮换中, 5分钟后自动重试; journalctl -u sing-box-ai)"
echo "---------------------------------------------"
echo "导入链接 (v2rayN: 从剪贴板导入批量URL):"
echo ""
echo "vless://$VUUID@$PUBIP:$VPORT?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$SNI&fp=chrome&pbk=$PUB&sid=$SID&type=tcp#SG自主-Reality家宽"
echo ""
echo "tuic://$TUUID:$TPASS@$PUBIP:$TPORT?sni=$TSNI&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1#SG自主-TUIC家宽"
echo ""
echo "运维: /opt/vpngate/{rotate,health}.sh | systemctl {sing-box-ai,openvpn-vgate} | status.json"
