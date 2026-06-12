#!/bin/bash
# =============================================================================
#  install-__PROJECT_NAME__-__PROJECT_VERSION__.sh
#  Installateur offline auto-contenu — généré par make-installer.sh v__BUILDER_VERSION__
#  Date de build : __BUILD_DATE__
#
#  Usage :  sudo bash install-__PROJECT_NAME__-__PROJECT_VERSION__.sh [OPTIONS]
#
#  Options :
#    --dry-run        Simule l'installation sans rien modifier
#    --no-docker      N'installe pas les images Docker
#    --no-packages    N'installe pas les paquets .deb
#    --install-dir    Répertoire d'installation (défaut: /opt/__PROJECT_NAME__)
#    --log-file       Chemin du fichier de log (défaut: /var/log/__PROJECT_NAME__-install.log)
#    --help           Affiche cette aide
# =============================================================================
set -euo pipefail

# ─── Métadonnées embarquées ───────────────────────────────────────────────────
readonly PROJECT_NAME="__PROJECT_NAME__"
readonly PROJECT_VERSION="__PROJECT_VERSION__"
readonly BUILD_DATE="__BUILD_DATE__"
readonly ENDMARK="####ENDOFSCRIPTMARK####"
readonly PAYLOAD_MARK="####BEGINPAYLOAD####"

# ─── Chemins ──────────────────────────────────────────────────────────────────
readonly DEFAULT_INSTALL_DIR="/opt/${PROJECT_NAME}"
readonly DEFAULT_LOG_FILE="/var/log/${PROJECT_NAME}-install.log"
readonly TMP_EXTRACT_DIR="$(mktemp -d /tmp/${PROJECT_NAME}-install-XXXXXX)"

# ─── Paramètres (injectés par le builder) ─────────────────────────────────────
__PARAMS_SECTION__

# ─── Valeurs par défaut des options runtime ───────────────────────────────────
OPT_DRY_RUN=false
OPT_NO_DOCKER=false
OPT_NO_PACKAGES=false
INSTALL_DIR="${DEFAULT_INSTALL_DIR}"
LOG_FILE="${DEFAULT_LOG_FILE}"

# ─── Codes de retour ──────────────────────────────────────────────────────────
readonly EXIT_OK=0
readonly EXIT_ERROR=1
readonly EXIT_NOT_ROOT=2
readonly EXIT_MISSING_DEP=3
readonly EXIT_CORRUPT_PAYLOAD=4
readonly EXIT_UNSUPPORTED_OS=5

# ─── Couleurs ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; RESET=''
fi

# ─── Logging ──────────────────────────────────────────────────────────────────
_log() {
    local level="$1"; shift
    local ts; ts="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    printf '[%s] [%s] %s\n' "${ts}" "${level}" "$*" >> "${LOG_FILE}" 2>/dev/null || true
}

info()    { echo -e "${BLUE}[INFO]${RESET}  $*"; _log INFO  "$*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; _log OK    "$*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; _log WARN  "$*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; _log ERROR "$*"; }
die()     { error "$*"; cleanup; exit "${EXIT_ERROR}"; }
banner()  { echo -e "\n${BOLD}━━━  $*  ━━━${RESET}\n"; _log INFO "=== $* ==="; }
step()    { echo -e "${BOLD}▶ $*${RESET}"; _log INFO "STEP: $*"; }

# ─── Nettoyage ────────────────────────────────────────────────────────────────
cleanup() {
    if [[ -d "${TMP_EXTRACT_DIR}" ]]; then
        rm -rf "${TMP_EXTRACT_DIR}"
        _log INFO "Dossier temporaire supprimé : ${TMP_EXTRACT_DIR}"
    fi
}
trap cleanup EXIT INT TERM

# ─── Parsing des arguments ────────────────────────────────────────────────────
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)      OPT_DRY_RUN=true;        shift ;;
            --no-docker)    OPT_NO_DOCKER=true;       shift ;;
            --no-packages)  OPT_NO_PACKAGES=true;     shift ;;
            --install-dir)  INSTALL_DIR="$2";          shift 2 ;;
            --log-file)     LOG_FILE="$2";              shift 2 ;;
            --help)         usage; exit "${EXIT_OK}" ;;
            *)              die "Argument inconnu : $1" ;;
        esac
    done
}

usage() {
    grep '^#  ' "${BASH_SOURCE[0]}" | sed 's/^#  //'
}

# ─── Vérifications système ────────────────────────────────────────────────────
check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "Ce script doit être exécuté en tant que root (sudo bash $0)"
    fi
    success "Exécuté en root"
}

check_os() {
    step "Détection du système d'exploitation"
    if [[ ! -f /etc/os-release ]]; then
        die "Impossible de détecter l'OS (/etc/os-release introuvable)"
    fi

    # shellcheck source=/dev/null
    source /etc/os-release

    case "${ID}" in
        ubuntu|debian)
            OS_FAMILY="debian"
            OS_NAME="${NAME}"
            OS_VERSION="${VERSION_ID}"
            ;;
        *)
            die "OS non supporté : ${ID}. Cet installateur cible Debian/Ubuntu uniquement."
            ;;
    esac

    success "OS détecté : ${OS_NAME} ${OS_VERSION}"

    # Vérification architecture
    local arch
    arch="$(uname -m)"
    if [[ "${arch}" != "x86_64" ]]; then
        die "Architecture non supportée : ${arch} (x86_64 requis)"
    fi
    success "Architecture : ${arch}"
}

check_dependencies() {
    step "Vérification des outils système"
    local missing=()
    local required_tools=(base64 tar gzip sha256sum dpkg)

    # docker optionnel
    if [[ "${OPT_NO_DOCKER}" == "false" ]]; then
        required_tools+=(docker)
    fi

    for cmd in "${required_tools[@]}"; do
        if command -v "$cmd" &>/dev/null; then
            success "  $cmd ✓"
        else
            missing+=("$cmd")
            warn "  $cmd ✗ (manquant)"
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        die "Outils manquants : ${missing[*]}"
    fi
}

check_disk_space() {
    step "Vérification de l'espace disque"
    local required_mb=500
    local available_mb
    available_mb=$(df -m "${INSTALL_DIR%/*}" 2>/dev/null | awk 'NR==2 {print $4}' || echo "0")

    if [[ "${available_mb}" -lt "${required_mb}" ]]; then
        die "Espace insuffisant : ${available_mb} Mo disponibles, ${required_mb} Mo requis"
    fi
    success "Espace disponible : ${available_mb} Mo"
}

# ─── Extraction de la payload ─────────────────────────────────────────────────
extract_payload() {
    step "Extraction de la payload embarquée"

    local script_path
    # Résolution du chemin réel du script courant
    if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
        script_path="${BASH_SOURCE[0]}"
    else
        script_path="$0"
    fi

    # Localisation de la ligne de début de la payload
    local payload_line
    payload_line=$(grep -n "^${PAYLOAD_MARK}" "${script_path}" | head -1 | cut -d: -f1)

    if [[ -z "${payload_line}" ]]; then
        die "Marqueur de payload introuvable dans le script (payload corrompue ou absente)"
    fi

    local data_start=$((payload_line + 1))
    info "Payload trouvée à la ligne ${data_start}"

    # Décodage base64 et décompression dans le dossier temporaire
    if ! tail -n +"${data_start}" "${script_path}" | base64 -d | tar -xzf - -C "${TMP_EXTRACT_DIR}" 2>/dev/null; then
        die "Échec de l'extraction de la payload (base64/tar corrompu)"
    fi

    success "Payload extraite dans ${TMP_EXTRACT_DIR}"
    ls -la "${TMP_EXTRACT_DIR}"/ >> "${LOG_FILE}" 2>/dev/null || true
}

verify_manifest() {
    step "Vérification du manifeste (intégrité)"
    local manifest="${TMP_EXTRACT_DIR}/MANIFEST"

    if [[ ! -f "${manifest}" ]]; then
        warn "Manifeste absent — vérification d'intégrité ignorée"
        return
    fi

    local errors=0
    while IFS='  ' read -r checksum filepath; do
        # Ignorer les commentaires et lignes de métadonnées
        [[ "${checksum}" == "#"* ]] && continue
        [[ "${checksum}" == *"="* ]] && continue
        [[ -z "${checksum}" ]] && continue

        local full_path="${TMP_EXTRACT_DIR}/${filepath}"
        if [[ ! -f "${full_path}" ]]; then
            warn "Fichier manquant dans la payload : ${filepath}"
            errors=$((errors + 1))
            continue
        fi

        local actual_checksum
        actual_checksum=$(sha256sum "${full_path}" | awk '{print $1}')
        if [[ "${actual_checksum}" != "${checksum}" ]]; then
            error "Checksum invalide pour ${filepath}"
            error "  Attendu  : ${checksum}"
            error "  Calculé  : ${actual_checksum}"
            errors=$((errors + 1))
        fi
    done < "${manifest}"

    if [[ $errors -gt 0 ]]; then
        die "Payload corrompue : ${errors} erreur(s) d'intégrité"
    fi
    success "Intégrité vérifiée — aucune erreur"
}

# ─── Installation par catégorie ───────────────────────────────────────────────
install_packages() {
    [[ "${OPT_NO_PACKAGES}" == "true" ]] && { info "Installation des paquets ignorée (--no-packages)"; return; }

    local pkg_dir="${TMP_EXTRACT_DIR}/packages"
    [[ -d "${pkg_dir}" ]] || { info "Aucun paquet .deb trouvé"; return; }

    local debs
    debs=$(find "${pkg_dir}" -name "*.deb" | sort)
    [[ -n "${debs}" ]] || { info "Dossier packages/ vide — rien à installer"; return; }

    step "Installation des paquets Debian"

    while IFS= read -r deb; do
        local pkg_name
        pkg_name="$(basename "${deb}")"
        info "  Installation : ${pkg_name}"

        if [[ "${OPT_DRY_RUN}" == "true" ]]; then
            info "  [DRY-RUN] dpkg -i ${deb}"
        else
            if ! dpkg -i "${deb}" >> "${LOG_FILE}" 2>&1; then
                # Tentative de résolution des dépendances manquantes en local
                warn "  dpkg a signalé des dépendances non satisfaites — tentative apt-get -f install"
                apt-get -f install -y >> "${LOG_FILE}" 2>&1 || die "Impossible d'installer ${pkg_name}"
            fi
            success "  ${pkg_name} installé"
        fi
    done <<< "${debs}"
}

install_tarballs() {
    local tar_dir="${TMP_EXTRACT_DIR}/tarballs"
    [[ -d "${tar_dir}" ]] || { info "Aucune archive .tar.gz trouvée"; return; }

    local archives
    archives=$(find "${tar_dir}" -name "*.tar.gz" | sort)
    [[ -n "${archives}" ]] || { info "Dossier tarballs/ vide — rien à décompresser"; return; }

    step "Déploiement des archives binaires"

    mkdir -p "${INSTALL_DIR}"

    while IFS= read -r archive; do
        local name
        name="$(basename "${archive}" .tar.gz)"
        info "  Décompression : $(basename "${archive}") → ${INSTALL_DIR}/"

        if [[ "${OPT_DRY_RUN}" == "true" ]]; then
            info "  [DRY-RUN] tar -xzf ${archive} -C ${INSTALL_DIR}"
        else
            tar -xzf "${archive}" -C "${INSTALL_DIR}" >> "${LOG_FILE}" 2>&1 \
                || die "Échec de la décompression de ${archive}"
            success "  ${name} déployé"
        fi
    done <<< "${archives}"
}

install_docker_images() {
    [[ "${OPT_NO_DOCKER}" == "true" ]] && { info "Chargement des images Docker ignoré (--no-docker)"; return; }

    local img_dir="${TMP_EXTRACT_DIR}/images"
    [[ -d "${img_dir}" ]] || { info "Aucune image Docker trouvée"; return; }

    local images
    images=$(find "${img_dir}" -name "*.tar" | sort)
    [[ -n "${images}" ]] || { info "Dossier images/ vide — rien à charger"; return; }

    step "Chargement des images Docker"

    if ! command -v docker &>/dev/null; then
        warn "Docker non trouvé — chargement des images ignoré"
        return
    fi

    if ! docker info &>/dev/null; then
        warn "Le daemon Docker n'est pas accessible — images ignorées"
        return
    fi

    while IFS= read -r img; do
        local img_name
        img_name="$(basename "${img}" .tar)"
        info "  Chargement : ${img_name}"

        if [[ "${OPT_DRY_RUN}" == "true" ]]; then
            info "  [DRY-RUN] docker load -i ${img}"
        else
            if docker load -i "${img}" >> "${LOG_FILE}" 2>&1; then
                success "  ${img_name} chargé"
            else
                warn "  Échec du chargement de ${img_name} (non fatal)"
            fi
        fi
    done <<< "${images}"
}

run_config_scripts() {
    local scripts_dir="${TMP_EXTRACT_DIR}/scripts"
    [[ -d "${scripts_dir}" ]] || { info "Aucun script de configuration trouvé"; return; }

    local scripts
    scripts=$(find "${scripts_dir}" -name "*.sh" | sort)
    [[ -n "${scripts}" ]] || { info "Dossier scripts/ vide — rien à exécuter"; return; }

    step "Exécution des scripts de configuration"

    while IFS= read -r scr; do
        local scr_name
        scr_name="$(basename "${scr}")"
        info "  Exécution : ${scr_name}"
        chmod +x "${scr}"

        if [[ "${OPT_DRY_RUN}" == "true" ]]; then
            info "  [DRY-RUN] bash ${scr}"
        else
            if bash "${scr}" >> "${LOG_FILE}" 2>&1; then
                success "  ${scr_name} exécuté avec succès"
            else
                local rc=$?
                die "Le script ${scr_name} a échoué (code ${rc})"
            fi
        fi
    done <<< "${scripts}"
}

# ─── Finalisation ─────────────────────────────────────────────────────────────
finalize() {
    step "Finalisation de l'installation"

    if [[ "${OPT_DRY_RUN}" == "false" ]]; then
        # Écriture d'un fichier de version pour idempotence
        mkdir -p "${INSTALL_DIR}"
        cat > "${INSTALL_DIR}/.install-info" <<EOF
PROJECT_NAME=${PROJECT_NAME}
PROJECT_VERSION=${PROJECT_VERSION}
INSTALL_DATE=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
INSTALL_DIR=${INSTALL_DIR}
EOF
        success "Fichier d'info créé : ${INSTALL_DIR}/.install-info"
    fi
}

# ─── Main ─────────────────────────────────────────────────────────────────────
main() {
    # Initialisation du log
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
    touch "${LOG_FILE}" 2>/dev/null || LOG_FILE="/tmp/${PROJECT_NAME}-install.log"

    banner "${PROJECT_NAME} v${PROJECT_VERSION} — Installateur offline"
    info "Build date : ${BUILD_DATE}"
    info "Log        : ${LOG_FILE}"
    [[ "${OPT_DRY_RUN}" == "true" ]] && warn "MODE DRY-RUN — aucune modification ne sera effectuée"
    echo ""

    parse_args "$@"

    # ── Pré-checks ──
    check_root
    check_os
    check_dependencies
    check_disk_space

    # ── Extraction ──
    extract_payload
    verify_manifest

    # ── Installation ──
    install_packages
    install_tarballs
    install_docker_images
    run_config_scripts

    # ── Finalisation ──
    finalize

    banner "Installation terminée"
    success "${PROJECT_NAME} v${PROJECT_VERSION} installé avec succès"
    info "Log complet : ${LOG_FILE}"
    echo ""
    exit "${EXIT_OK}"
}

main "$@"
