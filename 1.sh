#!/bin/bash
set -euo pipefail
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.sh | bash
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.sh | sudo bash
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.sh | bash -s -- --keys-only

usage() {
    cat <<'EOF'
Usage: 1.sh [--keys-only] [--root]

  (без аргументов)  обновить ключи и отключить вход по паролю в sshd
  --keys-only, -k   обновить только authorized_keys, sshd_config и фаервол не трогать
  --root            разрешить цель root (ключи в /root/.ssh, PermitRootLogin prohibit-password)
  -h, --help        показать эту справку

Правильный запуск: sudo bash 1.sh (цель — пользователь, вызвавший sudo).
Без аргументов от root: выбирается единственный обычный пользователь; если только root — ошибка.
Нужен root (sudo) для изменения sshd_config; --keys-only работает от обычного пользователя.
EOF
}

main() {
    local keys_only=false
    local allow_root=false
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
            target_home="$(getent passwd "$target_user" | cut -d: -f6)"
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
        cat "$1"
        printf x
    }

    detect_sshd_port() {
        local cfg="$1" port=22 line lc
        while IFS= read -r line || [[ -n "$line" ]]; do
            lc="${line,,}"
            if [[ "$lc" =~ ^[[:space:]]*port[[:space:]]+([0-9]+) ]]; then
                port="${BASH_REMATCH[1]}"
                break
            fi
        done < "$cfg"
        printf '%s' "$port"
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
        sys_prefix="${PREFIX:-}"
    fi
    local sshd_config="$sys_prefix/etc/ssh/sshd_config"
    local conf_dir="$sys_prefix/etc/ssh/sshd_config.d"
    local dropin_file="$conf_dir/01-keys-only.conf"

    if [[ ! -f "$sshd_config" ]]; then
        echo "❌ Не найден $sshd_config (OpenSSH server установлен?)" >&2
        exit 1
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
    local desired_content
    desired_content="$(printf '%s\n' "${desired_lines[@]}")"
    desired_content+=$'\n'

    local use_dropin=false
    if grep -Eq '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d/' "$sshd_config"; then
        use_dropin=true
    fi

    local conf_file="" old_content="" new_content="" existed_conf=false changed_conf=false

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

    # ==========================================
    # 3.1. Служба SSH: автозапуск и применение конфигурации
    # ==========================================
    if [[ "$is_termux" == true ]]; then
        if [[ "$changed_conf" == true ]]; then
            local sshd_pid=""
            sshd_pid="$(pgrep -o -x sshd 2>/dev/null || true)"
            if [[ -n "$sshd_pid" ]]; then
                kill -HUP "$sshd_pid" 2>/dev/null || true
                echo "✅ sshd перечитал конфигурацию."
            else
                echo "ℹ️ Запустите SSH в Termux: sshd"
            fi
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
        ssh_port="$(detect_sshd_port "$sshd_config")"
        ensure_ssh_firewall "$ssh_port"
    fi
}

main "$@"
