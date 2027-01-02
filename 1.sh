#!/bin/bash
set -euo pipefail
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.sh | bash
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.sh | sudo bash
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.sh | bash -s -- --keys-only

usage() {
    cat <<'EOF'
Usage: 1.sh [--keys-only] [--root]

  (без аргументов)  обновить ключи, отключить вход по паролю в sshd и включить SFTP
  --keys-only, -k   обновить только authorized_keys; sshd_config, автозапуск и фаервол не трогать
  --root            разрешить цель root (ключи в /root/.ssh, PermitRootLogin prohibit-password; в Termux игнорируется)
  -h, --help        показать эту справку

Правильный запуск: sudo bash 1.sh (цель — пользователь, вызвавший sudo).
Без аргументов от root: выбирается единственный обычный пользователь; если только root — ошибка.
Нужен root (sudo) для изменения sshd_config; --keys-only работает от обычного пользователя.
В Termux настраивается автозапуск sshd (~/.termux/boot или termux-services), если его ещё нет.
EOF
}

main() {
    local keys_only=false
    local allow_root=false
    local termux_start_mode="direct"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keys-only|-k) keys_only=true ;;
            --root) allow_root=true ;;
            -h|--help) usage; return 0 ;;
            *) echo "❌ Неизвестный аргумент: $1" >&2; usage >&2; return 2 ;;
        esac
        shift
    done

    # Новые файлы сразу получают 600/700, чтобы не делать лишний chmod.
    umask 077

    # ==========================================
    # 0. Окружение и пользователь
    # ==========================================
    local is_termux=false
    if [[ -d "/data/data/com.termux" || "$(uname -o 2>/dev/null)" == "Android" || -n "${TERMUX_VERSION:-}" || "${PREFIX:-}" == *"/com.termux/"* ]]; then
        is_termux=true
        echo "ℹ️ Обнаружен Termux."
    fi

    local target_user target_group target_home
    if [[ "$is_termux" == true ]]; then
        target_user="$(id -un)"
        target_group="$(id -gn)"
        target_home="${HOME:-/data/data/com.termux/files/home}"
    else
        if [[ "$allow_root" == true ]]; then
            target_user="root"
            echo "ℹ️ Аргумент --root: цель — root."
        elif [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
            target_user="$SUDO_USER"
        elif [[ "$(id -u)" -eq 0 ]]; then
            local -a regular_users=()
            local p_name p_pw p_uid p_gid p_gecos p_home p_shell
            while IFS=: read -r p_name p_pw p_uid p_gid p_gecos p_home p_shell; do
                [[ "$p_uid" =~ ^[0-9]+$ ]] || continue
                (( p_uid >= 1000 && p_uid < 60000 )) || continue
                [[ -n "$p_home" && -d "$p_home" && "$p_home" != "/" ]] || continue
                case "$p_shell" in
                    */nologin|*/false|/bin/sync|/usr/sbin/nologin) continue ;;
                esac
                regular_users+=("$p_name")
            done < /etc/passwd

            if (( ${#regular_users[@]} == 0 )); then
                echo "❌ Запуск от root, но обычных пользователей нет (только root). Создайте пользователя, запустите через sudo от него или укажите --root." >&2
                exit 1
            elif (( ${#regular_users[@]} == 1 )); then
                target_user="${regular_users[0]}"
                echo "ℹ️ Запуск от root: выбран единственный обычный пользователь $target_user."
            else
                echo "❌ Запуск от root и найдено несколько пользователей: ${regular_users[*]}. Запустите через sudo от нужного пользователя или укажите --root." >&2
                exit 1
            fi
        else
            target_user="$(id -un)"
        fi

        if command -v getent >/dev/null 2>&1; then
            target_home="$(getent passwd "$target_user" 2>/dev/null | cut -d: -f6 || true)"
        else
            target_home=""
            local f_name f_pw f_uid f_gid f_gecos f_home f_shell
            while IFS=: read -r f_name f_pw f_uid f_gid f_gecos f_home f_shell; do
                if [[ "$f_name" == "$target_user" ]]; then
                    target_home="$f_home"
                    break
                fi
            done < /etc/passwd
        fi
        target_group="$(id -gn "$target_user")"
    fi

    if [[ -z "$target_home" || ! -d "$target_home" ]]; then
        echo "❌ Не удалось определить домашний каталог: $target_user" >&2
        exit 1
    fi

    if [[ "$keys_only" == false && "$is_termux" == false && "$(id -u)" -ne 0 ]]; then
        echo "❌ Для изменения sshd_config нужен root: запустите через sudo или с --keys-only." >&2
        exit 1
    fi

    local ssh_dir="$target_home/.ssh"
    local authorized_keys="$ssh_dir/authorized_keys"

    # ==========================================
    # Вспомогательные функции (без лишних записей на диск)
    # ==========================================
    apply_mode() {
        local expected_mode="$1"
        local path="$2"
        local current_mode
        current_mode="$(stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path" 2>/dev/null || true)"
        if [[ -n "$current_mode" && "$current_mode" != "$expected_mode" ]]; then
            chmod "$expected_mode" "$path"
            echo "✅ Исправлены права ($expected_mode): $path"
        fi
    }

    apply_owner() {
        local expected_owner_group="$1"
        local path="$2"
        if [[ "$is_termux" == false && "$(id -u)" -eq 0 ]]; then
            local current_owner_group
            current_owner_group="$(stat -c '%U:%G' "$path" 2>/dev/null || true)"
            if [[ -n "$current_owner_group" && "$current_owner_group" != "$expected_owner_group" ]]; then
                chown "$expected_owner_group" "$path"
                echo "✅ Исправлен владелец ($expected_owner_group): $path"
            fi
        fi
    }

    read_exact() {
        cat "$1" || return 1
        printf x
    }

    detect_sshd_port() {
        local cfg="$1" dir="${2:-}" port=22 line lc file
        local -a files=("$cfg")
        if [[ -n "$dir" && -d "$dir" ]]; then
            for file in "$dir"/*.conf; do
                [[ -f "$file" ]] && files+=("$file")
            done
        fi
        for file in "${files[@]}"; do
            [[ -f "$file" ]] || continue
            while IFS= read -r line || [[ -n "$line" ]]; do
                lc="${line,,}"
                if [[ "$lc" =~ ^[[:space:]]*port[[:space:]]+([0-9]+) ]]; then
                    port="${BASH_REMATCH[1]}"
                    printf '%s' "$port"
                    return 0
                fi
            done < "$file"
        done
        printf '%s' "$port"
    }

    # Возвращает команду первого активного Subsystem sftp или код 1.
    # dropin-файл, которым управляет скрипт, можно исключить из поиска.
    find_active_sftp_subsystem() {
        local main_cfg="$1" dir="$2" exclude="${3:-}" exclude2="${4:-}"
        local file line lc rest _kw _name cmd _rest
        local -a files=("$main_cfg")
        if [[ -n "$dir" && -d "$dir" ]]; then
            for file in "$dir"/*.conf; do
                [[ -f "$file" ]] || continue
                if [[ -n "$exclude" && "$file" == "$exclude" ]]; then
                    continue
                fi
                if [[ -n "$exclude2" && "$file" == "$exclude2" ]]; then
                    continue
                fi
                files+=("$file")
            done
        fi
        for file in "${files[@]}"; do
            [[ -f "$file" ]] || continue
            while IFS= read -r line || [[ -n "$line" ]]; do
                lc="${line,,}"
                if [[ "$lc" =~ ^[[:space:]]*subsystem[[:space:]]+sftp[[:space:]]+[^[:space:]] ]]; then
                    rest="${line#"${line%%[![:space:]]*}"}"
                    read -r _kw _name cmd _rest <<< "$rest"
                    printf '%s' "$cmd"
                    return 0
                fi
            done < "$file"
        done
        return 1
    }

    termux_sshd_running() {
        local prefix="$1" pid=""
        if [[ -f "$prefix/var/run/sshd.pid" ]]; then
            pid="$(cat "$prefix/var/run/sshd.pid" 2>/dev/null || true)"
            if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
                return 0
            fi
        fi
        if command -v pgrep >/dev/null 2>&1 && pgrep -x sshd >/dev/null 2>&1; then
            return 0
        fi
        return 1
    }

    write_managed_file() {
        local path="$1" mode="$2" content="$3"
        local old_content=""
        if [[ -f "$path" ]]; then
            old_content="$(read_exact "$path")"
            old_content="${old_content%x}"
        fi
        if [[ "$old_content" != "$content" ]]; then
            printf '%s' "$content" > "$path"
            echo "✅ Обновлён файл автозапуска Termux: $path"
        fi
        apply_mode "$mode" "$path"
    }

    setup_termux_autostart() {
        local prefix="$1" home="$2"
        local boot_dir="$home/.termux/boot"
        local managed_sshd_boot="$boot_dir/90-sshd.sh"
        local managed_services_boot="$boot_dir/90-termux-services.sh"
        local sv_dir="$prefix/var/service"
        local use_services=false
        if command -v sv-enable >/dev/null 2>&1 && [[ -x "$sv_dir/sshd/run" ]]; then
            use_services=true
        fi
        termux_start_mode="direct"
        if [[ "$use_services" == true && ! -e "$sv_dir/sshd/down" ]]; then
            termux_start_mode="services"
        fi

        local f existing_autostart="" services_boot=""
        if [[ -d "$boot_dir" ]]; then
            for f in "$boot_dir"/*; do
                [[ -f "$f" ]] || continue
                [[ "$f" == "$managed_sshd_boot" || "$f" == "$managed_services_boot" ]] && continue
                if grep -Ev '^[[:space:]]*#' "$f" 2>/dev/null | grep -Eq '(^|[^[:alnum:]_])(sshd|sv-enable[[:space:]]+sshd|sv[[:space:]]+up[[:space:]]+sshd)([^[:alnum:]_]|$)'; then
                    existing_autostart="$f"
                    break
                fi
                if [[ -z "$services_boot" ]] && grep -Ev '^[[:space:]]*#' "$f" 2>/dev/null | grep -Eq '(start-services\.sh|service-daemon|runsvdir)'; then
                    services_boot="$f"
                fi
            done
        fi

        if [[ -n "$existing_autostart" ]]; then
            echo "ℹ️ Автозапуск sshd в Termux уже настроен: $existing_autostart"
            if [[ "$use_services" == true && ! -e "$sv_dir/sshd/down" ]]; then
                termux_start_mode="services"
            fi
            return 0
        fi

        if [[ "$use_services" == true ]]; then
            termux_start_mode="services"
            if [[ -e "$sv_dir/sshd/down" ]]; then
                SVDIR="$sv_dir" sv-enable sshd >/dev/null 2>&1 || rm -f "$sv_dir/sshd/down"
                echo "✅ Termux: сервис sshd включён (termux-services)."
            else
                echo "ℹ️ Termux: сервис sshd уже включён (termux-services)."
            fi

            if [[ -z "$services_boot" ]]; then
                [[ -d "$boot_dir" ]] || mkdir -p "$boot_dir"
                local services_content
                services_content="$(cat <<EOF
#!${prefix}/bin/sh
# Managed by megapro17/s 1.sh: запуск termux-services при загрузке
termux-wake-lock 2>/dev/null || true
if [ -r "${prefix}/etc/profile.d/start-services.sh" ]; then
    . "${prefix}/etc/profile.d/start-services.sh"
fi
EOF
)"
                services_content+=$'\n'
                write_managed_file "$managed_services_boot" 700 "$services_content"
                echo "ℹ️ Termux: создан автозапуск termux-services; убедитесь, что Termux:Boot установлен и хотя бы раз запущен."
            else
                echo "ℹ️ Termux: запуск termux-services при загрузке уже настроен: $services_boot"
            fi

            if [[ -e "$managed_sshd_boot" ]] && grep -q 'Managed by megapro17/s 1.sh' "$managed_sshd_boot" 2>/dev/null; then
                rm -f "$managed_sshd_boot"
                echo "ℹ️ Termux: удалён устаревший прямой автозапуск sshd."
            fi
            return 0
        fi

        [[ -d "$boot_dir" ]] || mkdir -p "$boot_dir"
        local sshd_boot_content
        sshd_boot_content="$(cat <<EOF
#!${prefix}/bin/sh
# Managed by megapro17/s 1.sh: автозапуск sshd в Termux
termux-wake-lock 2>/dev/null || true
PREFIX='${prefix}'
PATH="\$PREFIX/bin:\$PATH"
if [ -f "\$PREFIX/var/run/sshd.pid" ]; then
    pid=\$(cat "\$PREFIX/var/run/sshd.pid" 2>/dev/null)
    if [ -n "\$pid" ] && kill -0 "\$pid" 2>/dev/null; then
        exit 0
    fi
fi
if command -v pgrep >/dev/null 2>&1 && pgrep -x sshd >/dev/null 2>&1; then
    exit 0
fi
exec "\$PREFIX/bin/sshd"
EOF
)"
        sshd_boot_content+=$'\n'
        write_managed_file "$managed_sshd_boot" 700 "$sshd_boot_content"
        echo "ℹ️ Termux: автозапуск sshd настроен: $managed_sshd_boot (нужен установленный и запущенный Termux:Boot)."
        if [[ -e "$managed_services_boot" ]] && grep -q 'Managed by megapro17/s 1.sh' "$managed_services_boot" 2>/dev/null; then
            rm -f "$managed_services_boot"
            echo "ℹ️ Termux: удалён устаревший автозапуск termux-services."
        fi
    }

    start_termux_sshd() {
        local prefix="$1" mode="$2"
        if termux_sshd_running "$prefix"; then
            return 0
        fi
        if [[ "$mode" == "services" ]]; then
            if command -v service-daemon >/dev/null 2>&1; then
                service-daemon start >/dev/null 2>&1 || true
            elif [[ -r "$prefix/etc/profile.d/start-services.sh" ]]; then
                ( . "$prefix/etc/profile.d/start-services.sh" >/dev/null 2>&1 || true )
            fi
            if command -v sv >/dev/null 2>&1; then
                SVDIR="$prefix/var/service" sv up sshd >/dev/null 2>&1 || true
            fi
        else
            local sshd_cmd=""
            if [[ -x "$prefix/bin/sshd" ]]; then
                sshd_cmd="$prefix/bin/sshd"
            elif command -v sshd >/dev/null 2>&1; then
                sshd_cmd="$(command -v sshd)"
            fi
            if [[ -n "$sshd_cmd" ]]; then
                "$sshd_cmd" >/dev/null 2>&1 || true
            fi
        fi
        if termux_sshd_running "$prefix"; then
            echo "✅ sshd запущен."
            return 0
        fi
        sleep 1 2>/dev/null || true
        if termux_sshd_running "$prefix"; then
            echo "✅ sshd запущен."
            return 0
        fi
        echo "⚠️ Не удалось запустить sshd автоматически — запустите вручную: sshd" >&2
        return 1
    }

    ensure_ssh_firewall() {
        local port="$1"
        local handled=false

        if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
            handled=true
            local query add label perm_changed=false
            if [[ "$port" == "22" ]]; then
                query='--query-service=ssh'
                add='--add-service=ssh'
                label='service ssh'
            else
                query="--query-port=${port}/tcp"
                add="--add-port=${port}/tcp"
                label="port ${port}/tcp"
            fi

            if ! firewall-cmd --permanent "$query" >/dev/null 2>&1; then
                if firewall-cmd --permanent "$add" >/dev/null; then
                    perm_changed=true
                else
                    echo "⚠️ firewalld: не удалось добавить $label." >&2
                fi
            fi

            if [[ "$perm_changed" == true ]]; then
                firewall-cmd --reload >/dev/null || echo "⚠️ firewalld: не удалось выполнить reload." >&2
                echo "✅ firewalld: разрешён SSH ($label)."
            elif ! firewall-cmd "$query" >/dev/null 2>&1; then
                if firewall-cmd "$add" >/dev/null; then
                    echo "✅ firewalld: SSH ($label) разрешён в runtime."
                else
                    echo "⚠️ firewalld: не удалось разрешить SSH ($label) в runtime." >&2
                fi
            else
                echo "ℹ️ firewalld: SSH ($label) уже разрешён."
            fi
        fi

        if command -v ufw >/dev/null 2>&1; then
            local ufw_status
            ufw_status="$(LC_ALL=C ufw status 2>/dev/null || true)"
            if printf '%s\n' "$ufw_status" | grep -qi '^Status: active'; then
                handled=true
                local match_re="(^|[[:space:]])(OpenSSH|${port}|${port}/tcp)([[:space:]]|$)"
                if printf '%s\n' "$ufw_status" | grep -Eq "$match_re"; then
                    echo "ℹ️ ufw: SSH (${port}/tcp) уже разрешён."
                elif ufw allow "${port}/tcp" >/dev/null; then
                    echo "✅ ufw: разрешён ${port}/tcp."
                else
                    echo "⚠️ ufw: не удалось разрешить ${port}/tcp." >&2
                fi
            fi
        fi

        if [[ "$handled" == false ]]; then
            echo "ℹ️ Активный firewalld/ufw не обнаружен — фаервол не трогал."
        fi
    }

    # ==========================================
    # 1. Ключи
    # ==========================================
    local keys=""
    if command -v curl >/dev/null 2>&1; then
        keys="$(curl -fsSL --connect-timeout 10 --max-time 30 https://github.com/megapro17.keys)" || {
            echo "❌ Ошибка: не удалось скачать ключи." >&2
            exit 1
        }
    elif command -v wget >/dev/null 2>&1; then
        keys="$(wget -q -O - -T 30 https://github.com/megapro17.keys)" || {
            echo "❌ Ошибка: не удалось скачать ключи." >&2
            exit 1
        }
    else
        echo "❌ Не найден curl или wget." >&2
        exit 1
    fi

    keys="${keys//$'\r'/}"
    keys="$(printf '%s\n' "$keys" | grep -E '^(ssh-|ecdsa-|sk-)' || true)"
    if [[ -z "$keys" ]]; then
        echo "❌ Ошибка: GitHub вернул пустой список ключей." >&2
        exit 1
    fi

    if [[ ! -d "$ssh_dir" ]]; then
        mkdir -p "$ssh_dir"
        echo "✅ Создан каталог $ssh_dir"
    fi
    apply_mode 700 "$ssh_dir"
    apply_owner "$target_user:$target_group" "$ssh_dir"

    local current_keys=""
    if [[ -f "$authorized_keys" ]]; then
        current_keys="$(cat "$authorized_keys")"
    fi

    if [[ "$current_keys" == "$keys" ]]; then
        echo "ℹ️ Ключи не изменились."
    else
        printf '%s\n' "$keys" > "$authorized_keys"
        echo "✅ Ключи обновлены."
    fi
    apply_mode 600 "$authorized_keys"
    apply_owner "$target_user:$target_group" "$authorized_keys"

    if [[ "$keys_only" == true ]]; then
        echo "ℹ️ Режим --keys-only: sshd_config не изменялся."
        return 0
    fi

    # ==========================================
    # 2. Конфигурация SSH (только key-only вход)
    # ==========================================
    local sys_prefix=""
    if [[ "$is_termux" == true ]]; then
        sys_prefix="${PREFIX:-/data/data/com.termux/files/usr}"
        sys_prefix="${sys_prefix%/}"
    fi
    local sshd_config="$sys_prefix/etc/ssh/sshd_config"
    local conf_dir="$sys_prefix/etc/ssh/sshd_config.d"
    local dropin_file="$conf_dir/00-keys-only.conf"
    local legacy_dropin_file="$conf_dir/01-keys-only.conf"

    if [[ ! -f "$sshd_config" ]]; then
        echo "❌ Не найден $sshd_config (OpenSSH server установлен?)" >&2
        exit 1
    fi

    local use_dropin=false
    if grep -Eq '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d/' "$sshd_config"; then
        use_dropin=true
    fi

    local conf_file=""
    local sftp_exclude=""
    if [[ "$use_dropin" == true ]]; then
        conf_file="$dropin_file"
        sftp_exclude="$conf_file"
    else
        conf_file="$sshd_config"
    fi

    local sftp_scan_dir=""
    if [[ "$use_dropin" == true ]]; then
        sftp_scan_dir="$conf_dir"
    fi
    local sftp_cmd="" sftp_found=false
    if sftp_cmd="$(find_active_sftp_subsystem "$sshd_config" "$sftp_scan_dir" "$sftp_exclude" "$legacy_dropin_file")"; then
        sftp_found=true
        if [[ -n "$sftp_cmd" && "$sftp_cmd" != "internal-sftp" && "$sftp_cmd" == /* && ! -x "$sftp_cmd" ]]; then
            echo "⚠️ Subsystem sftp указывает на неисполняемый путь: $sftp_cmd" >&2
        fi
    fi

    local -a desired_lines=()
    if [[ "$is_termux" == false ]]; then
        if [[ "$target_user" == "root" ]]; then
            desired_lines+=('PermitRootLogin prohibit-password')
        else
            desired_lines+=('PermitRootLogin no')
        fi
    fi
    desired_lines+=(
        'PubkeyAuthentication yes'
        'PasswordAuthentication no'
        'KbdInteractiveAuthentication no'
        'AuthenticationMethods publickey'
    )
    if [[ "$sftp_found" == false ]]; then
        desired_lines+=('Subsystem sftp internal-sftp')
    fi
    local desired_content
    desired_content="$(printf '%s\n' "${desired_lines[@]}")"
    desired_content+=$'\n'

    local old_content="" new_content="" existed_conf=false changed_conf=false

    if [[ "$use_dropin" == true ]]; then
        if [[ ! -d "$conf_dir" ]]; then
            mkdir -p "$conf_dir"
            echo "✅ Создан каталог $conf_dir"
        fi
        if [[ -f "$conf_file" ]]; then
            existed_conf=true
            old_content="$(read_exact "$conf_file")"
            old_content="${old_content%x}"
        fi
        new_content="$desired_content"
    else
        # В основном sshd_config: убираем старые активные директивы и добавляем
        # канонический блок в начало (OpenSSH берёт первое значение ключевого слова).
        conf_file="$sshd_config"
        existed_conf=true
        old_content="$(read_exact "$sshd_config")"
        old_content="${old_content%x}"

        local strip_pattern='^[[:space:]]*(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods)([[:space:]]|$)'
        if [[ "$is_termux" == false ]]; then
            strip_pattern='^[[:space:]]*(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods|permitrootlogin)([[:space:]]|$)'
        fi

        local -a kept=()
        local line lc
        while IFS= read -r line || [[ -n "$line" ]]; do
            lc="${line,,}"
            if [[ "$lc" =~ $strip_pattern ]]; then
                continue
            fi
            kept+=("$line")
        done < "$sshd_config"

        local -a new_lines=("${desired_lines[@]}")
        if [[ ${#kept[@]} -gt 0 ]]; then
            new_lines+=("${kept[@]}")
        fi
        new_content="$( {
            printf '%s\n' "${new_lines[@]}"
            printf x
        } )"
        new_content="${new_content%x}"
    fi

    if [[ "$old_content" == "$new_content" ]]; then
        echo "ℹ️ Конфигурация SSH не изменилась: $conf_file"
    else
        printf '%s' "$new_content" > "$conf_file"
        changed_conf=true
        echo "✅ Конфигурация SSH обновлена: $conf_file"
    fi

    if [[ "$use_dropin" == true ]]; then
        apply_mode 600 "$conf_file"
        if [[ "$is_termux" == false ]]; then
            apply_owner "root:root" "$conf_file"
        fi
    fi

    # ==========================================
    # 3. Проверка и применение конфигурации
    # ==========================================
    if [[ "$changed_conf" == true ]]; then
        local sshd_bin=""
        if command -v sshd >/dev/null 2>&1; then
            sshd_bin="$(command -v sshd)"
        elif [[ -x "$sys_prefix/sbin/sshd" ]]; then
            sshd_bin="$sys_prefix/sbin/sshd"
        elif [[ -x "$sys_prefix/bin/sshd" ]]; then
            sshd_bin="$sys_prefix/bin/sshd"
        elif [[ -x /usr/local/sbin/sshd ]]; then
            sshd_bin=/usr/local/sbin/sshd
        elif [[ -x /usr/sbin/sshd ]]; then
            sshd_bin=/usr/sbin/sshd
        fi

        if [[ -n "$sshd_bin" ]]; then
            if ! "$sshd_bin" -t -f "$sshd_config"; then
                echo "❌ sshd -t не прошёл, возвращаю старую конфигурацию." >&2
                if [[ "$existed_conf" == true ]]; then
                    printf '%s' "$old_content" > "$conf_file"
                else
                    rm -f "$conf_file"
                fi
                exit 1
            fi
        else
            echo "⚠️ sshd не найден — конфигурация не проверена." >&2
        fi
    fi

    if [[ "$use_dropin" == true && "$legacy_dropin_file" != "$conf_file" && -f "$legacy_dropin_file" ]]; then
        rm -f "$legacy_dropin_file"
        echo "ℹ️ Удалён устаревший drop-in: $legacy_dropin_file"
    fi

    # ==========================================
    # 3.1. Служба SSH: автозапуск и применение конфигурации
    # ==========================================
    if [[ "$is_termux" == true ]]; then
        setup_termux_autostart "$sys_prefix" "$target_home"
        if termux_sshd_running "$sys_prefix"; then
            if [[ "$changed_conf" == true ]]; then
                local sshd_pid=""
                if [[ -f "$sys_prefix/var/run/sshd.pid" ]]; then
                    sshd_pid="$(cat "$sys_prefix/var/run/sshd.pid" 2>/dev/null || true)"
                fi
                if [[ ! "$sshd_pid" =~ ^[0-9]+$ ]] && command -v pgrep >/dev/null 2>&1; then
                    sshd_pid="$(pgrep -o -x sshd 2>/dev/null || true)"
                fi
                if [[ -n "$sshd_pid" ]] && kill -HUP "$sshd_pid" 2>/dev/null; then
                    echo "✅ sshd перечитал конфигурацию."
                elif [[ "$termux_start_mode" == "services" ]] && command -v sv >/dev/null 2>&1; then
                    if SVDIR="$sys_prefix/var/service" sv restart sshd >/dev/null 2>&1; then
                        echo "✅ sshd перезапущен через termux-services."
                    else
                        echo "⚠️ Не удалось перезапустить sshd через termux-services." >&2
                    fi
                else
                    echo "⚠️ Не удалось перечитать конфигурацию sshd (SIGHUP)." >&2
                fi
            else
                echo "ℹ️ sshd уже запущен."
            fi
        else
            start_termux_sshd "$sys_prefix" "$termux_start_mode" || true
        fi
    elif command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        local ssh_unit=""
        local candidate
        for candidate in ssh.service sshd.service ssh.socket; do
            if systemctl is-active --quiet "$candidate" 2>/dev/null; then
                ssh_unit="$candidate"
                break
            fi
        done
        if [[ -z "$ssh_unit" ]]; then
            for candidate in ssh.service sshd.service ssh.socket; do
                if systemctl cat "$candidate" >/dev/null 2>&1; then
                    ssh_unit="$candidate"
                    break
                fi
            done
        fi

        if [[ -n "$ssh_unit" ]]; then
            local was_active=false
            systemctl is-active --quiet "$ssh_unit" 2>/dev/null && was_active=true

            local enabled_state=""
            enabled_state="$(systemctl is-enabled "$ssh_unit" 2>/dev/null || true)"
            case "$enabled_state" in
                enabled|static|alias) ;;
                *)
                    if systemctl enable "$ssh_unit" >/dev/null 2>&1; then
                        echo "✅ Автозапуск службы включён: $ssh_unit"
                    else
                        echo "⚠️ Не удалось включить автозапуск: $ssh_unit" >&2
                    fi
                    ;;
            esac

            if [[ "$was_active" == false ]]; then
                if systemctl start "$ssh_unit" >/dev/null 2>&1; then
                    echo "✅ Служба запущена: $ssh_unit"
                else
                    echo "⚠️ Не удалось запустить службу: $ssh_unit" >&2
                fi
            elif [[ "$changed_conf" == true ]]; then
                if [[ "$ssh_unit" == "ssh.socket" ]]; then
                    echo "ℹ️ Активен ssh.socket — новая конфигурация применится к новым подключениям."
                elif systemctl reload "$ssh_unit" >/dev/null 2>&1; then
                    echo "✅ sshd перечитал конфигурацию."
                else
                    echo "⚠️ Не удалось перезагрузить $ssh_unit — перезапустите вручную." >&2
                fi
            fi
        else
            echo "🔄 systemd-служба sshd/ssh не найдена — запустите SSH вручную."
        fi
    elif command -v service >/dev/null 2>&1; then
        if [[ "$changed_conf" == true ]]; then
            if service sshd reload >/dev/null 2>&1 || service ssh reload >/dev/null 2>&1; then
                echo "✅ sshd перечитал конфигурацию."
            else
                echo "🔄 Перезапустите SSH сервер вручную (например: systemctl restart ssh / sshd)."
            fi
        fi
    elif [[ "$changed_conf" == true ]]; then
        echo "🔄 Перезапустите SSH сервер вручную (чтобы применить конфигурацию)."
    fi

    # ==========================================
    # 4. Фаервол (firewalld / ufw)
    # ==========================================
    if [[ "$is_termux" == false ]]; then
        local ssh_port
        ssh_port="$(detect_sshd_port "$sshd_config" "$conf_dir")"
        ensure_ssh_firewall "$ssh_port"
    fi
}

main "$@"
