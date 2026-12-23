#!/bin/ash
# OpenWrt / Podkop 0.7.24, URL mode. Optional peer: podkop-watchdog.sh.
# Install as /root/podkop-failover.sh. The list is private and is never sourced.
umask 077
SELF=/root/podkop-failover.sh
LIST=/root/.podkop-failover
STATE=/var/run/podkop-failover
LIB=/usr/lib/podkop
JOB="* * * * * /bin/ash $SELF tick >/dev/null 2>&1"
LIMIT=3
COOLDOWN=300
# LuCI 0.7.24: runSectionsCheck -> getClashApiProxyLatency(tag, 5000).
TEST_URL=https://www.gstatic.com/generate_204
MODE=${1:-help}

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

say() {
    printf '%s\n' "$*"
    [ "$MODE" != tick ] || logger -t podkop-failover "$*"
}
die() { say "$*" >&2; exit 1; }
get() { uci -q get "podkop.$1"; }
clean_uci() {
    local delta
    delta=$(uci -q changes podkop) && [ -z "$delta" ]
}
check_section() {
    case "$SEC" in ''|*[!a-zA-Z0-9_]*) die 'Некорректное имя секции.';; esac
    [ "$(get "$SEC")" = section ] && [ "$(get "$SEC.connection_type")" = proxy ] &&
        [ "$(get "$SEC.proxy_config_type")" = url ] ||
        die "Секция $SEC должна быть в режиме Proxy → URL подключения."
    KEY="$SEC.proxy_string"
    TAG="$SEC-out"
    CURRENT=$(get "$KEY") || die 'В Podkop нет текущего URL.'
    valid_url "$CURRENT" || die 'Проверьте URL в Podkop, включая обратные слеши.'
    CFG=$(get settings.config_path) || CFG=/etc/sing-box/config.json
    UDP=$(get "$SEC.enable_udp_over_tcp") || UDP=0
}
valid_url() {
    # UCI batch uses single quotes. Encode literal apostrophes as %27.
    case "$1" in
        *"'"*|*'\'*|*[[:cntrl:]]*) return 1;;
        vless://?*|trojan://?*|ss://?*|hy2://?*|hysteria2://?*|socks4://?*|socks4a://?*|socks5://?*) return 0;;
        *) return 1;;
    esac
}
setup_list() {
    SEC=${1:-main}
    check_section
    clean_uci || die 'Сначала сохраните либо отмените правки Podkop.'
    printf '%s\n%s\n' "$SEC" "$CURRENT" >"$W/list" || die 'Ошибка записи.'
    say "Секция $SEC. Текущий URL уже записан под №1. Вводите запасные по одному."
    say 'Пустая строка завершает ввод. При повторной настройке список заменяется.'
    local line n=1 cr
    cr=$(printf '\r')
    while :; do
        if [ -t 0 ]; then
            printf 'URL №%s (ввод скрыт) > ' "$((n+1))"
            # BusyBox ash supports silent input.
            # shellcheck disable=SC3045
            IFS= read -rs line || { printf '\n'; die 'Ввод прерван.'; }
            printf '\n'
        else
            IFS= read -r line || [ -n "$line" ] || break
        fi
        line=${line%"$cr"}
        [ -n "$line" ] || break
        valid_url "$line" || die 'Проверьте схему URL. Обратные слеши и апострофы не допускаются.'
        printf '%s\n' "$line" >>"$W/list" || die 'Ошибка записи.'
        n=$((n+1))
    done
    awk 'NR==1 || !seen[$0]++' "$W/list" >"$W/uniq" || die 'Ошибка обработки.'
    n=$(awk 'END{print NR-1}' "$W/uniq")
    [ "$n" -ge 2 ] || die 'Нужна хотя бы одна отличающаяся запасная ссылка.'
    cp "$W/uniq" "$LIST.new" && chmod 600 "$LIST.new" && mv -f "$LIST.new" "$LIST" ||
        die 'Не удалось сохранить список.'
    rm -f "$STATE.count"
    say "Сохранено подключений: $n. Запустите sh $SELF probe"
}
item() { sed -n "$(($1+1))p" "$LIST"; }
load_list() {
    [ -s "$LIST" ] || die 'Сначала выполните setup.'
    SEC=$(sed -n '1p' "$LIST")
    check_section
    COUNT=$(awk 'END{print NR-1}' "$LIST")
    [ "$COUNT" -ge 2 ] || die 'Нет запасных ссылок.'
    IDX=0
    local i=1
    while [ "$i" -le "$COUNT" ]; do
        if [ "$(item "$i")" = "$CURRENT" ]; then IDX=$i; break; fi
        i=$((i+1))
    done
    [ "$IDX" -gt 0 ] || die 'URL изменён вручную. Автосмена пропущена. Повторите setup.'
}

# Use the same CLI as LuCI. No jq regex engine, controller discovery or auth file.
# 0 = success, 1 = confirmed delay failure, 2 = no usable measurement.
health() {
    local result
    WHY=
    /usr/bin/podkop clash_api get_proxy_latency "$TAG" 5000 >"$W/reply" 2>/dev/null
    if [ ! -s "$W/reply" ]; then
        WHY="Podkop не вернул ответ для $TAG. Проверьте podkop get_sing_box_status."
        return 2
    fi
    result=$(jq -sr '
        if length != 1 or (.[0]|type) != "object" then "invalid"
        else .[0] |
          if (.delay|type) == "number" and .delay > 0 and (.message|not) then "ok"
          elif .message == "Timeout" or .message == "Request timeout" or
               .message == "An error occurred in the delay test" then "failed"
          elif .message == "Unauthorized" then "auth"
          elif .message == "Not Found" or .message == "Not found" then "missing"
          else "unknown" end
        end' "$W/reply" 2>/dev/null) || result=invalid
    case "$result" in
        ok) return 0;;
        failed) return 1;;
        auth) WHY="Clash API отклонил авторизацию Podkop.";;
        missing) WHY="Clash API не нашёл $TAG. Проверьте имя секции.";;
        invalid) WHY="Не удалось разобрать ответ Podkop через jq.";;
        *) WHY="Неизвестный ответ. Проверьте podkop clash_api get_proxy_latency $TAG 5000.";;
    esac
    return 2
}
dns_note() {
    # Main DNS is a separate LuCI test, never a reason to rotate by itself.
    if /usr/bin/podkop check_dns_available 2>/dev/null |
       jq -e '.dns_status == 0' >/dev/null 2>&1; then
        say 'Не прошла и проверка основного DNS. Это может влиять на все URL с доменами.'
    fi
}
report() {
    health
    case $? in
        0) say "Outbounds → $SEC → $(jq -r '.delay' "$W/reply") мс (№$IDX).";;
        1) say "Outbounds → $SEC → Не отвечает (№$IDX)."; dns_note;;
        *) say "$WHY"; return 2;;
    esac
}

# Parse each candidate with the same code as Podkop. No listeners, rulesets,
# fake IP, cache or API in the temporary sing-box client.
render() (
    . "$LIB/constants.sh"
    . "$LIB/sing_box_config_facade.sh"
    log() { :; }
    sing_box_cf_add_proxy_outbound '{"outbounds":[]}' "$SEC" "$1" "$UDP"
)
prepare() {
    valid_url "$1" || return 1
    render "$1" >"$W/out.json" 2>/dev/null || return 1
    jq -e --slurpfile o "$W/out.json" --arg t "$TAG" '
      select($o[0].outbounds[0].tag == $t) |
      {log:{disabled:true}, outbounds:$o[0].outbounds,
       dns:(.dns | del(.rules) |
            .servers |= map(select(.tag=="bootstrap-dns-server" or .tag=="dns-server"))),
       route:(.route | del(.rules,.rule_set) | .final=$t)}
    ' "$CFG" >"$W/probe.json" 2>/dev/null &&
        sing-box -c "$W/probe.json" check >/dev/null 2>&1
}
fetch() {
    local n=0 rc
    sing-box -c "$W/probe.json" tools fetch -o "$TAG" "$1" </dev/null >/dev/null 2>&1 8>&- 9>&- &
    CHILD=$!
    while kill -0 "$CHILD" 2>/dev/null; do
        if [ "$n" -ge 10 ]; then
            kill -KILL "$CHILD" 2>/dev/null
            wait "$CHILD" 2>/dev/null
            CHILD=
            return 1
        fi
        sleep 1
        n=$((n+1))
    done
    wait "$CHILD" 2>/dev/null
    rc=$?
    CHILD=
    return "$rc"
}
candidate() {
    prepare "$1" || return 2
    fetch "$TEST_URL"
}
probe() {
    local i=1 good=0 mark result live=0
    report || live=$?
    [ -r "$CFG" ] || die 'Не найден файл конфигурации sing-box. Проверьте podkop.settings.config_path.'
    say 'Предварительные проверки в отдельном клиенте sing-box. Итоговое решение принимает Outbounds в Podkop.'
    while [ "$i" -le "$COUNT" ]; do
        mark=
        [ "$i" != "$IDX" ] || mark=' (текущий)'
        candidate "$(item "$i")"
        case $? in
            0) result='доступен'; [ "$i" = "$IDX" ] || good=1;;
            1) result='нет ответа через прокси';;
            *) result='ошибка разбора или проверки конфигурации';;
        esac
        say "№$i$mark — $result"
        i=$((i+1))
    done
    [ "$live" = 0 ] || die 'Outbounds не удалось проверить. Автосмену пока не включайте.'
    [ "$good" = 1 ] || die 'Рабочий запасной URL не найден. Настройки Podkop не менялись.'
}

# Keep our staging area separate from the default UCI delta directory.
# Pass credentials on stdin, not on the command line.
write_url() {
    local old="$1" new="$2"
    valid_url "$new" && clean_uci && [ "$(get "$KEY")" = "$old" ] &&
        [ "$(get "$SEC.connection_type")" = proxy ] &&
        [ "$(get "$SEC.proxy_config_type")" = url ] || return 1
    printf "set podkop.%s='%s'\n" "$KEY" "$new" |
        uci -q -t "$W/uci" batch || return 1
    [ "$(uci -q -t "$W/uci" get "podkop.$KEY")" = "$new" ] &&
        clean_uci && [ "$(get "$KEY")" = "$old" ] &&
        uci -q -t "$W/uci" commit podkop && [ "$(get "$KEY")" = "$new" ]
}
reload_podkop() {
    # A service or a daemon it starts must never inherit either lock.
    /etc/init.d/podkop reload </dev/null >/dev/null 2>&1 8>&- 9>&-
}
rollback() {
    PENDING=
    if [ "$(get "$KEY")" = "$CURRENT" ]; then return 0; fi
    if write_url "$NEW" "$CURRENT" && reload_podkop; then
        say "Секция $SEC. Возвращён прежний URL №$IDX. Проверьте диагностику Podkop."
    else
        say "ВНИМАНИЕ. Возврат №$IDX не подтверждён. Проверьте изменения UCI и Podkop."
        return 1
    fi
}
cleanup() {
    trap '' INT TERM HUP
    [ -z "$CHILD" ] || kill -KILL "$CHILD" 2>/dev/null
    [ -z "$PENDING" ] || rollback
    if [ -n "$CHANGING" ]; then
        mark_change || say 'Не удалось сохранить время применения настроек.'
    fi
    rm -f "$W/auth" "$W/reply" "$W/out.json" "$W/probe.json" "$W/list" "$W/uniq" \
        "$W/cron" "$W/next" "$W/uci/podkop" "$W/original.json"
    rmdir "$W/uci" "$W" 2>/dev/null
}
loaded() {
    jq -e --slurpfile o "$1" 'any(.outbounds[]; . == $o[0].outbounds[0])' \
        "$CFG" >/dev/null 2>&1
}
switch_to() {
    local attempt=0 failed=0
    jq -e --arg t "$TAG" '{outbounds:[.outbounds[]|select(.tag==$t)]} |
        select(.outbounds|length==1)' "$CFG" >"$W/original.json" 2>/dev/null ||
        die 'Не удалось прочитать текущую конфигурацию sing-box.'
    mark_change || die 'Не удалось записать начало переключения.'
    CHANGING=1
    PENDING=1
    write_url "$CURRENT" "$NEW" || die 'Сохранение прервано. Проверьте UCI.'
    reload_podkop || die 'Не удалось применить URL.'
    while [ "$attempt" -lt 6 ]; do
        sleep 3
        attempt=$((attempt+1))
        [ "$(get "$KEY")" = "$NEW" ] || die 'Во время переключения URL был изменён.'
        # A stale config or a failed reload must not pass as a healthy replacement.
        loaded "$W/out.json" || continue
        health
        case $? in
            0) PENDING=
               rm -f "$STATE.count"
               say "Outbounds → $SEC отвечает. Переключение №$IDX → №$NEXT подтверждено."
               return 0;;
            1) failed=$((failed+1)); [ "$failed" -lt 3 ] || break;;
        esac
    done
    [ "$failed" -ge 3 ] || die "№$NEXT не удалось проверить после применения."
    say "№$NEXT работает отдельно, но Outbounds → $SEC не отвечает. Откатываю."
    rollback || exit 1
    # Only continue to the next URL if the original section is back and still down.
    attempt=0
    while [ "$attempt" -lt 6 ]; do
        sleep 3
        attempt=$((attempt+1))
        [ "$(get "$KEY")" = "$CURRENT" ] || die 'URL изменён вручную. Перебор остановлен.'
        loaded "$W/original.json" || continue
        health
        case $? in
            0) rm -f "$STATE.count"; say "№$IDX снова отвечает."; return 0;;
            1) return 1;;
        esac
    done
    die 'Не удалось проверить Podkop после отката. Перебор остановлен.'
}
save_state() {
    printf '%s %s %s %s %s\n' "$IDX" "$1" "$2" "$3" "$(last_change)" >"$STATE.count" || die 'Ошибка записи счётчика.'
}
tick() {
    local now previous misses until_ts cursor step rc generation stamp
    stamp=$(last_change)
    settling && return 0
    now=$(date +%s)
    if [ -f "$STATE.count" ]; then
        read -r previous misses until_ts cursor generation <"$STATE.count"
    fi
    if [ "$previous" != "$IDX" ] || [ -z "$cursor" ]; then misses=0; until_ts=0; cursor=$IDX; fi
    # A restart or switch invalidates old failure samples, not the retry timer.
    [ "$generation" = "$stamp" ] || misses=0
    clean_uci || { rm -f "$STATE.count"; die 'Есть несохранённые изменения UCI. Пропуск.'; }
    health
    rc=$?
    case "$rc" in
        0) rm -f "$STATE.count"; return 0;;
        2) rm -f "$STATE.count"; die "$WHY URL не менялся.";;
    esac
    [ "$now" -ge "$until_ts" ] || return 0
    if ! local_ready || settling || [ "$stamp" != "$(last_change)" ]; then
        rm -f "$STATE.count"
        say 'Проверка локального DNS или sing-box не прошла либо Podkop восстанавливается. URL сохранён.'
        return 0
    fi
    misses=$((misses+1))
    say "Outbounds → $SEC → Не отвечает (№$IDX). Проверка $misses из $LIMIT."
    if [ "$misses" -lt "$LIMIT" ]; then save_state "$misses" 0 "$cursor"; return 0; fi

    # A slow candidate must not prevent a watchdog restart.
    save_state 0 "$((now+COOLDOWN))" "$IDX"
    dns_note
    step=1
    while [ "$step" -le "$COUNT" ]; do
        NEXT=$(((cursor-1+step)%COUNT+1))
        step=$((step+1))
        [ "$NEXT" != "$IDX" ] || continue
        NEW=$(item "$NEXT")
        if candidate "$NEW"; then
            # Keep the lock across reload, validation and any rollback.
            if [ -z "$CHANGING" ]; then
                if ! lock_action || [ "$stamp" != "$(last_change)" ]; then
                    rm -f "$STATE.count"
                    return 0
                fi
            fi
            # Recheck before writing in case the original endpoint has recovered.
            health
            case $? in
                0) rm -f "$STATE.count"; say "№$IDX снова доступен. Оставляю его."; return 0;;
                1) # Keep the cursor if this pass is interrupted.
                   local_ready || { say 'Локальная проверка не прошла. Смена отменена.'; return 0; }
                   save_state 0 "$(($(date +%s)+COOLDOWN))" "$NEXT"
                   if switch_to; then return 0; fi
                   continue;;
                *) die 'Нет связи с локальным API. Смена отменена.';;
            esac
        fi
        say "№$NEXT не прошёл предварительную проверку."
    done
    save_state 0 "$(($(date +%s)+COOLDOWN))" "$IDX"
    say 'Ни один запасной URL не прошёл проверку. Сохраняю текущий.'
}

schedule() {
    if ! crontab -l >"$W/cron" 2>/dev/null; then
        [ ! -e /etc/crontabs/root ] || die 'Не удалось прочитать crontab.'
        : >"$W/cron"
    fi
    awk -v line="$JOB" '$0!=line' "$W/cron" >"$W/next" || die 'Ошибка чтения crontab.'
    if [ "$1" = enable ]; then
        [ -f "$SELF" ] || die "Сохраните скрипт как $SELF"
        pidof crond >/dev/null || die 'Cron не запущен. Выполните /etc/init.d/cron start'
        printf '%s\n' "$JOB" >>"$W/next" || die 'Не удалось добавить задачу.'
    fi
    crontab - <"$W/next" || die 'Не удалось обновить crontab.'
    rm -f "$STATE.count"
    if [ "$1" = enable ]; then
        say "Автосмена включена для $SEC. Проверка раз в минуту."
    else
        say 'Автосмена отключена. Текущий URL сохранён.'
    fi
}

case "$MODE" in
    setup|probe|enable|disable|tick|status) ;;
    *) say "sh $SELF setup [main] | probe | enable | disable | status"; exit 0;;
esac
command -v flock >/dev/null || die 'Не найден flock. Автосмена отключена до установки flock.'
exec 9>"$STATE.lock" || die 'Нет доступа к /var/run.'
flock -n 9 || { [ "$MODE" = tick ] && exit 0; die 'Проверка уже идёт. Повторите позже.'; }
W=$(mktemp -d "$STATE.XXXXXX") || die 'Нет временной папки.'
PENDING=
CHILD=
CHANGING=
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
mkdir "$W/uci" || die 'Не удалось подготовить каталог UCI.'
if [ "$MODE" = disable ]; then schedule disable; exit 0; fi
for tool in jq curl uci sing-box nslookup pidof; do
    command -v "$tool" >/dev/null || die "Не найдена команда $tool."
done
[ -r "$LIB/sing_box_config_facade.sh" ] || die 'Не найдена библиотека Podkop.'
if [ "$MODE" = setup ]; then setup_list "$2"; exit 0; fi
load_list
case "$MODE" in
    probe) probe;;
    enable)
        clean_uci || die 'Проверьте несохранённые изменения UCI.'
        health
        [ "$?" != 2 ] || die "$WHY Автосмена не включена."
        schedule enable;;
    status)
        if crontab -l 2>/dev/null | grep -Fxq "$JOB"; then auto=включена; else auto=отключена; fi
        say "Автосмена $auto. Секция $SEC. Активен №$IDX из $COUNT."
        report;;
    tick) tick;;
esac
