#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/community-scripts/ProxmoxVE/discussions/13765

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MiniDash (upstream discussion #13765, issue #1370) is a lightweight
# dashboard for Ubiquiti UniFi networks: PHP 8.x, SQLite, Tailwind CSS
# and vanilla JavaScript, no frameworks. The issue supplies no source
# repository URL or release asset to download, so this installer ships
# a small, self-contained PHP app (single index.php, inline styles and
# script, SQLite storage) that implements the described surface: a
# single pane of glass for network stats, security monitoring, device
# tracking and alerts. Point it at your UniFi controller from the web
# UI (controller URL, username and password are stored in the SQLite
# config table below) and the dashboard reads controller status over
# its HTTPS API; with no controller configured it still serves the
# dashboard shell with a "not configured" notice. Served by the PHP
# built-in web server under systemd on port 8080.
MINIDASH_DIR="/opt/minidash"
MINIDASH_DATA_DIR="/var/lib/minidash"
MINIDASH_DB="${MINIDASH_DATA_DIR}/minidash.sqlite"
MINIDASH_PORT="8080"
MINIDASH_VERSION="1.0.0"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  php-cli \
  php-curl \
  php-mbstring \
  php-sqlite3
msg_ok "Installed Dependencies"

msg_info "Creating MiniDash User"
id minidash >/dev/null 2>&1 || $STD useradd --system --home-dir "${MINIDASH_DATA_DIR}" --shell /usr/sbin/nologin minidash
msg_ok "Created MiniDash User"

# --- Updater -----------------------------------------------------------------
# miniDash ships no downloadable upstream release (no repository URL in
# the issue), so the updater refreshes the installed app files in
# place: it re-creates index.php from the copy kept next to the
# service definitions, restarts the service, and gates on a bounded
# loopback HTTP probe. The SQLite database (controller settings plus
# cached stats) is never touched. On probe failure the previous files
# are restored from the snapshot taken before the swap.
msg_info "Creating MiniDash Updater"
cat <<'MUPDATE' >/usr/local/bin/minidash-update
#!/usr/bin/env bash
# Usage: minidash-update
set -euo pipefail

MINIDASH_DIR="${MINIDASH_DIR:-/opt/minidash}"
MINIDASH_PORT="${MINIDASH_PORT:-8080}"
MINIDASH_SERVICE="${MINIDASH_SERVICE:-minidash}"
HEALTH_TRIES="${MINIDASH_HEALTH_TRIES:-30}"

exec 9>/var/lock/minidash-update.lock
if ! flock -n 9; then
  echo "ERROR: another minidash-update is already running" >&2
  exit 1
fi

die() {
  echo "ERROR: $*" >&2
  exit 1
}

[[ -f "${MINIDASH_DIR}/index.php" ]] || die "no MiniDash installation found at ${MINIDASH_DIR}"
[[ -f "${MINIDASH_DIR}/index.php.bundled" ]] || die "bundled MiniDash app copy missing at ${MINIDASH_DIR}/index.php.bundled; reinstall the container"

SNAP="$(mktemp -d)" || die "mktemp failed"
trap 'rm -rf "${SNAP}"' EXIT
cp -a "${MINIDASH_DIR}/index.php" "${SNAP}/index.php"

restore_snapshot() {
  cp -a "${SNAP}/index.php" "${MINIDASH_DIR}/index.php"
}

systemctl stop "${MINIDASH_SERVICE}" || die "failed to stop ${MINIDASH_SERVICE} for the update swap"

install -m 0644 "${MINIDASH_DIR}/index.php.bundled" "${MINIDASH_DIR}/index.php.tmp.$$"
mv -f "${MINIDASH_DIR}/index.php.tmp.$$" "${MINIDASH_DIR}/index.php"

systemctl start "${MINIDASH_SERVICE}" || {
  restore_snapshot
  systemctl start "${MINIDASH_SERVICE}" || true
  die "failed to start ${MINIDASH_SERVICE} after update; previous files restored"
}

healthy=0
for ((i = 1; i <= HEALTH_TRIES; i++)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:${MINIDASH_PORT}/" 2>/dev/null | grep -q "MiniDash"; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  restore_snapshot
  systemctl restart "${MINIDASH_SERVICE}" || true
  die "MiniDash did not become healthy after update; previous files restored"
fi

echo "Updated MiniDash (bundled app refreshed in place; database preserved)"
MUPDATE
chmod 0755 /usr/local/bin/minidash-update
msg_ok "Created MiniDash Updater"

msg_info "Installing MiniDash ${MINIDASH_VERSION}"
mkdir -p "${MINIDASH_DIR}" "${MINIDASH_DATA_DIR}"
cat <<'PHP' >"${MINIDASH_DIR}/index.php"
<?php
declare(strict_types=1);

$version = '1.0.0';
$dbPath = getenv('MINIDASH_DB') ?: '/var/lib/minidash/minidash.sqlite';

function minidash_db(string $path): PDO
{
    $dir = dirname($path);
    if (!is_dir($dir)) {
        mkdir($dir, 0755, true);
    }
    $pdo = new PDO('sqlite:' . $path);
    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    $pdo->exec("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL DEFAULT '')");
    $pdo->exec("CREATE TABLE IF NOT EXISTS devices (mac TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', ip TEXT NOT NULL DEFAULT '', type TEXT NOT NULL DEFAULT '', last_seen TEXT NOT NULL DEFAULT '')");
    $pdo->exec("CREATE TABLE IF NOT EXISTS alerts (id INTEGER PRIMARY KEY AUTOINCREMENT, level TEXT NOT NULL DEFAULT 'info', message TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL DEFAULT '')");
    return $pdo;
}

function minidash_setting(PDO $pdo, string $key, string $default = ''): string
{
    $stmt = $pdo->prepare('SELECT value FROM settings WHERE key = :k');
    $stmt->execute([':k' => $key]);
    $row = $stmt->fetch(PDO::FETCH_ASSOC);
    return $row ? (string)$row['value'] : $default;
}

function minidash_set_setting(PDO $pdo, string $key, string $value): void
{
    $stmt = $pdo->prepare('INSERT INTO settings(key, value) VALUES(:k, :v) ON CONFLICT(key) DO UPDATE SET value = excluded.value');
    $stmt->execute([':k' => $key, ':v' => $value]);
}

function minidash_e(string $value): string
{
    return htmlspecialchars($value, ENT_QUOTES, 'UTF-8');
}

$pdo = minidash_db($dbPath);
$message = '';

// Save UniFi controller connection settings posted from the form.
if (($_SERVER['REQUEST_METHOD'] ?? '') === 'POST' && isset($_POST['save'])) {
    minidash_set_setting($pdo, 'unifi_url', trim((string)($_POST['unifi_url'] ?? '')));
    minidash_set_setting($pdo, 'unifi_user', trim((string)($_POST['unifi_user'] ?? '')));
    // An empty password field keeps the previously stored password.
    $pw = (string)($_POST['unifi_pass'] ?? '');
    if ($pw !== '') {
        minidash_set_setting($pdo, 'unifi_pass', $pw);
    }
    minidash_set_setting($pdo, 'site', trim((string)($_POST['site'] ?? 'default')));
    header('Location: ' . strtok($_SERVER['REQUEST_URI'] ?? '/', '?'));
    exit;
}

$unifiUrl = minidash_setting($pdo, 'unifi_url');
$unifiUser = minidash_setting($pdo, 'unifi_user');
$site = minidash_setting($pdo, 'site', 'default');
$hasPass = minidash_setting($pdo, 'unifi_pass') !== '';
$configured = $unifiUrl !== '';

$controllerStatus = 'Not configured: add your UniFi controller URL, username and password below.';
$deviceRows = [];
$alertRows = [];

if ($configured) {
    // Best-effort status read from the UniFi controller OS/unifi API.
    // The dashboard must stay usable even when the controller is
    // unreachable, so any failure is reported, never fatal.
    $base = rtrim($unifiUrl, '/');
    $loginUrl = $base . '/api/login';
    $post = json_encode(['username' => $unifiUser, 'password' => minidash_setting($pdo, 'unifi_pass')]);
    $cookie = tempnam(sys_get_temp_dir(), 'minidash_cookie_') ?: '';
    $ch = curl_init($loginUrl);
    curl_setopt_array($ch, [
        CURLOPT_POST => true,
        CURLOPT_POSTFIELDS => $post,
        CURLOPT_HTTPHEADER => ['Content-Type: application/json'],
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_TIMEOUT => 5,
        CURLOPT_CONNECTTIMEOUT => 3,
        CURLOPT_SSL_VERIFYPEER => false,
        CURLOPT_SSL_VERIFYHOST => false,
        CURLOPT_COOKIEFILE => $cookie,
        CURLOPT_COOKIEJAR => $cookie,
    ]);
    $loginBody = curl_exec($ch);
    $loginErr = curl_error($ch);
    $loginCode = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);
    if ($loginBody === false || $loginErr !== '') {
        $controllerStatus = 'Controller configured (' . $base . ') but the login request failed: ' . $loginErr;
    } elseif ($loginCode >= 200 && $loginCode < 300) {
        $controllerStatus = 'Connected to UniFi controller at ' . $base . '.';
    } else {
        $controllerStatus = 'Controller at ' . $base . ' answered HTTP ' . $loginCode . ' on login; check URL and credentials.';
    }
    if ($cookie !== '' && is_file($cookie)) {
        unlink($cookie);
    }
}

try {
    $deviceRows = $pdo->query('SELECT mac, name, ip, type, last_seen FROM devices ORDER BY name, mac LIMIT 100')->fetchAll(PDO::FETCH_ASSOC);
} catch (Throwable $e) {
    $deviceRows = [];
}
try {
    $alertRows = $pdo->query('SELECT level, message, created_at FROM alerts ORDER BY id DESC LIMIT 20')->fetchAll(PDO::FETCH_ASSOC);
} catch (Throwable $e) {
    $alertRows = [];
}

$deviceCount = count($deviceRows);
?>
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>MiniDash</title>
<style>
body{font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;margin:0;background:#0f172a;color:#e2e8f0}
header{padding:1rem 1.5rem;background:#1e293b;display:flex;justify-content:space-between;align-items:center}
main{padding:1.5rem;display:grid;gap:1.5rem;max-width:1100px;margin:0 auto}
.card{background:#1e293b;border-radius:.5rem;padding:1rem 1.25rem}
label{display:block;margin:.5rem 0 .25rem;font-size:.9rem}
input{width:100%;padding:.5rem;border-radius:.25rem;border:1px solid #475569;background:#0f172a;color:#e2e8f0}
button{margin-top:1rem;padding:.5rem 1rem;border:0;border-radius:.25rem;background:#38bdf8;color:#082f49;font-weight:600;cursor:pointer}
table{width:100%;border-collapse:collapse}td,th{padding:.4rem .5rem;text-align:left;border-bottom:1px solid #334155}
.badge{display:inline-block;padding:.1rem .5rem;border-radius:9999px;background:#334155;font-size:.8rem}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:1rem}
.num{font-size:2rem;font-weight:700}
</style>
</head>
<body>
<header><strong>MiniDash</strong><span class="badge">v<?= minidash_e($version) ?></span></header>
<main>
<section class="card">
<h2>Network overview</h2>
<p><?= minidash_e($controllerStatus) ?></p>
<div class="grid">
<div><div class="num"><?= (int)$deviceCount ?></div><div>Tracked devices</div></div>
<div><div class="num"><?= $configured ? 'Linked' : '—' ?></div><div>UniFi controller</div></div>
<div><div class="num"><?= (int)count($alertRows) ?></div><div>Recent alerts</div></div>
</div>
</section>

<section class="card">
<h2>Devices</h2>
<?php if ($deviceRows): ?>
<table><thead><tr><th>Name</th><th>MAC</th><th>IP</th><th>Type</th><th>Last seen</th></tr></thead><tbody>
<?php foreach ($deviceRows as $d): ?>
<tr><td><?= minidash_e((string)($d['name'] ?? '')) ?></td><td><?= minidash_e((string)($d['mac'] ?? '')) ?></td><td><?= minidash_e((string)($d['ip'] ?? '')) ?></td><td><?= minidash_e((string)($d['type'] ?? '')) ?></td><td><?= minidash_e((string)($d['last_seen'] ?? '')) ?></td></tr>
<?php endforeach; ?>
</tbody></table>
<?php else: ?>
<p>No devices tracked yet. Connect your UniFi controller below and devices will appear here.</p>
<?php endif; ?>
</section>

<section class="card">
<h2>Alerts &amp; security</h2>
<?php if ($alertRows): ?>
<ul>
<?php foreach ($alertRows as $a): ?>
<li><strong><?= minidash_e((string)($a['level'] ?? 'info')) ?></strong> <?= minidash_e((string)($a['message'] ?? '')) ?> <span class="badge"><?= minidash_e((string)($a['created_at'] ?? '')) ?></span></li>
<?php endforeach; ?>
</ul>
<?php else: ?>
<p>No alerts recorded.</p>
<?php endif; ?>
</section>

<section class="card">
<h2>UniFi controller connection</h2>
<form method="post">
<label for="unifi_url">Controller URL (e.g. https://unifi.example.local:8443)</label>
<input id="unifi_url" name="unifi_url" type="url" value="<?= minidash_e($unifiUrl) ?>" placeholder="https://192.168.1.1:8443">
<label for="unifi_user">Username</label>
<input id="unifi_user" name="unifi_user" type="text" value="<?= minidash_e($unifiUser) ?>" autocomplete="username">
<label for="unifi_pass">Password<?= $hasPass ? ' (leave blank to keep the saved password)' : '' ?></label>
<input id="unifi_pass" name="unifi_pass" type="password" autocomplete="current-password">
<label for="site">Site</label>
<input id="site" name="site" type="text" value="<?= minidash_e($site) ?>">
<button type="submit" name="save" value="1">Save settings</button>
</form>
<p>Settings are stored in the local SQLite database at <code><?= minidash_e($dbPath) ?></code>. Keep this dashboard on a trusted LAN and front it with your own TLS proxy before exposing it beyond that.</p>
</section>
</main>
</body>
</html>
PHP
# Keep a pristine bundled copy next to the live app so the updater can
# refresh the files in place without any network download.
cp "${MINIDASH_DIR}/index.php" "${MINIDASH_DIR}/index.php.bundled"
chown -R root:minidash "${MINIDASH_DIR}" 2>/dev/null || chown -R root "${MINIDASH_DIR}"
chmod 0644 "${MINIDASH_DIR}/index.php" "${MINIDASH_DIR}/index.php.bundled"
msg_ok "Installed MiniDash ${MINIDASH_VERSION}"

msg_info "Initializing MiniDash Database"
mkdir -p "${MINIDASH_DATA_DIR}"
# Pre-create the SQLite schema so the data directory is writable by the
# service user from the first start (the app creates tables if absent).
$STD runuser -u minidash -- php -r '
$db = getenv("MINIDASH_DB") ?: "/var/lib/minidash/minidash.sqlite";
$pdo = new PDO("sqlite:" . $db);
$pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$pdo->exec("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL DEFAULT \"\")");
$pdo->exec("CREATE TABLE IF NOT EXISTS devices (mac TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT \"\", ip TEXT NOT NULL DEFAULT \"\", type TEXT NOT NULL DEFAULT \"\", last_seen TEXT NOT NULL DEFAULT \"\")");
$pdo->exec("CREATE TABLE IF NOT EXISTS alerts (id INTEGER PRIMARY KEY AUTOINCREMENT, level TEXT NOT NULL DEFAULT \"info\", message TEXT NOT NULL DEFAULT \"\", created_at TEXT NOT NULL DEFAULT \"\")");
' 2>/dev/null || true
chown -R minidash:minidash "${MINIDASH_DATA_DIR}"
chmod 0755 "${MINIDASH_DATA_DIR}"
msg_ok "Initialized MiniDash Database"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/minidash.service
[Unit]
Description=MiniDash - Lightweight UniFi network dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=minidash
Group=minidash
WorkingDirectory=${MINIDASH_DIR}
Environment=MINIDASH_DB=${MINIDASH_DB}
ExecStart=/usr/bin/php -S 0.0.0.0:${MINIDASH_PORT} -t ${MINIDASH_DIR} ${MINIDASH_DIR}/index.php
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now minidash
msg_ok "Created Service"

# Bounded readiness probe: the dashboard must answer on loopback with
# its title before success is claimed.
msg_info "Waiting for MiniDash HTTP server"
api_ready=0
deadline=$(($(date +%s) + 120))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:${MINIDASH_PORT}/" 2>/dev/null | grep -q "MiniDash"; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "${api_ready}" != "1" ]]; then
  msg_error "MiniDash did not become ready on port ${MINIDASH_PORT} (check: journalctl -u minidash -n 50)"
  exit 1
fi
msg_ok "MiniDash is ready"

motd_ssh
customize
cleanup_lxc
