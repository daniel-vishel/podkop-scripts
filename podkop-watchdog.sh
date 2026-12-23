#!/bin/ash
# OpenWrt. Standalone DNS/process watchdog; never changes the proxy URL.
umask 077
TAG=podkop-watchdog
STATE=/var/run/podkop-watchdog
MODE=${1:-tick}
LIMIT=2
COOLDOWN=300

# Both scripts carry this block. Only changes to Podkop need the same lock.
GUARD=/var/run/podkop-maintenance
GRACE=90
uptime_s() {
    local up rest
    read -r up rest </proc/uptime || return 1
    printf '%s\n' "${up%%.*}"
}
last_change() {
    local stamp
    if [ -s "$GUARD.last" ] && read -r stamp <"$GUARD.last"; then
        case "$stamp" in ''|*[!0-9]*) ;; *) printf '%s\n' "$stamp"; return;; esac
    fi
    echo 0
}
settling() {
    local previous age
    previous=$(last_change)
    [ "$previous" -gt 0 ] || return 1
    age=$(( $(uptime_s) - previous ))
    [ "$age" -ge 0 ] && [ "$age" -lt "$GRACE" ]
}
lock_action() {
    exec 8>>"$GUARD.lock" || return 1
    flock -n 8 && ! settling
}
mark_change() {
    uptime_s >"$GUARD.next" && mv -f "$GUARD.next" "$GUARD.last"
}
local_ready() {
    pidof sing-box >/dev/null 2>&1 || return 1
    nslookup ya.ru 127.0.0.1 >/dev/null 2>&1 ||
        nslookup example.org 127.0.0.1 >/dev/null 2>&1
}
# End of the standalone coordination block.

log() { logger -t "$TAG" "$*"; }
die() { printf '%s\n' "$*" >&2; log "$*"; exit 1; }
wan_reachable() {
    ping -c 2 -W 3 77.88.8.8 >/dev/null 2>&1 ||
        ping -c 2 -W 3 1.1.1.1 >/dev/null 2>&1
}
reset_count() { rm -f "$STATE.count"; }
status() {
    if settling; then echo 'После изменения Podkop действует пауза.'; fi
    if wan_reachable; then echo 'Проверка IP прошла.'; else echo 'Оба IP не ответили на ping.'; fi
    if local_ready; then
        echo 'sing-box и DNS отвечают.'
    else
        echo 'Проверьте sing-box и локальный DNS.'
        return 1
    fi
}
tick() {
    local misses=0 generation stamp last=0 now rc
    stamp=$(last_change)
    if settling || ! wan_reachable || local_ready; then
        reset_count
        return 0
    fi
    if [ -s "$STATE.count" ]; then
        read -r misses generation <"$STATE.count"
        [ "$generation" = "$stamp" ] || misses=0
    fi
    case "$misses" in ''|*[!0-9]*) misses=0;; esac
    misses=$((misses+1))
    if [ "$misses" -lt "$LIMIT" ]; then
        printf '%s %s\n' "$misses" "$stamp" >"$STATE.count" || die 'Ошибка записи счётчика.'
        log "Нет sing-box или ответа DNS ($misses/$LIMIT). Жду следующую проверку."
        return 0
    fi
    if [ -s "$STATE.last" ]; then read -r last <"$STATE.last"; fi
    case "$last" in ''|*[!0-9]*) last=0;; esac
    now=$(uptime_s) || die 'Нет данных о времени работы роутера.'
    if [ "$last" -gt 0 ] && [ "$now" -ge "$last" ] && [ "$((now-last))" -lt "$COOLDOWN" ]; then
        return 0
    fi
    reset_count
    # Ignore a stale result if another action started during the checks.
    lock_action || return 0
    [ "$stamp" = "$(last_change)" ] || return 0
    wan_reachable && ! local_ready || return 0
    mark_change || die 'Не удалось сохранить время перезапуска.'
    uptime_s >"$STATE.last" || die 'Ошибка записи времени перезапуска.'
    log 'Две проверки не прошли. Перезапускаю Podkop.'
    /etc/init.d/podkop restart </dev/null >/dev/null 2>&1 8>&- 9>&-
    rc=$?
    mark_change || die 'Не удалось сохранить время завершения.'
    [ "$rc" = 0 ] || die "Перезапуск Podkop завершился с кодом $rc."
    log 'Команда перезапуска Podkop выполнена.'
}

case "$MODE" in
    tick|status) ;;
    *) echo 'sh /usr/bin/podkop-watchdog.sh [tick|status]'; exit 1;;
esac
for tool in flock ping nslookup pidof; do
    command -v "$tool" >/dev/null || die "Не найдена команда $tool."
done
exec 9>>"$STATE.lock" || die 'Нет доступа к /var/run.'
flock -n 9 || { [ "$MODE" = tick ] && exit 0; die 'Проверка уже идёт.'; }
case "$MODE" in
    status) status;;
    tick) tick;;
esac
