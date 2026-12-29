#!/bin/bash
set -euo pipefail
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/2.sh | bash
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/2.sh | sudo bash
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/2.sh | bash -s -- --keys-only

usage() {
    cat <<'EOF'
Usage: 2.sh [--keys-only]

  (без аргументов)  обновить ключи и отключить вход по паролю в sshd
  --keys-only, -k   обновить только authorized_keys, sshd_config не трогать
  -h, --help        показать эту справку

Нужен root (sudo) для изменения sshd_config; --keys-only работает от обычного пользователя.
EOF
}

main() {
    local keys_only=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keys-only|-k) keys_only=true ;;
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
        if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
            target_user="$SUDO_USER"
        else
            target_user="$(id -un)"
        fi

        if command -v getent >/dev/null 2>&1; then
            target_home="$(getent passwd "$target_user" | cut -d: -f6)"
        else
            target_home="${HOME:-}"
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

        if [[ "$current_mode" != "$expected_mode" ]]; then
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

            if [[ "$current_owner_group" != "$expected_owner_group" ]]; then
                chown "$expected_owner_group" "$path"
                echo "✅ Исправлен владелец ($expected_owner_group): $path"
            fi
        fi
    }

    read_exact() {
        cat "$1"
        printf x
    }

    ensure_ssh_firewall() {
        local port="$1"
        local handled=false

        if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
            handled=true
            local perm_changed=false
            if [[ "$port" == "22" ]]; then
                if ! firewall-cmd --permanent --query-service=ssh >/dev/null 2>&1; then
                    if firewall-cmd --permanent --add-service=ssh >/dev/null; then
                        perm_changed=true
                    else
                        echo "⚠️ firewalld: не удалось добавить service ssh." >&2
                    fi
                fi
                if [[ "$perm_changed" == true ]]; then
                    firewall-cmd --reload >/dev/null || echo "⚠️ firewalld: не удалось выполнить reload." >&2
                    echo "✅ firewalld: разрешён SSH (service ssh)."
                elif ! firewall-cmd --query-service=ssh >/dev/null 2>&1; then
                    firewall-cmd --add-service=ssh >/dev/null || echo "⚠️ firewalld: не удалось разрешить SSH в runtime." >&2
                    echo "✅ firewalld: SSH разрешён в runtime."
                else
                    echo "ℹ️ firewalld: SSH уже разрешён."
                fi
            else
                local port_rule="${port}/tcp"
                if ! firewall-cmd --permanent --query-port="$port_rule" >/dev/null 2>&1; then
                    if firewall-cmd --permanent --add-port="$port_rule" >/dev/null; then
                        perm_changed=true
                    else
                        echo "⚠️ firewalld: не удалось добавить порт $port_rule." >&2
                    fi
                fi
                if [[ "$perm_changed" == true ]]; then
                    firewall-cmd --reload >/dev/null || echo "⚠️ firewalld: не удалось выполнить reload." >&2
                    echo "✅ firewalld: разрешён порт $port_rule."
                elif ! firewall-cmd --query-port="$port_rule" >/dev/null 2>&1; then
                    firewall-cmd --add-port="$port_rule" >/dev/null || echo "⚠️ firewalld: не удалось разрешить порт в runtime." >&2
                    echo "✅ firewalld: порт $port_rule разрешён в runtime."
                else
                    echo "ℹ️ firewalld: порт $port_rule уже разрешён."
                fi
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
                else
                    if ufw allow "${port}/tcp" >/dev/null; then
                        echo "✅ ufw: разрешён ${port}/tcp."
                    else
                        echo "⚠️ ufw: не удалось разрешить ${port}/tcp." >&2
                    fi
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
    if ! command -v curl >/dev/null 2>&1; then
        echo "❌ Не найден curl." >&2
        exit 1
    fi

    local keys
    keys="$(curl -fsSL --connect-timeout 10 --max-time 30 https://github.com/megapro17.keys)" || {
        echo "❌ Ошибка: не удалось скачать ключи." >&2
        exit 1
    }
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
    local sys_prefix="${PREFIX:-}"
    local sshd_config="$sys_prefix/etc/ssh/sshd_config"
    local conf_dir="$sys_prefix/etc/ssh/sshd_config.d"
    local dropin_file="$conf_dir/01-keys-only.conf"

    if [[ ! -f "$sshd_config" ]]; then
        echo "❌ Не найден $sshd_config (OpenSSH server установлен?)" >&2
        exit 1
    fi

    local -a desired_lines=()
    if [[ "$is_termux" == false ]]; then
        desired_lines+=('PermitRootLogin no')
    fi
    desired_lines+=(
        'PubkeyAuthentication yes'
        'PasswordAuthentication no'
        'KbdInteractiveAuthentication no'
        'AuthenticationMethods publickey'
    )
    local desired_conf
    desired_conf="$(printf '%s\n' "${desired_lines[@]}")"

    local use_dropin=false
    if grep -Eq '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d/' "$sshd_config"; then
        use_dropin=true
    fi

    local conf_file=""
    local old_content=""
    local existed_conf=false
    local changed_conf=false

    if [[ "$use_dropin" == true ]]; then
        conf_file="$dropin_file"
        if [[ ! -d "$conf_dir" ]]; then
            mkdir -p "$conf_dir"
            echo "✅ Создан каталог $conf_dir"
        fi
        if [[ -f "$conf_file" ]]; then
            existed_conf=true
            old_content="$(read_exact "$conf_file")"
            old_content="${old_content%x}"
        fi

        local new_content="${desired_conf}"$'\n'
        if [[ "$old_content" == "$new_content" ]]; then
            echo "ℹ️ Конфигурация SSH не изменилась: $conf_file"
        else
            printf '%s' "$new_content" > "$conf_file"
            changed_conf=true
            echo "✅ Конфигурация SSH обновлена: $conf_file"
        fi
        apply_mode 600 "$conf_file"
        if [[ "$is_termux" == false ]]; then
            apply_owner "root:root" "$conf_file"
        fi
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
        local new_content
        new_content="$( {
            printf '%s\n' "${new_lines[@]}"
            printf x
        } )"
        new_content="${new_content%x}"

        if [[ "$old_content" == "$new_content" ]]; then
            echo "ℹ️ Конфигурация SSH не изменилась: $conf_file"
        else
            printf '%s' "$new_content" > "$sshd_config"
            changed_conf=true
            echo "✅ Конфигурация SSH обновлена: $conf_file"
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

        if [[ "$is_termux" == true ]]; then
            local sshd_pid=""
            sshd_pid="$(pgrep -o -x sshd 2>/dev/null || true)"
            if [[ -n "$sshd_pid" ]]; then
                kill -HUP "$sshd_pid" 2>/dev/null || true
                echo "✅ sshd перечитал конфигурацию."
            else
                echo "ℹ️ Запустите SSH в Termux: sshd"
            fi
        elif command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet sshd 2>/dev/null; then
                if systemctl reload sshd; then
                    echo "✅ sshd перечитал конфигурацию."
                else
                    echo "⚠️ Не удалось перезагрузить sshd — перезапустите вручную." >&2
                fi
            elif systemctl is-active --quiet ssh 2>/dev/null; then
                if systemctl reload ssh; then
                    echo "✅ sshd перечитал конфигурацию."
                else
                    echo "⚠️ Не удалось перезагрузить ssh — перезапустите вручную." >&2
                fi
            else
                echo "🔄 Служба sshd/ssh не активна — перезапустите SSH вручную."
            fi
        elif command -v service >/dev/null 2>&1; then
            if service sshd reload >/dev/null 2>&1 || service ssh reload >/dev/null 2>&1; then
                echo "✅ sshd перечитал конфигурацию."
            else
                echo "🔄 Перезапустите SSH сервер вручную (например: systemctl restart ssh / sshd)."
            fi
        else
            echo "🔄 Перезапустите SSH сервер вручную (чтобы применить конфигурацию)."
        fi
    fi

    # ==========================================
    # 4. Фаервол (firewalld / ufw)
    # ==========================================
    local ssh_port=22
    local cfg_port=""
    local line lc
    while IFS= read -r line || [[ -n "$line" ]]; do
        lc="${line,,}"
        if [[ "$lc" =~ ^[[:space:]]*port[[:space:]]+([0-9]+) ]]; then
            cfg_port="${BASH_REMATCH[1]}"
            break
        fi
    done < "$sshd_config"
    if [[ -n "$cfg_port" ]]; then
        ssh_port="$cfg_port"
    fi
    ensure_ssh_firewall "$ssh_port"
}

main "$@"
