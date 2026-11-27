#!/bin/bash
# ==============================================================================
# SCRIPT DE BACKUP E REDUNDÂNCIA DO POSINAS (v2)
# Dumps MariaDB (BookStack/WordPress), configs, sync do storage com versionamento
# ==============================================================================
set -u -o pipefail

# Precisa de root: containers (ex.: AdGuard) criam arquivos que só o root lê.
if [ "$EUID" -ne 0 ]; then
    exec sudo "$0" "$@"
fi

# --- Configuração -------------------------------------------------------------
ORIGEM_STORAGE="/mnt/armazenamento"
PONTO_MONTAGEM="/mnt/hd_externo"
DESTINO_BASE="${PONTO_MONTAGEM}/Backups_PosiNAS"
DATA=$(date +%Y-%m-%d_%H-%M)
PASTA_HOJE="${DESTINO_BASE}/Snapshots/${DATA}"
PASTA_VERSOES="${DESTINO_BASE}/Storage_Versoes/${DATA}"   # arquivos apagados/alterados
SNAPSHOTS_MANTER=7
VERSOES_DIAS=30
LOCKFILE="/run/posi-backup.lock"
NTFY_URL="${NTFY_URL:-}"   # opcional, ex: https://ntfy.sh/meu-topico-secreto

ERROS=0
aviso() { echo "[!] $*"; }
falha() { echo "[✘] $*"; ERROS=$((ERROS + 1)); }
ok()    { echo "[✔] $*"; }

notificar() {
    [ -n "$NTFY_URL" ] && curl -fsS -m 10 -d "$1" "$NTFY_URL" >/dev/null 2>&1
    return 0
}

# --- Evita execuções simultâneas ---------------------------------------------
if ! exec 9>"$LOCKFILE"; then
    echo "[!] ERRO: não consegui abrir o lockfile $LOCKFILE. Abortando."
    exit 1
fi
if ! flock -n 9; then
    echo "[!] Outra execução do backup já está em andamento. Abortando."
    exit 1
fi

echo "=================================================="
echo "[+] Iniciando rotina de Backup do PosiNAS: $DATA"
echo "=================================================="

# --- 1. Pré-checagens ---------------------------------------------------------
if ! mountpoint -q "$PONTO_MONTAGEM"; then
    echo "[!] ERRO: HD Externo não está montado em $PONTO_MONTAGEM! Abortando."
    notificar "PosiNAS backup: HD externo NÃO montado. Backup abortado."
    exit 1
fi

# Proteção contra espelhar uma origem vazia/desmontada com --delete
if [ -z "$(ls -A "$ORIGEM_STORAGE" 2>/dev/null)" ]; then
    echo "[!] ERRO: $ORIGEM_STORAGE está vazio ou inacessível! Abortando para não apagar o backup."
    notificar "PosiNAS backup: origem $ORIGEM_STORAGE vazia. Backup abortado."
    exit 1
fi

mkdir -p "$PASTA_HOJE" "$DESTINO_BASE/Storage_Sincronizado" \
         "$DESTINO_BASE/Storage_Versoes" "$DESTINO_BASE/Dev_WordPress" || {
    echo "[!] ERRO ao criar diretórios de destino. Abortando."
    exit 1
}

# --- 2. Dump dos bancos -------------------------------------------------------
# Usa as variáveis de ambiente do próprio container (sem senha neste script).
dump_db() {
    local container="$1" nome="$2"
    local saida="${PASTA_HOJE}/${nome}_db_${DATA}.sql"

    if [ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" != "true" ]; then
        falha "Container '$container' não está em execução."
        return
    fi

    if docker exec "$container" sh -c '
            USR="${MYSQL_USER:-${MARIADB_USER:-}}"
            PWD_DB="${MYSQL_PASSWORD:-${MARIADB_PASSWORD:-}}"
            DB="${MYSQL_DATABASE:-${MARIADB_DATABASE:-}}"
            MYSQL_PWD="$PWD_DB" mariadb-dump --single-transaction --routines -u"$USR" "$DB"
        ' > "${saida}.tmp" 2> "${saida}.err" \
       && [ -s "${saida}.tmp" ] \
       && tail -n 5 "${saida}.tmp" | grep -q "Dump completed"; then
        mv "${saida}.tmp" "$saida" && gzip -f "$saida"
        rm -f "${saida}.err"
        ok "Dump do $nome concluído: $(basename "$saida").gz"
    else
        falha "Dump do $nome FALHOU. Detalhes: $(head -c 300 "${saida}.err" 2>/dev/null)"
        rm -f "${saida}.tmp"
    fi
}

echo "[+] 1/5 Exportando banco do BookStack..."
dump_db bookstack_db bookstack
echo "[+] 2/5 Exportando banco do WordPress..."
dump_db wordpress_db wordpress

# --- 3. Configurações ---------------------------------------------------------
echo "[+] 3/5 Compactando configurações e Docker-Composes..."
tar -czf "$PASTA_HOJE/posinas_configs_${DATA}.tar.gz" \
    --exclude='/home/mestre/wordpress/wp_data' \
    --exclude='/home/mestre/.cache' \
    /home/mestre/ \
    /etc/samba/smb.conf
rc=$?
if [ $rc -eq 0 ]; then
    ok "Configurações compactadas."
elif [ $rc -eq 1 ]; then
    aviso "tar terminou com aviso (arquivo alterado durante a leitura)."
else
    falha "tar falhou (código $rc). Algum arquivo pode ser do root ou ilegível."
fi

# --- 4. Sincronização do storage (com versionamento) --------------------------
echo "[+] 4/5 Sincronizando storage (rsync com histórico de apagados)..."
RSYNC_OPTS=(-rltDvO --no-perms --no-owner --no-group --modify-window=2)

rsync "${RSYNC_OPTS[@]}" --delete --backup --backup-dir="$PASTA_VERSOES" \
    "$ORIGEM_STORAGE/" "$DESTINO_BASE/Storage_Sincronizado/"
rc=$?
# 24 = arquivos sumiram durante a leitura (normal em sistema ativo)
if [ $rc -eq 0 ] || [ $rc -eq 24 ]; then
    ok "Storage sincronizado."
else
    falha "rsync do storage falhou (código $rc)."
fi

if [ -d "/home/mestre/wordpress" ]; then
    rsync "${RSYNC_OPTS[@]}" /home/mestre/wordpress/ "$DESTINO_BASE/Dev_WordPress/"
    rc=$?
    if [ $rc -eq 0 ] || [ $rc -eq 24 ]; then
        ok "Projeto WordPress sincronizado."
    else
        falha "rsync do WordPress falhou (código $rc)."
    fi
fi

# --- 5. Retenção --------------------------------------------------------------
echo "[+] 5/5 Aplicando política de retenção..."
SNAP_DIR="${DESTINO_BASE:?}/Snapshots"
VERS_DIR="${DESTINO_BASE:?}/Storage_Versoes"

ERROS_ANTES=$ERROS

# Mantém apenas os N snapshots mais recentes (nomes ordenáveis por data)
mapfile -t ANTIGOS < <(find "$SNAP_DIR" -mindepth 1 -maxdepth 1 -type d | sort | head -n -"$SNAPSHOTS_MANTER")
for d in "${ANTIGOS[@]}"; do
    rm -rf -- "$d" || falha "Não consegui remover snapshot antigo: $d"
done

# Remove versões antigas de arquivos apagados/alterados
find "$VERS_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +"$VERSOES_DIAS" \
    -exec rm -rf -- {} + || falha "Falha ao limpar versões antigas."

if [ "$ERROS" -eq "$ERROS_ANTES" ]; then
    ok "Retenção aplicada (${SNAPSHOTS_MANTER} snapshots, ${VERSOES_DIAS} dias de versões)."
fi

# --- Resumo -------------------------------------------------------------------
echo "=================================================="
if [ "$ERROS" -eq 0 ]; then
    echo "[✔] BACKUP CONCLUÍDO SEM ERROS."
    notificar "PosiNAS backup OK ($DATA)"
    exit 0
else
    echo "[✘] BACKUP CONCLUÍDO COM $ERROS ERRO(S). Verifique o log acima."
    notificar "PosiNAS backup com $ERROS ERRO(S) ($DATA). Verifique o log."
    exit 2
fi
