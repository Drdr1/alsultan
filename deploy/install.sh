#!/bin/bash
# Al-Sultan: install the live system on an Ubuntu server with one command.
#
#   curl -fsSL https://raw.githubusercontent.com/Drdr1/alsultan/main/deploy/install.sh | sudo bash -s -- [domain]
#
# domain is optional (its DNS must point at the server IP).
# Without it the app runs on <ip>.sslip.io with a free https certificate.
#
# What it does: Docker + self-hosted Supabase (official compose) behind Caddy (https), the app served on the
# same domain, schema applied, agencies + owner accounts created, nightly backups (DB + shop photos, 30 days),
# firewall (22/80/443 only). Safe to run again (updates the app and the schema, keeps data and secrets).
set -euo pipefail
# everything runs inside main(): with `curl | bash` the script is stdin, and a command that reads stdin
# (docker exec -i) would otherwise eat the rest of the script and the install would stop silently.
main() {

BASE=/opt/alsultan
SB=$BASE/supabase
REPO=${ALSULTAN_REPO:-https://github.com/Drdr1/alsultan}
RAW=${ALSULTAN_RAW:-https://raw.githubusercontent.com/Drdr1/alsultan/main}
OWNERS=${OWNERS:-"sayed:سيد,mohamed:محمد"}   # username:name, comma separated
AGENCIES=${AGENCIES:-"تايجر,مولفيكس"}

log() { printf '\n\033[1;33m==> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run it with sudo"

# ---------- domain ----------
DOMAIN=${1:-${DOMAIN:-}}
if [ -z "$DOMAIN" ]; then
  IP=$(curl -fsS4 --max-time 10 https://api.ipify.org || curl -fsS4 --max-time 10 https://ifconfig.me || true)
  [ -n "$IP" ] || die "could not detect the server IP, pass the domain in the command"
  DOMAIN="$(echo "$IP" | tr . -).sslip.io"
fi
case "$DOMAIN" in http://*) SITE="$DOMAIN"; CADDY_SITE="$DOMAIN" ;; *) DOMAIN=${DOMAIN#https://}; SITE="https://$DOMAIN"; CADDY_SITE="$DOMAIN" ;; esac
log "Domain: $SITE"

# ---------- packages, swap, firewall ----------
if [ -z "${SKIP_DEPS:-}" ]; then
  log "Preparing the server"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq git curl openssl jq ca-certificates ufw cron >/dev/null
  if ! swapon --show | grep -q . && [ "$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)" -lt 6000 ]; then
    fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile && echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
  ufw allow 22/tcp >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443 >/dev/null; ufw --force enable >/dev/null
  timedatectl set-timezone Africa/Cairo || true
fi
mkdir -p "$BASE" "$BASE/backups" "$BASE/app"

# ---------- Supabase (official docker setup) ----------
set_env() { if grep -q "^$1=" "$SB/.env"; then sed -i "s|^$1=.*|$1=$2|" "$SB/.env"; else echo "$1=$2" >> "$SB/.env"; fi; }
get_env() { grep "^$1=" "$SB/.env" | head -n1 | cut -d= -f2-; }
if [ ! -f "$SB/.env" ]; then
  log "Installing Supabase"
  curl -fsSL https://raw.githubusercontent.com/supabase/supabase/master/docker/setup.sh -o /tmp/supabase-setup.sh
  (cd "$BASE" && sh /tmp/supabase-setup.sh -y -p supabase ${SKIP_DEPS:+--skip-deps})
  set_env DASHBOARD_PASSWORD "$(openssl rand -hex 16)"
fi
set_env SUPABASE_PUBLIC_URL "$SITE"
set_env API_EXTERNAL_URL "$SITE/auth/v1"
set_env SITE_URL "$SITE"
set_env PROXY_DOMAIN "$CADDY_SITE"
set_env ENABLE_EMAIL_AUTOCONFIRM true     # usernames become internal emails, no mail is sent
set_env ENABLE_PHONE_SIGNUP false
set_env DISABLE_SIGNUP true               # no self sign-up: owners create every account in the app

# our proxy: the app at /, the Supabase APIs on the same domain, nothing else published
cat > "$SB/volumes/proxy/caddy/Caddyfile" <<'CADDY'
{$PROXY_DOMAIN} {
    encode zstd gzip
    @api path /auth/v1/* /rest/v1/* /realtime/v1/* /storage/v1/*
    handle @api {
        reverse_proxy api-gw:8000
    }
    handle {
        root * /srv/app
        @html path / /index.html
        header @html Cache-Control "no-cache"
        try_files {path} /index.html
        file_server
    }
    header -server
}
CADDY
# the temporary address used during the 2026-12-15 domain outage: old links (WhatsApp) go to the real domain
if [ "$CADDY_SITE" != "${IP:-x}" ] && ! echo "$CADDY_SITE" | grep -q sslip.io; then
  FALLBACK="$(curl -fsS4 --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')"
  [ -n "$FALLBACK" ] && printf '\n%s.sslip.io {\n    redir %s{uri}\n}\n' "$(echo "$FALLBACK" | tr . -)" "$SITE" >> "$SB/volumes/proxy/caddy/Caddyfile"
fi
cat > "$SB/docker-compose.alsultan.yml" <<'YML'
services:
  caddy:
    volumes:
      - /opt/alsultan/app:/srv/app:ro
  # not used by the app: connection pooler and edge functions stay off (less RAM, nothing extra exposed)
  supavisor:
    ports: !reset []
    profiles: [off]
  functions:
    profiles: [off]
YML
CF="docker-compose.yml:docker-compose.caddy.yml:docker-compose.alsultan.yml"
set_env COMPOSE_FILE "$CF"

# ---------- the app ----------
log "Downloading the app"
rm -rf /tmp/alsultan-app && git clone -q --depth 1 -b gh-pages "$REPO" /tmp/alsultan-app
find "$BASE/app" -mindepth 1 -delete
cp -a /tmp/alsultan-app/. "$BASE/app/" && rm -rf "$BASE/app/.git"
cat > "$BASE/app/config.js" <<JS
window.APP_CONFIG = {
  supabaseUrl: '$SITE',
  supabaseAnonKey: '$(get_env ANON_KEY)',
  emailDomain: 'alsultan.app',
  termDays: 15
};
JS
chmod -R a+rX "$BASE/app"

# ---------- start ----------
log "Starting services (a few minutes the first time)"
(cd "$SB" && (docker compose pull -q --ignore-pull-failures || true) && docker compose up -d --wait)

psql_db() { docker exec -i -e PGOPTIONS="-c client_min_messages=warning" supabase-db psql -v ON_ERROR_STOP=1 -q -U supabase_admin -d postgres "$@"; }
log "Database"
curl -fsSL "$RAW/supabase/schema.sql" -o /tmp/alsultan-schema.sql
cp /tmp/alsultan-schema.sql $BASE/schema.sql
psql_db < $BASE/schema.sql
cat > $BASE/grants.sql <<'SQL'
grant usage on schema public to anon, authenticated, service_role;
grant all on all tables in schema public to authenticated, service_role;
grant all on all sequences in schema public to authenticated, service_role;
grant execute on all functions in schema public to anon, authenticated, service_role;
grant select on public.agencies to anon;
SQL
psql_db < $BASE/grants.sql
IFS=, read -ra AG <<< "$AGENCIES"
for a in "${AG[@]}"; do psql_db -c "insert into public.agencies(name) select '$a' where not exists (select 1 from public.agencies where name = '$a');"; done

# ---------- owner accounts ----------
CRED=$BASE/CREDENTIALS.txt
touch "$CRED"; chmod 600 "$CRED"
SERVICE=$(get_env SERVICE_ROLE_KEY)
api() { docker exec -i supabase-caddy wget -qO- --header "apikey: $SERVICE" --header "Authorization: Bearer $SERVICE" --header "Content-Type: application/json" "$@"; }
IFS=, read -ra OW <<< "$OWNERS"
for o in "${OW[@]}"; do
  u=${o%%:*}; n=${o#*:}
  if psql_db -tAc "select 1 from public.profiles where username = '$u'" | grep -q 1; then continue; fi
  pw=$(openssl rand -base64 9 | tr -d '/+=' | cut -c1-10)
  api --post-data "{\"email\":\"$u@alsultan.app\",\"password\":\"$pw\",\"email_confirm\":true,\"user_metadata\":{\"username\":\"$u\",\"full_name\":\"$n\"}}" http://api-gw:8000/auth/v1/admin/users >/dev/null
  psql_db -c "update public.profiles set role='admin', active=true, is_owner=true, title='مدير عام' where username='$u';"
  echo "$u  $pw   (owner)" >> "$CRED"
done

# ---------- backups ----------
cat > /usr/local/bin/alsultan-backup <<'BK'
#!/bin/bash
# Nightly: database (custom format) + shop photos, kept 30 days in /opt/alsultan/backups
set -e
D=/opt/alsultan/backups; TS=$(date +%Y-%m-%d_%H%M)
docker exec supabase-db pg_dump -U supabase_admin -d postgres -Fc > "$D/db-$TS.dump"
tar czf "$D/photos-$TS.tgz" -C /opt/alsultan/supabase/volumes storage 2>/dev/null || true
find "$D" -type f -mtime +30 -delete
[ -x /opt/alsultan/offsite.sh ] && /opt/alsultan/offsite.sh "$D/db-$TS.dump" "$D/photos-$TS.tgz" || true
BK
cat > /usr/local/bin/alsultan-restore <<'RS'
#!/bin/bash
# alsultan-restore /opt/alsultan/backups/db-YYYY-MM-DD_HHMM.dump
# Puts the app's data back as it was in that backup (also works on a fresh server after install.sh).
set -e; [ -f "$1" ] || { echo "usage: alsultan-restore <db-*.dump>"; exit 1; }
read -rp "This restores the data to $1 and erases everything after it. Type yes to confirm: " ok; [ "$ok" = yes ] || exit 1
PS="docker exec -i -e PGOPTIONS=-cclient_min_messages=warning supabase-db psql -q -U supabase_admin -d postgres"
# accounts (only the missing ones get added; existing ones are kept)
docker exec -i supabase-db pg_restore -U supabase_admin -d postgres --data-only -n auth -t users -t identities < "$1" 2>/dev/null || true
$PS -c "drop schema public cascade; create schema public;"
docker exec -i supabase-db pg_restore -U supabase_admin -d postgres --no-owner -n public < "$1" 2>&1 | grep -v "already exists\|errors ignored\|Command was\|^$" || true
$PS -v ON_ERROR_STOP=1 < /opt/alsultan/schema.sql
$PS -v ON_ERROR_STOP=1 < /opt/alsultan/grants.sql
echo "Done"
RS
cat > /usr/local/bin/alsultan-update <<UP
#!/bin/bash
# get the latest app version and schema (data and secrets are kept)
curl -fsSL $RAW/deploy/install.sh | SKIP_DEPS=1 bash -s -- "$DOMAIN"
UP
cat > /usr/local/bin/alsultan-reset <<'RS'
#!/bin/bash
# Wipe test data: customers, invoices, collections, closings, cash, photos. A backup is taken first.
#   sudo alsultan-reset                 -> also deletes every account except the owners
#   sudo alsultan-reset --keep-accounts -> keeps all accounts (only the test t.* accounts are removed)
set -e
KEEP=0; [ "$1" = "--keep-accounts" ] && KEEP=1
if [ $KEEP = 1 ]; then MSG="This deletes ALL customers, transactions and cash records. Accounts stay (test t.* accounts are removed)."; else MSG="This deletes ALL customers, transactions, cash records and every account except the owners."; fi
read -rp "$MSG Type RESET to confirm: " ok
[ "$ok" = RESET ] || { echo "Cancelled"; exit 1; }
/usr/local/bin/alsultan-backup && echo "Backup taken in /opt/alsultan/backups"
if [ $KEEP = 1 ]; then WHO="username like 't.%' and not coalesce(is_owner, false)"; else WHO="not coalesce(is_owner, false)"; fi
docker exec -i supabase-db psql -v ON_ERROR_STOP=1 -q -U supabase_admin -d postgres <<SQL
begin;
set local session_replication_role = replica;
truncate public.cash_closings, public.cash_receipts, public.transactions, public.day_closings, public.customers, public.audit_log;
delete from public.profiles where $WHO;
delete from auth.identities where user_id not in (select id from public.profiles);
delete from auth.users where id not in (select id from public.profiles);
delete from storage.objects where bucket_id = 'shop-photos';
commit;
SQL
find /opt/alsultan/supabase/volumes/storage -type d -name shop-photos -prune -exec sh -c 'rm -rf "$1"/*' _ {} \; 2>/dev/null || true
echo "Done: test data wiped. Accounts left:"
docker exec supabase-db psql -U supabase_admin -d postgres -tAc "select username from public.profiles order by 1"
RS
cat > /usr/local/bin/alsultan-testusers <<'TU'
#!/bin/bash
# Testing: create 7 test accounts t.* (password test1234).
# sudo alsultan-testusers --remove : delete the t.* accounts and everything their test reps entered (real data stays)
set -e
if [ "$1" = "--remove" ]; then
docker exec -i supabase-db psql -v ON_ERROR_STOP=1 -q -U supabase_admin -d postgres <<'SQL'
begin;
create temp table _t on commit drop as select id from public.profiles where username like 't.%' and not coalesce(is_owner, false);
create temp table _c on commit drop as select id from public.customers where rep_id in (select id from _t);
set local session_replication_role = replica;
-- everything the test reps had: their traders, entries, closings, cash receipts
delete from public.transactions where customer_id in (select id from _c) or rep_id in (select id from _t);
delete from public.cash_receipts where rep_id in (select id from _t);
delete from public.day_closings where rep_id in (select id from _t);
update public.customers set moved_from = null where moved_from in (select id from _c);
update public.customers set moved_to = null where moved_to in (select id from _c);
delete from public.customers where id in (select id from _c);
-- a test cashier shift with no receipts left is removed
delete from public.cash_closings x where x.created_by in (select id from _t)
  and not exists (select 1 from public.cash_receipts r where r.created_by in (select id from _t));
-- test admins only reviewed / created: clear those marks on real rows
update public.customers set created_by = null where created_by in (select id from _t);
update public.customers set reviewed_by = null where reviewed_by in (select id from _t);
update public.customers set deleted_by = null where deleted_by in (select id from _t);
update public.transactions set created_by = null where created_by in (select id from _t);
update public.transactions set reviewed_by = null where reviewed_by in (select id from _t);
-- a test cashier who took real money stays (stopped), so the cash record keeps who received it
update public.profiles set active = false where id in (select id from _t)
  and (exists (select 1 from public.cash_receipts r where r.created_by = profiles.id) or exists (select 1 from public.cash_closings x where x.created_by = profiles.id));
delete from public.profiles where id in (select id from _t) and active is not false;
delete from public.profiles where id in (select id from _t) and not exists (select 1 from public.cash_receipts r where r.created_by = profiles.id) and not exists (select 1 from public.cash_closings x where x.created_by = profiles.id);
delete from auth.identities where user_id not in (select id from public.profiles);
delete from auth.users where id not in (select id from public.profiles);
commit;
SQL
echo "Done. Test accounts left (kept only if they received real cash, now stopped):"
docker exec supabase-db psql -U supabase_admin -d postgres -tAc "select username from public.profiles where username like 't.%' order by 1"
exit 0
fi
docker exec -i supabase-db psql -v ON_ERROR_STOP=1 -q -U supabase_admin -d postgres <<'SQL'
do $$
declare t uuid := (select id from public.agencies where name = 'تايجر'); m uuid := (select id from public.agencies where name = 'مولفيكس');
  tb jsonb; mb jsonb;
begin
  tb := jsonb_build_array(jsonb_build_object('agency_id', t, 'rep_type', 'retail'), jsonb_build_object('agency_id', t, 'rep_type', 'wholesale'));
  mb := jsonb_build_array(jsonb_build_object('agency_id', m, 'rep_type', 'retail'), jsonb_build_object('agency_id', m, 'rep_type', 'wholesale'));
  -- a t.* account made earlier through the old sign-up page is inactive with no name: remake it
  create temp table _old on commit drop as select id from public.profiles p where p.username like 't.%' and not p.active
    and not exists (select 1 from public.customers c where c.rep_id = p.id) and not exists (select 1 from public.transactions x where x.rep_id = p.id);
  perform set_config('session_replication_role', 'replica', true);
  delete from public.profiles where id in (select id from _old);
  delete from auth.identities where user_id in (select id from _old);
  delete from auth.users where id in (select id from _old);
  perform set_config('session_replication_role', 'origin', true);
  if not exists (select 1 from public.profiles where username = 't.rep1') then perform private.create_user('t.rep1', 'test1234', 'مندوب تجربة 1', 'alsultan.app', 'rep', t, 'retail', 10000); end if;
  if not exists (select 1 from public.profiles where username = 't.rep2') then perform private.create_user('t.rep2', 'test1234', 'مندوب تجربة 2', 'alsultan.app', 'rep', t, 'wholesale', 50000); end if;
  if not exists (select 1 from public.profiles where username = 't.rep3') then perform private.create_user('t.rep3', 'test1234', 'مندوب تجربة 3', 'alsultan.app', 'rep', m, 'retail', 50000); end if;
  if not exists (select 1 from public.profiles where username = 't.sup') then perform private.create_user('t.sup', 'test1234', 'مشرف تجربة', 'alsultan.app', 'admin', null, null, 0, 'مشرف تجزئة', jsonb_build_array(jsonb_build_object('agency_id', t, 'rep_type', 'retail')), '[]'); end if;
  if not exists (select 1 from public.profiles where username = 't.acc') then perform private.create_user('t.acc', 'test1234', 'محاسب تجربة', 'alsultan.app', 'admin', null, null, 0, 'محاسب', tb, '["credit","review","coding"]'); end if;
  if not exists (select 1 from public.profiles where username = 't.cash1') then perform private.create_user('t.cash1', 'test1234', 'خزنة تايجر تجربة', 'alsultan.app', 'admin', null, null, 0, 'خزنة تايجر', tb, '["cash"]'); end if;
  if not exists (select 1 from public.profiles where username = 't.cash2') then perform private.create_user('t.cash2', 'test1234', 'خزنة مولفيكس تجربة', 'alsultan.app', 'admin', null, null, 0, 'خزنة مولفيكس', mb, '["cash"]'); end if;
end $$;
SQL
echo "Test accounts (password test1234):"
docker exec supabase-db psql -U supabase_admin -d postgres -tAc "select username || '  ' || coalesce(title, case rep_type when 'retail' then 'rep retail' else 'rep wholesale' end) from public.profiles where username like 't.%' order by username"
TU
cat > /usr/local/bin/alsultan-offsite-setup <<'OS'
#!/bin/bash
# Send a copy of every nightly backup to Cloudflare R2 (outside Hetzner). Asks for the R2 keys once.
set -e
command -v rclone >/dev/null || curl -fsSL https://rclone.org/install.sh | bash >/dev/null
read -rp "R2 Account ID: " ACC; read -rp "R2 Access Key ID: " KEY; read -rsp "R2 Secret Access Key: " SEC; echo; read -rp "Bucket name: " BUCKET
mkdir -p /root/.config/rclone
cat > /root/.config/rclone/rclone.conf <<CONF
[r2]
type = s3
provider = Cloudflare
access_key_id = $KEY
secret_access_key = $SEC
endpoint = https://$ACC.r2.cloudflarestorage.com
acl = private
no_check_bucket = true
CONF
chmod 600 /root/.config/rclone/rclone.conf
cat > /opt/alsultan/offsite.sh <<SH
#!/bin/bash
# copy tonight's backup files to R2 and keep 30 days there
for f in "\$@"; do rclone copy "\$f" r2:$BUCKET/; done
rclone delete --min-age 30d r2:$BUCKET/
SH
chmod 700 /opt/alsultan/offsite.sh
/usr/local/bin/alsultan-backup
if rclone ls r2:$BUCKET/ 2>/dev/null | grep -q dump; then rclone ls r2:$BUCKET/ | tail -3; echo "OK: backups are copied to R2 every night"; else echo "FAILED: nothing reached R2. Check the keys (token needs Object Read & Write on this bucket) and run again."; exit 1; fi
OS
chmod +x /usr/local/bin/alsultan-testusers /usr/local/bin/alsultan-reset /usr/local/bin/alsultan-backup /usr/local/bin/alsultan-restore /usr/local/bin/alsultan-update /usr/local/bin/alsultan-offsite-setup
echo "0 3 * * * root /usr/local/bin/alsultan-backup >> /var/log/alsultan-backup.log 2>&1" > /etc/cron.d/alsultan-backup
# reps' days close by themselves at 6 AM Cairo (hourly run catches up if the server was down at 6)
echo '1 * * * * root docker exec supabase-db psql -U supabase_admin -d postgres -tAc "select public.auto_close_days()" >> /var/log/alsultan-autoclose.log 2>&1' > /etc/cron.d/alsultan-autoclose
docker exec supabase-db psql -U supabase_admin -d postgres -tAc "select public.auto_close_days()" >/dev/null 2>&1 || true
/usr/local/bin/alsultan-backup || true

log "Done"
echo "Link:            $SITE"
echo "Owner accounts:  (saved in $CRED)"
cat "$CRED"
echo "Backups:         every day at 3 AM in $BASE/backups"
echo "Update the app:  sudo alsultan-update"
echo "Test accounts:   sudo alsultan-testusers   (--remove deletes them)"
echo "Wipe test data:  sudo alsultan-reset   (add --keep-accounts to keep staff accounts)"
}
main "$@" </dev/null
