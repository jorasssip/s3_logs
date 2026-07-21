#!/usr/bin/env bash
set -Eeuo pipefail

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    echo "Запустите установщик через sudo." >&2
    exit 1
fi

TTY=/dev/tty
if [[ ! -r "$TTY" || ! -w "$TTY" ]]; then
    echo "Для установки требуется интерактивный терминал." >&2
    exit 1
fi

prompt() {
    local variable=$1 label=$2 default=${3-} value
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$label" "$default" >"$TTY"
    else
        printf '%s: ' "$label" >"$TTY"
    fi
    IFS= read -r value <"$TTY"
    printf -v "$variable" '%s' "${value:-$default}"
}

prompt_secret() {
    local variable=$1 label=$2 value
    printf '%s: ' "$label" >"$TTY"
    IFS= read -r -s value <"$TTY"
    printf '\n' >"$TTY"
    printf -v "$variable" '%s' "$value"
}

echo "Настройка ежедневной выгрузки логов RemnaNode в S3"
prompt S3_ENDPOINT "S3 endpoint" "https://s3.twcstorage.ru"
prompt S3_REGION "S3 region" "ru-1"
prompt S3_BUCKET "S3 bucket"
prompt S3_ACCESS_KEY "S3 access key"
prompt_secret S3_SECRET_KEY "S3 secret key (ввод скрыт)"
prompt S3_PATH "Путь внутри bucket" "remnanode-logs"

S3_ENDPOINT=${S3_ENDPOINT%/}
while [[ $S3_PATH == /* ]]; do S3_PATH=${S3_PATH#/}; done
while [[ $S3_PATH == */ ]]; do S3_PATH=${S3_PATH%/}; done

[[ $S3_ENDPOINT =~ ^https?://[^[:space:]]+$ ]] || {
    echo "Некорректный S3 endpoint." >&2
    exit 1
}
[[ $S3_BUCKET =~ ^[A-Za-z0-9._-]+$ ]] || {
    echo "Некорректное имя S3 bucket." >&2
    exit 1
}
[[ -n $S3_REGION && -n $S3_ACCESS_KEY && -n $S3_SECRET_KEY ]] || {
    echo "Region, access key и secret key не могут быть пустыми." >&2
    exit 1
}

if ! command -v apt-get >/dev/null 2>&1; then
    echo "Поддерживаются серверы Debian/Ubuntu с apt-get." >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1 \
    || ! command -v unzip >/dev/null 2>&1 \
    || ! command -v crontab >/dev/null 2>&1; then
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl unzip ca-certificates cron
fi

if ! command -v aws >/dev/null 2>&1; then
    case "$(uname -m)" in
        x86_64|amd64)  AWS_ARCH=x86_64 ;;
        aarch64|arm64) AWS_ARCH=aarch64 ;;
        *) echo "Неподдерживаемая архитектура: $(uname -m)" >&2; exit 1 ;;
    esac

    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_ARCH}.zip" \
        -o "$TMP/awscliv2.zip"
    unzip -q "$TMP/awscliv2.zip" -d "$TMP"
    "$TMP/aws/install" >/dev/null
    rm -rf "$TMP"
    trap - EXIT
fi

export AWS_ACCESS_KEY_ID=$S3_ACCESS_KEY
export AWS_SECRET_ACCESS_KEY=$S3_SECRET_KEY
export AWS_EC2_METADATA_DISABLED=true
export AWS_PAGER=""

if ! aws s3 ls "s3://$S3_BUCKET/" \
    --endpoint-url "$S3_ENDPOINT" --region "$S3_REGION" >/dev/null; then
    echo "Не удалось подключиться к s3://$S3_BUCKET/. Проверьте параметры доступа." >&2
    exit 1
fi

install -d -m 700 /opt/remnanode-s3-upload /var/lib/remnanode-s3-upload

umask 077
{
    printf 'S3_ENDPOINT=%q\n' "$S3_ENDPOINT"
    printf 'S3_REGION=%q\n' "$S3_REGION"
    printf 'S3_BUCKET=%q\n' "$S3_BUCKET"
    printf 'S3_ACCESS_KEY=%q\n' "$S3_ACCESS_KEY"
    printf 'S3_SECRET_KEY=%q\n' "$S3_SECRET_KEY"
    printf 'S3_PATH=%q\n' "$S3_PATH"
} > /opt/remnanode-s3-upload/.env
chmod 600 /opt/remnanode-s3-upload/.env

cat > /opt/remnanode-s3-upload/upload.sh <<'WORKER'
#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
source /opt/remnanode-s3-upload/.env
export AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY"
export AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
export AWS_EC2_METADATA_DISABLED=true
export AWS_PAGER=""

STATE_FILE=/var/lib/remnanode-s3-upload/uploaded.list
mkdir -p "$(dirname "$STATE_FILE")"
touch "$STATE_FILE"

IP=$(curl -fsSL --max-time 10 https://api.ipify.org 2>/dev/null \
   || curl -fsSL --max-time 10 https://ifconfig.me 2>/dev/null \
   || curl -fsSL --max-time 10 https://icanhazip.com 2>/dev/null)
IP=$(printf '%s' "$IP" | tr -d '[:space:]')
[[ $IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || {
    echo "[$(date)] нет публичного IPv4" >&2
    exit 1
}

DATE=$(date -d yesterday +%F)
PREFIX="${S3_PATH:+${S3_PATH%/}/}${IP}"

for STEM in access error; do
    SRC="/var/log/remnanode/${STEM}.log.1.gz"
    [[ -s $SRC ]] || continue

    MARKER="${STEM}-${DATE}"
    if grep -Fxq "$MARKER" "$STATE_FILE"; then
        echo "[$(date)] skip: ${MARKER} (уже выгружен)"
        continue
    fi

    if aws s3 cp "$SRC" "s3://${S3_BUCKET}/${PREFIX}/${STEM}-${DATE}.log.gz" \
        --endpoint-url "$S3_ENDPOINT" --region "$S3_REGION" --only-show-errors; then
        echo "$MARKER" >> "$STATE_FILE"
        echo "[$(date)] OK: ${STEM}-${DATE}.log.gz -> s3://${S3_BUCKET}/${PREFIX}/"
    else
        echo "[$(date)] FAIL: ${STEM}-${DATE}.log.gz" >&2
    fi
done
WORKER
chmod 700 /opt/remnanode-s3-upload/upload.sh

CRON_FILE=$(mktemp)
trap 'rm -f "$CRON_FILE"' EXIT
crontab -l 2>/dev/null | grep -vF /opt/remnanode-s3-upload/upload.sh >"$CRON_FILE" || true
echo "0 4 * * * /opt/remnanode-s3-upload/upload.sh >> /var/log/remnanode-s3-upload.log 2>&1" \
    >>"$CRON_FILE"
crontab "$CRON_FILE"
rm -f "$CRON_FILE"
trap - EXIT

if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now cron >/dev/null 2>&1 || true
elif command -v service >/dev/null 2>&1; then
    service cron start >/dev/null 2>&1 || true
fi

echo "Готово. Выгрузка выполняется ежедневно в 04:00."
echo "Назначение: s3://$S3_BUCKET/${S3_PATH:+${S3_PATH%/}/}<ip>/"
echo "Лог: /var/log/remnanode-s3-upload.log"
