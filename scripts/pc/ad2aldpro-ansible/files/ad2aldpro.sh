#!/usr/bin/env bash
# ad2aldpro.sh — перевод рабочей станции Astra Linux из домена AD (samba-winbind) в ALD PRO
#
# Использование (по этапам, от root):
#   ./ad2aldpro.sh pre       # пока машина ещё в AD: проверки, карта UID, бэкап
#   ./ad2aldpro.sh leave     # выход из AD и зачистка winbind
#   ./ad2aldpro.sh join      # DNS/время/имя, установка aldpro-client, ввод в ALD PRO
#   reboot
#   ./ad2aldpro.sh profiles  # перенос профилей и смена владельца файлов
#
# DRY_RUN=1 ./ad2aldpro.sh <этап>  — только показать команды, ничего не менять.
# Все настройки можно передать через переменные окружения (так делает Ansible).
# Пароли: AD_PASS и ALD_PASS. Если не заданы, запрашиваются интерактивно.
# После успешного этапа создаётся /var/lib/ad2aldpro/<этап>.done.

set -euo pipefail
# Ansible запускает скрипт с урезанным PATH: без sbin не находятся ipa-client-install, pam-auth-update и др.
export PATH="/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

# ===================== НАСТРОЙКИ =====================
AD_DOMAIN="${AD_DOMAIN:-ad.company.lan}"
AD_ADMIN="${AD_ADMIN:-Administrator}"        # учётка AD с правом вывода компьютеров
AD_PASS="${AD_PASS:-}"
ALD_DOMAIN="${ALD_DOMAIN:-ald.company.lan}"
ALD_ADMIN="${ALD_ADMIN:-admin}"              # учётка ALD PRO с правом ввода компьютеров
ALD_PASS="${ALD_PASS:-}"
ALD_DC="${ALD_DC:-dc01.ald.company.lan}"     # контроллер ALD PRO (источник времени)
HOST_SHORT="${HOST_SHORT:-$(hostname -s)}"
UID_MIN="${UID_MIN:-}"                       # пусто = определить по idmap из smb.conf
DRY_RUN="${DRY_RUN:-0}"

# --- Репозитории, DNS, версия Astra (значения по умолчанию взяты из autoald*/automig*) ---
ASTRA_VERSION="${ASTRA_VERSION:-}"            # пусто = определить из /etc/astra_version
LOCAL_MIRROR="${LOCAL_MIRROR:-http://aldpro-repo.atomtes.ru}"
DNS_SERVERS="${DNS_SERVERS:-192.168.100.1 192.168.110.1}"
DNS_SEARCH="${DNS_SEARCH:-atomtes.ru}"
DNS_LOCAL_GW="${DNS_LOCAL_GW:-}"              # 1/0; пусто = 1 для Astra 1.8, 0 для 1.7 (как в скриптах)
LOCAL_SUBNET="${LOCAL_SUBNET:-}"              # третий октет 192.168.X.0; пусто = взять из адреса машины
RESOLV_LOCK="${RESOLV_LOCK:-1}"               # chattr +i /etc/resolv.conf (как в скриптах)
ALD_SRV_EXPECT="${ALD_SRV_EXPECT:-}"          # regexp имён контроллеров ALD PRO в SRV-записи (см. README)
TARGET_VERSION="${TARGET_VERSION:-}"          # например 1.7.11 или 1.8.5: подтянуть машину до этой точечной версии той же серии (репозитории целевой версии + dist-upgrade в join)
SYSTEM_UPDATE="${SYSTEM_UPDATE:-none}"        # none | dist-upgrade | astra-update
CHRONY_TO_DC="${CHRONY_TO_DC:-0}"             # 1 = переписать chrony на ALD_DC
INSTALL_GETAUTO="${INSTALL_GETAUTO:-1}"       # ставить getAuto после ввода в домен
GETAUTO_URL="${GETAUTO_URL:-http://aldpro-pxe.atomtes.ru/tftp/scripts}"
REPO_SOURCE="${REPO_SOURCE:-}"                # пусто = как в ваших скриптах; mirror | official
REPO_COMPONENTS="${REPO_COMPONENTS:-main contrib non-free non-free-firmware}"
ASTRA_OFFICIAL="${ASTRA_OFFICIAL:-https://dl.astralinux.ru/astra/frozen}"
# =====================================================

STATE_DIR="/var/lib/ad2aldpro"
MAP_FILE="$STATE_DIR/uid_map.tsv"   # login <TAB> old_uid <TAB> old_gid <TAB> old_home
LOGIN_MAP_FILE="$STATE_DIR/login_map.tsv"   # необязательно: AD-логин <TAB> логин в ALD PRO (если названия различаются)
OLD_HOME_SYMLINK="${OLD_HOME_SYMLINK:-0}"       # 1 = старый путь профиля становится симлинком на новый (старый каталог переименовывается в <имя>.pre-ald)
LOG="$STATE_DIR/migrate.log"

[[ $EUID -eq 0 ]] || { echo "Запускать от root"; exit 1; }
mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
exec > >(tee -a "$LOG") 2>&1

log() { echo "[$(date '+%F %T')] $*"; }
die() { log "ОШИБКА: $*" >&2; exit 1; }   # >&2: иначе сообщение теряется внутри $(...)
run() {
  if [[ "$DRY_RUN" == 1 ]]; then log "DRY: $*"; else log "RUN: $*"; "$@"; fi
}
mark_done() { [[ "$DRY_RUN" == 1 ]] || touch "$STATE_DIR/$1.done"; }

ask_pass() {   # ask_pass <имя_переменной> <подсказка>
  local __var="$1"
  [[ -n "${!__var}" ]] && return
  [[ -t 0 ]] || die "не задан $__var и нет терминала для ввода пароля"
  read -rsp "$2: " "$__var"; echo
}

fail() {   # в боевом режиме останавливает работу, в пробном только предупреждает
  if [[ "$DRY_RUN" == 1 ]]; then log "DRY-ПРЕДУПРЕЖДЕНИЕ (в боевом режиме остановило бы работу): $*"
  else die "$*"; fi
}

write_file() {   # write_file <путь> <содержимое>
  if [[ "$DRY_RUN" == 1 ]]; then
    log "DRY: запись $1:"; sed 's/^/      | /' <<< "$2"
  else
    log "WRITE: $1"; printf '%s\n' "$2" > "$1"
  fi
}

# ---------- версия Astra и репозитории ----------
detect_astra_version() {
  if [[ -n "$ASTRA_VERSION" ]]; then echo "$ASTRA_VERSION"; return 0; fi
  local f v=""
  for f in /etc/astra_version /etc/astra/build_version; do
    [[ -r "$f" ]] || continue
    v=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' "$f" | head -1 || true)
    [[ -n "$v" ]] && break
  done
  [[ -n "$v" ]] || return 1
  echo "$v"
}

ald_port() {   # порт репозитория ALD PRO по мажорной версии
  case "${1%.*}" in 1.7) echo 8003 ;; 1.8) echo 8002 ;; *) return 1 ;; esac
}

mirror_lines() {   # mirror_lines <suite> <имя в /repos/>...  (компоненты — как в Release зеркал)
  local suite="$1" r comp="$REPO_COMPONENTS"; shift
  [[ "$suite" == 1.7_* ]] && comp="main contrib non-free"   # у зеркал 1.7 нет non-free-firmware
  for r in "$@"; do echo "deb [trusted=yes] $LOCAL_MIRROR/repos/$r/ $suite $comp"; done
}

official_lines() {   # official_lines <версия Astra> <main|update|base|extended>...
  local v="$1" series r comp="$REPO_COMPONENTS"; series="${v%.*}_x86-64"; shift
  [[ "$v" == 1.7.* ]] && comp="main contrib non-free"   # в репозиториях 1.7 нет non-free-firmware
  for r in "$@"; do echo "deb $ASTRA_OFFICIAL/$series/$v/repository-$r/ $series $comp"; done
}

repo_lines() {   # содержимое /etc/apt/sources.list; набор зависит от версии Astra и REPO_SOURCE
  local ver="$1"
  case "$ver:$REPO_SOURCE" in
    # --- 1.7 ---
    1.7.9:official)  official_lines 1.7.9 main update base extended ;;       # закомментировано в autoald17.sh
    1.7.9:*)         mirror_lines 1.7_x86-64 base179 ext179 ;;                # automig17.sh
    1.7.10:official) official_lines 1.7.10 main update base extended ;;      # по аналогии с 1.7.11, не проверено
    1.7.10:*)        mirror_lines 1.7_x86-64 main1710 base1710 ext1710 ;;     # есть на aldpro-repo, скрипта-образца нет
    1.7.11:mirror)   mirror_lines 1.7_x86-64 main1711 base1711 ext1711 ;;     # есть на aldpro-repo; без repository-update
    1.7.11:*)        official_lines 1.7.11 main update base extended ;;       # automig1711.sh
    # --- 1.8 ---
    1.8.3:|1.8.3:official) official_lines 1.8.5 main extended ;;               # клиент ALD PRO 3.1 не стыкуется с базой 1.8.3 (krb5 astra2 vs astra5) — репозитории 1.8.5 + dist-upgrade в join
    1.8.4:official)  official_lines 1.8.4 main extended ;;                    # закомментировано в autoald184.sh
    1.8.4:*)         mirror_lines 1.8_x86-64 inst184 ext184 ;;                # autoald184.sh
    1.8.5:mirror)    mirror_lines 1.8_x86-64 inst185 instdi185 ext185 ;;      # autoald185.sh (чистая установка)
    1.8.5:*)         official_lines 1.8.5 main extended ;;                    # automig18.sh
    1.8.6:|1.8.6:official) official_lines 1.8.6 main extended ;;              # autoald186.sh (зеркала нет)
    *) return 1 ;;
  esac
}

# ---------- проверка до выхода из AD ----------
http_ok() {   # http_ok <URL>
  if command -v curl >/dev/null; then curl -fsIL --max-time 20 "$1" >/dev/null 2>&1
  else wget -q --spider --timeout=20 "$1" >/dev/null 2>&1; fi
}

preflight_join() {   # всё, что понадобится на этапе join, проверяется, пока машина ещё в AD
  local ver="$1" major port line url suite bad=0 dns1
  major="${ver%.*}"; port=$(ald_port "$ver")
  log "Проверка доступности репозиториев (до выхода из AD):"
  while IFS= read -r line; do
    [[ -n "$line" && "$line" != \#* ]] || continue
    read -r url suite _ <<< "$(sed -E 's/^deb (\[[^]]*\] )?//' <<< "$line")"
    if http_ok "${url%/}/dists/$suite/Release"; then log "  OK    ${url%/}/dists/$suite/Release"
    else log "  НЕТ   ${url%/}/dists/$suite/Release"; bad=1; fi
  done <<< "$(repo_lines "$ver")
deb ${LOCAL_MIRROR}:8001/ ates main
deb ${LOCAL_MIRROR}:${port}/ ${major}_x86-64 main
deb ${LOCAL_MIRROR}/repos/mosd/ lastest main"
  (( bad == 0 )) || fail "часть репозиториев недоступна — выход из AD отменяется, чтобы машина не осталась без домена"

  read -r dns1 _ <<< "$DNS_SERVERS"
  if command -v host >/dev/null && [[ -n "$ALD_SRV_EXPECT" ]]; then
    if host -t SRV "_kerberos._tcp.${ALD_DOMAIN}" "$dns1" 2>&1 | grep -Eq "$ALD_SRV_EXPECT"; then
      log "  OK    DNS $dns1 отдаёт контроллеры ALD PRO ($ALD_SRV_EXPECT)"
    else
      fail "DNS $dns1 не отдаёт контроллеры ALD PRO для _kerberos._tcp.${ALD_DOMAIN} (ожидалось: $ALD_SRV_EXPECT)"
    fi
  fi
}

check_astra_version() {   # возвращает версию или останавливает работу
  local ver
  case "$REPO_SOURCE" in ""|mirror|official) ;; *) die "REPO_SOURCE: ожидается mirror или official, получено '$REPO_SOURCE'" ;; esac
  ver=$(detect_astra_version) \
    || die "не удалось определить версию Astra (нет /etc/astra_version). Задайте ASTRA_VERSION, например 1.8.5"
  if [[ -n "$TARGET_VERSION" && "$ver" != "$TARGET_VERSION" ]]; then
    [[ "${ver%.*}" == "${TARGET_VERSION%.*}" ]] \
      || die "TARGET_VERSION=$TARGET_VERSION: переход между сериями ($ver -> $TARGET_VERSION) не поддерживается"
    [[ "$(printf '%s\n%s\n' "$ver" "$TARGET_VERSION" | sort -V | tail -1)" == "$TARGET_VERSION" ]] && ver="$TARGET_VERSION"
  fi
  repo_lines "$ver" >/dev/null \
    || die "для Astra $ver (REPO_SOURCE=${REPO_SOURCE:-по умолчанию}) набор репозиториев не описан. Поддерживаются: 1.7.9, 1.7.10, 1.7.11, 1.8.3, 1.8.4, 1.8.5, 1.8.6 (см. repo_lines())"
  echo "$ver"
}

backup_apt() {   # один раз, чтобы повторный запуск не затёр оригинал
  local d="$STATE_DIR/apt-backup"
  [[ -d "$d" ]] && return 0
  run mkdir -p "$d"
  run cp -a /etc/apt/sources.list /etc/apt/sources.list.d /etc/apt/preferences.d "$d/" || true
}

write_apt_sources() {
  local ver="$1" major port
  major="${ver%.*}"
  port=$(ald_port "$ver")
  write_file /etc/apt/sources.list "$(repo_lines "$ver")"
  write_file /etc/apt/sources.list.d/ates.list \
    "deb [trusted=yes] ${LOCAL_MIRROR}:8001/ ates main contrib non-free"
  write_file /etc/apt/sources.list.d/aldpro.list \
    "deb [trusted=yes] ${LOCAL_MIRROR}:${port}/ ${major}_x86-64 main base contrib"
  write_file /etc/apt/sources.list.d/myoffice.list \
    "deb [trusted=yes] ${LOCAL_MIRROR}/repos/mosd/ lastest main"
  write_file /etc/apt/preferences.d/aldpro $'Package: *\nPin: release n=generic\nPin-Priority: 900'
}

# ---------- DNS ----------
write_resolv() {
  local ver="$1" servers gw="" use_gw="$DNS_LOCAL_GW" my_ip subnet content
  read -ra servers <<< "$DNS_SERVERS"
  [[ -n "$use_gw" ]] || { [[ "${ver%.*}" == 1.8 ]] && use_gw=1 || use_gw=0; }
  if [[ "$use_gw" == 1 ]]; then
    subnet="$LOCAL_SUBNET"
    if [[ -z "$subnet" ]]; then
      my_ip=$(ip -4 route get "${servers[0]}" 2>/dev/null | grep -oP 'src \K[\d.]+' || true)
      [[ "$my_ip" =~ ^192\.168\.([0-9]+)\. ]] && subnet="${BASH_REMATCH[1]}"
    fi
    if [[ -n "$subnet" ]]; then gw="192.168.${subnet}.254"
    else log "ВНИМАНИЕ: подсеть не определена, DNS 192.168.X.254 не добавлен (задайте LOCAL_SUBNET)"; fi
  fi
  content="search ${DNS_SEARCH}"
  local s; for s in "${servers[@]}" ${gw:+"$gw"}; do content+=$'\n'"nameserver $s"; done
  [[ -L /etc/resolv.conf ]] && log "ВНИМАНИЕ: /etc/resolv.conf — символическая ссылка на $(readlink -f /etc/resolv.conf)"
  run chattr -i /etc/resolv.conf 2>/dev/null || true
  write_file /etc/resolv.conf "$content"
  [[ "$RESOLV_LOCK" == 1 ]] && { run chattr +i /etc/resolv.conf || true; }
}

check_dns() {
  command -v host >/dev/null || run apt-get install -y bind9-host
  local srv
  srv=$(host -t SRV "_kerberos._tcp.${ALD_DOMAIN}" 2>&1) \
    || { fail "не резолвится _kerberos._tcp.${ALD_DOMAIN}: $srv"; return 0; }
  log "SRV _kerberos._tcp.${ALD_DOMAIN}:"; sed 's/^/      /' <<< "$srv"
  if [[ -n "$ALD_SRV_EXPECT" ]] && ! grep -Eq "$ALD_SRV_EXPECT" <<< "$srv"; then
    fail "в SRV-записи нет контроллера ALD PRO (ожидалось: $ALD_SRV_EXPECT) — клиент смотрит не в тот DNS"
  fi
  host -t SRV "_ldap._tcp.${ALD_DOMAIN}" >/dev/null || fail "не резолвится _ldap._tcp.${ALD_DOMAIN}"
}

# ---------- getAuto (как в automig*, но без wget -b и waitFile) ----------
install_getauto() {
  local d=/opt/getauto f
  log "getAuto: установка"
  run rm -rf "$d" /etc/xdg/autostart/getAuto.desktop
  run mkdir -p "$d/bin"
  [[ "$DRY_RUN" == 1 ]] && return 0
  printf '1.03\n' > "$d/bin/ver"
  printf 'softseting\nuserseting\nwalpapers\n' > "$d/bin/ls.cfg"
  for f in getAuto.png getAuto.sh; do
    if ! wget -q -O "$d/bin/$f" "$GETAUTO_URL/$f" || [[ ! -s "$d/bin/$f" ]]; then
      log "ВНИМАНИЕ: не скачался $f — getAuto не установлен, домен это не затрагивает"
      return 0
    fi
  done
  cat > "$d/bin/getAuto.desktop" <<'EOF'
[Desktop Entry]
Name=getAuto.sh
Name[ru]=getAuto
Type=Application
NoDisplay=false
Exec=/opt/getauto/bin/getAuto.sh
Icon=/opt/getauto/bin/getAuto.png
Icon[ru]=/opt/getauto/bin/getAuto.png
Hidden=false
Terminal=false
StartupNotify=false
EOF
  chmod -R 755 "$d/bin"
  cp -p "$d/bin/getAuto.desktop" /etc/xdg/autostart/
}

detect_uid_min() {
  [[ -n "$UID_MIN" ]] && return
  UID_MIN=$(testparm -s 2>/dev/null \
    | awk -F'=' '/idmap config .* : range/ {split($2,r,"-"); gsub(/ /,"",r[1]); print r[1]}' \
    | sort -n | head -1)
  [[ -n "$UID_MIN" && "$UID_MIN" -ge 1000 ]] || UID_MIN=10000
  log "Нижняя граница доменных UID: $UID_MIN"
}

# ---------------------------------------------------------------------------
# Этап 1. Пока машина в AD: проверяем, запоминаем соответствие UID и профилей
# ---------------------------------------------------------------------------
phase_pre() {
  log "== Этап pre =="
  [[ -f "$STATE_DIR/leave.done" ]] \
    && die "машина уже выведена из AD: старые UID больше не разрешаются, карту пользователей заново не собрать. Текущая карта: $MAP_FILE"
  [[ -s "$MAP_FILE" ]] && run cp -a "$MAP_FILE" "$MAP_FILE.$(date +%F_%H%M%S).bak"
  net ads testjoin || die "машина не в домене AD (net ads testjoin)"
  grep -qE '^(passwd|group):.*winbind' /etc/nsswitch.conf \
    || die "winbind не используется в nsswitch.conf — скрипт рассчитан на winbind"
  detect_uid_min
  local astra_ver; astra_ver=$(check_astra_version)
  log "Astra Linux $astra_ver — репозитории и порт ALD PRO определены (порт $(ald_port "$astra_ver"))"
  preflight_join "$astra_ver"

  : > "$MAP_FILE"
  declare -A seen=()
  # Профили могут лежать в /home/user или /home/ДОМЕН/user (template homedir)
  while IFS= read -r dir; do
    uid=$(stat -c %u "$dir"); gid=$(stat -c %g "$dir")
    (( uid >= UID_MIN )) || continue
    [[ -n "${seen[$uid]:-}" ]] && continue
    # getent по UID работает даже при выключенном winbind enum users
    entry=$(getent passwd "$uid") || { log "UID $uid ($dir) не разрешается — пропуск"; continue; }
    name=${entry%%:*}
    login=${name##*\\}; login=${login%%@*}; login=${login,,}   # ДОМЕН\User / user@dom -> user
    seen[$uid]=1
    printf '%s\t%s\t%s\t%s\n' "$login" "$uid" "$gid" "$dir" >> "$MAP_FILE"
  done < <(find /home -mindepth 1 -maxdepth 2 -type d | sort)

  [[ -s "$MAP_FILE" ]] || log "ВНИМАНИЕ: доменных профилей не найдено"
  log "Карта пользователей ($MAP_FILE):"; cat "$MAP_FILE"

  run tar czf "$STATE_DIR/backup_$(date +%F_%H%M).tgz" \
    /etc/samba /etc/krb5.conf /etc/nsswitch.conf /etc/pam.d /etc/hosts /var/lib/samba 2>/dev/null || true
  log "Бэкап конфигурации сохранён в $STATE_DIR"
}

# ---------------------------------------------------------------------------
# Этап 2. Вывод из AD и зачистка winbind
# ---------------------------------------------------------------------------
phase_leave() {
  [[ -f "$STATE_DIR/pre.done" || "$DRY_RUN" == 1 ]] || die "сначала выполните этап pre"
  log "== Этап leave =="

  ask_pass AD_PASS "Пароль ${AD_ADMIN}@${AD_DOMAIN}"
  # Одна попытка с этими учётными данными: повтор с неверным паролем может заблокировать учётку в AD
  if command -v astra-winbind >/dev/null; then
    leave_cmd="astra-winbind -l -u ${AD_ADMIN} -p *****"
  else
    leave_cmd="net ads leave -U ${AD_ADMIN}%*****"
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    log "DRY: $leave_cmd"
  else
    log "RUN: $leave_cmd"
    if command -v astra-winbind >/dev/null; then
      astra-winbind -l -u "$AD_ADMIN" -p "$AD_PASS" \
        || log "astra-winbind -l не удался — удалите объект компьютера в AD вручную"
    else
      net ads leave -U "${AD_ADMIN}%${AD_PASS}" \
        || log "net ads leave не удался — удалите объект компьютера в AD вручную"
    fi
  fi
  unset AD_PASS

  for s in winbind smbd nmbd; do run systemctl disable --now "$s" 2>/dev/null || true; done
  run pam-auth-update --package --remove winbind || true
  log "Пакеты, которые apt удалит вместе с winbind (только программы, данные пользователей не затрагиваются):"
  { apt-get -s purge winbind libnss-winbind libpam-winbind 2>/dev/null | grep -E '^(Purg|Remv) ' | sed 's/^/      /'; } || true
  run apt-get purge -y winbind libnss-winbind libpam-winbind || true

  run sed -i -E '/^(passwd|group|shadow|gshadow|netgroup):/ s/[[:space:]]+winbind\b//g' /etc/nsswitch.conf
  if grep -rl pam_winbind /etc/pam.d/ 2>/dev/null; then
    log "ВНИМАНИЕ: pam_winbind ещё встречается в файлах выше — исправьте вручную"
  fi

  run rm -f /var/lib/samba/private/secrets.tdb /var/lib/samba/secrets.tdb \
            /var/lib/samba/winbindd_*.tdb /var/cache/samba/*.tdb /etc/krb5.keytab
  [[ -f /etc/krb5.conf ]] && run mv /etc/krb5.conf /etc/krb5.conf.ad-bak
  # Если на машине нет нужных общих папок Samba:
  [[ -f /etc/samba/smb.conf ]] && run mv /etc/samba/smb.conf /etc/samba/smb.conf.ad-bak

  # Проверка: старые UID больше не должны разрешаться
  olduid=""
  [[ -s "$MAP_FILE" ]] && read -r _ olduid _ < "$MAP_FILE"
  if [[ "$DRY_RUN" != 1 && -n "$olduid" ]] && getent passwd "$olduid" >/dev/null; then
    die "UID $olduid всё ещё разрешается — проверьте nsswitch.conf"
  fi
  log "Машина выведена из AD"
}

# ---------------------------------------------------------------------------
# Этап 3. Репозитории, DNS, ввод в ALD PRO
# ---------------------------------------------------------------------------
phase_join() {
  [[ -f "$STATE_DIR/leave.done" || "$DRY_RUN" == 1 ]] || die "сначала выполните этап leave"
  log "== Этап join =="
  local ver; ver=$(check_astra_version)
  log "Astra Linux $ver"

  backup_apt
  write_apt_sources "$ver"
  write_resolv "$ver"
  check_dns

  if [[ "$CHRONY_TO_DC" == 1 && -f /etc/chrony/chrony.conf ]]; then
    if ! grep -qE "^server[[:space:]]+${ALD_DC}" /etc/chrony/chrony.conf; then
      run sed -i -E 's/^(pool|server)[[:space:]]/#&/' /etc/chrony/chrony.conf
      [[ "$DRY_RUN" == 1 ]] || echo "server ${ALD_DC} iburst" >> /etc/chrony/chrony.conf
      run systemctl restart chrony
      sleep 3; run chronyc makestep || true
    fi
  fi
  command -v chronyc >/dev/null && chronyc tracking 2>/dev/null | grep -E 'Reference ID|System time' || true

  run apt-get update
  local upd="$SYSTEM_UPDATE"
  local cur; cur=$(detect_astra_version || true)
  if [[ ( "$ver" == 1.8.3 || ( -n "$cur" && "$cur" != "$ver" ) ) && ( "$upd" == none || -z "$upd" ) ]]; then
    upd=dist-upgrade
    local note=""
    [[ "$ver" == 1.8.3 ]] && note=" (для 1.8.3 клиенту ALD PRO 3.1 нужна база 1.8.5)"
    log "Astra ${cur:-$ver} -> ${ver}: обновление системы до версии репозиториев (dist-upgrade)${note}"
  fi
  case "$upd" in
    dist-upgrade) run env DEBIAN_FRONTEND=noninteractive apt-get \
      -o Dpkg::Options::='--force-confdef' \
      -o Dpkg::Options::='--force-confold' \
      dist-upgrade -y ;;
    astra-update) run astra-update -A -r -T ;;
    none|"")      ;;
    *) die "SYSTEM_UPDATE: ожидается none, dist-upgrade или astra-update" ;;
  esac
  run env DEBIAN_FRONTEND=noninteractive apt-get install -yq aldpro-client freeipa-client
  [[ "$DRY_RUN" == 1 ]] || command -v ipa-client-install >/dev/null \
    || die "не установился freeipa-client (нет ipa-client-install): проверьте репозитории и версии пакетов (apt-get -s install freeipa-client)"

  local installer=/opt/rbta/aldpro/client/bin/aldpro-client-installer
  [[ "$DRY_RUN" == 1 || -x "$installer" ]] || die "после установки aldpro-client нет $installer"
  ask_pass ALD_PASS "Пароль ${ALD_ADMIN}@${ALD_DOMAIN}"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "DRY: aldpro-client-installer -i -f -c $ALD_DOMAIN -d $HOST_SHORT -u $ALD_ADMIN -p *****"
  else
    log "RUN: aldpro-client-installer -i -f -c $ALD_DOMAIN -d $HOST_SHORT -u $ALD_ADMIN -p *****"
    "$installer" -i -f -c "$ALD_DOMAIN" -d "$HOST_SHORT" -u "$ALD_ADMIN" -p "$ALD_PASS"
  fi
  unset ALD_PASS

  [[ "$INSTALL_GETAUTO" == 1 ]] && install_getauto
  log "Готово. Перезагрузите машину и выполните этап profiles"
}

# ---------------------------------------------------------------------------
# Этап 4. После перезагрузки: перенос профилей и смена владельца
# ---------------------------------------------------------------------------
phase_profiles() {
  [[ -f "$STATE_DIR/join.done" || "$DRY_RUN" == 1 ]] || die "сначала выполните этап join"
  log "== Этап profiles =="
  if [[ "$DRY_RUN" != 1 ]]; then
    # в ALD PRO имена могут быть полными (user@домен), поэтому пробуем оба варианта
    { getent passwd "$ALD_ADMIN" || getent passwd "${ALD_ADMIN}@${ALD_DOMAIN}"; } >/dev/null \
      || die "пользователи ALD PRO не разрешаются (getent passwd ${ALD_ADMIN}@${ALD_DOMAIN}) — проверьте ввод в домен"
  fi

  [[ -s "$MAP_FILE" ]] || { log "Карта пользователей пуста — переносить нечего"; return; }

  local ok_n=0
  while IFS=$'\t' read -r login olduid oldgid oldhome; do
    target="$login"
    if [[ -s "$LOGIN_MAP_FILE" ]]; then
      mapped=$(awk -F'\t' -v l="$login" '$1==l {print $2; exit}' "$LOGIN_MAP_FILE")
      [[ -n "$mapped" ]] && { target="$mapped"; log "$login: в ALD PRO логин $target (login_map.tsv)"; }
    fi
    entry=$(getent passwd "$target" || getent passwd "${target}@${ALD_DOMAIN}") \
      || { log "$login (ALD: $target) не найден в ALD PRO — пропуск"; continue; }
    IFS=: read -r _ _ newuid newgid _ newhome _ <<< "$entry"
    log "$login: UID $olduid -> $newuid, GID $oldgid -> $newgid, $oldhome -> $newhome"

    # Защита: не менять владельца, если новые данные выглядят неправильно
    if ! [[ "$newuid" =~ ^[0-9]+$ && "$newgid" =~ ^[0-9]+$ ]] || (( newuid < 1000 )); then
      log "  некорректные UID/GID ($newuid:$newgid) — пользователь пропущен"; continue
    fi
    if [[ "$newhome" != /?* || "$newhome" == /home || "$newhome" == /home/ ]]; then
      log "  некорректный домашний каталог '$newhome' — пользователь пропущен"; continue
    fi
    [[ -d "$oldhome" ]] || { log "  старого профиля $oldhome нет — пользователь пропущен"; continue; }

    if [[ -L "$oldhome" ]]; then
      log "  $oldhome уже симлинк — копирование пропущено"
    elif [[ "$oldhome" != "$newhome" ]]; then
      # Копия требует места; оригинал не удаляется никогда
      need=$(du -sk "$oldhome" 2>/dev/null | cut -f1)
      avail=$(df -Pk "$(dirname "$newhome")" 2>/dev/null | awk 'NR==2{print $4}')
      if (( ${need:-0} + ${need:-0} / 10 > ${avail:-0} )); then
        log "  мало места для копии профиля (нужно ~${need:-?} КБ, свободно ${avail:-?} КБ) — пользователь пропущен"; continue
      fi
      [[ -e "$newhome" ]] && log "  $newhome уже существует — копирую поверх"
      run mkdir -p "$newhome"
      # -A ACL, -X xattr (в т.ч. мандатные метки Astra SE)
      run rsync -aHAX "$oldhome"/ "$newhome"/
    fi

    # Все файлы со старым UID (корень и /home, если это отдельный раздел)
    run find / /home -xdev \( -path /proc -o -path /sys -o -path /run \) -prune \
        -o -uid "$olduid" -exec chown -h "${newuid}:${newgid}" {} +
    run chmod 700 "$newhome"
    if [[ "$OLD_HOME_SYMLINK" == 1 && "$oldhome" != "$newhome" && -d "$oldhome" && ! -L "$oldhome" && -d "$newhome" ]]; then
      if [[ -e "${oldhome}.pre-ald" ]]; then
        log "  ${oldhome}.pre-ald уже существует — симлинк не создан"
      else
        # переименование в том же каталоге: данные не копируются и не удаляются
        run mv "$oldhome" "${oldhome}.pre-ald"
        run ln -s "$newhome" "$oldhome" || run mv "${oldhome}.pre-ald" "$oldhome"
        log "  $oldhome теперь симлинк на $newhome (оригинал: ${oldhome}.pre-ald)"
      fi
    fi
    ok_n=$((ok_n+1))
  done < "$MAP_FILE"

  local total; total=$(wc -l < "$MAP_FILE")
  log "Перенесено профилей: $ok_n из $total."
  (( ok_n < total )) && log "ВНИМАНИЕ: часть пользователей пропущена (строки 'пропуск'/'пропущен' выше). Их профили не тронуты."
  log "Старые каталоги не удаляются: удалите их сами после проверки входа пользователей."
}

phase_upgrade() {   # только обновление ОС до TARGET_VERSION: домен, DNS и профили не трогаются
  log "== Этап upgrade =="
  run mkdir -p "$STATE_DIR"
  [[ -n "$TARGET_VERSION" ]] || die "upgrade: задайте TARGET_VERSION (например 1.7.11 или 1.8.5)"
  local cur ver upd="$SYSTEM_UPDATE"
  cur=$(detect_astra_version) || die "не удалось определить версию Astra"
  ver=$(check_astra_version)
  if [[ "$ver" == "$cur" ]]; then
    log "Astra $cur: версия уже не ниже $TARGET_VERSION — обновление не требуется"
    return 0
  fi
  log "Astra $cur -> $ver"
  backup_apt
  write_file /etc/apt/sources.list "$(repo_lines "$ver")"
  run apt-get update
  [[ "$upd" == none || -z "$upd" ]] && upd=dist-upgrade
  case "$upd" in
    dist-upgrade) run env DEBIAN_FRONTEND=noninteractive apt-get \
      -o Dpkg::Options::='--force-confdef' \
      -o Dpkg::Options::='--force-confold' \
      dist-upgrade -y ;;
    astra-update) run astra-update -A -r -T ;;
    *) die "SYSTEM_UPDATE: ожидается dist-upgrade или astra-update" ;;
  esac
  log "Готово. Перезагрузите машину; версию проверьте командой: cat /etc/astra/build_version"
}

case "${1:-}" in
  pre)      phase_pre;      mark_done pre ;;
  leave)    phase_leave;    mark_done leave ;;
  join)     phase_join;     mark_done join ;;
  profiles) phase_profiles; mark_done profiles ;;
  upgrade)  phase_upgrade;  mark_done upgrade ;;
  *) echo "Использование: $0 {pre|leave|join|profiles|upgrade}   (DRY_RUN=1 — пробный прогон)"; exit 1 ;;
esac
