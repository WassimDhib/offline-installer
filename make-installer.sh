#!/usr/bin/env bash
# =============================================================================
#  make-installer.sh — Constructeur d'installateur offline auto-contenu
#
#  Usage :
#    ./make-installer.sh [OPTIONS]
#
#  Options :
#    -n, --name       <nom>        Nom du projet (défaut: myapp)
#    -v, --version    <version>    Version du projet (défaut: 1.0.0)
#    -o, --output     <fichier>    Nom du script de sortie (défaut: install-<nom>-<version>.sh)
#    -a, --artifacts  <dossier>    Dossier contenant les artefacts à embarquer (défaut: ./artifacts)
#    -c, --config     <fichier>    Fichier de paramètres (défaut: ./installer.conf)
#    -h, --help                   Affiche cette aide
#
#  Structure attendue du dossier artifacts/ :
#    artifacts/
#    ├── tarballs/    *.tar.gz   — binaires / librairies
#    ├── packages/    *.deb      — paquets Debian
#    ├── images/      *.tar      — images Docker exportées (docker save)
#    └── scripts/     *.sh       — scripts de configuration
#
#  Le script généré est un installateur shell autonome (self-extracting).
#  Il peut être copié sur n'importe quel hôte Debian/Ubuntu x86_64 sans accès
#  réseau et exécuté avec : sudo bash install-<nom>-<version>.sh
# =============================================================================
set -euo pipefail

# ─── Constantes ──────────────────────────────────────────────────────────────
readonly BUILDER_VERSION="1.0.0"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly TEMPLATE_DIR="${SCRIPT_DIR}/templates"
readonly ENDMARK="####ENDOFSCRIPTMARK####"
readonly PAYLOAD_MARK="####BEGINPAYLOAD####"

# ─── Couleurs ─────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'

# ─── Logging ──────────────────────────────────────────────────────────────────
info()    { echo -e "${BLUE}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
die()     { error "$*"; exit 1; }
banner()  { echo -e "\n${BOLD}━━━  $*  ━━━${RESET}\n"; }

# ─── Valeurs par défaut ───────────────────────────────────────────────────────
PROJECT_NAME="myapp"
PROJECT_VERSION="1.0.0"
ARTIFACTS_DIR="${SCRIPT_DIR}/artifacts"
CONFIG_FILE="${SCRIPT_DIR}/installer.conf"
OUTPUT_FILE=""          # calculé après parsing des arguments

# ─── Parsing des arguments ────────────────────────────────────────────────────
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--name)      PROJECT_NAME="$2";      shift 2 ;;
            -v|--version)   PROJECT_VERSION="$2";   shift 2 ;;
            -o|--output)    OUTPUT_FILE="$2";        shift 2 ;;
            -a|--artifacts) ARTIFACTS_DIR="$2";      shift 2 ;;
            -c|--config)    CONFIG_FILE="$2";         shift 2 ;;
            -h|--help)      usage; exit 0 ;;
            *) die "Argument inconnu : $1. Utilisez --help pour l'aide." ;;
        esac
    done

    # Nom de sortie par défaut si non fourni
    if [[ -z "${OUTPUT_FILE}" ]]; then
        OUTPUT_FILE="${SCRIPT_DIR}/install-${PROJECT_NAME}-${PROJECT_VERSION}.sh"
    fi
}

usage() {
    grep '^#  ' "${BASH_SOURCE[0]}" | sed 's/^#  //'
}

# ─── Vérifications préalables ─────────────────────────────────────────────────
check_dependencies() {
    banner "Vérification des dépendances du builder"
    local missing=()
    for cmd in base64 gzip tar sha256sum; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        else
            success "$cmd trouvé → $(command -v "$cmd")"
        fi
    done
    [[ ${#missing[@]} -eq 0 ]] || die "Outils manquants : ${missing[*]}"
}

check_artifacts_dir() {
    banner "Inventaire des artefacts"
    if [[ ! -d "${ARTIFACTS_DIR}" ]]; then
        warn "Dossier artifacts introuvable : ${ARTIFACTS_DIR}"
        warn "Création d'une structure vide pour démonstration…"
        mkdir -p "${ARTIFACTS_DIR}"/{tarballs,packages,images,scripts}
        return
    fi

    local total=0
    for category in tarballs packages images scripts; do
        local dir="${ARTIFACTS_DIR}/${category}"
        if [[ -d "$dir" ]]; then
            local count
            count=$(find "$dir" -maxdepth 1 -type f | wc -l)
            info "  ${category}/ → ${count} fichier(s)"
            total=$((total + count))
        else
            warn "  ${category}/ → absent (ignoré)"
        fi
    done
    info "Total artefacts : ${total}"
    [[ $total -gt 0 ]] || warn "Aucun artefact trouvé — l'installateur sera généré sans payload"
}

# ─── Lecture du fichier de config ─────────────────────────────────────────────
load_config() {
    if [[ -f "${CONFIG_FILE}" ]]; then
        info "Chargement de la configuration : ${CONFIG_FILE}"
        # shellcheck source=/dev/null
        source "${CONFIG_FILE}"
    else
        warn "Pas de fichier de config trouvé (${CONFIG_FILE}) — valeurs par défaut utilisées"
    fi
}

# ─── Construction de la payload ───────────────────────────────────────────────
build_payload() {
    banner "Construction de la payload"

    local staging_dir
    staging_dir="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '${staging_dir}'" EXIT

    # Copie des artefacts par catégorie
    for category in tarballs packages images scripts; do
        local src="${ARTIFACTS_DIR}/${category}"
        if [[ -d "$src" ]] && [[ -n "$(ls -A "$src" 2>/dev/null)" ]]; then
            info "Packaging ${category}…"
            mkdir -p "${staging_dir}/${category}"
            cp -r "${src}/." "${staging_dir}/${category}/"
        fi
    done

    # Génération d'un manifeste des contenus
    info "Génération du manifeste…"
    {
        echo "# Manifeste généré le $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "PROJECT_NAME=${PROJECT_NAME}"
        echo "PROJECT_VERSION=${PROJECT_VERSION}"
        echo "BUILDER_VERSION=${BUILDER_VERSION}"
        echo ""
        echo "# Checksums SHA256"
        find "${staging_dir}" -type f | sort | while read -r f; do
            local rel="${f#${staging_dir}/}"
            echo "$(sha256sum "$f" | awk '{print $1}')  ${rel}"
        done
    } > "${staging_dir}/MANIFEST"
    success "Manifeste créé"

    # Compression et encodage base64 de l'archive
    info "Compression de la payload (tar.gz | base64)…"
    PAYLOAD_B64=$(tar -czf - -C "${staging_dir}" . | base64 -w 0)
    PAYLOAD_SIZE=${#PAYLOAD_B64}
    success "Payload encodée — ${PAYLOAD_SIZE} octets (base64)"

    rm -rf "${staging_dir}"
    trap - EXIT
}

# ─── Lecture du template du script installateur ───────────────────────────────
read_installer_template() {
    local tpl="${TEMPLATE_DIR}/installer.sh.tpl"
    if [[ ! -f "$tpl" ]]; then
        die "Template introuvable : ${tpl}\nExécutez d'abord : ${SCRIPT_DIR}/make-installer.sh --help"
    fi
    INSTALLER_TEMPLATE=$(cat "$tpl")
}

# ─── Assemblage final ─────────────────────────────────────────────────────────
assemble_installer() {
    banner "Assemblage de l'installateur"

    info "Injection des variables dans le template…"

    # Substitution des placeholders dans le template
    local script_content
    script_content="${INSTALLER_TEMPLATE}"
    script_content="${script_content//__PROJECT_NAME__/${PROJECT_NAME}}"
    script_content="${script_content//__PROJECT_VERSION__/${PROJECT_VERSION}}"
    script_content="${script_content//__BUILD_DATE__/$(date -u '+%Y-%m-%dT%H:%M:%SZ')}"
    script_content="${script_content//__BUILDER_VERSION__/${BUILDER_VERSION}}"

    # Injection de la section de paramètres si le fichier de config existe
    local params_section=""
    if [[ -f "${CONFIG_FILE}" ]]; then
        params_section=$(grep -v '^\s*#' "${CONFIG_FILE}" | grep -v '^\s*$' || true)
    fi
    script_content="${script_content//__PARAMS_SECTION__/${params_section}}"

    # Écriture du script final
    {
        echo "${script_content}"
        echo ""
        echo "${ENDMARK}"
        echo ""
        echo "${PAYLOAD_MARK}"
        printf '%s\n' "${PAYLOAD_B64}"
    } > "${OUTPUT_FILE}"

    chmod +x "${OUTPUT_FILE}"

    local final_size
    final_size=$(du -sh "${OUTPUT_FILE}" | cut -f1)
    success "Installateur généré : ${OUTPUT_FILE} (${final_size})"
}

# ─── Résumé final ─────────────────────────────────────────────────────────────
print_summary() {
    banner "Résumé"
    echo -e "  Projet          : ${BOLD}${PROJECT_NAME} v${PROJECT_VERSION}${RESET}"
    echo -e "  Script généré   : ${BOLD}${OUTPUT_FILE}${RESET}"
    echo -e "  Artefacts src   : ${ARTIFACTS_DIR}"
    echo -e "  Config          : ${CONFIG_FILE}"
    echo ""
    echo -e "  ${BOLD}Déploiement :${RESET}"
    echo -e "    scp ${OUTPUT_FILE} user@target-host:/tmp/"
    echo -e "    ssh user@target-host 'sudo bash /tmp/$(basename "${OUTPUT_FILE}")'${RESET}"
    echo ""
}

# ─── Main ─────────────────────────────────────────────────────────────────────
main() {
    banner "make-installer.sh v${BUILDER_VERSION}"
    parse_args "$@"
    check_dependencies
    load_config
    check_artifacts_dir
    read_installer_template
    build_payload
    assemble_installer
    print_summary
}

main "$@"
