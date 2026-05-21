#!/usr/bin/env bash
#
# loggibud_setup.sh
# -----------------
# Setup completo do LoggiBUD (Loggi Benchmark for Urban Deliveries):
#   - Clona o repo oficial
#   - Cria venv Python e instala dependências
#   - Inicializa servidor OSRM (distancias reais via OSM)
#   - Baixa instâncias pré-geradas (RJ, DF, PA) OU gera novas
#     instâncias para a cidade que voce escolher (ex.: SAO PAULO)
#
# Uso:
#   ./loggibud_setup.sh prepare              # passos 1..4 (clone, venv, deps, osrm)
#   ./loggibud_setup.sh download             # baixa instâncias pré-geradas (RJ, DF, PA)
#   ./loggibud_setup.sh generate SP "sao-paulo"   # gera instâncias para São Paulo
#   ./loggibud_setup.sh all                  # prepare + download (caminho rápido)
#
# Pré-requisitos no host: git, python3 (>=3.7), pip, docker, curl, unzip
#
# Autor: gerado para Cap Melo (BR-UTM Project)
# Licença: MIT (mesma do LoggiBUD upstream)

set -euo pipefail

# ---------- Configuração ----------
WORKDIR="${WORKDIR:-$HOME/loggibud_workspace}"
#REPO_URL="https://github.com/loggi/loggibud.git"
REPO_URL="https://github.com/thnery/loggibud.git"
REPO_DIR="${WORKDIR}/loggibud"
VENV_DIR="${WORKDIR}/.venv"
DATA_DIR="${REPO_DIR}/data"
OSRM_DIR="${WORKDIR}/osrm"
OSRM_PORT="${OSRM_PORT:-5000}"
OSRM_CONTAINER="loggibud-osrm"

# OSM do Brasil (Geofabrik mantém extracts atualizados, gratuito)
OSM_PBF_URL="https://download.geofabrik.de/south-america/brazil-latest.osm.pbf"

# Versão do backend OSRM compatível com o pipeline da Loggi
OSRM_IMAGE="osrm/osrm-backend:v5.24.0"

# Cores para o output (apenas se o terminal suportar)
if [ -t 1 ]; then
    C_INFO="\033[1;34m"; C_OK="\033[1;32m"; C_WARN="\033[1;33m"; C_ERR="\033[1;31m"; C_END="\033[0m"
else
    C_INFO=""; C_OK=""; C_WARN=""; C_ERR=""; C_END=""
fi

log()  { echo -e "${C_INFO}[+]${C_END} $*"; }
ok()   { echo -e "${C_OK}[✓]${C_END} $*"; }
warn() { echo -e "${C_WARN}[!]${C_END} $*"; }
err()  { echo -e "${C_ERR}[✗]${C_END} $*" >&2; }

# ---------- Verificação de pré-requisitos ----------
check_deps() {
    log "Verificando pré-requisitos..."
    local missing=0
    for cmd in git python3 pip3 docker curl unzip; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            err "Comando '$cmd' não encontrado."
            missing=1
        fi
    done

    # Docker tem que estar rodando
    if command -v docker >/dev/null 2>&1; then
        if ! docker info >/dev/null 2>&1; then
            err "Docker está instalado mas o daemon não responde. Inicie-o: 'sudo systemctl start docker'."
            missing=1
        fi
    fi

    # Python >= 3.7
    if command -v python3 >/dev/null 2>&1; then
        py_ver=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
        py_major=$(echo "$py_ver" | cut -d. -f1)
        py_minor=$(echo "$py_ver" | cut -d. -f2)
        if [ "$py_major" -lt 3 ] || { [ "$py_major" -eq 3 ] && [ "$py_minor" -lt 7 ]; }; then
            err "Python $py_ver detectado; LoggiBUD requer >= 3.7."
            missing=1
        fi
    fi

    if [ $missing -eq 1 ]; then
        err "Instale os pré-requisitos faltantes e tente novamente."
        exit 1
    fi
    ok "Todos os pré-requisitos presentes."
}

# ---------- Clonagem do repo ----------
clone_repo() {
    mkdir -p "$WORKDIR"
    if [ -d "$REPO_DIR/.git" ]; then
        log "Repo já clonado em $REPO_DIR — fazendo pull..."
        (cd "$REPO_DIR" && git pull --ff-only) || warn "Pull falhou (sem conexão?). Continuando com a versão local."
    else
        log "Clonando LoggiBUD em $REPO_DIR..."
        git clone --depth 1 "$REPO_URL" "$REPO_DIR"
    fi
    mkdir -p "$DATA_DIR"
    ok "Repo pronto em $REPO_DIR"
}

# ---------- Setup do venv e dependências ----------
setup_venv() {
    log "Configurando virtualenv em $VENV_DIR..."
    if [ ! -d "$VENV_DIR" ]; then
        python3 -m venv "$VENV_DIR"
    fi
    # shellcheck disable=SC1091
    . "$VENV_DIR/bin/activate"
    pip install --upgrade pip wheel >/dev/null
    # O repo tem requirements.txt; se não tiver, instala o mínimo
    if [ -f "$REPO_DIR/requirements.txt" ]; then
        log "Instalando dependências de requirements.txt..."
        pip install -r "$REPO_DIR/requirements.txt"
    else
        warn "requirements.txt não encontrado; instalando deps comuns do pipeline."
        pip install numpy pandas geopandas requests tqdm shapely pydantic scikit-learn
    fi
    # Instala o próprio pacote em modo editável (necessário para os módulos loggibud.v1.*)
    pip install -e "$REPO_DIR"
    ok "Venv pronto. Ative com: source $VENV_DIR/bin/activate"
}

# ---------- Setup do OSRM ----------
setup_osrm() {
    mkdir -p "$OSRM_DIR"
    local pbf_file="$OSRM_DIR/brazil-latest.osm.pbf"
    local osrm_file="$OSRM_DIR/brazil-latest.osrm"

    # Baixa o PBF do Brasil se ainda não estiver presente (~500 MB)
    if [ ! -f "$pbf_file" ]; then
        log "Baixando OSM do Brasil (~500 MB)... isso pode levar 5-15 min."
        curl -L --fail --progress-bar -o "$pbf_file" "$OSM_PBF_URL"
        ok "OSM PBF baixado."
    else
        ok "OSM PBF já presente em $pbf_file"
    fi

    # Processa OSRM (extract, partition, customize) se ainda não houver .osrm
    if [ ! -f "$osrm_file" ]; then
        log "Pré-processando dados OSRM (extract + partition + customize)..."
        log "Aviso: cada etapa abaixo pode levar 10-60 min e consumir >8 GB de RAM."

        docker run --rm -t \
            -v "$OSRM_DIR:/data" \
            "$OSRM_IMAGE" \
            osrm-extract -p /opt/car.lua /data/brazil-latest.osm.pbf

        docker run --rm -t \
            -v "$OSRM_DIR:/data" \
            "$OSRM_IMAGE" \
            osrm-partition /data/brazil-latest.osrm

        docker run --rm -t \
            -v "$OSRM_DIR:/data" \
            "$OSRM_IMAGE" \
            osrm-customize /data/brazil-latest.osrm

        ok "OSRM pré-processado."
    else
        ok "OSRM já pré-processado."
    fi

    # Mata container antigo se houver
    if docker ps -a --format '{{.Names}}' | grep -q "^${OSRM_CONTAINER}$"; then
        log "Removendo container OSRM anterior..."
        docker rm -f "$OSRM_CONTAINER" >/dev/null
    fi

    log "Subindo container OSRM em localhost:${OSRM_PORT}..."
    docker run --rm -t -id \
        --name "$OSRM_CONTAINER" \
        -p "${OSRM_PORT}:5000" \
        -v "$OSRM_DIR:/data" \
        "$OSRM_IMAGE" \
        osrm-routed --algorithm mld /data/brazil-latest.osrm --max-table-size 10000

    # Testa o endpoint
    sleep 3
    if curl -sSf "http://localhost:${OSRM_PORT}/route/v1/driving/-46.6,-23.5;-46.7,-23.6?overview=false" >/dev/null; then
        ok "OSRM respondendo em http://localhost:${OSRM_PORT}"
    else
        err "OSRM não respondeu. Cheque 'docker logs $OSRM_CONTAINER'."
        return 1
    fi
}

# ---------- Download de instâncias pré-geradas ----------
# Atenção: a URL exata do zip oficial muda eventualmente. O quickstart.md
# do repo sempre tem o link atual (procure por "available to download here").
# Aqui tentamos primeiro a URL conhecida; se 404, instruímos o usuário.
download_prebuilt() {
    log "Tentando baixar instâncias pré-geradas (RJ, DF, PA)..."

    # URL histórica usada pela Loggi (Google Cloud Storage). Pode ter mudado.
    local candidate_urls=(
        "https://storage.googleapis.com/loggibud/cvrp-instances-1.0.zip"
        "https://storage.googleapis.com/loggibud/delivery-instances-1.0.zip"
    )

    cd "$DATA_DIR"
    local success=0
    for url in "${candidate_urls[@]}"; do
        local fname
        fname=$(basename "$url")
        log "Tentando $url ..."
        if curl -L --fail --silent --show-error -o "$fname" "$url"; then
            unzip -q -o "$fname" && rm -f "$fname"
            ok "Extraído $fname"
            success=1
        else
            warn "Falha em $url (provavelmente link desatualizado)."
        fi
    done

    if [ $success -eq 0 ]; then
        warn "Não consegui baixar os zips pré-gerados pelas URLs conhecidas."
        warn "Abra $REPO_DIR/docs/quickstart.md e procure pelo link atualizado em"
        warn "  \"The full dataset is available to download here\"."
        warn "Como alternativa, use './loggibud_setup.sh generate' para gerar instâncias localmente."
        return 1
    fi
    ok "Instâncias pré-geradas em $DATA_DIR"
    ls -1 "$DATA_DIR"
}

# ---------- Geração de instâncias para uma cidade específica ----------
# Uso: generate_for_city <UF> <city-slug>
# Ex.: generate_for_city SP sao-paulo
generate_for_city() {
    local uf="${1:-}"
    local city_slug="${2:-}"

    if [ -z "$uf" ] || [ -z "$city_slug" ]; then
        err "Uso: $0 generate <UF> <city-slug>   ex.: $0 generate SP sao-paulo"
        return 1
    fi

    # shellcheck disable=SC1091
    . "$VENV_DIR/bin/activate"
    cd "$REPO_DIR"

    log "Gerando instâncias para $city_slug ($uf)..."
    log "Aviso: o pipeline da Loggi foi calibrado/testado para RJ, DF e PA."
    log "Para outras cidades você pode precisar ajustar parâmetros de geração"
    log "(centro do CD, raio de atendimento, densidade alvo) em loggibud/v1/distances/ e generators/."

    # O pipeline do LoggiBUD está em loggibud/v1/instance_generation/
    # A invocação real depende da versão atual do repo. Variantes comuns:
    if [ -f "$REPO_DIR/loggibud/v1/instance_generation/generate.py" ]; then
        python -m loggibud.v1.instance_generation.generate \
            --city "$city_slug" \
            --state "$uf" \
            --output "$DATA_DIR/${city_slug}-instances-1.0" \
            --osrm-host "http://localhost:${OSRM_PORT}" \
            || warn "Pipeline falhou. Cheque os argumentos com: python -m loggibud.v1.instance_generation.generate --help"
    else
        warn "Não encontrei loggibud/v1/instance_generation/generate.py."
        warn "Verifique a estrutura atual do repo com:"
        warn "  find $REPO_DIR -name '*.py' -path '*generation*'"
        warn "e ajuste o comando python -m ... conforme o entry point atualizado."
        return 1
    fi
    ok "Instâncias geradas em $DATA_DIR/${city_slug}-instances-1.0"
}

# ---------- Status ----------
status() {
    echo "=== LoggiBUD setup status ==="
    [ -d "$REPO_DIR" ]  && ok "Repo: $REPO_DIR"          || warn "Repo NÃO presente"
    [ -d "$VENV_DIR" ]  && ok "Venv: $VENV_DIR"          || warn "Venv NÃO criado"
    [ -d "$OSRM_DIR" ]  && ok "OSRM: $OSRM_DIR"          || warn "OSRM NÃO baixado"
    if docker ps --format '{{.Names}}' | grep -q "^${OSRM_CONTAINER}$"; then
        ok "OSRM container rodando em :${OSRM_PORT}"
    else
        warn "OSRM container NÃO está rodando"
    fi
    if [ -d "$DATA_DIR" ]; then
        echo "Instâncias disponíveis em $DATA_DIR:"
        ls -1 "$DATA_DIR" 2>/dev/null | sed 's/^/   - /' || echo "   (vazio)"
    fi
}

# ---------- Main ----------
cmd="${1:-help}"
case "$cmd" in
    check)     check_deps ;;
    prepare)   check_deps; clone_repo; setup_venv; setup_osrm ;;
    download)  download_prebuilt ;;
    generate)  generate_for_city "${2:-}" "${3:-}" ;;
    osrm)      setup_osrm ;;
    status)    status ;;
    all)       check_deps; clone_repo; setup_venv; setup_osrm; download_prebuilt; status ;;
    help|*)
        cat <<EOF
Uso: $0 <comando> [args]

Comandos:
  check                       Verifica pré-requisitos (git, python3, docker, etc.)
  prepare                     Clona o repo, monta venv, baixa OSM e sobe OSRM
  download                    Baixa instâncias pré-geradas (RJ, DF, PA)
  generate <UF> <city-slug>   Gera instâncias para uma cidade (ex.: SP sao-paulo)
  osrm                        Apenas (re)inicializa o servidor OSRM
  status                      Mostra o status atual
  all                         prepare + download (caminho rápido)

Variáveis de ambiente:
  WORKDIR=$WORKDIR
  OSRM_PORT=$OSRM_PORT

Exemplo completo (RMSP):
  $0 prepare
  $0 generate SP sao-paulo
EOF
        ;;
esac
