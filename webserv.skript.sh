#!/bin/bash
# Интерактивная настройка сервера. Bash >= 4.1 (включая CentOS 6).
# Все действия выполняются только из меню. Для проверки синтаксиса: bash -n webserv.skript.sh

# === Настройки скрипта ===
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# В legacy сохранены точные версии из старого меню CentOS, в branches перечислены ветки для выбора релиза.
legacy=(5.3.9 5.4.9 5.5.9 5.6.9 7.0.9 7.1.9 7.2.5)
branches=(5.3 5.4 5.5 5.6 7.0 7.1 7.2 7.3 7.4 8.0 8.1 8.2 8.3 8.4 8.5 8.6)
# Для ранних веток в Docker указана версия архива, из которого собирается PHP.
declare -A docker_legacy=([5.3]=5.3.29 [5.4]=5.4.45 [5.5]=5.5.38 [5.6]=5.6.40
                          [7.0]=7.0.33 [7.1]=7.1.33 [7.2]=7.2.34)
# В alt хранятся отдельные сборки PHP, в ngdir — конфигурации сайтов Nginx.
alt=/opt/alt.php
ngdir=/etc/nginx/conf.d

# === Управление терминалом и ввод данных ===
# Прерывает текущее действие с ошибкой. Обработчик finish проверит, какие файлы нужно восстановить.
fail() { printf 'Ошибка — %s\n' "$*" >&2; exit 1; }
# Код 125 возвращает пользователя в главное меню без сообщения об ошибке.
cancel() { echo 'Отменено.'; exit 125; }
# Проверяет, работает ли сейчас экранное меню.
screen_ready() { [[ $ui == tui ]]; }
# Считывает размер окна и при необходимости ждёт, пока в нём поместится форма.
ui_size() {
    local h w
    if read -r h w < <(stty size 2>/dev/null) && (( h && w )); then
        while screen_ready && (( h < 12 || w < 52 )); do
            printf '\033[r\033[0m\033[2J\033[HУвеличьте окно до 52×12' >&2
            sleep 0.3
            read -r h w < <(stty size 2>/dev/null) || exit 130
        done
        rows=$h cols=$w
    fi
}
# Восстанавливает режим ввода, курсор и содержимое терминала, видимое до запуска.
ui_close() {
    printf '\033[r\033[0m\033[?25h\033[?1049l' >&2
    stty "$tty_state" 2>/dev/null || :
}
# Подбирает доступную локаль UTF-8 для сеанса, если параметры из SSH не поддерживаются.
session_locale() {
    local glyph=─ available
    if (( ${#glyph} != 1 )) || [[ $(locale 2>&1 >/dev/null) ]]; then
        available=$(LC_ALL=C locale -a 2>/dev/null | awk 'tolower($0) ~ /^(c|ru_ru|en_us)\.utf-?8$/ {print; exit}')
        export LC_ALL=${available:-C}
    fi
}
# Включает экранное меню в подходящем терминале и назначает восстановление экрана при выходе.
ui_open() {
    local glyph=─
    [[ $ui != text && -t 0 && -t 1 && -t 2 && ${TERM:-dumb} != dumb ]] || return 0
    ui_size
    (( ${#glyph} == 1 && rows >= 12 && cols >= 52 )) || return 0
    # Значение должно остаться доступно ловушке EXIT после возврата из main.
    tty_state=$(stty -g) || return 0
    ui=tui
    trap ui_close EXIT
    trap 'exit 130' INT TERM HUP
    printf '\033[?1049h\033[0;37;44m\033[2J' >&2
}
# Закрепляет заголовок и подсказку, оставляя середину экрана для прокрутки журнала команд.
ui_work() {
    screen_ready || return 0
    local status=${1:-Выполнение} hint=${2:-Журнал команд} end
    ui_size
    end=$((rows-2))
    {
        printf '\033[r\033[0;37;44m'
        printf '\033[H\033[1;33;44m  %s\033[0;37;44m\033[K' "${section:0:cols-3}"
        printf '\033[2;1H\033[0;30;47m  %s\033[K' "${status:0:cols-3}"
        printf '\033[%d;1H\033[0;37;44m\033[2K\033[%d;1H  %s\033[K' "$((rows-1))" "$rows" "${hint:0:cols-3}"
        printf '\033[0m\033[3;%dr\033[%d;1H\033[?25h' "$end" "$end"
    } >&2
}
# Показывает итог операции и ждёт Enter или Esc, чтобы пользователь успел прочитать журнал.
ui_result() {
    local key
    ui_work "$1" 'Enter — вернуться в главное меню'
    while IFS= read -rsn1 key; do [[ -z $key || $key == $'\e' ]] && return 0; done
    exit 130
}
# Разбирает нажатие клавиши и переводит управляющие последовательности терминала в команды меню.
ui_key() {
    local seq= part
    IFS= read -rsn1 key || exit 130
    [[ $key == $'\e' ]] || return 0
    while IFS= read -rsn1 -t 0.15 part; do
        seq+=$part
        [[ $seq == '[' || $seq == O || $seq =~ ^\[[0-9]+$ ]] || break
    done
    case $seq in
        '') key=esc ;;
        '[A'|OA) key=up ;; '[B'|OB) key=down ;;
        '[C'|OC) key=right ;; '[D'|OD) key=left ;;
        '[H'|OH|'[1~') key=home ;; '[F'|OF|'[4~') key=end ;;
        '[5~') key=prev ;; '[6~') key=next ;; '[3~') key=del ;;
        '[Z') key=$'\t' ;; *) key=ignore ;;
    esac
}
# Переносит текст вопроса по ширине окна, по возможности сохраняя слова целиком.
wrap_text() {
    local text=$1 n
    while (( ${#text} > span )); do
        n=$span
        while (( n > 0 )) && [[ ${text:n:1} != ' ' ]]; do n=$((n-1)); done
        (( n )) || n=$span
        lines+=("${text:0:n}")
        text=${text:n}
        text=${text# }
    done
    if [[ $text ]]; then lines+=("$text"); fi
}
# Рисует форму, обрабатывает ввод и возвращает ответ через stdout. Пароль на экране заменяет звёздочками.
screen_form() (
    local kind=$1 prompt=$2 help=$3 input=$4 issue=$5 key cursor=${#4} button=0
    local width=$((cols-8)) span bar blank panel=$'\033[0;30;47m' focus=$'\033[1;33;44m'
    local lines=() i count offset=0 ok back display start=0 field row header legend selected
    (( width <= 76 )) || width=76
    local left=$(((cols-width-2)/2))
    span=$((width-4))
    printf -v blank '%*s' "$width" ''
    bar=${blank// /─}
    wrap_text "$prompt"
    header=${#lines[@]}
    wrap_text "$help"
    count=${#lines[@]}
    (( count <= rows-8 )) || count=$((rows-8))
    row=$((count+4))
    field=$((span-1))
    legend='Enter — принять   Tab — кнопки   Esc — отменить'
    if [[ $kind == confirm ]]; then
        button=1
        legend='← →  Да / Нет   Enter — выбор   Esc — отменить'
    fi
    stty -echo
    trap 'printf "\033[%d;1H\033[1J\033[2K" "$((row+3))" >&2; stty "$tty_state" 2>/dev/null || :' EXIT
    trap 'exit 130' INT TERM HUP
    printf '\033[r\033[0;37;44m\033[%d;1H\033[1J\033[2K' "$((row+3))" >&2
    while true; do
        ok=$focus back=$panel
        if (( button )); then ok=$panel back=$focus; fi
        {
            printf '\033[?25l\033[1;1H\033[0;37;44m  %s\033[K' "${section:0:cols-4}"
            printf '\033[2;%dH%s┌%s┐' "$left" "$panel" "$bar"
            for ((i=0;i<count;i++)); do
                selected=${lines[i+offset]}
                printf '\033[%d;%dH%s│  ' "$((i+3))" "$left" "$panel"
                if (( i+offset < header )); then printf '\033[0;34;47m'; fi
                printf '%s%s%s│' "$selected" "$panel" "${blank:${#selected}+2}"
            done
            printf '\033[%d;%dH│%s│' "$((row-1))" "$left" "$blank"
            if [[ $kind != confirm ]]; then
                (( cursor >= start )) || start=$cursor
                (( cursor <= start+field )) || start=$((cursor-field))
                display=${input:start:field}
                if [[ $kind == secret ]]; then display=${display//?/*}; fi
                printf '\033[%d;%dH\033[0;37;44m%s%s%s' "$((row-1))" "$((left+3))" \
                    "$display" "${blank:${#display}+4}" "$panel"
            fi
            printf '\033[%d;%dH│%s│\033[%d;%dH' "$row" "$left" "$blank" "$row" "$((left+width/2-12))"
            if [[ $kind == confirm ]]; then
                printf '%s<  Да  >%s       %s< Нет >' "$ok" "$panel" "$back"
            else
                printf '%s<  OK  >%s     %s< Отмена >' "$ok" "$panel" "$back"
            fi
            printf '\033[%d;%dH%s└%s┘' "$((row+1))" "$left" "$panel" "$bar"
            printf '\033[%d;1H\033[0;37;44m  %s\033[K' "$((row+2))" "${legend:0:cols-3}"
            if [[ $issue ]]; then
                printf '\033[%d;1H\033[1;33;44m  %s\033[K' "$((row+3))" "${issue:0:cols-3}"
            elif (( count < ${#lines[@]} )); then
                printf '\033[%d;1H  PgUp / PgDn — прокрутка описания\033[K' "$((row+3))"
            fi
            if [[ $kind != confirm && $button == 0 ]]; then
                printf '\033[%d;%dH\033[?25h' "$((row-1))" "$((left+3+cursor-start))"
            fi
        } >&2
        ui_key
        case $key in
            esc) exit 125 ;;
            '') if [[ $kind == confirm ]]; then
                    if (( button )); then printf n; else printf y; fi
                elif (( button )); then exit 125
                else printf '%s' "$input"; fi
                exit 0 ;;
            $'\t') button=$((1-button)); continue ;;
            prev) (( offset == 0 )) || offset=$((offset-1)); continue ;;
            next) (( offset+count >= ${#lines[@]} )) || offset=$((offset+1)); continue ;;
        esac
        if [[ $kind == confirm ]]; then
            case $key in
                left|up|y|Y|д|Д) button=0 ;;
                right|down|n|N|н|Н) button=1 ;;
            esac
            continue
        fi
        button=0
        case $key in
            home|$'\001') cursor=0 ;; end|$'\005') cursor=${#input} ;;
            left) (( cursor == 0 )) || cursor=$((cursor-1)) ;;
            right) (( cursor == ${#input} )) || cursor=$((cursor+1)) ;;
            $'\177'|$'\b')
                if (( cursor )); then
                    cursor=$((cursor-1))
                    input=${input:0:cursor}${input:cursor+1}
                fi ;;
            del) input=${input:0:cursor}${input:cursor+1} ;;
            $'\025') input= cursor=0 ;;
            [[:print:]]) input=${input:0:cursor}$key${input:cursor}; cursor=$((cursor+1)) ;;
        esac
    done
)
# Проверяет ответ по типу поля. Текст в issue объясняет, что нужно исправить.
check_input() {
    local part parts
    case $1 in
        account) [[ $reply =~ ^[a-zA-Z_][a-zA-Z0-9_-]{0,31}$ ]] || issue='Имя должно начинаться с буквы или _ и содержать до 32 знаков.' ;;
        domain)
            reply=${reply,,}
            [[ $reply == *.* && $reply != *. && $reply != *..* && ${#reply} -le 253 ]] || issue='Укажите полное имя домена, например example.org.'
            IFS=. read -ra parts <<< "$reply"
            for part in "${parts[@]}"; do
                [[ $part =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || issue='Проверьте имя. Допустимы латиница, цифры и дефис.'
            done ;;
        path)
            if [[ $reply =~ ^/[[:alnum:]_./\ -]+$ && $reply != *..* ]]; then
                reply=$(readlink -m -- "$reply")
                [[ $reply != / && $reply =~ ^/[[:alnum:]_./\ -]+$ ]] || issue='Укажите каталог ниже корня файловой системы.'
            else issue='Нужен абсолютный путь без .. и спецсимволов.'; fi ;;
        php_version) [[ $reply =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || issue='Укажите все три числа, например 8.5.2.' ;;
        size) [[ ! $reply || $reply =~ ^[1-9][0-9]{0,4}$ ]] || issue='Введите число от 1 до 99999 или оставьте поле пустым.' ;;
        db) [[ $reply =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]{0,63}$ ]] || issue='Проверьте имя базы. Допускается от 1 до 64 знаков.' ;;
        secret) [[ $reply ]] || issue='Пароль не может быть пустым.' ;;
        share) [[ $reply =~ ^[[:alnum:]_][[:alnum:]_.\ -]*$ && $reply != global ]] || issue='Недопустимое сетевое имя.' ;;
        workgroup) [[ ! $reply || $reply =~ ^[a-zA-Z0-9_-]{1,15}$ ]] || issue='Для рабочей группы допустимо до 15 знаков.' ;;
        endpoint) [[ $reply =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || issue='Введите IPv4 или DNS-имя сервера.' ;;
        client) [[ $reply =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && $reply != server && $reply != ca ]] || issue='Имя клиента недопустимо или зарезервировано.' ;;
        ftp) [[ $reply =~ ^[a-zA-Z0-9_-]+$ ]] && grep -q "^$reply:" "$users" || issue='Логин не найден.' ;;
    esac
}
# Запрашивает значение и записывает его в переменную вызывающей функции. В меню даёт исправить ошибку на месте.
ask() {
    local reply= issue= kind=${4:-text} help=${3:-} rc
    if screen_ready; then
        ui_size
        while true; do
            reply=$(screen_form "$kind" "$2" "$help" "$reply" "$issue") || {
                rc=$?
                ui_work
                exit "$rc"
            }
            issue=
            check_input "$kind"
            [[ $issue ]] || break
        done
        ui_work
    else
        if [[ $help ]]; then printf '%s\n' "$help" >&2; fi
        printf '%s ' "$2" >&2
        if [[ $kind == secret ]]; then IFS= read -rs reply || cancel; echo >&2
        else IFS= read -r reply || cancel; fi
        check_input "$kind"
        [[ ! $issue ]] || fail "$issue"
    fi
    printf -v "$1" '%s' "$reply"
}
# Возвращает код 0 для «Да» и 1 для «Нет». В экранном меню по умолчанию выбрано «Нет».
yesno() {
    local answer
    if screen_ready; then
        ask answer "$1" "$2" confirm
        [[ $answer == y ]] || return 1
        return 0
    fi
    while true; do
        ask answer "$1 [y/n]" "$2"
        case $answer in
            y|Y|д|Д) return 0 ;;
            n|N|н|Н) return 1 ;;
        esac
    done
}
# Дважды запрашивает скрытый пароль и повторяет ввод, пока значения не совпадут.
new_password() {
    local again
    while true; do
        ask secret "$1" "$2" secret
        ask again 'Повторите пароль' 'Введите тот же пароль для проверки. Символы скрыты.' secret
        [[ $secret != "$again" ]] || return 0
        set -- "$1" 'Пароли не совпали. Задайте пароль заново.'
    done
}

# === Навигация по меню ===
# Показывает прокручиваемый список и возвращает номер пункта. Ноль означает выход из списка.
screen_menu() (
    local back=$1 title=$2 rows=$3 cols=$4
    shift 4
    local items=("$@") count=$# pos=1 first=1 button=0 digits= key
    local width=$((cols-8)) height=$((rows-9)) i top left blank bar label color ok quit
    local item note split php_list= max=70
    local panel=$'\033[0;30;47m' focus=$'\033[1;33;44m' blue=$'\033[0;34;47m'
    if [[ $title == 'Версия PHP для сайта' || $title == 'Альтернативные версии PHP' ]]; then
        php_list=1
        for item in "${items[@]}"; do
            if (( ${#item}+12 > max )); then max=$((${#item}+12)); fi
        done
    fi
    (( width <= max )) || width=$max
    (( height <= count )) || height=$count
    split=$((width/2-5))
    top=$(((rows-height-7)/2+1))
    left=$(((cols-width-2)/2+1))
    printf -v blank '%*s' "$width" ''
    bar=${blank// /─}
    trap 'exit 130' INT TERM HUP
    printf '\033[r\033[?25l\033[0;37;44m\033[2J' >&2
    while true; do
        (( pos >= first )) || first=$pos
        (( pos < first+height )) || first=$((pos-height+1))
        ok=$focus quit=$panel
        if (( button )); then ok=$panel quit=$focus; fi
        {
            printf '\033[%d;%dH%s┌%s┐' "$top" "$left" "$panel" "$bar"
            label=${title:0:width-4}
            printf '\033[%d;%dH│  %s%s%s%s│' "$((top+1))" "$left" "$blue" "$label" "$panel" "${blank:${#label}+2}"
            printf '\033[%d;%dH├%s┤' "$((top+2))" "$left" "$bar"
            for ((i=first; i<first+height; i++)); do
                color=$panel
                (( pos != i )) || color=$focus
                item=${items[i-1]}
                label=${item%%|*}
                # На узком экране помещаем подсказку сразу после названия.
                if [[ $php_list && $label == 'PHP '* ]]; then
                    note=${item#*|}
                    if (( ${#note} > width-16 )); then
                        note=${note//FastCGI/CGI}
                        note=${note//PHP-FPM/FPM}
                        note=${note/Доступны · /Можно }
                        note=${note/из исходников/сборка}
                        note=${note//, /\/}
                    fi
                    if (( ${#note} > width-16 )); then
                        note=${note#Есть · }
                        note=${note// · / }
                    fi
                    label+="  $note"
                elif [[ $title == 'Выбор домена'* && ${#label} -gt $((width-7)) ]]; then
                    label="${label:0:width-24}…${label: -16}"
                elif [[ $title == 'Выбор домена'* && ( $width -lt 60 || ${#label} -ge $split ) ]]; then
                    label+="  ${item#*|}"
                elif [[ $width -lt 60 && $item == *'|'* && ( $label == 'PHP '* || $title == 'Установка PHP '* || $title == 'Режим PHP '* || $title == СУБД* ) ]]; then
                    note=${item#*|}
                    label=${label/' (сист.)'/}
                    label=${label/Модуль Apache/Apache}
                    note=${note/Собрано из исходников/Готовая сборка}
                    label+="  $note"
                elif [[ $item == *'|'* && $width -ge 60 && ${#label} -lt $split ]]; then
                    note=${item#*|}
                    label="$label${blank:0:split-${#label}}$note"
                fi
                label=${label:0:width-7}
                printf '\033[%d;%dH│ %s%2d  %s%s%s │' "$((top+3+i-first))" "$left" \
                    "$color" "$i" "$label" "${blank:${#label}+6}" "$panel"
            done
            printf '\033[%d;%dH├%s┤' "$((top+3+height))" "$left" "$bar"
            printf '\033[%d;%dH│%s│' "$((top+4+height))" "$left" "$blank"
            printf '\033[%d;%dH%s< Выбрать >' "$((top+4+height))" "$((left+width/2-13))" "$ok"
            printf '\033[%d;%dH%s< %s >%s' "$((top+4+height))" "$((left+width/2+3))" "$quit" "$back" "$panel"
            printf '\033[%d;%dH└%s┘' "$((top+5+height))" "$left" "$bar"
            printf '\033[%d;%dH\033[0;37;44m ↑↓  1–%d  Enter  Tab  Esc/0   %d/%d  ' "$((top+6+height))" "$left" "$count" "$pos" "$count"
        } >&2
        ui_key
        case $key in
            esc) key=q ;;
            up) key=k ;; down) key=j ;;
            right|left) key=$'\t' ;;
            home) pos=1 ;; end) pos=$count ;;
            prev) pos=$((pos>height ? pos-height : 1)) ;;
            next) pos=$((pos+height>count ? count : pos+height)) ;;
        esac
        case $key in
            '')
                if [[ $digits == invalid ]]; then printf '\a' >&2; digits=; continue; fi
                (( button == 0 )) || pos=0
                break ;;
            q|Q) pos=0; break ;;
            k) pos=$((pos==1 ? count : pos-1)) ;;
            j) pos=$((pos==count ? 1 : pos+1)) ;;
            $'\t') button=$((1-button)) ;;
            [0-9])
                [[ $digits != invalid ]] || digits=
                digits+=$key
                if [[ $digits == 0 ]]; then button=1; digits=; continue; fi
                if (( digits <= count )); then
                    pos=$digits button=0
                else
                    digits=invalid
                    printf '\a' >&2
                fi
                continue ;;
        esac
        [[ $key == $'\t' ]] || button=0
        digits=
    done
    printf '%s' "$pos"
)
# Выбирает экранный или текстовый интерфейс и сохраняет номер пункта в choice.
pick() {
    local back=$1 title=$2 label i
    shift 2
    if screen_ready; then
        ui_size
        choice=$(screen_menu "$back" "$title" "$rows" "$cols" "$@") || exit 130
        if (( choice )); then
            label=${!choice}
            section="$title  /  ${label%%|*}"
        fi
        printf '\033[0m\033[2J' >&2
        if (( choice )); then ui_work; fi
        return 0
    fi
    printf '\n\033[1;36m%s\033[0m\n' "$title" >&2
    i=0
    for label; do printf '%2d  %s\n' "$((++i))" "${label/|/ — }" >&2; done
    printf ' 0  %s\n' "$back" >&2
    while true; do
        ask choice 'Выбор>'
        [[ $choice =~ ^(0|[1-9][0-9]*)$ && ${#choice} -le ${#i} && $choice -le $i ]] && return 0
        echo 'Нет такого пункта' >&2
    done
}
# В подменю кнопка «Назад» отменяет всё текущее действие и возвращает в главное меню.
menu() {
    pick Назад "$@"
    [[ $choice != 0 ]] || cancel
}
# Запрашивает имя учётной записи или группы и проверяет допустимые символы.
name() { ask "$1" "$2" "$3" account; }
# Проверяет абсолютный путь и сохраняет его в переменной path.
directory() { ask path "$1" "$2" path; }

# === Дистрибутив, пакеты и службы ===
# Проверяет, доступна ли команда в текущем окружении.
has() { command -v "$1" >/dev/null 2>&1; }

# По дистрибутиву и версии задаёт имена пакетов, служб, групп и пути к конфигурациям.
platform() {
    os=$1 version=$2
    case "$os:$version" in
        centos:6|centos:7)
            family=rpm apache=httpd actl=httpd apdir=/etc/httpd/conf.d
            ports=/etc/httpd/conf/httpd.conf webuser=apache proxyuser=nginx
            smb=smb nmb=nmb ftpconf=/etc/proftpd.conf admins=wheel
            ;;
        debian:12|debian:13|ubuntu:24.04|ubuntu:26.04)
            family=deb apache=apache2 actl=apache2ctl apdir=/etc/apache2/sites-available
            ports=/etc/apache2/ports.conf webuser=www-data proxyuser=www-data
            smb=smbd nmb=nmbd ftpconf=/etc/proftpd/proftpd.conf admins=sudo
            ;;
        *) fail "Неподдерживаемая система ($os $version)" ;;
    esac
}
# Читает сведения об ОС. На старых CentOS при отсутствии os-release использует redhat-release.
detect() {
    local ID= VERSION_ID= release
    if [[ -r /etc/os-release ]]; then
        . /etc/os-release
    elif [[ -r /etc/redhat-release ]]; then
        release=$(< /etc/redhat-release)
        [[ $release =~ ^CentOS.*release[[:space:]]([67])\. ]] || fail "$release"
        ID=centos VERSION_ID=${BASH_REMATCH[1]}
    fi
    [[ $ID != centos ]] || VERSION_ID=${VERSION_ID%%.*}
    platform "$ID" "$VERSION_ID"
}
# Определяет, нужно ли использовать ветку Debian и Ubuntu с APT.
deb() { [[ $family == deb ]]; }
# Выделяет CentOS 6 с управлением службами через service и chkconfig.
el6() { [[ $os == centos && $version == 6 ]]; }
# Проверяет наличие конкретного пакета в локальной базе dpkg или RPM.
installed() {
    if deb; then
        [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == installed ]]
    else
        rpm -q "$1" >/dev/null 2>&1
    fi
}
# === Загрузка пакетов Debian и Ubuntu ===
# Подменю работают в дочерних оболочках. Время обновления и выбор загрузчика общие для всего сеанса.
apt_index() {
    local f key stamp=$apt_session/index
    key=$(for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.{list,sources}; do
        if [[ -f $f ]]; then sha256sum "$f"; fi
    done | sha256sum)
    if [[ $1 != force && -s $stamp && $(<"$stamp") == "$key" && $(find "$stamp" -mmin -30 -print) ]]; then
        return 0
    fi
    ui_work 'Обновление индексов APT'
    apt-get "${apt_net[@]}" -o APT::Update::Error-Mode=any update || fail 'Не удалось обновить индексы APT. Проверьте сообщения репозиториев выше.'
    echo "$key" > "$stamp"
}
# При отказе или отсутствии необходимых средств продолжаем обычную установку APT.
apt_downloader() {
    local flag=$apt_session/standard
    [[ ! -e $flag ]] || return 1
    if ! has runuser || ! id _apt >/dev/null 2>&1 ||
        apt-config dump | grep -Ei '^Acquire::(http|https)::(Proxy|Dl-Limit)' >/dev/null; then
        touch "$flag"
        return 1
    fi
    if ! has aria2c; then
        if ! yesno 'Включить ускоренную загрузку пакетов?' \
            'Да — APT установит aria2. Пакеты будут загружаться параллельно с проверкой SHA-256. Нет — использовать обычную загрузку APT до выхода из скрипта.'; then
            touch "$flag"
            return 1
        fi
        ui_work 'Установка загрузчика aria2 через APT'
        if ! DEBIAN_FRONTEND=noninteractive apt-get "${apt_net[@]}" install -y --no-remove --no-install-recommends aria2 || ! has aria2c; then
            echo 'Не удалось установить aria2. Продолжаю через APT.'
            touch "$flag"
            return 1
        fi
    fi
    return 0
}
# Зеркала добавляем только для известных публичных архивов. Источники APT на диске не меняем.
apt_mirrors() {
    local url=$1 path=${1#*://} suffix
    case $path in
        deb.debian.org/debian/pool/*|ftp.debian.org/debian/pool/*)
            mirrors=(https://deb.debian.org https://ftp.debian.org https://cdn-fastly.deb.debian.org) ;;
        security.debian.org/debian-security/pool/*|deb.debian.org/debian-security/pool/*)
            mirrors=(https://security.debian.org https://deb.debian.org) ;;
        archive.ubuntu.com/ubuntu/pool/*|??.archive.ubuntu.com/ubuntu/pool/*)
            mirrors=(https://archive.ubuntu.com https://mirrors.kernel.org) ;;
        security.ubuntu.com/ubuntu/pool/*|ports.ubuntu.com/ubuntu-ports/pool/*|packages.sury.org/php/pool/*|ppa.launchpadcontent.net/ondrej/php/ubuntu/pool/*)
            mirrors=("$url"); return 0 ;;
        *) return 1 ;;
    esac
    suffix=/${path#*/}
    mirrors=("${mirrors[@]/%/$suffix}")
}
# APT может принять файл из кеша по размеру. Сверяем SHA-256 копии, закрытой для записи пользователю _apt.
apt_cache_file() {
    local from=$1 name=$2 digest=$3 copy=$apt_session/check
    [[ -f $from && ! -L $from ]] || return 1
    if cp -P --reflink=auto "$from" "$copy" && [[ -f $copy && ! -L $copy ]] &&
        printf '%s  %s\n' "$digest" "$copy" | sha256sum -c --status; then
        mv -f "$copy" "$apt_session/archives/$name"
    else
        rm -f -- "$copy"
        return 1
    fi
}
# Только APT выбирает версии и зависимости. Неизвестные URL и слабые контрольные суммы оставляем APT.
apt_prefetch() {
    local cache=$apt_session/archives inbox=$apt_session/downloads plan=$tmp/plan list=$tmp/aria
    local uri file size hash rest mirrors=() opts=() count=0 bytes=0 rc=0 pass
    mkdir -p "$cache" || return 1
    if [[ ! -d $inbox ]]; then install -d -m 700 -o _apt "$inbox" || return 1; fi
    LC_ALL=C apt-get -o Dir::Cache::archives="$cache" -o Acquire::ForceHash=sha256 \
        --print-uris -y --no-remove install "$@" > "$plan" || return 1
    : > "$list" && : > "$tmp/hashes" || return 1
    while read -r uri file size hash rest; do
        [[ $uri == \'http*\' && $size =~ ^[0-9]+$ && $hash =~ ^SHA256:[a-fA-F0-9]{64}$ ]] || continue
        [[ $file =~ ^[a-z0-9][a-zA-Z0-9.+_%~-]*\.deb$ ]] || continue
        uri=${uri:1:-1}
        [[ $uri =~ ^https?://[a-zA-Z0-9./_+%~-]+$ && $uri != */../* ]] || continue
        apt_mirrors "$uri" || continue
        hash=${hash#*:}
        if apt_cache_file "/var/cache/apt/archives/$file" "$file" "$hash"; then continue; fi
        (IFS=$'\t'; printf '%s\n  out=%s\n  checksum=sha-256=%s\n' "${mirrors[*]}" "$file" "$hash") >> "$list" || return 1
        printf '%s %s\n' "$hash" "$file" >> "$tmp/hashes" || return 1
        bytes=$((bytes+size)) count=$((count+1))
    done < "$plan"
    (( count )) || return 0
    ui_work "Загрузка пакетов — $count шт., $(((bytes+1048575)/1048576)) МиБ" 'DL — скорость   ETA — осталось времени'
    printf 'aria2 — файлов в очереди %d. DL — скорость, ETA — оставшееся время.\n' "$count"
    # При обрыве всех соединений перепроверяем готовые файлы и докачиваем оставшиеся части.
    for pass in 1 2; do
        if [[ -s $inbox/servers ]]; then opts=(--server-stat-if="$inbox/servers"); fi
        rc=0
        runuser -u _apt -- aria2c --no-conf --no-netrc --follow-torrent=false --follow-metalink=false \
            -j4 -x4 -s4 -k1M --file-allocation=none --continue=true --auto-file-renaming=false --check-integrity=true \
            --uri-selector=adaptive --server-stat-of="$inbox/servers" "${opts[@]}" \
            --lowest-speed-limit=32K --max-tries=3 --retry-wait=1 --connect-timeout=6 --timeout=15 \
            --enable-color=false --show-console-readout=true --summary-interval=5 --console-log-level=warn \
            --download-result=hide --dir="$inbox" --input-file=- < "$list" || rc=$?
        case $rc in
            0) break ;;
            7|130|143) exit 130 ;;
            2|5|6|19|28|29) if (( pass == 1 )); then echo 'Повторная загрузка через новое соединение…'; fi ;;
            *) break ;;
        esac
    done
    while read -r hash file; do
        if apt_cache_file "$inbox/$file" "$file" "$hash"; then
            rm -f -- "$inbox/$file"
        else
            rc=1
        fi
    done < "$tmp/hashes"
    if (( rc )); then echo 'Недостающие или непроверенные пакеты повторно запросит APT.'; fi
}
# Окончательное разрешение зависимостей, загрузку пропущенных файлов и установку выполняет APT.
apt_install() {
    local opts=()
    apt_index
    if apt_downloader && apt_prefetch "$@"; then
        opts+=(-o Dir::Cache::archives="$apt_session/archives")
    fi
    ui_work 'Установка пакетов через APT'
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_net[@]}" "${opts[@]}" install -y --no-remove "$@"
}
# Устанавливает недостающие пакеты и затем проверяет каждый из них в локальной базе.
packages() {
    local pkg missing=()
    for pkg; do installed "$pkg" || missing+=("$pkg"); done
    (( ${#missing[@]} )) || return 0
    if deb; then
        apt_install "${missing[@]}"
    else
        yum -y install "${missing[@]}"
    fi
    for pkg in "${missing[@]}"; do installed "$pkg" || fail "Не установлен пакет $pkg"; done
}
# Подключает EPEL на CentOS. Для CentOS 6 использует архивный пакет репозитория.
epel() {
    if ! deb && ! installed epel-release; then
        if el6; then
            yum -y install "https://archives.fedoraproject.org/pub/archive/epel/6/$(uname -m)/epel-release-6-8.noarch.rpm"
        else
            packages epel-release
        fi
    fi
}
# Подключает Remi для PHP. На CentOS 6 формирует файл репозиториев для архивных веток.
remi() {
    epel
    if ! installed remi-release && [[ ! -s /etc/yum.repos.d/remi.repo ]]; then
        if el6; then
            local stream repo
            for stream in safe remi php54 php55 php56 php70 php71 php72 php73; do
                repo=remi-$stream
                [[ $stream != remi ]] || repo=remi
                cat >> "$tmp/remi.repo" <<EOF
[$repo]
name=Remi $stream EL6
baseurl=https://rpms.remirepo.net/enterprise/6/$stream/\$basearch/
enabled=$([[ $stream == safe ]] && echo 1 || echo 0)
gpgcheck=1
gpgkey=https://rpms.remirepo.net/RPM-GPG-KEY-remi

EOF
            done
            write_config /etc/yum.repos.d/remi.repo < "$tmp/remi.repo"
        else
            yum -y install "https://rpms.remirepo.net/enterprise/remi-release-$version.rpm"
        fi
    fi
}
# Выполняет команду управления службой через systemctl или средства CentOS 6.
service_do() {
    if el6; then
        if [[ $2 == enable ]]; then chkconfig "$1" on; else service "$1" "$2"; fi
    else
        systemctl "$2" "$1"
    fi
}
# Включает автозапуск службы и выполняет указанное действие, по умолчанию перезапуск.
activate() { service_do "$1" enable; service_do "$1" "${2:-restart}"; }

# === Изменение файлов и откат при ошибке ===
# Перед первым изменением запоминает путь и сохраняет копию исходного файла или ссылки.
remember() {
    local file=$1 i
    for i in "${saved[@]}"; do [[ $i != "$file" ]] || return 0; done
    [[ ! -d $file ]] || fail "Ожидался файл $file"
    if [[ -e $file || -L $file ]]; then cp -a -- "$file" "$tmp/${#saved[@]}"; fi
    saved+=("$file")
}
# Записывает данные из stdin с заданными правами. Отказывается заменять символическую ссылку.
write_config() {
    local file=$1
    remember "$file"
    [[ ! -L $file ]] || fail "Ссылка вместо файла $file"
    cat > "$tmp/new"
    install -m "${2:-644}" "$tmp/new" "$file"
}
# Сохраняет файл для отката перед удалением.
drop_config() {
    if [[ -f $1 || -L $1 ]]; then remember "$1"; rm -f -- "$1"; fi
}
# При ошибке восстанавливает отмеченные файлы в обратном порядке и перезапускает службы из списка restarted.
# Установка пакетов, изменения учётных записей и операции с базами данных этим механизмом не отменяются.
finish() {
    local rc=$? i f failed=0
    trap - EXIT
    set +e
    if (( rc && ${#saved[@]} )); then
        echo 'Возвращаю прежние конфиги.' >&2
        for ((i=${#saved[@]}-1; i>=0; i--)); do
            f=${saved[i]}
            rm -f -- "$f"
            if [[ -e $tmp/$i || -L $tmp/$i ]]; then cp -a -- "$tmp/$i" "$f" || failed=1; fi
        done
        for f in "${built_pools[@]}"; do sync_built_fpm "$f" || failed=1; done
        for f in "${restarted[@]}"; do service_do "$f" restart; done
    fi
    if (( failed )); then
        printf 'Не все конфиги восстановлены. Копии сохранены в %s\n' "$tmp" >&2
    else
        rm -rf -- "${tmp:?}"
    fi
    exit "$rc"
}
# Вносит службу в список для повторного перезапуска на случай отката.
restart_checked() {
    restarted+=("$1")
    activate "$1"
}

# === Apache и Nginx ===
# Согласует порт Apache с директивами виртуальных хостов. При работе за Nginx переводит их на 8080.
apache_port() {
    local file old
    old=$(awk '$1=="Listen" && ($2==80 || $2==8080) {print $2; exit}' "$ports")
    [[ $old ]] || fail "Проверьте Listen в $ports"
    if [[ $old != "$port" ]]; then
        yesno "Перевести Apache с порта $old на $port?" \
            "Изменятся Listen и виртуальные хосты скрипта. Apache будет перезапущен. При отказе настройка сайта прервётся." || cancel
        remember "$ports"
        sed -i -r "s/^([[:space:]]*Listen[[:space:]]+)$old([[:space:]]*)$/\1$port\2/;
            s/^#?(NameVirtualHost \*|ServerName www\.example\.com):$old$/\1:$port/" "$ports"
        for file in "$apdir"/*.conf; do
            [[ -f $file ]] || continue
            if grep -Eq '^[[:space:]]*DocumentRoot /var/www/[^/]+/site/' "$file"; then
                if [[ $port == 8080 ]]; then proxy_existing "$file"; fi
                remember "$file"
                sed -i "s|<VirtualHost \*:$old>|<VirtualHost *:$port>|" "$file"
            fi
        done
    fi
    if el6 && ! grep -q "^NameVirtualHost \*:$port" "$ports"; then
        remember "$ports"
        echo "NameVirtualHost *:$port" >> "$ports"
    fi
}
# Создаёт для прежнего сайта прокси на Apache, если у сайта ещё нет конфигурации Nginx.
proxy_existing() {
    local file=${1##*/} hosts
    [[ ! -e $ngdir/$file && ! -e $ngdir/${file%.conf}.PHP_FPM.conf ]] || return 0
    hosts=$(awk '$1=="ServerName" || $1=="ServerAlias" {for(i=2;i<=NF;i++) printf "%s ",$i}' "$1")
    [[ $hosts =~ ^[a-zA-Z0-9._*\ -]+$ ]] || fail "Проверьте имена сайтов в $1"
    mkdir -p "$ngdir"
    write_config "$ngdir/$file" <<EOF
server {
    listen 80;
    server_name $hosts;
    client_max_body_size 50m;
    location / {
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_pass http://127.0.0.1:8080;
    }
}
EOF
}
# При предупреждении AH00558 задаёт глобальный ServerName из имени машины или использует localhost.
apache_name() {
    local check host file=$apdir/webserv-servername.conf
    check=$("$actl" -t 2>&1) || fail "$check"
    [[ $check == *AH00558* ]] || return 0
    host=$(hostname -f 2>/dev/null || :)
    [[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z0-9-]+$ ]] || host=localhost
    if deb; then file=/etc/apache2/conf-available/webserv-servername.conf; fi
    write_config "$file" <<< "ServerName $host"
    if deb; then
        remember /etc/apache2/conf-enabled/webserv-servername.conf
        a2enconf webserv-servername
    fi
}
# Устанавливает недостающие веб-службы и определяет, кто будет принимать запросы на порту 80.
setup_web() {
    local front=0
    if ! installed "$apache"; then
        yesno 'Установить Apache?' 'Apache нужен для виртуальных хостов. Сервер установится из репозитория и будет добавлен в автозагрузку. При отказе настройка сайта прервётся.' || cancel
        if deb; then
            packages apache2
            a2enmod rewrite
        else
            epel
            packages httpd mod_fcgid
            sed -i -E 's/^ServerTokens .*/ServerTokens Prod/; s/^ServerSignature .*/ServerSignature Off/' "$ports"
        fi
    fi
    apache_name
    if installed nginx || has nginx || yesno 'Установить Nginx перед Apache?' \
        'Да — Nginx примет запросы на порту 80, отдаст статику и передаст остальные запросы Apache на 8080 или напрямую PHP-FPM. Нет — Apache останется на порту 80.'; then front=1; fi
    if [[ $mode == docker && $front == 0 ]]; then fail 'Для сайта в Docker нужен Nginx'; fi
    # Когда Nginx занимает порт 80, Apache принимает переданные ему запросы на 8080.
    port=$((80 + 8000 * front))
    apache_port
    if (( front )); then
        # Перед установкой Nginx освобождаем порт 80, чтобы служба могла сразу запуститься.
        if ! has nginx; then
            "$actl" -t
            restart_checked "$apache"
            epel
            packages nginx
        fi
        if deb; then
            a2enmod remoteip
            remember /etc/apache2/conf-enabled/webserv-remoteip.conf
        elif has getenforce && [[ $(getenforce) == Enforcing ]]; then
            if ! getsebool httpd_can_network_connect | grep -q ' on$'; then
                if yesno 'Разрешить HTTP-прокси сетевые подключения в SELinux?' 'Параметр httpd_can_network_connect будет включён постоянно для веб-служб. Без него SELinux может блокировать передачу запросов от Nginx к Apache.'; then
                    setsebool -P httpd_can_network_connect on
                fi
            fi
        fi
        # Передаём Apache адрес клиента через доверенный локальный прокси. На CentOS 6 для этого нужен mod_rpaf.
        if ! el6; then
            local remote=$apdir/webserv-remoteip.conf
            if deb; then remote=/etc/apache2/conf-available/webserv-remoteip.conf; fi
            write_config "$remote" <<'EOF'
RemoteIPHeader X-Forwarded-For
RemoteIPInternalProxy 127.0.0.1
EOF
            if deb; then a2enconf webserv-remoteip; fi
        elif [[ ! -f $apdir/mod_rpaf.conf ]]; then
            if [[ ! -f /etc/httpd/modules/mod_rpaf.so ]]; then
                if yum -q list available mod_rpaf >/dev/null 2>&1; then packages mod_rpaf; fi
            fi
            if [[ ! -f /etc/httpd/modules/mod_rpaf.so ]]; then
                echo 'mod_rpaf не найден. Apache увидит адрес прокси.'
                return 0
            fi
            write_config "$apdir/mod_rpaf.conf" <<'EOF'
LoadModule rpaf_module modules/mod_rpaf.so
RPAFenable On
RPAFproxy_ips 127.0.0.1
RPAFheader X-Forwarded-For
EOF
        fi
    fi
}
# Проверяет синтаксис конфигураций перед перезапуском Apache и Nginx.
apply_web() {
    if [[ -f $ports ]]; then "$actl" -t; fi
    if has nginx; then nginx -t; fi
    if [[ -f $ports ]]; then restart_checked "$apache"; fi
    if has nginx; then restart_checked nginx; fi
}

# === Параметры сайта и шаблоны виртуальных хостов ===
# Для нового и выбранного из списка домена используем одинаковые пути и псевдоним www.
domain_paths() {
    conf=$apdir/$site.conf
    ng=$ngdir/$site.conf
    alias=www.$site
}
# Проверяет владельца и вычисляет пути к сайту, журналам и обёрткам FastCGI в /var/www.
site_paths() {
    [[ $owner =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail 'Неизвестный владелец сайта'
    group=$(id -gn "$owner")
    [[ $(id -u "$owner") != 0 ]] || fail 'Пользователь root не подходит'
    home=/var/www/$owner
    root=$home/site/$site
    logs=$home/logs
    cgi=$home/php-cgi
}
# Создаёт недостающие каталоги и передаёт владельцу сайта каталог с файлами и каталог CGI.
site_dirs() {
    local d
    for d in "$home" "$home/site" "$root" "$logs" "$cgi"; do
        [[ ! -L $d ]] || fail "Ссылка вместо каталога $d"
        if [[ ! -d $d ]]; then mkdir -m 755 "$d"; fi
    done
    chown "$owner:$group" "$root" "$cgi"
}
# Читает прежние настройки Nginx и уточняет лимит загрузки. Для полей формы добавляет 2 МБ.
site_options() {
    local value
    gzip=off limit=20
    if [[ -f $ng ]]; then
        if grep -Eq '^[[:space:]]*gzip[[:space:]]+on' "$ng"; then gzip=on; fi
        value=$(awk '$1=="client_max_body_size" {print int($2);exit}' "$ng")
        if [[ $value =~ ^[1-9][0-9]{0,4}$ ]]; then
            limit=$value
            if (( limit > 2 )) && grep -q '^# webserv' "$ng"; then limit=$((limit-2)); fi
        fi
    elif (( port == 8080 )) && yesno "Включить gzip для $site?" 'Nginx будет сжимать текстовые ответы, CSS, JavaScript и JSON. Это снижает трафик за счёт дополнительной работы процессора.'; then gzip=on
    fi
    ask value "Размер загрузки для $site, МБ [$limit]" \
        "Укажите лимит одного файла. Enter оставит $limit МБ. Для всего запроса скрипт добавит ещё 2 МБ на поля формы." size
    limit=${value:-$limit}
    [[ $limit =~ ^[1-9][0-9]{0,4}$ ]] || fail 'Нужен положительный размер в МБ'
    body=$((limit + 2))
}
# Формирует виртуальный хост Apache с обработчиком PHP для выбранного режима.
apache_site() {
    local grant='Require all granted'
    if el6 && [[ $mode != docker ]]; then grant=$'Order allow,deny\n    Allow from all'; fi
    cat <<EOF
<VirtualHost *:$1>
    ServerName ${servername:-$site}
    ServerAlias $alias
    ServerAdmin webmaster@$site
    DocumentRoot $root
    ErrorLog $logs/$site.error.log
    CustomLog $logs/$site.access.log common
    DirectoryIndex index.php index.html
    <Directory "$root">
        $grant
        Options +FollowSymLinks -Indexes +ExecCGI
        AllowOverride All
    </Directory>
EOF
    case $mode in
        cgi) cat <<EOF
    SuexecUserGroup $owner $group
    FcgidMaxRequestLen $((body * 1048576))
    FcgidWrapper $wrapper .php
    <FilesMatch "\.php$">
        SetHandler fcgid-script
    </FilesMatch>
EOF
            ;;
        module|docker) cat <<EOF
    <FilesMatch "\.php$">
        SetHandler application/x-httpd-php
    </FilesMatch>
    php_value upload_max_filesize ${limit}M
    php_value post_max_size ${body}M
EOF
            ;;
        fpm) cat <<EOF
    <FilesMatch "\.php$">
        SetHandler "proxy:unix:$socket|fcgi://localhost/"
    </FilesMatch>
EOF
            ;;
        disabled) echo '    Redirect 403 /' ;;
    esac
    echo '</VirtualHost>'
}
# Формирует конфигурацию Nginx. Статику отдаёт сам Nginx, остальные запросы идут в PHP-FPM или на HTTP-сервер.
nginx_site() {
    cat <<EOF
# webserv — 2 МБ на служебные поля POST
server {
    listen 80;
    server_name $site $alias;
    root $root;
    access_log $logs/$site.nginx.access.log combined;
    error_log $logs/$site.nginx.error.log error;
    client_max_body_size ${body}m;
    server_tokens off;
    gzip $gzip;
    gzip_comp_level 4;
    gzip_min_length 1024;
    gzip_types text/css text/plain text/javascript text/xml application/json application/javascript application/xml application/xml+rss;
    gzip_vary on;
    gzip_http_version 1.0;
    gzip_disable "msie6";
    location ~ /\.ht { deny all; }
    location ~* \.(jpg|jpeg|gif|png|ico|css|zip|tgz|gz|rar|bz2|doc|xls|exe|pdf|ppt|txt|tar|wav|bmp|rtf|swf|js|html|htm)$ { try_files \$uri =404; }
EOF
    if [[ $mode == fpm ]]; then
        cat <<EOF
    index index.php index.html index.htm;
    location / { try_files \$uri \$uri/ /index.php?\$query_string; }
    location ~ \.php$ {
        try_files \$uri =404;
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:$socket;
    }
EOF
    else
        cat <<EOF
    location / {
        proxy_pass http://127.0.0.1:$backend;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_pass_header Set-Cookie;
    }
EOF
    fi
    echo '}'
}

# === Источники и выбор версии PHP ===
# Подбирает кодовое имя выпуска для репозиториев APT.
apt_suite() {
    case $os:$version in
        debian:12) suite=bookworm ;; debian:13) suite=trixie ;;
        ubuntu:24.04) suite=noble ;; ubuntu:26.04) suite=resolute ;;
    esac
}
# Задаёт адрес стороннего репозитория PHP для Debian или Ubuntu.
php_repo_info() {
    apt_suite
    if [[ $os == debian ]]; then
        provider=Sury uri=https://packages.sury.org/php
    else
        provider=ppa:ondrej/php uri=https://ppa.launchpadcontent.net/ondrej/php/ubuntu
    fi
}
# Ищет записи Sury или PPA ondrej/php в файлах источников APT.
php_repo_enabled() {
    local pattern='packages\.sury\.org/php'
    [[ $os != ubuntu ]] || pattern='ppa\.launchpad(content)?\.net/ondrej/php/ubuntu'
    grep -Eqs "^[[:space:]]*(deb[[:space:]]|URIs:).*$pattern" \
        /etc/apt/sources.list /etc/apt/sources.list.d/*.{list,sources}
}
# После подтверждения проверяет наличие пакетов для архитектуры и подпись индекса репозитория.
# Привязывает ключ к новому источнику и обновляет APT. При успешном обновлении источник остаётся в системе.
php_add_repo() {
    local src=/etc/apt/sources.list.d/webserv-php.sources key=/etc/apt/keyrings/webserv-php.gpg
    local previous=${#saved[@]} arch
    local fingerprint=B8DC7E53946656EFBCE4C1DD71DAEAAB4AD4CAB6
    yesno "Подключить $provider для $suite?" \
        "Сторонний источник $uri будет доступен APT для всей системы и может изменить кандидатов обновления. Пакеты PHP выберете отдельно. Источник останется после выхода из меню." || cancel
    [[ ! -e $src && ! -e $key ]] || fail "Проверьте существующие файлы $src и $key"
    packages ca-certificates curl
    curl -fsSL --max-time 30 "$uri/dists/$suite/InRelease" -o "$tmp/php-release"
    arch=$(dpkg --print-architecture)
    if ! awk -v file="main/binary-$arch/Packages" '$3==file && $2>0 {available=1} END{exit !available}' "$tmp/php-release"; then
        local msg="В $provider нет пакетов для $suite ($arch). Используйте исходники или Docker."
        if screen_ready; then ui_result "$msg"; else echo "$msg"; fi
        return 0
    fi
    if ! has gpgv; then packages gpgv; fi
    mkdir -p /etc/apt/keyrings
    if [[ $os == debian ]]; then
        curl -fsSL --max-time 60 https://packages.sury.org/debsuryorg-archive-keyring.deb -o "$tmp/sury.deb"
        dpkg-deb -x "$tmp/sury.deb" "$tmp/sury"
        cp "$tmp/sury/usr/share/keyrings/debsuryorg-archive-keyring.gpg" "$tmp/php.gpg"
    else
        packages gpg
        mkdir -m 700 "$tmp/gnupg"
        curl -fsSL --max-time 30 "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fingerprint" -o "$tmp/ppa.asc"
        gpg --homedir "$tmp/gnupg" --batch --import "$tmp/ppa.asc"
        gpg --homedir "$tmp/gnupg" --batch --export "$fingerprint" > "$tmp/php.gpg"
    fi
    # Launchpad может подписать один индекс новым и старым ключом одновременно.
    if ! gpgv --keyring "$tmp/php.gpg" --status-fd 1 "$tmp/php-release" > "$tmp/signatures" 2>"$tmp/gpg.log"; then
        if [[ $os != ubuntu ]] || ! grep -Fq "[GNUPG:] VALIDSIG $fingerprint " "$tmp/signatures" ||
            grep -Eq ' (BADSIG|EXPSIG|EXPKEYSIG|REVKEYSIG) ' "$tmp/signatures"; then
            cat "$tmp/gpg.log" >&2
            fail 'Подпись репозитория не прошла проверку'
        fi
    fi
    write_config "$key" < "$tmp/php.gpg"
    write_config "$src" <<EOF
Types: deb
URIs: $uri/
Suites: $suite
Components: main
Signed-By: $key
EOF
    apt_index force
    # Исключаем ключ и источник из отката, чтобы последующая отмена установки PHP не отключила репозиторий.
    saved=("${saved[@]:0:previous}")
}

# Для каждого обработчика показываем установленную версию, а при её отсутствии — кандидата APT.
apt_php_catalog() {
    local pkgs=() pkg patch state v kind
    apt_index
    mapfile -t pkgs < <(apt-cache pkgnames | grep -E '^(php[0-9]+\.[0-9]+-(cli|cgi|fpm)|libapache2-mod-php[0-9]+\.[0-9]+)$')
    (( ${#pkgs[@]} )) || return 0
    while read -r pkg patch state; do
        if [[ $pkg == libapache2-* ]]; then
            kind=module v=${pkg#libapache2-mod-php}
        else
            kind=${pkg##*-} v=${pkg#php}; v=${v%-*}
        fi
        [[ $v =~ ^[0-9]+\.[0-9]+$ ]] || continue
        catalog[$kind,$v]=$patch
        if [[ $state == installed ]]; then present[$kind,$v]=1; fi
    done < <(LC_ALL=C apt-cache policy "${pkgs[@]}" | awk '
        /^[^ ]+:/ {split($1,a,":"); name=a[1]; installed=""}
        $1=="Installed:" && $2!="(none)" {installed=$2}
        $1=="Candidate:" {
            ver=installed ? installed : $2
            if (!installed && tolower(ver) ~ /alpha|beta|rc[0-9]|~dev/) next
            sub(/^[0-9]+:/,"",ver)
            if (ver ~ /^[0-9]+\.[0-9]+\.[0-9]+([+~-]|$)/) {
                sub(/[+~-].*/,"",ver); print name,ver,(installed?"installed":"available")
            }
        }')
}

# Собирает список системных веток PHP и параллельных пакетов Remi для CentOS.
rpm_php_catalog() {
    local tag v suffix repo
    # Базовая PHP и репозитории замены системной версии.
    if el6; then catalog[cli,5.3]=base; else catalog[cli,5.4]=base; fi
    for repo in /etc/yum.repos.d/remi*.repo; do
        [[ -f $repo ]] || continue
        while read -r tag; do
            v=${tag:0:1}.${tag:1}
            catalog[cli,$v]=remi
        done < <(sed -nE 's/^\[remi-php([0-9]{2})\]$/\1/p' "$repo")
    done
    # Параллельные версии Remi из реально подключённых репозиториев.
    while read -r tag suffix; do
        v=${tag:0:1}.${tag:1}
        [[ $suffix != cli ]] || suffix=cgi
        catalog[$suffix,$v]=scl
        if installed "php$tag-php-${suffix/cgi/cli}"; then present[$suffix,$v]=1; fi
    done < <(LC_ALL=C yum -q list 'php??-php-fpm' 'php??-php-cli' 2>/dev/null |
        sed -nE 's/^php([0-9]{2})-php-(cli|fpm)\.[^[:space:]]+.*/\1 \2/p' | sort -u)
}

# Дополняет встроенный список веток стабильными тегами X.Y-apache из каталога официальных образов.
docker_catalog() {
    local url=https://raw.githubusercontent.com/docker-library/official-images/master/library/php v
    # Сохраняем снятые с публикации ветки. Новые теги берём только в формате X.Y-apache.
    for v in "${branches[@]}"; do catalog[docker,$v]=docker; done
    if has curl; then
        curl -fsSL --connect-timeout 4 --max-time 10 "$url" -o "$tmp/tags" || return 0
    elif has wget; then
        wget -q -T 6 -t 1 -O "$tmp/tags" "$url" || return 0
    else return 0; fi
    while read -r v; do catalog[docker,$v]=docker; done < <(
        awk -F '[, ]+' '/^Tags:/ {for(i=2;i<=NF;i++) if($i~/^[0-9]\.[0-9]-apache$/){sub(/-apache$/,"",$i);print $i}}' "$tmp/tags")
}

# У созданного контейнера проверяем причину последней ошибки запуска.
docker_start_error() {
    local error
    error=$(timeout 4 docker inspect --type container --format '{{.State.Error}}' "$1" 2>/dev/null) || return 0
    if [[ $error =~ :([0-9]+)(:|[[:space:]]) && ( $error == *'address already in use'* || $error == *'port is already allocated'* ) ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ $error ]]; then echo failed; fi
}
# Запрашиваем образы и контейнеры списком. Базовый php:X.Y-apache ещё не содержит настроек сайта.
docker_inventory() {
    local images containers name state v error
    docker_problem='Docker не установлен'
    has docker || return 0
    docker_problem='Docker — статус недоступен'
    images=$(timeout 5 docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null) || return 0
    containers=$(timeout 5 docker ps -a --format '{{.Names}} {{.State}}' 2>/dev/null) || return 0
    docker_problem=
    while read -r name; do
        if [[ $name =~ ^apache_php([0-9])([0-9]):latest$ ]]; then
            v=${BASH_REMATCH[1]}.${BASH_REMATCH[2]}
            catalog[docker,$v]=docker present[docker,$v]='Образ собран'
        elif [[ $name =~ ^php:([0-9]\.[0-9])-apache$ ]]; then
            v=${BASH_REMATCH[1]}
            if [[ ! ${docker_legacy[$v]} && ! ${present[docker,$v]} ]]; then
                present[docker,$v]='Есть только базовый образ'
            fi
        fi
    done <<< "$images"
    while read -r name state; do
        [[ $name =~ ^apache_php([0-9])([0-9])$ ]] || continue
        v=${BASH_REMATCH[1]}.${BASH_REMATCH[2]}
        catalog[docker,$v]=docker
        case $state in
            running) state=запущен ;;
            exited) state=остановлен ;;
            created)
                error=$(docker_start_error "$name")
                if [[ $error ]]; then
                    if [[ $error == failed ]]; then error='ошибка запуска'; else error="порт $error занят"; fi
                    state=Контейнер
                    if [[ ${present[docker,$v]} == 'Образ собран' ]]; then state=Собран; fi
                    present[docker,$v]="$state · $error"
                    continue
                fi
                state=создан ;;
            paused) state=приостановлен ;;
            restarting) state=перезапускается ;;
            dead) state=неисправен ;;
        esac
        present[docker,$v]="Контейнер $state"
    done <<< "$containers"
}
# Описывает системный пакет CLI или состояние Docker для выбранной ветки.
php_note() {
    local source=${catalog[$1,$2]} found=${present[$1,$2]}
    case $source in
        remi|base) note='Системный пакет' ;;
        docker)
            if [[ $found ]]; then note=$found
            elif [[ ${docker_legacy[$2]} ]]; then note="Из исходников PHP ${docker_legacy[$2]}"
            else note="На базе php:$2-apache"; fi ;;
        *)
            if [[ $found ]]; then note="Установлена · APT $source"
            else note="Установить из APT · $source"; fi ;;
    esac
}

# Строит общий каталог. Системные пакеты CentOS и параллельные пакеты Remi могут быть одной ветки.
php_catalog() {
    local v f key k bin
    catalog=() present=() system=
    if deb; then apt_php_catalog; else rpm_php_catalog; fi
    [[ $1 != cli ]] || return 0
    if [[ $1 == site ]]; then
        if has php; then system=$(native_php 2>/dev/null) || system=; fi
        if ! deb; then
            if [[ $system =~ ^[0-9]+\.[0-9]+$ ]]; then
                catalog[native,$system]=native
                if has php-cgi; then present[native-cgi,$system]=1; fi
                if installed php-fpm; then present[native-fpm,$system]=1; fi
                if installed php; then present[native-module,$system]=1; fi
            else
                for key in "${!catalog[@]}"; do
                    if [[ $key == cli,* ]]; then catalog[native,${key#*,}]=native; fi
                done
            fi
        fi
    fi
    docker_catalog
    docker_inventory
    for k in cgi fpm; do
        if [[ $k == cgi ]]; then bin=bin/php-cgi; else bin=sbin/php-fpm; fi
        for f in "$alt"/php*/"$bin"; do
            [[ -x $f ]] || continue
            v=${f%/"$bin"}; v=${v##*/php}
            [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
            if [[ $k == fpm ]] && ! fpm_supported "$v"; then continue; fi
            catalog[$k,$v]=built present[$k,$v]=1
        done
    done
    for key in "${!catalog[@]}"; do
        v=${key#*,}
        [[ $v =~ ^[5789]\.[0-9]+$ ]] || continue
        : "${catalog[cgi,$v]:=source}" "${catalog[fpm,$v]:=source}"
    done
}
# Преобразует внутреннее обозначение режима PHP в подпись для меню.
php_label() {
    case $1 in
        cgi) label=FastCGI ;; fpm) label=PHP-FPM ;; module) label='Модуль Apache' ;;
        cli) label='Системная PHP' ;; docker) label=Docker ;; alt) label='Альтернативные версии PHP' ;;
        site) label='Версия PHP для сайта' ;;
    esac
}
# Группирует установленные обработчики по источнику. Для пустой ветки перечисляет варианты установки.
alternative_status() {
    local v=$1 k release label group modes state=${present[docker,$1]} available=
    local -A found=()
    local handlers=(cgi fpm)
    if [[ $kind == site ]]; then handlers+=(module); fi
    for k in "${handlers[@]}"; do
        php_label "$k"
        if [[ $k == module ]]; then
            [[ ${catalog[module,$v]} || ${catalog[native,$v]} ]] || continue
            label=Apache
        fi
        available+="${available:+, }$label"
        if [[ ${present[$k,$v]} ]]; then
            if deb; then found[APT,$k]=1; else found[Remi,$k]=1; fi
        fi
        if [[ ${present[native-$k,$v]} ]]; then found[Система,$k]=1; fi
        for release in "${releases[@]}"; do
            if [[ $release == "$v".* && ${present[$k,$release]} ]]; then found[Сборка,$k]=1; break; fi
        done
    done
    note=
    for group in APT Remi Система Сборка; do
        modes=
        for k in "${handlers[@]}"; do
            [[ ${found[$group,$k]} ]] || continue
            php_label "$k"
            if [[ $k == module ]]; then label=Apache; fi
            modes+="${modes:+/}$label"
        done
        if [[ $modes ]]; then
            if [[ $group == Сборка ]]; then group='из исходников'; fi
            note+="${note:+ · }$modes ($group)"
        fi
    done
    if [[ ${catalog[docker,$v]} ]]; then available+=', Docker'; fi
    case $state in
        ''|'Есть только базовый образ') ;;
        'Контейнер запущен') note+="${note:+ · }Docker" ;;
        *) state=${state#Собран · }; note+="${note:+ · }Docker (${state#Контейнер })" ;;
    esac
    if [[ $note ]]; then note="Есть · $note"
    else note="Доступны · $available"; fi
}
# Выбирает ветку, затем обработчик. Из второго меню можно вернуться без обновления индексов.
choose_php() {
    local kind=$1 label title v note provider uri suite choice item build_kind=$1 docker_problem= repo system
    local -A catalog=() present=()
    local items=() values=() versions=() releases=()
    php_label "$kind"; title=$label
    while true; do
        php_catalog "$kind"
        items=() values=() repo=
        if [[ $kind == cli ]]; then
            mapfile -t versions < <(printf '%s\n' "${!catalog[@]}" | sed -n 's/^cli,//p' | sort -Vru)
        else
            mapfile -t versions < <(printf '%s\n' "${!catalog[@]}" | sed -nE 's/^(cgi|fpm|docker|native|module),([0-9]+\.[0-9]+)(\.[0-9]+)?$/\2/p' | sort -Vru)
            mapfile -t releases < <(printf '%s\n' "${!catalog[@]}" | sed -nE 's/^(cgi|fpm),([0-9]+\.[0-9]+\.[0-9]+)$/\2/p' | sort -Vru)
        fi
        if deb; then
            php_repo_info
            if ! php_repo_enabled; then repo="Ещё версии PHP|Подключить $provider"; fi
        elif [[ ! -e /etc/yum.repos.d/remi.repo ]] && ! installed remi-release; then
            repo='Ещё версии PHP|Подключить Remi'
        fi
        for v in "${versions[@]}"; do
            if [[ $kind == cli ]]; then php_note cli "$v"; else alternative_status "$v"; fi
            items+=("PHP $v|$note") values+=("$v")
        done
        if [[ $kind != cli ]]; then
            items+=('Собрать из исходников|Ветка или точный выпуск') values+=(source)
        fi
        if [[ $repo ]]; then items+=("$repo") values+=(repo); fi
        if [[ $kind == alt ]]; then items+=('Установить все версии|В выбранном режиме') values+=(all); fi
        (( ${#items[@]} )) || fail "Нет доступных версий PHP для $title"
        while true; do
            menu "$title" "${items[@]}"
            item=${values[choice-1]}
            case $item in
                repo) break ;;
                source) build_menu "$kind"; return 0 ;;
            esac
            if [[ $kind == cli ]]; then
                phpver=$item php_source_kind=${catalog[cli,$item]}
                return 0
            fi
            alternative_mode "$item"
            if (( choice )); then return 0; fi
        done
        if deb; then php_add_repo
        else
            yesno 'Подключить Remi и EPEL?' 'Эти сторонние репозитории будут доступны для всей системы. На старых CentOS нужны рабочие архивные зеркала.' || cancel
            remi
        fi
    done
}
# === Системная PHP и обработчики запросов ===
# Устанавливает системную PHP из базового репозитория CentOS или выбранной ветки Remi и сверяет версию.
rpm_php() {
    local v=${phpver/./} repo=() mysql=php-mysql extra=()
    epel
    case "$version:$v" in
        6:53|7:54) ;;
        *) remi; repo=("--enablerepo=remi-php$v"); mysql=php-mysqlnd ;;
    esac
    if (( v < 72 )); then extra+=(php-mcrypt); fi
    if (( v < 80 )); then extra+=(php-xmlrpc); fi
    if [[ $site == pma ]]; then extra+=(php-ldap php-snmp php-pear); fi
    yum -y "${repo[@]}" install php-cli php-common php-gd php-mbstring "$mysql" php-odbc \
        php-pdo php-soap php-tidy php-xml php-devel "${extra[@]}" "$@"
    [[ $(native_php) == "$phpver" ]] || fail "Репозиторий не предоставил PHP $phpver"
}
# Получает номер ветки X.Y у интерпретатора php из PATH.
native_php() { php -r 'echo PHP_MAJOR_VERSION,".",PHP_MINOR_VERSION;'; }
# Устанавливает PHP с расширениями. На Debian и Ubuntu возвращает прежний выбор php и php-cgi, если APT его сменил.
php_packages() {
    local prefix=php$phpver bin old=()
    if deb; then
        # Сохраняем системную версию, если APT автоматически переключил симлинк.
        for bin in php php-cgi; do
            if [[ -L /etc/alternatives/$bin ]]; then old+=("$(readlink "/etc/alternatives/$bin")"); fi
        done
        packages "$prefix"-{cli,common,mysql,gd,mbstring,xml,curl,zip,odbc,soap,tidy} "$@"
        local target
        for target in "${old[@]}"; do
            case $target in
                /usr/bin/php-cgi[0-9]*) bin=php-cgi ;;
                /usr/bin/php[0-9]*) bin=php ;;
                *) continue ;;
            esac
            if [[ -x $target && $(readlink "/etc/alternatives/$bin") != "$target" ]]; then
                update-alternatives --set "$bin" "$target"
            fi
        done
    else
        rpm_php "$@"
    fi
}
# Использует текущую системную PHP или предлагает выбрать ветку для первой установки.
system_php() {
    php_source_kind=native
    if has php; then
        phpver=$(native_php)
    else
        yesno 'Установить PHP?' 'Для обработки PHP-файлов нужен интерпретатор. После подтверждения выберите версию из доступных пакетов. При отказе операция прервётся.' || cancel
        choose_php cli
    fi
}
# Включает модуль PHP в Apache. Смена версии влияет на все сайты, использующие этот модуль.
setup_module() {
    if deb; then
        local f mod enabled=/etc/apache2/mods-enabled
        for f in "$enabled"/php[0-9]*.load; do
            [[ -L $f ]] || continue
            mod=${f##*/}; mod=${mod%.load}
            [[ $mod != "php$phpver" ]] || continue
            yesno "Заменить $mod на PHP $phpver в Apache?" \
                'Версия сменится у всех сайтов на модуле Apache. Для отдельного сайта используйте FastCGI, PHP-FPM или Docker.' || cancel
            remember "$enabled/$mod.load"; remember "$enabled/$mod.conf"
            a2dismod "$mod"
        done
        remember "$enabled/php$phpver.load"; remember "$enabled/php$phpver.conf"
        php_packages "libapache2-mod-php$phpver"
        a2dismod mpm_event mpm_worker
        a2enmod mpm_prefork "php$phpver"
    else
        php_packages php
        local mod=${phpver%%.*}
        if [[ ! -f $apdir/php.conf && -f $apdir/php.conf.bkp ]]; then
            remember "$apdir/php.conf"
            cp "$apdir/php.conf.bkp" "$apdir/php.conf"
        fi
        if [[ $mod == 8 ]]; then mod=; fi
        if ! "$actl" -M 2>&1 | grep "php${mod}_module" >/dev/null; then
            write_config "$apdir/webserv-module.conf" <<EOF
LoadModule php${mod}_module modules/libphp$mod.so
EOF
        fi
    fi
}
# Настраивает запуск FastCGI от владельца сайта и создаёт отдельные php.ini и обёртку запуска.
setup_cgi() {
    local bin ini target=$cgi/$site.php.ini
    if deb; then
        packages libapache2-mod-fcgid apache2-suexec-pristine
        a2enmod fcgid suexec
    else
        epel
        packages mod_fcgid
    fi
    if ! deb && has getenforce && [[ $(getenforce) == Enforcing ]]; then
        if ! getsebool httpd_enable_cgi | grep -q ' on$'; then
            if yesno 'Разрешить CGI в SELinux?' 'Параметр httpd_enable_cgi разрешит веб-серверу запускать CGI-скрипты. Изменение сохранится после перезагрузки.'; then setsebool -P httpd_enable_cgi on; fi
        fi
    fi
    # Номер X.Y.Z указывает на локальную сборку. Для X.Y ищем двоичный файл в каталогах пакета.
    if [[ $phpver == *.*.* ]]; then
        bin=$alt/php$phpver/bin/php-cgi
        ini=$alt/php$phpver/php.ini
    elif [[ $php_source_kind == scl ]]; then
        rpm_parallel cgi
        local tag=php${phpver/./}
        bin=/opt/remi/$tag/root/usr/bin/php-cgi
        ini=/etc/opt/remi/$tag/php.ini
        [[ -r $ini ]] || ini=/opt/remi/$tag/root/etc/php.ini
    elif deb; then
        php_packages "php$phpver-cgi"
        bin=/usr/bin/php-cgi$phpver
        ini=/etc/php/$phpver/cgi/php.ini
    else
        php_packages
        bin=/usr/bin/php-cgi
        ini=/etc/php.ini
    fi
    [[ -x $bin && -r $ini ]] || fail "Не найден $bin или $ini"
    wrapper=$cgi/wrapper.$site.php$phpver.cgi
    # Не разыменовываем ссылки владельца сайта при записи от root.
    if [[ -f $target && ! -L $target && -f $wrapper ]]; then ini=$target; fi
    sed -E '/^[[:space:]]*(post_max_size|upload_max_filesize|session.save_path)[[:space:]]*=/d' "$ini" > "$tmp/ini"
    mkdir -p "$home/tmp"
    [[ ! -L $home/tmp ]] || fail 'Недопустимый путь tmp'
    chown "$owner:$group" "$home/tmp"
    chmod 700 "$home/tmp"
    printf '\n[PHP]\nupload_max_filesize=%sM\npost_max_size=%sM\nsession.save_path="%s/tmp"\n' \
        "$limit" "$body" "$home" >> "$tmp/ini"
    write_config "$target" 640 < "$tmp/ini"
    write_config "$wrapper" 755 <<EOF
#!/bin/sh
export PHPRC=$target PHP_FCGI_MAX_REQUESTS=5000 PHP_FCGI_CHILDREN=4
exec $bin
EOF
    chown "$owner:$group" "$target" "$wrapper"
    if ! deb && has selinuxenabled && selinuxenabled; then chcon -t httpd_sys_script_exec_t "$wrapper"; fi
}

# Определяет службу и команду проверки PHP-FPM по пути к каталогу пулов.
fpm_paths() {
    case $1 in
        "$alt"/php*/etc/webserv-fpm.d)
            local release=${1#"$alt"/php}
            release=${release%%/*}
            [[ $release =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Неверный каталог PHP-FPM'
            unit=webserv-php$release-fpm fpm_bin=$alt/php$release/sbin/php-fpm ;;
        /etc/php/*)
            local v=${1#/etc/php/}
            v=${v%%/*}
            unit=php$v-fpm fpm_bin=/usr/sbin/php-fpm$v ;;
        /opt/remi/*|/etc/opt/remi/*)
            local tag=${1#*/remi/}
            tag=${tag%%/*}
            unit=$tag-php-fpm fpm_bin=/opt/remi/$tag/root/usr/sbin/php-fpm ;;
        *) unit=php-fpm fpm_bin=/usr/sbin/php-fpm ;;
    esac
}
# Создаёт отдельную службу для выпуска из /opt/alt.php. Пулы пакетных PHP остаются в своих каталогах.
built_fpm_service() {
    local dir=$1 prefix=${1%/etc/webserv-fpm.d} pid=/var/run/$unit.pid
    local config=$prefix/etc/webserv-fpm.conf file
    mkdir -p "$dir"
    if [[ ! -e $config ]]; then
        cat > "$config" <<EOF
[global]
pid = $pid
error_log = /var/log/$unit.log
daemonize = yes
include = $dir/*.conf
EOF
    fi
    if el6; then
        file=/etc/init.d/$unit
        if [[ ! -e $file ]]; then
            cat > "$tmp/init-fpm" <<EOF
#!/bin/bash
# chkconfig: - 85 15
# description: PHP-FPM $unit
. /etc/init.d/functions
pid=$pid
bin=$fpm_bin
conf=$config
EOF
            cat >> "$tmp/init-fpm" <<'EOF'
case $1 in
    start) "$bin" -y "$conf" ;;
    stop) [[ ! -s $pid ]] || killproc -p "$pid" "$bin" ;;
    restart) "$0" stop && "$0" start ;;
    status) status -p "$pid" "$bin" ;;
    *) exit 2 ;;
esac
EOF
            install -m 755 "$tmp/init-fpm" "$file"
            chkconfig --add "$unit"
        fi
    else
        file=/etc/systemd/system/$unit.service
        if [[ ! -e $file ]]; then
            cat > "$file" <<EOF
[Unit]
Description=PHP-FPM $unit
After=network.target

[Service]
Type=forking
PIDFile=$pid
ExecStartPre=$fpm_bin -t -y $config
ExecStart=$fpm_bin -y $config
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
        fi
    fi
}
# После удаления последнего пула FPM не запустится. Останавливаем только службу этой сборки.
sync_built_fpm() {
    local dir=$1 unit fpm_bin
    fpm_paths "$dir"
    if compgen -G "$dir/*.conf" >/dev/null; then
        "$fpm_bin" -t -y "${dir%/*}/webserv-fpm.conf" || return 1
        service_do "$unit" enable && service_do "$unit" restart
    else
        service_do "$unit" stop || return 1
        if el6; then chkconfig "$unit" off; else systemctl disable "$unit"; fi
    fi
}
# При откате повторно сверяем состояние собственных служб с восстановленными файлами пулов.
apply_fpm() {
    local dir=$1 unit fpm_bin
    if [[ $dir == "$alt"/php*/etc/webserv-fpm.d ]]; then
        built_pools+=("$dir")
        sync_built_fpm "$dir"
    else
        fpm_paths "$dir"
        "$fpm_bin" -t
        restart_checked "$unit"
    fi
}
# Создаёт пул PHP-FPM для домена, проверяет конфигурацию и перезапускает службу выбранной версии.
setup_fpm() {
    local dir tag socket_user=$proxyuser nginx_user unit fpm_bin
    if [[ $php_source_kind == built ]]; then
        dir=$alt/php$phpver/etc/webserv-fpm.d
        fpm_paths "$dir"
        [[ -x $fpm_bin ]] || fail "Не найден $fpm_bin"
        built_fpm_service "$dir"
    elif deb; then
        php_packages "php$phpver-fpm"
        dir=/etc/php/$phpver/fpm/pool.d
    elif [[ $php_source_kind == scl ]]; then
        tag=php${phpver/./}
        rpm_parallel fpm
        dir=/etc/opt/remi/$tag/php-fpm.d
        [[ -d $dir ]] || dir=/opt/remi/$tag/root/etc/php-fpm.d
        # Назначаем стандартным пулам Remi разные порты, чтобы версии PHP-FPM могли работать одновременно.
        if grep -Eq '^listen *= *127\.0\.0\.1:9000$' "$dir/www.conf"; then
            remember "$dir/www.conf"
            sed -i "/^listen *= *127\.0\.0\.1:9000$/s/9000$/90${tag#php}/" "$dir/www.conf"
        fi
    else
        php_packages php-fpm
        dir=/etc/php-fpm.d
    fi
    # Назначаем владельцем сокета пользователя Apache или Nginx в зависимости от схемы обработки запросов.
    if (( port == 80 )); then
        deb || fail 'Для этого режима на CentOS нужен Nginx'
        a2enmod proxy_fcgi setenvif
        socket_user=$webuser
    elif [[ -r /etc/nginx/nginx.conf ]]; then
        nginx_user=$(awk '$1=="user" {sub(/;$/,"",$2);print $2;exit}' /etc/nginx/nginx.conf)
        socket_user=${nginx_user:-$proxyuser}
    fi
    [[ -d $dir ]] || fail "Нет каталога пулов $dir"
    fpm_paths "$dir"
    local key
    # Короткий хеш домена и имени службы даёт постоянный путь к сокету даже для длинных доменных имён.
    key=$(printf '%s:%s' "$site" "$unit" | sha256sum)
    key=${key:0:20}
    socket=/var/run/ws-$key.sock
    pool=$dir/$site.conf
    write_config "$pool" <<EOF
[ws-$key]
user = $owner
group = $group
listen = $socket
listen.owner = $socket_user
listen.mode = 0600
pm = dynamic
pm.max_children = 10
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 4
php_admin_value[memory_limit] = 128M
php_admin_value[upload_max_filesize] = ${limit}M
php_admin_value[post_max_size] = ${body}M
php_admin_flag[log_errors] = on
php_admin_value[error_log] = $logs/$site.php.log
EOF
    apply_fpm "$dir"
}

# === Docker и загрузка исходников PHP ===
# Устанавливает недостающие компоненты Docker, запускает службу и проверяет связь с ней.
ensure_docker() {
    if ! has docker || (deb && ! has dockerd); then
        if deb; then
            packages docker.io
            if ! has docker; then packages docker-cli; fi
        elif el6; then
            epel
            packages docker-io
        else
            packages yum-utils device-mapper-persistent-data lvm2
            yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
            packages docker-ce
        fi
    fi
    activate docker start
    docker info >/dev/null
}
# Запрашивает на PHP.net последний релиз ветки X.Y или точную версию X.Y.Z и читает контрольную сумму архива.
php_release() {
    local requested=$1 entry
    [[ $requested =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail 'Неверный номер версии PHP'
    wget -q -T 20 -t 2 -O "$tmp/release.json" \
        "https://www.php.net/releases/index.php?json&version=$requested" || fail "Нет данных PHP.net для $requested"
    entry=$(tr '{' '\n' < "$tmp/release.json" | sed -n '/"filename"[ ]*:[ ]*"php-[0-9.]*\.tar\.gz"/{p;q;}')
    [[ $entry =~ php-([0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz ]] || fail "Нет стабильного архива PHP $requested"
    release=${BASH_REMATCH[1]}
    [[ $release == "$requested" || ${release%.*} == "$requested" ]] || fail "Получена другая версия PHP ($release)"
    checksum=$(sed -nE 's/.*"sha256" *: *"([a-f0-9]{64})".*/\1/p' <<< "$entry")
    if [[ ! $checksum && $release == 5.* ]]; then
        checksum=$(sed -nE 's/.*"md5" *: *"([a-f0-9]{32})".*/\1/p' <<< "$entry")
    fi
    [[ $checksum ]] || fail "На PHP.net нет контрольной суммы PHP $release"
}
# Загружает архив с PHP.net или из архива старых релизов и сверяет контрольную сумму до распаковки.
php_source() {
    local ver=$1 archive=php-$1.tar.gz dest=$2/php.tar.gz
    local main=https://www.php.net/distributions museum=https://museum.php.net/php${ver%%.*}
    printf 'Загрузка PHP %s\n' "$ver"
    if grep -Eq '"museum" *: *true' "$tmp/release.json"; then
        wget -nv -T 60 -t 2 -O "$dest" "$museum/$archive"
    else
        wget -nv -T 60 -t 2 -O "$dest" "$main/$archive" ||
            wget -nv -T 60 -t 2 -O "$dest" "$museum/$archive"
    fi
    local check=sha256sum
    if (( ${#checksum} == 32 )); then
        echo 'PHP.net публикует для этого архива только MD5. Она проверяет лишь целостность загрузки.'
        check=md5sum
    fi
    printf '%s  %s\n' "$checksum" "$dest" | "$check" -c -
}
# Создаёт или запускает контейнер Apache для ветки PHP. Для старых веток собирает PHP внутри образа.
# При настройке домена записывает виртуальный хост и проверяет Apache в контейнере.
docker_php() {
    local v=${1/./} state previous= binding
    local container=apache_php$v dir=$apdir/docker$v internal=80$v
    # Внутри образа порт постоянный. На хосте оставляем 8080 для Apache и 8081 для Nexus.
    backend=$internal
    if [[ $internal == 808[01] ]]; then backend=1$internal; fi
    mkdir -p "$dir"
    # Между открытием меню и выбором версии контейнер или образ мог измениться.
    state=$(docker inspect --type container --format '{{.State.Status}}' "$container" 2>/dev/null) || state=
    if [[ $state == created && $backend != "$internal" &&
          $(docker_start_error "$container") == "$internal" ]]; then
        previous=$container-before-$(date +%Y%m%d-%H%M%S)
        yesno "Порт $internal был занят. Запустить PHP $1 на порту $backend?" \
            "Старый контейнер останется остановленным под именем $previous. Скрипт создаст новый из локального образа со стандартными каталогами сайтов. Нет — отменить без переименования." || cancel
        state=
    fi
    if [[ $state ]]; then
        case $state in
            running) echo "Контейнер $container уже запущен" ;;
            exited|created) docker start "$container" ;;
            *) fail "Проверьте контейнер $container. Текущее состояние — $state" ;;
        esac
    else
        if docker inspect --type image "$container:latest" >/dev/null 2>&1; then
            echo "Использую готовый образ $container:latest"
            if [[ $previous ]]; then docker rename "$container" "$previous"; fi
        elif [[ $previous ]]; then
            fail "Нет образа $container:latest. Старый контейнер сохранён без изменений."
        else
            docker_php_build "$1"
        fi
        # Публикуем порт контейнера только на 127.0.0.1. Запросы снаружи принимает Nginx.
        docker run -d --restart=always --name "$container" -p "127.0.0.1:$backend:$internal" \
            -v "$dir:/etc/httpd/conf.d:ro" -v /var/www:/var/www "$container"
    fi
    if [[ $mode == docker ]]; then
        # Для существующих контейнеров сохраняем фактический порт, на который проксирует Nginx.
        binding=$(docker port "$container" "$internal/tcp")
        backend=$(awk -F: '/^(127\.0\.0\.1|0\.0\.0\.0):[0-9]+$/ {print $2; exit}' <<< "$binding")
        [[ $backend ]] || fail "Нет локального порта для $container ($internal/tcp)"
        dockerconf=$dir/$site.conf
        apache_site "$internal" > "$tmp/docker.conf"
        write_config "$dockerconf" < "$tmp/docker.conf"
        docker exec "$container" sh -c 'if command -v apache2ctl >/dev/null; then apache2ctl -t && apache2ctl -k graceful; else httpd -t && httpd -k graceful; fi'
    fi
}
# Подготавливает Dockerfile и собирает образ только при отсутствии готовой версии apache_phpXY.
docker_php_build() {
    local release=${docker_legacy[$1]} checksum build=$tmp/docker${1/./}
    mkdir "$build"
    if [[ $release ]]; then
        packages ca-certificates wget
        php_release "$release"
        php_source "$release" "$build"
        cat > "$build/Dockerfile" <<'EOF'
FROM debian:jessie
RUN echo 'deb http://archive.debian.org/debian jessie main' > /etc/apt/sources.list && \
    apt-get -o Acquire::Check-Valid-Until=false update && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    apache2 apache2-dev build-essential libxml2-dev libssl-dev libcurl4-openssl-dev \
    libpng-dev libjpeg-dev libldap2-dev libmcrypt-dev zlib1g-dev && \
    a2dismod mpm_event && a2enmod mpm_prefork rewrite && a2dissite 000-default
COPY php.tar.gz /tmp/
RUN mkdir /tmp/src && cd /tmp/src && tar xzf ../php.tar.gz --strip-components=1 && \
    ./configure --with-apxs2=/usr/bin/apxs --with-config-file-path=/etc \
    --with-libdir=lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH) \
    --with-openssl --with-curl --with-zlib --with-gd --with-jpeg-dir=/usr \
    --with-ldap --with-mcrypt --enable-mbstring --enable-zip --with-mysqli=mysqlnd \
    --with-mysql=mysqlnd --with-pdo-mysql=mysqlnd && make -j2 && make install && \
    cp php.ini-production /etc/php.ini && cd / && rm -rf /tmp/src /tmp/php.tar.gz && \
    echo 'IncludeOptional /etc/httpd/conf.d/*.conf' >> /etc/apache2/apache2.conf
EOF
    else
        cat > "$build/Dockerfile" <<EOF
FROM php:$1-apache
RUN docker-php-ext-install mysqli pdo_mysql && a2enmod rewrite && a2dissite 000-default && echo 'IncludeOptional /etc/httpd/conf.d/*.conf' >> /etc/apache2/apache2.conf
EOF
    fi
    echo "RUN echo 'Listen $internal' > /etc/apache2/ports.conf" >> "$build/Dockerfile"
    if [[ $release ]]; then echo 'CMD ["/usr/sbin/apache2ctl", "-D", "FOREGROUND"]' >> "$build/Dockerfile"; fi
    docker build -t "$container" "$build"
}
# === Добавление, изменение и отключение сайтов ===
# Ищет конфигурации выбранного домена или все файлы для списка отключения.
site_files() {
    local dir f paths=()
    files=()
    for dir in "$apdir" "$ngdir" "$apdir"/docker[0-9][0-9] /etc/php/*/fpm/pool.d \
        /etc/php-fpm.d /etc/opt/remi/php*/php-fpm.d /opt/remi/php*/root/etc/php-fpm.d "$alt"/php*/etc/webserv-fpm.d; do
        if [[ $1 == list ]]; then paths+=("$dir"/*.*.conf)
        else paths+=("$dir/$site.conf"); fi
    done
    if [[ $1 == list ]]; then paths+=("$ngdir"/*.*.conf.conf-before_PHP_FPM)
    else paths+=("$ngdir/$site.PHP_FPM.conf" "$ng.conf-before_PHP_FPM"); fi
    for f in "${paths[@]}"; do
        if [[ -f $f ]]; then files+=("$f"); fi
    done
}
# Убирает конфигурации прежнего режима и перезапускает затронутые пулы или контейнеры.
cleanup_site() {
    local f tag
    for f in "${files[@]}"; do
        case $f in
            "$conf"|"$ng") [[ $mode == delete ]] || continue ;;
            "$pool"|"$dockerconf") continue ;;
        esac
        drop_config "$f"
        case $f in
            */php-fpm.d/*|*/fpm/pool.d/*|*/etc/webserv-fpm.d/*)
                apply_fpm "${f%/*}" ;;
            */docker[0-9][0-9]/*)
                tag=${f%/*}
                if has docker && docker inspect --type container "apache_php${tag##*docker}" >/dev/null 2>&1; then
                    docker restart "apache_php${tag##*docker}"
                fi ;;
        esac
    done
}
# Подключает выбранный обработчик PHP, записывает виртуальные хосты и применяет изменения веб-служб.
save_site() {
    local backend=$port pool= dockerconf= original=$mode
    case $mode in
        cgi) setup_cgi ;;
        module) setup_module ;;
        fpm) setup_fpm ;;
        docker)
            (( port == 8080 )) || fail 'Для Docker нужен Nginx перед Apache'
            ensure_docker
            docker_php "$phpver" ;;
    esac
    # Если Nginx обращается к контейнеру или PHP-FPM напрямую, системный Apache должен отвечать 403 для сайта.
    if [[ $mode == docker || ( $mode == fpm && $port == 8080 ) ]]; then mode=disabled; fi
    apache_site "$port" > "$tmp/site"
    write_config "$conf" < "$tmp/site"
    mode=$original
    if deb; then
        remember "/etc/apache2/sites-enabled/${conf##*/}"
        a2ensite "${conf##*/}"
    fi
    if (( port == 8080 )); then
        nginx_site > "$tmp/ng"
        write_config "$ng" < "$tmp/ng"
    fi
    cleanup_site
    apply_web
    printf 'Сайт %s, каталог %s, режим %s\n' "$site" "$root" "$mode"
    if [[ ! -e $root/index.php && ! -e $root/index.html && ! -e $root/index.htm ]]; then
        echo 'Стартовой страницы нет. Пока в каталоге нет index.php или index.html, возможен HTTP 403.'
    fi
}
# Проверяет, свободен ли домен, выбирает владельца и режим PHP, затем создаёт каталоги и настраивает сайт.
add_site() {
    local tip='Введите имя без https://, порта и пути. Например, example.org. Для нового сайта добавится также www.example.org.'
    while true; do
        ask site 'Домен сайта' "$tip" domain
        domain_paths
        site_files
        (( ${#files[@]} )) || break
        tip="Сайт $site уже настроен. Введите другой домен или нажмите Esc для отмены."
        screen_ready || fail "$tip"
    done
    name owner 'Владелец сайта' "Системный пользователь для файлов $site. Например, webuser. Если учётной записи нет, скрипт предложит её создать."
    if ! id "$owner" >/dev/null 2>&1; then
        yesno "Создать пользователя $owner?" "Появится системная учётная запись с домашним каталогом. Файлы сайта будут расположены в /var/www/$owner/site/$site. При отказе добавление сайта прервётся." || cancel
        useradd -m "$owner"
    fi
    site_paths
    choose_php site
    prepare_site_php
    setup_web
    site_dirs
    site_options
    save_site
}
# Извлекает владельца только из стандартного пути, совпадающего с именем домена.
site_owner() {
    local doc
    [[ -f $apdir/$1.conf ]] || return 1
    doc=$(awk '$1=="DocumentRoot" {gsub(/^"|"$/, "", $2); print $2; exit}' "$apdir/$1.conf") || return 1
    [[ $doc =~ ^/var/www/([a-zA-Z_][a-zA-Z0-9_-]*)/site/([^/]+)/?$ && ${BASH_REMATCH[2]} == "$1" ]] || return 1
    owner=${BASH_REMATCH[1]}
}
# Для смены PHP нужен виртуальный хост Apache. Отключить можно и оставшиеся конфиги других служб.
existing_site() {
    local file name reply issue note owner choice title="Выбор домена · PHP $phpver"
    local -a items=()
    local -A domains=()
    if [[ $mode == delete ]]; then
        title='Выбор домена для отключения'
        site_files list
    else
        files=("$apdir"/*.*.conf)
    fi
    for file in "${files[@]}"; do
        [[ -f $file ]] || continue
        name=${file##*/}
        name=${name%.conf-before_PHP_FPM}
        name=${name%.conf}
        if [[ ${file%/*} == "$ngdir" ]]; then name=${name%.PHP_FPM}; fi
        reply=$name issue=
        check_input domain
        [[ ! $issue && $reply == "$name" && $name != *$'\n'* ]] || continue
        domains[$name]=1
    done
    while read -r name; do
        [[ $name ]] || continue
        if site_owner "$name"; then note="Владелец — $owner"
        elif [[ $mode == delete ]]; then note='Только конфигурации'
        else continue; fi
        items+=("$name|$note")
    done < <(printf '%s\n' "${!domains[@]}" | LC_ALL=C sort)
    (( ${#items[@]} )) || fail 'Нет подходящих сайтов. Добавьте сайт через «Домены → Добавить».'
    menu "$title" "${items[@]}"
    site=${items[choice-1]%%|*}
    domain_paths
    site_files
    (( ${#files[@]} )) || fail "Конфигурация $site больше не найдена"
}
# Определяет владельца по DocumentRoot и после подтверждения пересоздаёт конфигурации с выбранной PHP.
change_site() {
    choose_php site
    existing_site
    site_owner "$site" || fail "Проверьте DocumentRoot в $conf"
    site_paths
    printf 'Будут пересозданы конфиги %s и %s\n' "$conf" "$ng"
    yesno "Пересоздать конфигурацию $site?" "PHP $phpver · $site_method. Будет заменён $conf и при наличии Nginx — $ng. Ручные изменения этих файлов будут потеряны." || cancel
    prepare_site_php
    setup_web
    site_dirs
    site_options
    save_site
}
# После подтверждения удаляет конфигурации домена. Файлы сайта и базы данных сохраняются.
delete_site() {
    local mode=delete pool= dockerconf=
    existing_site
    printf '%s\n' "${files[@]}"
    yesno "Отключить сайт $site?" "Будут удалены конфиги (${#files[@]}) и перезапущены затронутые службы. Файлы сайта и базы останутся. Список — ${files[*]}." || cancel
    if deb && [[ -L /etc/apache2/sites-enabled/$site.conf ]]; then
        remember "/etc/apache2/sites-enabled/$site.conf"
        a2dissite "$site.conf"
    fi
    cleanup_site
    apply_web
}

# === Сборка и установка альтернативных версий PHP ===
# В PHP 5.3.0–5.3.2 ещё нет встроенного FPM.
fpm_supported() { [[ $1 =~ ^(5\.[3-6]|[789]\.[0-9]+)\.[0-9]+$ && $1 != 5.3.[012] ]]; }
# Старые PHP допускают один обработчик за сборку. FPM ставим отдельно от CLI и FastCGI той же версии.
build_php() {
    local release checksum dest src branch profile flags=() base=() bin=bin/php-cgi
    [[ $build_kind != fpm ]] || bin=sbin/php-fpm
    packages ca-certificates wget
    php_release "$1"
    phpver=$release php_source_kind=built
    branch=${release%.*} dest=$alt/php$release src=$tmp/php$release
    if [[ $build_kind == fpm ]] && ! fpm_supported "$release"; then
        fail 'Встроенный PHP-FPM появился в PHP 5.3.3. Выберите более новый выпуск или FastCGI.'
    fi
    if [[ -x $dest/$bin && -s $dest/php.ini ]]; then
        echo "Уже установлен $dest/$bin"
        return 0
    fi
    # Выбираем профиль сборки и устанавливаем инструменты компиляции для текущего дистрибутива.
    build_profile "$branch"
    if deb; then
        packages build-essential pkg-config zlib1g-dev
    else
        packages gcc gcc-c++ make pkgconfig zlib-devel
    fi
    # Общие параметры задают отдельные пути к php.ini и php.d и включают поддержку MySQL.
    base=(--prefix="$dest" --with-config-file-path="$dest" --with-config-file-scan-dir="$dest/php.d"
          --with-zlib --enable-sockets --enable-mbstring --enable-pdo
          --with-mysqli=mysqlnd --with-pdo-mysql=mysqlnd --enable-session --enable-pcntl)
    if [[ $build_kind == fpm ]]; then
        base+=(--enable-fpm --disable-cgi --disable-cli --disable-phpdbg --without-pear)
    else
        base+=(--enable-cli --enable-cgi)
    fi
    if [[ $branch == 5.* ]]; then base+=(--with-mysql=mysqlnd); fi
    case $profile in
        centos)
            # Сохраняем набор расширений для прежних сборок PHP на CentOS.
            epel
            packages libxml2-devel libXpm-devel gmp-devel libicu-devel aspell-devel openssl-devel \
                libcurl-devel libjpeg-devel libpng-devel freetype-devel libtidy-devel libxslt-devel \
                libwebp-devel bzip2-devel libmcrypt-devel
            if [[ $(uname -m) == x86_64 ]]; then flags+=(--with-libdir=lib64); fi
            if [[ $branch == 5.* || $branch == 7.[01] ]]; then flags+=(--with-mcrypt); fi
            flags+=(--with-layout=PHP --with-openssl --with-pear --enable-calendar --with-gmp --enable-exif
                --with-mhash --with-bz2 --enable-zip --enable-ftp --with-iconv --enable-intl --with-icu-dir=/usr
                --with-gettext --with-pspell --with-curl --with-gd --enable-gd-native-ttf --with-jpeg-dir=/usr
                --with-png-dir=/usr --with-xpm-dir=/usr --with-freetype-dir=/usr --with-webp-dir=/usr
                --enable-shmop --enable-soap --with-xmlrpc --with-xsl --with-tidy=/usr) ;;
        full)
            # Для современных версий PHP на Debian и Ubuntu добавляем библиотеки для HTTPS, графики, XML и архивов.
            packages libxml2-dev libssl-dev libcurl4-openssl-dev libonig-dev libzip-dev libsqlite3-dev \
                libicu-dev libxslt1-dev libpng-dev libjpeg-dev libwebp-dev libfreetype-dev libbz2-dev libgmp-dev libtidy-dev
            flags+=(--with-openssl --with-curl --with-zip --with-bz2 --with-gmp --with-tidy --with-xsl
                --enable-gd --with-jpeg --with-freetype --with-webp --enable-intl --enable-soap
                --enable-calendar --enable-exif --enable-ftp --enable-bcmath --enable-shmop) ;;
        minimal)
            # У старых интерпретаторов OpenSSL, ICU и GD несовместимы с новыми системными библиотеками.
            echo "PHP $release — минимальная сборка с MySQL, без OpenSSL, GD, ICU и cURL."
            flags+=(--disable-all --disable-mbregex --enable-filter --enable-ctype --enable-tokenizer --enable-bcmath)
            if [[ $branch == [57].* ]]; then flags+=(--enable-json); fi ;;
    esac
    # Распаковываем проверенный архив во временный каталог. В каталоге установки остаётся отдельный набор настроек.
    mkdir -p "$src" "$dest/php.d"
    php_source "$release" "$src"
    tar -xzf "$src/php.tar.gz" -C "$src" --strip-components=1
    # Смена рабочего каталога и параметры компилятора действуют только внутри этой сборки.
    (
        cd "$src"
        if deb && [[ $profile == minimal ]]; then
            export CFLAGS='-O2 -std=gnu11 -fcommon -Wno-error=implicit-function-declaration -Wno-error=incompatible-pointer-types'
        fi
        ./configure "${flags[@]}" "${base[@]}"
        make
        if [[ $build_kind == fpm ]]; then
            # Ставим только FPM, чтобы не заменить ранее собранные CLI и FastCGI.
            install -D -m 755 sapi/fpm/php-fpm "$dest/$bin"
        else
            make install
        fi
    )
    # Общий php.ini этого выпуска сохраняется при добавлении второго обработчика.
    if [[ ! -s $dest/php.ini ]]; then cp "$src/php.ini-production" "$dest/php.ini"; fi
    "$dest/$bin" -v
    rm -rf -- "$src"
    printf 'Готово — %s/%s\n' "$dest" "$bin"
}
# Выбирает набор расширений по ОС и ветке PHP с учётом совместимости системных библиотек.
build_profile() {
    case "$family:$1" in
        deb:[57].*|deb:8.0|deb:8.0.*) profile=minimal ;;
        deb:*) profile=full ;;
        rpm:5.*|rpm:7.[0-3]|rpm:7.[0-3].*) profile=centos ;;
        *) profile=minimal ;;
    esac
}
# Предлагает последний релиз ветки, точную версию или прежние сборки CentOS.
build_menu() {
    local mode_from=$1 choice v selected=() options=() targets=()
    mapfile -t targets < <(
        { printf '%s\n' "${branches[@]}"; printf '%s\n' "${!catalog[@]}" | cut -d, -f2; } |
            grep -E '^[0-9]+\.[0-9]+$' | sort -Vru
    )
    for v in "${targets[@]}"; do options+=("PHP $v|Последний релиз ветки"); done
    options+=('Точная версия|Указать X.Y.Z' 'Старые сборки CentOS|Изначальные версии')
    if [[ $mode_from == alt ]]; then options+=('Собрать все ветки|По релизу из каждой'); fi
    menu 'Сборка PHP на хосте' "${options[@]}"
    if (( choice <= ${#targets[@]} )); then selected=("${targets[choice-1]}")
    elif (( choice == ${#targets[@]}+1 )); then
        ask v 'Точный номер PHP' 'Например, 8.4.1 или 5.6.9. Архив должен быть опубликован на PHP.net.' php_version
        selected=("$v")
    elif (( choice == ${#targets[@]}+2 )); then
        if [[ $mode_from == alt ]]; then menu 'Архив PHP' "${legacy[@]}" 'Собрать все'
        else menu 'Архив PHP' "${legacy[@]}"; fi
        if (( choice > ${#legacy[@]} )); then selected=("${legacy[@]}"); else selected=("${legacy[choice-1]}"); fi
    else selected=("${targets[@]}"); fi
    if [[ $mode_from == site ]]; then
        phpver=${selected[0]}
        options=(FastCGI)
        if [[ $phpver != *.*.* ]] || fpm_supported "$phpver"; then options+=(PHP-FPM); fi
        menu "Режим PHP $phpver · исходники" "${options[@]}"
        if (( choice == 1 )); then mode=cgi; else mode=fpm; fi
        site_method="${options[choice-1]} · исходники"
        php_source_kind=source
        if [[ ${catalog[$mode,$phpver]} == built ]]; then php_source_kind=built; fi
    else
        confirm_build "${selected[@]}"
    fi
}
# Сборка начинается только после выбора домена и подтверждения изменения сайта.
prepare_site_php() {
    local build_kind=$mode
    if [[ $php_source_kind == source ]]; then confirm_build "$phpver"; fi
}
# Предупреждает об ограничениях выбранных версий и после подтверждения собирает их по очереди.
confirm_build() {
    local v profile limited=() target='CLI и FastCGI' hint choice
    if [[ $build_kind == alt ]]; then
        menu 'Что собрать на хосте?' 'CLI и FastCGI' 'PHP-FPM|Отдельная служба на выпуск'
        if (( choice == 2 )); then build_kind=fpm; else build_kind=cgi; fi
    fi
    if [[ $build_kind == fpm ]]; then target=PHP-FPM; fi
    if [[ $1 == *.*.* ]]; then hint='Скрипт проверит указанные выпуски на PHP.net.'
    else hint="Скрипт найдёт на PHP.net последний выпуск каждой выбранной ветки ($*)."; fi
    hint+=" Готовую сборку для $target скрипт использует повторно. Если её нет, установит зависимости и соберёт PHP в /opt/alt.php на сервере. Системная PHP останется прежней."
    if [[ $build_kind == fpm ]]; then hint+=' Служба запускается при подключении сайта.'; fi
    for v; do
        build_profile "$v"
        if [[ $profile == minimal ]]; then limited+=("$v"); fi
    done
    if (( ${#limited[@]} )); then
        hint+=" Для PHP ${limited[*]} доступна минимальная сборка с MySQL, без OpenSSL, GD, ICU и cURL."
    fi
    yesno "Собрать PHP $*?" "$hint Старые ветки могут содержать уязвимости и не собраться с системным компилятором." || cancel
    for v; do build_php "$v"; done
}
# Ставит пакеты Remi для параллельной работы версий PHP без замены общего модуля Apache.
rpm_parallel() {
    local tag=php${phpver/./} suffix=cli
    [[ $1 != fpm ]] || suffix=fpm
    packages "$tag-php-$suffix" "$tag-php-mbstring" "$tag-php-mysqlnd" "$tag-php-xml" "$tag-php-gd"
}
# Второй экран показывает источники пакетов, Docker и сборки именно выбранной ветки.
# Нулевой choice возвращает в список версий, не начиная установку.
alternative_mode() {
    local v=$1 k label note release source action build_kind choices=() modes=() handlers=(cgi fpm)
    local title="Установка PHP ${1/all/всех версий}"
    if [[ $kind == site ]]; then title="Режим PHP $v для сайта"; handlers+=(module); fi
    if [[ $v == all ]]; then
        choices=('FastCGI|Пакеты или сборка' 'PHP-FPM|Пакеты или сборка' 'Docker|По контейнеру на ветку')
        modes=(cgi fpm docker)
    else
        for k in "${handlers[@]}"; do
            php_label "$k"
            if [[ $kind == site && ${catalog[native,$v]} ]]; then
                if [[ ${present[native-$k,$v]} ]]; then note='Уже установлен'; else note='Установить'; fi
                choices+=("$label · система|$note") modes+=("native-$k")
            fi
            source=${catalog[$k,$v]}
            [[ $source && $source != source ]] || continue
            if [[ $source == scl ]]; then
                label+=' · Remi'
                if [[ ${present[$k,$v]} ]]; then note='Уже установлена'; else note='Установить пакет'; fi
            else
                label+=' · APT'
                if [[ ${present[$k,$v]} ]]; then note="Установлена · $source"
                else note="Установить · $source"; fi
            fi
            if [[ $v == "$system" && $k == cgi && $source != scl ]]; then label+=' (сист.)'; fi
            choices+=("$label|$note") modes+=("$k")
        done
        if [[ ${catalog[docker,$v]} ]]; then
            php_note docker "$v"
            choices+=("Docker|${docker_problem:-$note}") modes+=(docker)
        fi
        for k in cgi fpm; do
            php_label "$k"
            choices+=("$label · исходники|Последний выпуск") modes+=("build-$k")
        done
        # Точный выпуск можно подключить к сайту или собрать для него второй обработчик.
        for release in "${releases[@]}"; do
            [[ $release == "$v".* ]] || continue
            for k in cgi fpm; do
                if [[ $k == fpm ]] && ! fpm_supported "$release"; then continue; fi
                php_label "$k"
                if [[ ${present[$k,$release]} ]]; then
                    choices+=("$label $release|Собрано из исходников") modes+=("ready-$k-$release")
                else
                    choices+=("$label $release|Собрать этот выпуск") modes+=("build-$k-$release")
                fi
            done
        done
    fi
    pick Назад "$title" "${choices[@]}"
    (( choice )) || return 0
    action=${modes[choice-1]}
    # Для сайта возвращаем выбранный обработчик. Установкой займётся настройка сайта.
    if [[ $kind == site ]]; then
        phpver=$v site_method=${choices[choice-1]%%|*}
        case $action in
            native-*) mode=${action#native-} php_source_kind=native ;;
            ready-*|build-*)
                k=${action#*-}
                mode=${k%%-*}
                if [[ $k == *-* ]]; then phpver=${k#*-}; fi
                if [[ $action == ready-* ]]; then
                    php_source_kind=built
                    php_label "$mode"; site_method="$label · готовая сборка"
                else php_source_kind=source; fi ;;
            *) mode=$action php_source_kind=${catalog[$action,$v]} ;;
        esac
        return 0
    fi
    case $action in
        ready-*)
            echo "PHP ${action##*-} уже собрана. Подключите её в разделе «Домены»." ;;
        build-*)
            k=${action#build-}
            build_kind=${k%%-*}
            if [[ $k == *-* ]]; then v=${k#*-}; fi
            confirm_build "$v" ;;
        *)
            if [[ $v != all && $action != docker && ${present[$action,$v]} ]]; then
                php_label "$action"
                yesno "Проверить расширения $label для PHP $v?" 'Обработчик уже установлен. Скрипт запросит только недостающие пакеты. Если они не нужны, выберите «Нет».' || { choice=0; return 0; }
            fi
            install_php_set "$action" "$v" ;;
    esac
}
# Для отсутствующих пакетов отдельно подтверждаем сборку. Готовые локальные выпуски пропускаем.
install_php_set() {
    local k=$1 requested=$2 v list=() builds=() label mode=all build_kind=$1
    for v in "${versions[@]}"; do
        [[ $requested == all || $requested == "$v" ]] || continue
        [[ ${catalog[$k,$v]} && ${catalog[$k,$v]} != built ]] || continue
        if [[ ${catalog[$k,$v]} == source ]]; then builds+=("$v"); else list+=("$v"); fi
    done
    (( ${#list[@]} + ${#builds[@]} )) || fail 'В выбранном режиме нет версий для установки'
    php_label "$k"
    if (( ${#list[@]} )) && [[ $requested == all || $requested == 5.* || $requested == 7.* || $requested == 8.[01] ]]; then
        local hint='Список может включать устаревшие ветки без поддержки PHP.net. Используйте их только для совместимости.'
        if [[ $k != docker ]] && deb; then
            hint="Скрипт запросит у APT только недостающие пакеты и расширения. Для совместимости зависимостей APT может обновить связанные пакеты. $hint"
        fi
        yesno "Подготовить $label для PHP ${list[*]}?" "$hint Установка нескольких версий потребует дополнительного места." || cancel
    fi
    if (( ${#builds[@]} )); then confirm_build "${builds[@]}"; fi
    if [[ $k == docker ]]; then ensure_docker; fi
    for phpver in "${list[@]}"; do
        printf 'PHP %s — %s\n' "$phpver" "$label"
        if [[ $k == docker ]]; then docker_php "$phpver"
        elif deb; then php_packages "php$phpver-$k"
        else rpm_parallel "$k"; fi
    done
}
# Открывает общий каталог альтернативных версий PHP в разделе «Сервер и утилиты».
alternative_php() { choose_php alt; }
# Подбирает ionCube Loader по архитектуре и ветке PHP и подключает его через отдельные файлы 00-ioncube.ini.
ioncube() {
    local arch dir v loader count=0
    case $(uname -m) in
        x86_64) arch=x86-64 ;; i?86) arch=x86 ;; aarch64) arch=aarch64 ;;
        *) fail 'Неизвестная архитектура ionCube' ;;
    esac
    packages ca-certificates wget
    wget -O "$tmp/loader.tgz" "https://downloads.ioncube.com/loader_downloads/ioncube_loaders_lin_$arch.tar.gz"
    tar -xzf "$tmp/loader.tgz" -C "$tmp"
    mkdir -p "$alt/ioncube"
    for dir in "$alt"/php*/php.d /etc/php/*/cgi/conf.d; do
        [[ -d $dir ]] || continue
        if [[ $dir == /etc/php/* ]]; then
            v=${dir#/etc/php/}; v=${v%%/*}
        else
            v=${dir#"$alt"/php}; v=${v%.*}
        fi
        loader=ioncube_loader_lin_$v.so
        if [[ ! -f $tmp/ioncube/$loader ]]; then echo "Нет ionCube для $v"; continue; fi
        install -m 755 "$tmp/ioncube/$loader" "$alt/ioncube/"
        write_config "$dir/00-ioncube.ini" <<< "zend_extension=$alt/ioncube/$loader"
        ((++count))
    done
    (( count )) || fail 'Нет подходящих версий PHP CGI'
    if [[ -f $ports ]]; then "$actl" -t; restart_checked "$apache"; fi
}

# === MySQL, MariaDB и phpMyAdmin ===
# Читает выпуск пакета из APT без эпохи Debian и номера сборки.
db_candidate() {
    LC_ALL=C apt-cache policy "$1" | awk '$1=="Candidate:" {print $2}' |
        sed -nE 's/^([0-9]+:)?([0-9]+\.[0-9]+(\.[0-9]+)*).*/\2/p'
}
# Получает индексы и ключи по HTTPS. Установка и проверка подписей остаются за APT.
db_fetch() {
    if has curl; then curl -fsSL --proto '=https' --connect-timeout 5 --max-time 12 --retry 1 --retry-max-time 18 "$1"
    elif has wget; then wget --https-only -q -T 12 -t 2 -O - "$1"
    else return 1; fi
}
# Ищет выпуски сервера в индексах для конкретной ОС и архитектуры. Индексы веток читаются параллельно.
db_repo_versions() {
    local base=$uri arch component v release entries=() choices=() choice
    arch=$(dpkg --print-architecture)
    ui_work "Проверка версий $engine для $suite ($arch)"
    if [[ $engine == MySQL ]]; then
        db_fetch "$base/dists/$suite/Release" > "$tmp/db-index" || fail "Нет доступа к $base для $suite"
        mapfile -t entries < <(awk -v arch="$arch" '$2>0 && $3 ~ ("^mysql-([0-9]+\\.[0-9]+(-lts)?|innovation)/binary-" arch "/Packages.gz$") {split($3,a,"/");print a[1]}' "$tmp/db-index" | sort -u)
    else
        db_fetch "$base/" > "$tmp/db-index" || fail "Нет доступа к $base"
        mapfile -t entries < <(sed -nE 's/^.*href="([0-9]+\.[0-9]+)\/".*/\1/p' "$tmp/db-index" | sort -Vru | head -20)
    fi
    for v in "${entries[@]}"; do
        (
            if [[ $engine == MySQL ]]; then component=$v
            else component=main; uri=$base/$v/$os; fi
            db_fetch "$uri/dists/$suite/$component/binary-$arch/Packages.gz" > "$tmp/$v.gz" 2>/dev/null &&
                gzip -dc "$tmp/$v.gz" 2>/dev/null | awk -v p="$pkg" '$1=="Package:" {ok=($2==p)}
                ok && $1=="Version:" && tolower($2) !~ /alpha|beta|rc([0-9+~-]|$)/ {
                    sub(/^[0-9]+:/,"",$2); sub(/[^0-9.].*/,"",$2)
                    if ($2 ~ /^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$/) print $2
                }' | sort -Vru > "$tmp/db-$v" || : > "$tmp/db-$v"
        ) &
    done
    wait
    local rows=() title="СУБД · $engine на хосте · $suite"
    for v in "${entries[@]}"; do
        if read -r release < "$tmp/db-$v"; then rows+=("$release $v")
        else title="СУБД · $engine · часть веток недоступна"; fi
    done
    (( ${#rows[@]} )) || fail "Нет доступных пакетов $engine для $suite ($arch). Проверьте доступ к $base или выберите Docker."
    mapfile -t rows < <(printf '%s\n' "${rows[@]}" | sort -Vru)
    for v in "${rows[@]}"; do choices+=("$engine ${v% *}|APT · ${v#* }"); done
    menu "$title" "${choices[@]}"
    read -r selected v <<< "${rows[choice-1]}"
    if [[ $engine == MySQL ]]; then component_name=$v
    else uri=$base/$v/$os; component_name=main; fi
}
# Включает только выбранную ветку. Ключ ограничен одним источником и проверяется по отпечатку.
db_repo() {
    local engine=$1 uri key_url fingerprint suite selected component_name pkg
    local src=/etc/apt/sources.list.d/webserv-db.sources key=/etc/apt/keyrings/webserv-db.gpg
    local old=${#saved[@]}
    apt_suite
    if [[ $engine == MySQL ]]; then
        uri=https://repo.mysql.com/apt/$os pkg=mysql-community-server unit=mysql
        key_url=https://repo.mysql.com/RPM-GPG-KEY-mysql-2025
        fingerprint=BCA43417C3B485DD128EC6D4B7B3B788A8D3785C
    else
        uri=https://deb.mariadb.org pkg=mariadb-server unit=mariadb
        key_url=https://mariadb.org/mariadb_release_signing_key.asc
        fingerprint=177F4010FE56CA3336300305F1656F24C74CD1D8
    fi
    if ! has curl && ! has wget; then
        yesno 'Установить curl для получения списка версий?' 'Для чтения индексов репозитория нужен curl или wget.' || cancel
        packages ca-certificates curl
    fi
    db_repo_versions
    yesno "Установить $engine $selected на хост?" "Для $suite будет подключён источник $uri ($component_name). Он останется в APT и может изменить последующие обновления. Проверьте срок поддержки ветки. Скрипт установит сервер и запустит мастер настройки." || cancel
    [[ ! -e $src && ! -e $key ]] || fail "Уже есть $src или $key. Проверьте источники APT."
    packages ca-certificates gpg
    mkdir -p /etc/apt/keyrings
    mkdir -m 700 "$tmp/db-keys"
    db_fetch "$key_url" > "$tmp/db.asc"
    gpg --batch --homedir "$tmp/db-keys" --import "$tmp/db.asc"
    gpg --batch --homedir "$tmp/db-keys" --export "$fingerprint" > "$tmp/db.gpg"
    [[ -s $tmp/db.gpg ]] || fail "Не найден ожидаемый ключ $engine"
    write_config "$key" < "$tmp/db.gpg"
    write_config "$src" <<EOF
Types: deb
URIs: $uri/
Suites: $suite
Components: $component_name
Signed-By: $key
EOF
    apt_index force
    [[ $(db_candidate "$pkg") == "$selected" ]] || fail "APT не выбрал $engine $selected. Проверьте приоритеты и источники пакетов."
    db_label="$engine $selected"
    packages "$pkg"
    saved=("${saved[@]:0:old}")
}
# Добавляет к встроенным веткам стабильные теги X.Y и уже созданные этим скриптом контейнеры.
db_docker() {
    local image=${1,,} v name status label choice port base=13000 secret_dir=/etc/webserv-db
    local -a tags=(5.7 8.0 8.4 9.7) items=()
    local -A states=()
    if [[ $image == mariadb ]]; then tags=(5.5 10.3 10.4 10.5 10.6 10.11 11.4 11.8 12.3); base=23000; fi
    if has docker; then
        while read -r name status; do
            [[ $name == webserv-$image-* ]] || continue
            v=${name#webserv-$image-}
            [[ $v =~ ^[0-9]{1,2}\.[0-9]{1,2}$ ]] || continue
            states[$v]=$status
        done < <(timeout 5 docker ps -a --filter label=webserv.db --format '{{.Names}} {{.State}}' 2>/dev/null)
    fi
    ui_work "Версии $1 в Docker"
    mapfile -t tags < <({
        printf '%s\n' "${tags[@]}" "${!states[@]}"
        db_fetch "https://raw.githubusercontent.com/docker-library/official-images/master/library/$image" 2>/dev/null |
            awk -F '[, ]+' '/^Tags:/ {for(i=2;i<=NF;i++) print $i}' || :
    } | grep -E '^[0-9]{1,2}\.[0-9]{1,2}$' | sort -Vru)
    for v in "${tags[@]}"; do
        case ${states[$v]} in
            running) label='Контейнер запущен' ;;
            exited|created) label='Запустить контейнер' ;;
            '') label="Создать из $image:$v" ;;
            *) label="Состояние · ${states[$v]}" ;;
        esac
        items+=("$1 $v|$label")
    done
    menu "СУБД · $1 в Docker" "${items[@]}"
    v=${tags[choice-1]} name=webserv-$image-$v
    port=$((base + 100 * 10#${v%.*} + 10#${v#*.}))
    if [[ ! ${states[$v]} ]]; then
        yesno "Создать $1 $v в Docker?" "Если нужно, скрипт установит Docker. Образ $image:$v получит отдельный том $name и адрес 127.0.0.1:$port. Данные с хоста не переносятся. Старые образы могут быть недоступны или не получать исправлений." || cancel
    fi
    ensure_docker
    local file=$secret_dir/$name status_info
    if status_info=$(docker inspect --type container --format '{{index .Config.Labels "webserv.db"}} {{.State.Status}}' "$name" 2>/dev/null); then
        case $status_info in
            "$image:$v running") ;;
            "$image:$v exited"|"$image:$v created") docker start "$name" ;;
            *) fail "Проверьте состояние и метку контейнера $name" ;;
        esac
    else
        [[ ! ${states[$v]} ]] || fail "Контейнер $name больше не найден"
        if [[ -L $secret_dir || -e $file || -L $file ]] || docker volume inspect "$name" >/dev/null 2>&1; then
            fail "Уже есть том или ключ для $name. Проверьте данные перед восстановлением контейнера."
        fi
        if has ss && [[ $(ss -H -lnt "sport = :$port" 2>/dev/null) ]]; then
            fail "Порт $port занят. Освободите его или выберите другую ветку."
        fi
        if ! docker inspect --type image "$image:$v" >/dev/null 2>&1; then docker pull "$image:$v"; fi
        # Только root на хосте открывает каталог. В контейнере файл доступен процессу СУБД для чтения.
        install -d -m 700 "$secret_dir"
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$file"
        chmod 444 "$file"
        docker run -d --restart=always --name "$name" --label "webserv.db=$image:$v" \
            -p "127.0.0.1:$port:3306" -v "$name:/var/lib/mysql" -v "$file:/run/webserv-db:ro" \
            -e MYSQL_ROOT_HOST=localhost -e MYSQL_ROOT_PASSWORD_FILE=/run/webserv-db "$image:$v"
    fi
    # Временный сервер при инициализации тоже принимает SQL. Ждём основной процесс.
    client=(docker exec -i "$name" sh -ec 'case $(cat /proc/1/comm) in mysqld|mariadbd) ;; *) exit 1;; esac
        cfg=$(mktemp)
        trap "rm -f -- \"$cfg\"" EXIT
        printf "[client]\nuser=root\npassword=%s\n" "$(cat /run/webserv-db)" > "$cfg"
        if command -v mariadb >/dev/null; then bin=mariadb; else bin=mysql; fi
        "$bin" --defaults-extra-file="$cfg" "$@"' sh)
    ui_work "Ожидание запуска $name"
    local n
    for ((n=0; n<60; n++)); do
        if sql 'SELECT 1;' >/dev/null 2>&1; then
            dbhost=$(docker inspect --format '{{(index .NetworkSettings.Networks "bridge").Gateway}}' "$name")
            [[ $dbhost =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Не удалось определить адрес хоста в сети Docker'
            db_label="$1 $v · 127.0.0.1:$port"
            return 0
        fi
        sleep 2
    done
    fail "Сервер не отвечает. Проверьте docker logs $name"
}
# Существующий сервер открывается без переустановки. Вторую СУБД можно запустить отдельно.
install_db() {
    local unit=mysqld binary= version_text pkg v selected choice
    local items=() keys=()
    if has mariadbd; then binary=mariadbd
    elif has mysqld; then binary=mysqld
    elif [[ -x /usr/libexec/mysqld ]]; then binary=/usr/libexec/mysqld; fi
    if [[ $binary ]]; then
        version_text=$("$binary" --version 2>/dev/null) || version_text=
        db_label=MySQL
        if [[ $binary == mariadbd || $version_text == *MariaDB* ]]; then db_label=MariaDB; fi
        if [[ $version_text =~ [0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)? ]]; then db_label+=" ${BASH_REMATCH[0]}"; fi
        items+=("$db_label|На хосте · открыть") keys+=(host)
    elif deb; then
        apt_index
        for pkg in mariadb mysql; do
            v=$(db_candidate "$pkg-server")
            [[ $v ]] || continue
            if [[ $pkg == mysql ]]; then db_label=MySQL; else db_label=MariaDB; fi
            items+=("$db_label $v|Установить из APT") keys+=("$pkg")
        done
        items+=('MySQL на хосте|Версии из Oracle APT' 'MariaDB на хосте|Версии из MariaDB APT')
        keys+=(MySQL MariaDB)
    else
        items+=('На хосте|Версии для CentOS') keys+=(rpm)
    fi
    if ! el6; then
        items+=('MySQL в Docker|Выбрать версию' 'MariaDB в Docker|Выбрать версию')
        keys+=(docker-MySQL docker-MariaDB)
    fi
    menu 'СУБД · выбор сервера' "${items[@]}"
    selected=${keys[choice-1]}
    case $selected in
        host) return 0 ;;
        docker-*) db_docker "${selected#docker-}"; return 0 ;;
    esac
    if [[ -d /var/lib/mysql && $(ls -A /var/lib/mysql) ]]; then
        fail 'В /var/lib/mysql есть данные. Проверьте прежнюю установку или выберите Docker.'
    fi
    if [[ $selected == rpm ]]; then
        yesno 'Установить СУБД на хост?' 'Выберите ветку для CentOS. После установки скрипт запустит службу и мастер начальной настройки. Старые версии могут требовать архивных репозиториев.' || cancel
    fi
    if deb; then
        if [[ $selected == MySQL || $selected == MariaDB ]]; then
            db_repo "$selected"
        else
            db_label=${items[choice-1]%%|*}
            yesno "Установить $db_label на хост?" 'APT установит сервер и клиент из подключённых источников. Затем скрипт запустит службу и мастер начальной настройки.' || cancel
            unit=$selected
            packages "$unit-server" "$unit-client"
        fi
    elif el6; then
        menu 'MySQL' 5.1 5.5
        db_label=MySQL
        if [[ $choice == 2 ]]; then
            remi
            yum -y --enablerepo=remi install mysql mysql-server
        else
            packages mysql mysql-server
        fi
    else
        menu 'Сервер' 'MariaDB 5.5' 'MySQL 5.7'
        if [[ $choice == 1 ]]; then
            db_label='MariaDB 5.5'
            packages mariadb mariadb-server
            unit=mariadb
        else
            db_label='MySQL 5.7'
            yum -y install https://dev.mysql.com/get/mysql57-community-release-el7-9.noarch.rpm
            packages mysql-community-server mysql-community-client
            echo 'Временный пароль root записан в /var/log/mysqld.log'
        fi
    fi
    activate "$unit" start
    ui_work 'Мастер начальной настройки базы данных' 'Следуйте подсказкам СУБД. Пароли вводятся без отображения.'
    if has mariadb-secure-installation; then mariadb-secure-installation
    elif has mysql_secure_installation; then mysql_secure_installation; fi
}
# Передаёт запрос клиенту MySQL или MariaDB через stdin. При необходимости клиент сам запросит пароль root.
sql() {
    if [[ ${client[*]} == *' -p' ]]; then ui_work 'Подключение к базе данных' 'Введите пароль администратора базы данных (root).'; fi
    "${client[@]}" <<< "$1"
}
# Запрашивает и проверяет имя базы данных для запроса SQL.
db_name() {
    ask db 'Имя базы данных' 'Введите имя из латинских букв, цифр, дефисов и знаков _. Например, shop_db.' db
}
# Запрашивает пароль пользователя базы дважды и экранирует обратные косые черты и кавычки для SQL.
db_password() {
    local secret value
    new_password "Пароль для $user@$dbhost" 'Этот пароль нужен для подключения приложения к базе данных. Ввод скрыт.'
    value=$secret
    value=${value//\\/\\\\}
    password=${value//\'/\'\'}
}
# Проверяет доступ администратора и открывает меню баз данных, локальных пользователей и паролей.
database() {
    local client=(mysql -u root) user db password ver dbhost=localhost db_label=
    local hint='Введите логин без адреса. Учётная запись предназначена для приложений на этом сервере.'
    install_db
    if [[ $dbhost == localhost ]]; then
        if has mariadb; then client[0]=mariadb; fi
        if ! sql 'SELECT 1;' >/dev/null 2>&1; then client+=(-p); fi
    else
        hint="Введите логин без адреса. Для $db_label подключение с хоста идёт через шлюз Docker $dbhost."
    fi
    menu "Базы данных · $db_label" Создать Удалить 'Изменить пароль' 'Показать базы' 'Ничего не делать'
    case $choice in
        1)
            db_name
            name user 'Пользователь базы' "$hint"
            db_password
            sql "SET SESSION sql_mode='';
CREATE DATABASE \`$db\`;
CREATE USER '$user'@'$dbhost' IDENTIFIED BY '$password';
GRANT ALL PRIVILEGES ON \`${db//_/\\_}\`.* TO '$user'@'$dbhost';" ;;
        2)
            sql 'SHOW DATABASES; SELECT User,Host FROM mysql.user;'
            db_name
            name user 'Пользователь базы' "$hint"
            yesno "Удалить базу $db и пользователя $user@$dbhost?" 'Будут безвозвратно удалены все таблицы и учётная запись, включая доступ этой записи к другим базам. Проверьте резервную копию.' || cancel
            sql "DROP DATABASE \`$db\`; DROP USER '$user'@'$dbhost';" ;;
        3)
            name user 'Пользователь базы' "$hint"
            db_password
            ver=$("${client[@]}" -Ns -e 'SELECT VERSION()')
            # Для старых версий MySQL и MariaDB меняем пароль через SET PASSWORD, для остальных используем ALTER USER.
            if [[ $ver == 5.[0-6].* || $ver == 5.*MariaDB* || $ver == 10.[01].*MariaDB* ]]; then
                sql "SET SESSION sql_mode=''; SET PASSWORD FOR '$user'@'$dbhost'=PASSWORD('$password');"
            else
                sql "SET SESSION sql_mode=''; ALTER USER '$user'@'$dbhost' IDENTIFIED BY '$password';"
            fi ;;
        4) sql 'SHOW DATABASES;' ;;
        5) cancel ;;
    esac
}
# Разворачивает phpMyAdmin как отдельный сайт FastCGI с владельцем pma и входом через cookie.
phpmyadmin_site() {
    local site=pma alias='pma.*' owner=pma mode=cgi url secret files=()
    local servername=pma.example.com
    conf=$apdir/phpmyadmin.conf ng=$ngdir/phpmyadmin.conf
    [[ ! -e $conf && ! -e $ng && ! -e /var/www/pma/site/pma ]] || fail 'phpMyAdmin уже настроен'
    setup_web
    system_php
    if ! id pma >/dev/null 2>&1; then useradd -M pma; fi
    site_paths
    site_options
    packages ca-certificates wget openssl
    if deb; then packages "php$phpver-ldap"; fi
    case $phpver in
        5.[34]) url=4.1.12 ;;
        5.*|7.[01]) url=4.7.2 ;;
        *) url=latest ;;
    esac
    url="https://files.phpmyadmin.net/phpMyAdmin/$url/phpMyAdmin-$url-all-languages.tar.gz"
    wget -O "$tmp/pma.tgz" "$url"
    site_dirs
    chown root:root "$root"
    tar -xzf "$tmp/pma.tgz" --strip-components=1 -C "$root"
    if [[ -d $root/setup ]]; then chmod 000 "$root/setup"; fi
    secret=$(openssl rand -hex 16)
    write_config "$root/config.inc.php" 640 <<EOF
<?php
\$cfg['blowfish_secret'] = '$secret';
\$cfg['Servers'][1]['host'] = 'localhost';
\$cfg['Servers'][1]['auth_type'] = 'cookie';
\$cfg['UploadDir'] = \$cfg['SaveDir'] = \$cfg['TempDir'] = '$home/tmp';
\$cfg['DefaultLang'] = 'ru';
EOF
    chown root:"$group" "$root/config.inc.php"
    save_site
}

# === Виртуальные пользователи ProFTPD ===
# Настраивает вход по файлам пользователей и групп, ограничивает доступ домашним каталогом и включает журналы.
setup_ftp() {
    epel
    if deb; then packages proftpd-core; else packages proftpd proftpd-utils; fi
    mkdir -p /etc/proftpd /var/log/proftpd
    touch "$users" "$groups"
    chmod 600 "$users" "$groups"
    if ! grep -Fq "$users" "$ftpconf"; then
        remember "$ftpconf"
        sed -i -E '/^[[:space:]]*(AuthOrder|DefaultRoot|RequireValidShell|AuthUserFile|AuthGroupFile)[[:space:]]/d' "$ftpconf"
        cat >> "$ftpconf" <<EOF

<Global>
    AuthOrder mod_auth_file.c
    DefaultRoot ~
    RequireValidShell off
    AuthUserFile $users
    AuthGroupFile $groups
</Global>
LogFormat ws "%h %l %u %t %r %s %b"
ExtendedLog /var/log/proftpd/access.log WRITE,READ ws
ExtendedLog /var/log/proftpd/auth.log AUTH ws
SystemLog /var/log/proftpd/proftpd.log
TransferLog /var/log/proftpd/xfer.log
EOF
    fi
}
# Добавляет или удаляет виртуальный логин, затем проверяет конфигурацию и перезапускает ProFTPD.
ftp_menu() {
    local secret
    local users=/etc/proftpd/ftpd.passwd groups=/etc/proftpd/ftpd.group user virtual path uid gid
    menu 'ProFTPD' 'Добавить пользователя' 'Удалить пользователя'
    if [[ $choice == 1 ]]; then
        name user 'Системный пользователь' 'Укажите существующего владельца файлов. Виртуальный пользователь FTP получит его права в выбранном каталоге.'
        uid=$(id -u "$user")
        gid=$(id -g "$user")
        [[ $uid != 0 ]] || fail 'Нельзя использовать root'
        name virtual 'Суффикс логина FTP' "К имени добавится префикс ${user}_. Например, при вводе upload логин будет ${user}_upload."
        virtual=${user}_$virtual
        directory "Домашний каталог $virtual" 'Полный путь к существующему каталогу. FTP-пользователь не сможет выйти за его пределы.'
        [[ -d $path ]] || fail 'Нет такого каталога'
        setup_ftp
        if grep -q "^$virtual:" "$users"; then fail 'Пользователь уже есть'; fi
        remember "$users"; remember "$groups"
        new_password "Пароль FTP для $virtual" "Для входа в каталог $path используйте этот пароль и виртуальный логин, не системный пароль $user."
        printf '%s\n' "$secret" | ftpasswd --passwd --stdin --file="$users" --name="$virtual" --uid="$uid" --gid="$gid" --home="$path" --shell=/bin/false
        unset secret
        ftpasswd --group --file="$groups" --name="$user" --gid="$gid" --member="$virtual"
    else
        awk -F: '{print $1, $6}' "$users"
        ask virtual 'Логин FTP для удаления' 'Введите полное виртуальное имя из списка, включая префикс пользователя. Каталог и файлы останутся.' ftp
        remember "$users"; remember "$groups"
        sed -i "/^$virtual:/d" "$users"
        awk -F: -v u="$virtual" 'BEGIN{OFS=":"}
          {n=split($4,a,","); $4=""; for(i=1;i<=n;i++) if(a[i]!=u) $4=$4 ($4?",":"") a[i]; if($4)print}' \
            "$groups" > "$tmp/groups"
        cat "$tmp/groups" > "$groups"
    fi
    chmod 600 "$users" "$groups"
    proftpd -t
    restart_checked proftpd
    echo "Логин FTP — $virtual"
}

# === Сетевые каталоги Samba ===
# Выводит список ресурсов или находит границы секции в smb.conf и группу доступа по пути каталога.
shares() {
    awk -v target="$1" '
    function show(){
        if(path!="" && label!="global"){
            if(target=="")print (grp?"С паролем":"Общий"), label, path, grp
            else if(path==target) print first, last, grp
        }
    }
    /^[[:space:]]*\[/ {last=NR-1; show(); first=NR; label=$0; gsub(/^[[:space:]]*\[|\].*$/,"",label); path=grp=""}
    /^[[:space:]]*path[[:space:]]*=/ {sub(/^[^=]*=[[:space:]]*/,""); sub(/[[:space:]]+$/,""); path=$0}
    /^[[:space:]]*valid users[[:space:]]*=[[:space:]]*@/ {sub(/^[^@]*@/,"");grp=$0}
    END{last=NR; show()}' "$smbconf"
}
# Добавляет пользователя в системную группу и задаёт ему отдельный пароль Samba.
samba_user() {
    name user 'Пользователь Samba' "Пользователь войдёт в группу $grp. Если его нет в системе, будет создана новая учётная запись."
    if ! id "$user" >/dev/null 2>&1; then useradd -m "$user"; fi
    usermod -aG "$grp" "$user"
    local secret
    new_password "Пароль Samba для $user" 'Задайте пароль для сетевых ресурсов. Он не меняет системный пароль Linux.'
    printf '%s\n%s\n' "$secret" "$secret" | smbpasswd -s -a "$user"
    unset secret
    smbpasswd -e "$user"
}
# Создаёт гостевой или групповой ресурс, настраивает права каталога и добавляет секцию в smb.conf.
samba_add() {
    local label guest=yes access= workgroup kind
    menu 'Доступ к каталогу Samba' 'С паролем|Только члены группы' 'Гостевой|Доступ без авторизации'
    kind=$choice
    directory 'Полный путь к каталогу' 'Например, /srv/share. Если каталога нет, скрипт создаст его для сетевого доступа.'
    ask label 'Сетевое имя' 'Под этим именем каталог будет виден в сети. Например, Documents.' share
    if ! installed samba; then
        ask workgroup 'Рабочая группа [WORKGROUP]' 'Укажите группу сети Windows. Enter оставит WORKGROUP.' workgroup
        workgroup=${workgroup:-WORKGROUP}
        if deb; then packages samba smbclient; else packages samba samba-common samba-client; fi
        remember "$smbconf"
        sed -i -E '/^[[:space:]]*workgroup[[:space:]]*=/Id; /^\[global\]/Ia\    workgroup = '"$workgroup" "$smbconf"
    fi
    [[ -z $(shares "$path") ]] || fail 'Путь уже добавлен'
    if grep -Fixq "[$label]" "$smbconf"; then fail 'Имя уже используется'; fi
    # Для ресурса с паролем разрешаем доступ только членам выбранной группы.
    if [[ $kind == 1 ]]; then
        name grp 'Группа доступа' "Члены этой системной группы получат доступ к $path. Отсутствующая группа будет создана."
        if ! getent group "$grp" >/dev/null; then groupadd "$grp"; fi
        samba_user
        guest=no access="valid users = @$grp"
    fi
    if [[ ! -d $path ]] || yesno "Изменить владельца и права каталога $path?" 'Для гостевого доступа назначается nobody и режим 755, для закрытого — выбранные пользователь и группа с режимом 2770. Права вложенных файлов сохранятся.'; then
        mkdir -p "$path"
        if [[ $guest == yes ]]; then
            chown nobody "$path"; chmod 755 "$path"
        else
            chown "$user:$grp" "$path"; chmod 2770 "$path"
        fi
    fi
    remember "$smbconf"
    if [[ $guest == yes ]]; then
        sed -i -E '/^[[:space:]]*map to guest[[:space:]]*=/Id; /^\[global\]/Ia\    map to guest = Bad User' "$smbconf"
    fi
    cat >> "$smbconf" <<EOF

[$label]
    path = $path
    $access
    guest ok = $guest
    browsable = yes
    writable = yes
    create mask = 0660
    force create mode = 0660
    directory mask = 0770
    force directory mode = 0770
EOF
    printf '\\\\%s\\%s\n' "$(hostname)" "$label"
}
# Управляет ресурсами и членством в группах. После изменений проверяет smb.conf и перезапускает службы Samba.
samba_menu() {
    local smbconf=/etc/samba/smb.conf user grp path first last record
    menu Samba 'Добавить каталог' 'Убрать каталог из доступа' 'Добавить пользователя' \
        'Удалить пользователя' 'Показать каталоги'
    case $choice in
        1) samba_add ;;
        5) shares ''; return ;;
        *)
            shares ''
            directory 'Путь к каталогу' 'Укажите полный путь из списка ресурсов Samba, например /srv/share.'
            record=$(shares "$path")
            [[ $record && $record != *$'\n'* ]] || fail 'Нужен один существующий ресурс'
            read -r first last grp <<< "$record"
            if [[ $choice == 2 ]]; then
                yesno "Убрать $path из Samba?" 'Сетевой ресурс исчезнет после перезапуска Samba. Сам каталог, его файлы и учётные записи сохранятся.' || cancel
                remember "$smbconf"
                sed -i "$first,${last}d" "$smbconf"
            else
                [[ $grp =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail 'Нужен ресурс с группой доступа'
                getent group "$grp"
                if [[ $choice == 3 ]]; then samba_user
                else
                    name user 'Пользователь' "Укажите логин для исключения из группы $grp. Это затронет все ресурсы этой группы."
                    gpasswd -d "$user" "$grp"
                    if yesno "Удалить логин Samba $user для всех ресурсов?" 'Из группы пользователь уже исключён. Да — удалить его из базы Samba. Нет — сохранить вход к остальным ресурсам.'; then smbpasswd -x "$user"; fi
                fi
            fi ;;
    esac
    testparm -s "$smbconf" >/dev/null
    restart_checked "$smb"
    restart_checked "$nmb"
}

# === OpenVPN и сертификаты Easy-RSA ===
# Показывает IPv4-адреса сервера и запрашивает адрес или DNS-имя для клиентских профилей.
vpn_endpoint() {
    ip -4 -o addr show scope global
    ask endpoint 'Адрес сервера для клиентов' 'Введите доступное клиентам IPv4 или DNS-имя без порта. Этот адрес запишется в профиль OpenVPN.' endpoint
}
# При первой установке создаёт центр сертификации и сертификат сервера, настраивает туннель и запускает OpenVPN.
vpn_install() {
    local src key value iface field
    [[ ! -e $vpn/server.conf && ! -e $rsa/pki ]] || fail 'Найдена существующая конфигурация или PKI'
    epel
    packages openvpn easy-rsa openssl
    if deb; then packages iproute2 procps; fi
    vpn_endpoint
    mkdir -p "$vpn" "$rsa"
    for src in /usr/share/easy-rsa/{,3,3.*}; do
        if [[ -x $src/easyrsa ]]; then cp -a "$src/." "$rsa/"; break; fi
    done
    [[ -x $rsa/easyrsa ]] || fail 'Не найдена Easy-RSA 3'
    cd "$rsa"
    export EASYRSA_DN=org
    for key in COUNTRY:RU PROVINCE:NW CITY:Moscow ORG:OrgName EMAIL:me@myhost.mydomain OU:MyOrganizationalUnit CN:EasyRSA; do
        case ${key%:*} in
            COUNTRY) field='Код страны из двух букв' ;; PROVINCE) field='Область или регион' ;;
            CITY) field='Город' ;; ORG) field='Организация' ;; EMAIL) field='Электронная почта' ;;
            OU) field='Подразделение' ;; CN) field='Имя центра сертификации' ;;
        esac
        ask value "$field [${key#*:}]" "Поле ${key%:*} в сертификате OpenVPN. Enter оставит значение в скобках."
        export "EASYRSA_REQ_${key%:*}=${value:-${key#*:}}"
    done
    # Создаём центр сертификации и подписываем серверный сертификат. Закрытый ключ центра остаётся в PKI.
    ./easyrsa init-pki
    ui_work 'Easy-RSA  /  Создание центра сертификации' 'Сохраните пароль ключа CA. Он понадобится для подписи и отзыва.'
    ./easyrsa build-ca
    unset EASYRSA_REQ_CN
    ./easyrsa gen-req server nopass
    ./easyrsa sign-req server server
    ./easyrsa gen-dh
    ./easyrsa gen-crl
    install -m 644 pki/{ca.crt,dh.pem,crl.pem,issued/server.crt} "$vpn/"
    install -m 600 pki/private/server.key "$vpn/"
    if deb; then openvpn --genkey secret "$vpn/ta.key"; else openvpn --genkey --secret "$vpn/ta.key"; fi
    chmod 600 "$vpn/ta.key"
    printf '%s\n' "$endpoint" > "$rsa/endpoint"
    cat > "$vpn/server.conf" <<EOF
port 1194
proto udp
dev tun
ca $vpn/ca.crt
cert $vpn/server.crt
key $vpn/server.key
dh $vpn/dh.pem
tls-auth $vpn/ta.key 0
crl-verify $vpn/crl.pem
topology subnet
server 10.8.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "route 192.168.0.0 255.255.255.0"
push "dhcp-option DNS 8.8.8.8"
push "dhcp-option DNS 8.8.4.4"
client-to-client
duplicate-cn
keepalive 10 120
persist-key
persist-tun
user nobody
group $(id -gn nobody)
status /var/log/openvpn-status.log
log-append /var/log/openvpn.log
verb 3
EOF
    if ! deb; then echo 'cipher AES-256-CBC' >> "$vpn/server.conf"; fi
    # Сохраняем пересылку IPv4 для следующих загрузок и включаем её сразу через sysctl.
    if el6; then
        echo 'net.ipv4.ip_forward = 1' >> /etc/sysctl.conf
    else
        echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/90-webserv-openvpn.conf
    fi
    sysctl -w net.ipv4.ip_forward=1
    activate "$vpn_unit"
    # Определяем внешний интерфейс для примера правил. Команды iptables ниже только выводятся на экран.
    iface=$(ip route show default | awk '$1=="default"{for (i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
    cat <<EOF
Проверьте правила межсетевого экрана. Пример для iptables (вручную)
iptables -I INPUT -p udp --dport 1194 -j ACCEPT
iptables -I FORWARD -i $iface -o tun0 -j ACCEPT
iptables -I FORWARD -i tun0 -o $iface -j ACCEPT
iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o $iface -j MASQUERADE
EOF
}
# Выпускает профиль клиента в /etc/openvpn/keys или отзывает сертификат и обновляет список отзыва на сервере.
vpn_menu() {
    local rsa=/etc/openvpn/easy-rsa vpn=/etc/openvpn vpn_unit=openvpn endpoint user dest opts=()
    if deb; then vpn=/etc/openvpn/server vpn_unit=openvpn-server@server
    elif ! el6; then vpn_unit=openvpn@server; fi
    menu OpenVPN 'Добавить пользователя' 'Отозвать сертификат'
    if [[ ! -f $vpn/server.conf && $choice == 1 ]]; then vpn_install; fi
    [[ -x $rsa/easyrsa && -f $rsa/pki/ca.crt && -f $vpn/server.conf ]] || fail 'Не найдена конфигурация OpenVPN и Easy-RSA 3'
    cd "$rsa"
    export EASYRSA_PKI=$rsa/pki
    awk -F/ '/^V/{print $NF}' pki/index.txt
    ask user 'Имя клиента OpenVPN' 'Укажите имя сертификата без расширения. Допустимы латинские буквы, цифры, дефис, точка и _.' client
    dest=/etc/openvpn/keys/$user
    if [[ $choice == 2 ]]; then
        [[ -f pki/issued/$user.crt ]] || fail 'Нет сертификата клиента'
        ui_work "Easy-RSA  /  Отзыв сертификата $user" 'Проверьте имя перед подтверждением. Потребуется ключ CA.'
        # После отзыва обновляем список недействительных сертификатов и удаляем выданные клиенту файлы с сервера.
        ./easyrsa revoke "$user"
        ./easyrsa gen-crl
        install -m 644 pki/crl.pem "$vpn/crl.pem"
        service_do "$vpn_unit" restart
        rm -f -- "$dest"/{"$user".crt,"$user".key,"$user".ovpn,ta.key,ca.crt}
        if [[ -d $dest ]]; then rmdir "$dest"; fi
        return
    fi
    if [[ -s endpoint ]]; then endpoint=$(<endpoint); else vpn_endpoint; fi
    if ! yesno "Защитить ключ клиента $user паролем?" 'При выборе Да мастер Easy-RSA запросит пароль. Он понадобится для подключения. Без пароля для входа будет достаточно файлов клиента.'; then opts=(nopass); fi
    ui_work "Easy-RSA  /  Сертификат клиента $user" 'Сначала создаётся ключ клиента, затем запрос подписывается ключом CA.'
    ./easyrsa gen-req "$user" "${opts[@]}"
    ./easyrsa sign-req client "$user"
    # В каталог клиента помещаем профиль, его ключ и сертификат, общий ключ TLS и публичный сертификат центра.
    install -d -m 700 "$dest"
    install -m 600 "pki/issued/$user.crt" "pki/private/$user.key" "$vpn"/{ta.key,ca.crt} "$dest/"
    cat > "$dest/$user.ovpn" <<EOF
client
dev tun
proto udp
remote $endpoint 1194
resolv-retry infinite
nobind
persist-key
persist-tun
ca ca.crt
cert $user.crt
key $user.key
tls-auth ta.key 1
remote-cert-tls server
topology subnet
tun-mtu 1500
EOF
    if ! deb; then echo 'cipher AES-256-CBC' >> "$dest/$user.ovpn"; fi
    chmod 600 "$dest/$user.ovpn"
    echo "Файлы для клиента в $dest"
}

# === Nexus, Ansible и утилиты ===
# Запускает имеющийся контейнер Nexus или создаёт новый на порту 8081 с отдельным каталогом данных.
nexus() {
    local path
    ensure_docker
    if docker inspect --type container nexus >/dev/null 2>&1; then
        docker start nexus
    else
        directory 'Каталог данных Nexus' 'Абсолютный путь, например /srv/nexus. Нужно не менее 5 ГБ свободного места. Данные останутся здесь после остановки контейнера.'
        if [[ ! -d $path ]]; then install -d -o 200 -m 750 "$path"; fi
        [[ $(df -Pk "$path" | awk 'END{print $4}') -ge 5242880 ]] || fail 'Недостаточно места'
        docker run -d --restart=always -p 8081:8081 --name nexus -v "$path:/nexus-data" sonatype/nexus3
    fi
    docker logs --tail 5 nexus
}
# Добавляет ansible в группу администраторов, настраивает окружение и загружает репозиторий ролей.
setup_ansible() {
    local cfg=/etc/ansible/ansible.cfg repo=/etc/ansible/role_from_git
    epel
    packages ansible git sudo
    if ! id ansible >/dev/null 2>&1; then useradd -m ansible; fi
    usermod -aG "$admins" ansible
    mkdir -p /etc/ansible/roles
    touch /etc/ansible/hosts /var/log/ansible.log
    chown ansible /var/log/ansible.log
    if [[ ! -s $cfg ]] || yesno "Заменить $cfg?" "Текущий файл будет скопирован в $cfg.bak. Скрипт запишет пути инвентаря, ролей, журнала и SSH-ключа. Нет — оставить прежнюю конфигурацию."; then
        if [[ -s $cfg ]]; then cp -a "$cfg" "$cfg.bak"; fi
        write_config "$cfg" <<EOF
[defaults]
inventory = /etc/ansible/hosts
forks = 5
roles_path = /etc/ansible/roles:$repo/roles:/usr/share/ansible/roles
log_path = /var/log/ansible.log
private_key_file = /home/ansible/.ssh/id_rsa
EOF
        if yesno 'Отключить проверку SSH-ключей хостов Ansible?' 'Если отключить проверку, Ansible сможет подключиться к подменённому серверу. Выберите Нет, чтобы сохранить проверку.'; then echo 'host_key_checking = False' >> "$cfg"; fi
    fi
    # Правило sudo без пароля добавляем только после подтверждения и проверки синтаксиса через visudo.
    if yesno 'Разрешить пользователю ansible sudo без пароля?' 'Любая команда этой учётной записи сможет получить права root без подтверждения. Нет — сохранить действующие правила sudo.'; then
        echo 'ansible ALL=(ALL) NOPASSWD: ALL' > "$tmp/ansible"
        visudo -cf "$tmp/ansible"
        write_config /etc/sudoers.d/ansible 440 < "$tmp/ansible"
    fi
    if [[ ! -d $repo ]]; then git clone git@github.com:midnight47/ansible-playbook.git "$repo"; fi
    ls -la "$repo"
}
# Устанавливает Nano и Midnight Commander, добавляет в Nano подсветку конфигураций и PHP.
editors() {
    packages nano mc
    mkdir -p /usr/share/nano
    write_config /usr/share/nano/webserv.nanorc <<'EOF'
syntax "webserv" "(\.(conf|config|cfg|cnf|rc|lst|list|defs|ini|desktop|mime|types|preset|cache|seat|service|htaccess)$|(^|/)(.*crontab|mirrorlist|group|hosts|passwd|rpc|netconfig|shadow|fstab|inittab|inputrc|protocols|sudoers)$|conf.d/)"
color magenta "^.*$"
icolor brightblue "(^|[[:space:]]|=)(default|true|false|on|off|yes|no)([[:space:]]|$)"
icolor cyan "^[[:space:]]*(set[[:space:]]+)?[a-z0-9_/.%@+-]+[[:space:]]*[:=]"
color red "[0-9]+"
color brightyellow "^[[:space:]]*\[.*\]"
color brightcyan "</?[^>]+>"
color yellow ""[^"]*"" "'[^']*'"
color white "#.*$" "^;.*$"
color blue "^##.*$"
EOF
    if [[ ! -f /usr/share/nano/php.nanorc ]]; then
        write_config /usr/share/nano/php.nanorc <<'EOF'
syntax "php" "\.php[0-9s~]?$"
color brightgreen "(<\?(php)?|\?>)"
color white "[a-z_]*\("
color green "\<(var|float|global|double|bool|char|int|enum|const)\>"
color brightyellow "\<(class|new|private|public|function|for|foreach|if|while|do|else|elseif|case|default|switch)\>"
color magenta "\<(goto|continue|break|return)\>"
color brightyellow "<[^= ]*>" ""[^"]*""
color brightblue "//.*"
color brightblue start="/\*" end="\*/"
color ,green "[[:space:]]+$"
EOF
    fi
    if ! grep -Eq '^include .*nano/\*\.nanorc' /etc/nanorc "$HOME/.nanorc" 2>/dev/null; then
        echo 'include "/usr/share/nano/*.nanorc"' >> "$HOME/.nanorc"
    fi
}
# Устанавливает редактор, загрузчик и сетевые утилиты из пакетов текущего дистрибутива.
utilities() {
    if deb; then packages wget vim inetutils-telnet net-tools
    else packages wget vim-enhanced telnet yum-utils net-tools; fi
}

# === Главное меню и выполнение действий ===
# Передаёт управление выбранному модулю из раздела «Сервер и утилиты».
server_menu() {
    menu 'Сервер и утилиты' 'Альтернативные версии PHP' 'ionCube Loader' 'Nano и Midnight Commander' \
        phpMyAdmin ProFTPD Samba OpenVPN 'Ansible и роли' 'Nexus в Docker' 'wget, vim, telnet и сетевые утилиты'
    case $choice in
        1) alternative_php ;; 2) ioncube ;; 3) editors ;; 4) phpmyadmin_site ;;
        5) ftp_menu ;; 6) samba_menu ;; 7) vpn_menu ;; 8) setup_ansible ;;
        9) nexus ;; 10) utilities ;;
    esac
}
# Выполняет один пункт меню в дочерней оболочке Bash с временным каталогом и обработчиком завершения finish.
action() (
    set -eo pipefail
    umask 022
    local saved=() restarted=() built_pools=() files=() tmp choice servername= php_source_kind= phpver=
    tmp=$(mktemp -d /tmp/webserv.XXXXXXXX)
    trap finish EXIT
    trap 'exit 130' INT TERM
    case $1 in
        1)
            menu 'Домены' Добавить Удалить 'Изменить версию или режим PHP'
            case $choice in 1) add_site ;; 2) delete_site ;; 3) change_site ;; esac ;;
        2) database ;;
        3) server_menu ;;
    esac
)
# Проверяет ОС и права root, открывает интерфейс и возвращает пользователя в меню после каждого действия.
main() {
    local choice rc rows=24 cols=80 ui=auto section= status
    case ${1:-} in
        --text) ui=text ;;
        '') ;;
        *) printf 'Использование: bash %s [--text]\n' "$0" >&2; return 2 ;;
    esac
    session_locale
    detect
    (( EUID == 0 )) || fail 'Для настройки сервера нужны права root'
    ui_open
    if deb; then
        # Сохраняем состояние между действиями, но очищаем кеш при закрытии меню.
        apt_session=$(mktemp -d /var/cache/apt/webserv.XXXXXXXX) || fail 'Не удалось создать временный каталог APT'
        if screen_ready; then trap 'ui_close; rm -rf -- "${apt_session:?}"' EXIT
        else trap 'rm -rf -- "${apt_session:?}"' EXIT; fi
        chmod 711 "$apt_session" || fail 'Не удалось открыть каталог для загрузчика APT'
        apt_net=(-o Acquire::Retries=3 -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15)
    fi
    while true; do
        pick Выход "Веб-сервер  ·  $os $version" 'Домены|Сайты и версии PHP' \
            'Базы данных|MySQL и MariaDB' 'Сервер и утилиты|Установка и настройка'
        [[ $choice != 0 ]] || return 0
        # В if или || Bash отключает errexit во вложенных функциях.
        action "$choice"
        rc=$?
        case $rc in
            0) status='Готово.' ;;
            125) continue ;;
            130) return 130 ;;
            *) status="Действие прервано (код $rc)." ;;
        esac
        if screen_ready; then ui_result "$status"; else echo "$status"; fi
    done
}
# При подключении через source функции доступны без автоматического запуска главного меню.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
