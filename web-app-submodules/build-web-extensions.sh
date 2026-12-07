#!/usr/bin/env bash
set -euo pipefail

SUBMODULES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SUBMODULES_DIR}/.." && pwd)"
WEB_EXTENSIONS_DIR="${SUBMODULES_DIR}/web-extensions"
PNPM_IMAGE="${PNPM_IMAGE:-ghcr.io/pnpm/pnpm:11.9.0}"
PRESENTATION_IMAGE="${PRESENTATION_IMAGE:-node:20-bookworm}"
NODE_VERSION="${NODE_VERSION:-24}"
PRESENTATION_VIEWER_APP="mdpresentation-viewer"
# true: run the build commands directly instead of in temporary containers, e.g.
# inside a CI job container without Docker (needs node, pnpm, git, jq, rsync).
NATIVE="${OC_BUILD_NATIVE:-false}"

MONOREPO_APP_NAMES=(
  arcade
  bpmn
  calculator
  cast
  draw-io
  excalidraw
  external-sites
  importer
  json-viewer
  maps
  notes
  pastebin
  progress-bars
  unzip
)

# Monorepo apps omitted from --all (still buildable by name).
MONOREPO_EXCLUDE_FROM_ALL=(
  maps
)

# deploy_name|relative_dir[|dist_subdir]
# dist_subdir defaults to "dist" when omitted
STANDALONE_PNPM_SUBMODULES=(
  "comments|web-app-comments"
  "3dviewer|opencloud-3dviewer"
  "web-calendar|opencloud-web-calendar"
  "blockberry-editor|blockberry-editor|dist/web"
  "pdf-annotator|pdf-annotator|dist/web"
  "typst-editor|web-app-typst/typst-editor|dist/web"
  "flowberry|flowberry|dist/web"
  "emlviewer|emlviewer|dist/web"
)

if [[ -f "${ROOT_DIR}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/.env"
  set +a
fi

APPS_DIR="${OC_APPS_DIR:-${ROOT_DIR}/config/opencloud/apps}"
APPS_DIR="${APPS_DIR/#\~/$HOME}"

# Resolved on the host and handed into the containerised builds: the pnpm
# container only mounts the app's repository, so the git metadata of a
# submodule is unavailable there (consumed by *-info.ts for about dialogs).
# The dirty check is limited to the app directory, so changes elsewhere in
# its repository (web-app-typst: examples/) do not mark the build dirty.
resolve_git_commit() {
  local dir="$1"
  local current="${2:-}"
  if [[ -n "${current}" ]]; then
    printf '%s' "${current}"
    return
  fi
  local commit
  commit="$(git -C "${dir}" rev-parse --short=10 HEAD 2>/dev/null || true)"
  if [[ -z "${commit}" ]]; then
    return
  fi
  if [[ "${commit}" != *-dirty ]] && [[ -n "$(git -C "${dir}" status --porcelain -- . 2>/dev/null)" ]]; then
    commit="${commit}-dirty"
  fi
  printf '%s' "${commit}"
}

PDFA_GIT_COMMIT="$(resolve_git_commit "${SUBMODULES_DIR}/pdf-annotator" "${PDFA_GIT_COMMIT:-}")"
BB_GIT_COMMIT="$(resolve_git_commit "${SUBMODULES_DIR}/blockberry-editor" "${BB_GIT_COMMIT:-}")"
TYPST_GIT_COMMIT="$(resolve_git_commit "${SUBMODULES_DIR}/web-app-typst/typst-editor" "${TYPST_GIT_COMMIT:-}")"
EMLVIEWER_GIT_COMMIT="$(resolve_git_commit "${SUBMODULES_DIR}/emlviewer" "${EMLVIEWER_GIT_COMMIT:-}")"
FLOWBERRY_GIT_COMMIT="$(resolve_git_commit "${SUBMODULES_DIR}/flowberry" "${FLOWBERRY_GIT_COMMIT:-}")"

# typst-editor: space with the shared templates, baked into the build as the
# default for the app option templateSpace (see .env.example). Empty: none.
TYPST_TEMPLATE_SPACE="${TYPST_TEMPLATE_SPACE:-}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] [APP ...]

Build OpenCloud web extensions and deploy them to OC_APPS_DIR (default: config/opencloud/apps).

With no APP arguments, exactly the apps listed in OC_WEB_APPS (.env) are built - nothing
else. OC_WEB_APPS accepts every name/alias listed below, monorepo apps and standalone
extensions alike (e.g. OC_WEB_APPS=calculator,pdf-annotator,typst-editor). Names this
script does not know (apps of other pipelines) are skipped there.

With APP arguments, only the listed extensions are built and deployed.

Apps from web-extensions (monorepo):
  ${MONOREPO_APP_NAMES[*]}

Standalone submodule repos (aliases in parentheses):
  comments (web-app-comments)
  3dviewer (opencloud-3dviewer)
  web-calendar (opencloud-web-calendar, calendar)
  blockberry-editor (blockberry)
  pdf-annotator
  typst-editor (web-app-typst)
  flowberry — private submodule (protronic/flowberry)
  emlviewer (eml-viewer, eml) — .eml e-mail preview
  mdpresentation-viewer (presentation-viewer, web-app-presentation-viewer)

Options:
  -a, --all       Build every web-extensions app plus all standalone extensions (maps excluded)
  -N, --native    Run the builds directly on this machine instead of in Docker containers
                  (same as OC_BUILD_NATIVE=true; for CI jobs without Docker; needs node,
                  pnpm, git, jq and rsync)
  -l, --list      List available app names and exit
  -r, --resolve   Print the deploy names for the given APP arguments (one per line) and exit;
                  used by deploy-built-apps.sh to map OC_WEB_APPS entries to OC_APPS_DIR folders
  -h, --help      Show this help

Examples:
  $(basename "$0")                          # exactly the apps from OC_WEB_APPS
  $(basename "$0") comments                 # only comments
  $(basename "$0") calculator draw-io       # two monorepo apps only
  $(basename "$0") --all                    # everything
EOF
}

normalize_monorepo_app() {
  local app="$1"
  app="${app#web-app-}"
  echo "${app}"
}

monorepo_package_dir() {
  local app_name="$1"
  echo "${WEB_EXTENSIONS_DIR}/packages/web-app-${app_name}"
}

is_monorepo_app() {
  local app="$1"
  local candidate

  for candidate in "${MONOREPO_APP_NAMES[@]}"; do
    if [[ "${candidate}" == "${app}" ]]; then
      return 0
    fi
  done

  return 1
}

is_excluded_from_all() {
  local app="$1"
  local excluded

  for excluded in "${MONOREPO_EXCLUDE_FROM_ALL[@]}"; do
    if [[ "${excluded}" == "${app}" ]]; then
      return 0
    fi
  done

  return 1
}

add_monorepo_apps_for_all() {
  local app

  for app in "${MONOREPO_APP_NAMES[@]}"; do
    if is_excluded_from_all "${app}"; then
      continue
    fi
    MONOREPO_APPS+=("${app}")
  done
}

resolve_app_name() {
  local input="$1"
  local normalized alias deploy_name relative_dir

  normalized="$(normalize_monorepo_app "${input}")"
  if is_monorepo_app "${normalized}"; then
    echo "${normalized}"
    return 0
  fi

  for entry in "${STANDALONE_PNPM_SUBMODULES[@]}"; do
    deploy_name="${entry%%|*}"
    rest="${entry#*|}"
    relative_dir="${rest%%|*}"

    if [[ "${input}" == "${deploy_name}" || "${input}" == "${relative_dir}" ]]; then
      echo "${deploy_name}"
      return 0
    fi

    if [[ "${deploy_name}" == "web-calendar" && "${input}" == "calendar" ]]; then
      echo "${deploy_name}"
      return 0
    fi

    if [[ "${deploy_name}" == "blockberry-editor" && "${input}" == "blockberry" ]]; then
      echo "${deploy_name}"
      return 0
    fi

    if [[ "${deploy_name}" == "emlviewer" && ("${input}" == "eml-viewer" || "${input}" == "eml") ]]; then
      echo "${deploy_name}"
      return 0
    fi
  done

  if [[ "${input}" == "${PRESENTATION_VIEWER_APP}" \
    || "${input}" == "presentation-viewer" \
    || "${input}" == "web-app-presentation-viewer" ]]; then
    echo "${PRESENTATION_VIEWER_APP}"
    return 0
  fi

  return 1
}

list_available_apps() {
  echo "Monorepo apps (web-extensions):"
  printf '  %s\n' "${MONOREPO_APP_NAMES[@]}"
  echo
  echo "Standalone submodules:"
  for entry in "${STANDALONE_PNPM_SUBMODULES[@]}"; do
    printf '  %s (%s)\n' "${entry%%|*}" "$(standalone_relative_dir "${entry%%|*}")"
  done
  echo "  ${PRESENTATION_VIEWER_APP} (web-app-presentation-viewer)"
}

standalone_relative_dir() {
  local deploy_name="$1"
  local entry rest

  for entry in "${STANDALONE_PNPM_SUBMODULES[@]}"; do
    if [[ "${entry%%|*}" == "${deploy_name}" ]]; then
      rest="${entry#*|}"
      echo "${rest%%|*}"
      return 0
    fi
  done

  return 1
}

standalone_dist_dir() {
  local deploy_name="$1"
  local entry rest relative_dir dist_subdir

  for entry in "${STANDALONE_PNPM_SUBMODULES[@]}"; do
    if [[ "${entry%%|*}" == "${deploy_name}" ]]; then
      rest="${entry#*|}"
      relative_dir="${rest%%|*}"
      if [[ "${rest}" == *"|"* ]]; then
        dist_subdir="${rest#*|}"
      else
        dist_subdir="dist"
      fi
      echo "${SUBMODULES_DIR}/${relative_dir}/${dist_subdir}"
      return 0
    fi
  done

  return 1
}

is_standalone_pnpm_app() {
  local deploy_name="$1"
  standalone_relative_dir "${deploy_name}" >/dev/null 2>&1
}

add_resolved_app() {
  local resolved_app="$1"

  if is_monorepo_app "${resolved_app}"; then
    if [[ " ${MONOREPO_APPS[*]:-} " != *" ${resolved_app} "* ]]; then
      MONOREPO_APPS+=("${resolved_app}")
    fi
  elif is_standalone_pnpm_app "${resolved_app}"; then
    if [[ " ${STANDALONE_PNPM_APPS[*]:-} " != *" ${resolved_app} "* ]]; then
      STANDALONE_PNPM_APPS+=("${resolved_app}")
    fi
  elif [[ "${resolved_app}" == "${PRESENTATION_VIEWER_APP}" ]]; then
    BUILD_PRESENTATION=true
  fi
}

# Apps from OC_WEB_APPS that this script does not know belong to other pipelines.
IGNORE_UNKNOWN=false
SKIPPED_APPS=()

add_app_from_input() {
  local raw_app="$1"
  local resolved_app=""

  if ! resolved_app="$(resolve_app_name "${raw_app}")"; then
    if [[ "${IGNORE_UNKNOWN}" == true ]]; then
      SKIPPED_APPS+=("${raw_app}")
      return 0
    fi
    echo "Unknown app: ${raw_app}" >&2
    echo >&2
    list_available_apps >&2
    exit 1
  fi
  add_resolved_app "${resolved_app}"
}

# mount_dir: what the build container gets to see. An app in a subfolder of its
# repository (web-app-typst/typst-editor) may bundle files next to its folder (the
# template in examples/), so the repository is mounted and the app folder is the workdir.
run_pnpm_build() {
  local source_dir="$1"
  local install_flags="${2:---frozen-lockfile}"
  local mount_dir="${3:-${source_dir}}"
  local work_dir="/work${source_dir#"${mount_dir}"}"

  if [[ "${NATIVE}" == true ]]; then
    (
      cd "${source_dir}"
      export CI=true PDFA_GIT_COMMIT BB_GIT_COMMIT TYPST_GIT_COMMIT EMLVIEWER_GIT_COMMIT FLOWBERRY_GIT_COMMIT
      export TYPST_TEMPLATE_SPACE
      # shellcheck disable=SC2086
      pnpm install ${install_flags}
      pnpm build
    )
    return
  fi

  docker run --rm \
    -u "$(id -u):$(id -g)" \
    -e CI=true \
    -e HOME=/tmp \
    -e PDFA_GIT_COMMIT="${PDFA_GIT_COMMIT}" \
    -e BB_GIT_COMMIT="${BB_GIT_COMMIT}" \
    -e TYPST_GIT_COMMIT="${TYPST_GIT_COMMIT}" \
    -e TYPST_TEMPLATE_SPACE="${TYPST_TEMPLATE_SPACE}" \
    -e EMLVIEWER_GIT_COMMIT="${EMLVIEWER_GIT_COMMIT}" \
    -e FLOWBERRY_GIT_COMMIT="${FLOWBERRY_GIT_COMMIT}" \
    -v "${mount_dir}:/work" \
    -w "${work_dir}" \
    "${PNPM_IMAGE}" \
    bash -c "pnpm runtime set node ${NODE_VERSION} -g && pnpm install ${install_flags} && pnpm build"
}

verify_mf_remote_entry() {
  local deploy_name="$1"
  local dist_dir="$2"
  local remote_entry

  remote_entry="$(find "${dist_dir}" -name 'remoteEntry*.mjs' -print -quit)"
  if [[ -z "${remote_entry}" ]]; then
    return 0
  fi

  if grep -q '__mf_module_cache__' "${remote_entry}"; then
    echo "Incompatible Module Federation build for ${deploy_name}: ${remote_entry} uses runtime 2.4.x." >&2
    echo "Use @opencloud-eu/extension-sdk 8.3.0 (same as web-extensions, runtime 2.3.1) and rebuild." >&2
    exit 1
  fi
}

deploy_dist() {
  local deploy_name="$1"
  local dist_dir="$2"
  local target="${APPS_DIR}/${deploy_name}"

  if [[ ! -d "${dist_dir}" ]]; then
    echo "Build output not found: ${dist_dir}" >&2
    exit 1
  fi

  echo "Deploying ${deploy_name} to ${target}..."
  mkdir -p "${target}"
  cp -a "${dist_dir}/." "${target}/"
}

clean_app_targets() {
  local deploy_name

  mkdir -p "${APPS_DIR}"
  for deploy_name in "$@"; do
    local target="${APPS_DIR}/${deploy_name}"
    if [[ -e "${target}" ]]; then
      echo "Cleaning ${target}..."
      rm -rf "${target}"
    fi
  done
}

build_monorepo_apps() {
  local app build_commands build_script

  build_commands=(
    "pnpm runtime set node ${NODE_VERSION} -g"
    "pnpm install --frozen-lockfile"
  )
  for app in "${MONOREPO_APPS[@]}"; do
    build_commands+=("pnpm --filter ./packages/web-app-${app} build")
  done

  build_script="${build_commands[0]}"
  for ((i = 1; i < ${#build_commands[@]}; i++)); do
    build_script+=" && ${build_commands[i]}"
  done

  if [[ "${NATIVE}" == true ]]; then
    # Without the container the runtime comes from the machine, not from pnpm.
    build_script="${build_script#"${build_commands[0]} && "}"
    echo "Building web-extensions apps (${#MONOREPO_APPS[@]}) natively..."
    (cd "${WEB_EXTENSIONS_DIR}" && CI=true bash -c "${build_script}")
    return
  fi

  echo "Building web-extensions apps (${#MONOREPO_APPS[@]}) in ${PNPM_IMAGE} container..."
  docker run --rm \
    -u "$(id -u):$(id -g)" \
    -e CI=true \
    -e HOME=/tmp \
    -v "${WEB_EXTENSIONS_DIR}:/work" \
    -w /work \
    "${PNPM_IMAGE}" \
    bash -c "${build_script}"
}

build_standalone_pnpm_app() {
  local deploy_name="$1"
  local relative_dir source_dir dist_dir

  relative_dir="$(standalone_relative_dir "${deploy_name}")"
  source_dir="${SUBMODULES_DIR}/${relative_dir}"
  dist_dir="$(standalone_dist_dir "${deploy_name}")"

  if [[ "${NATIVE}" == true ]]; then
    echo "Building standalone extension ${deploy_name} natively..."
  else
    echo "Building standalone extension ${deploy_name} in ${PNPM_IMAGE} container..."
  fi
  # The first path component is the submodule; for most apps that is the app itself.
  run_pnpm_build "${source_dir}" --frozen-lockfile "${SUBMODULES_DIR}/${relative_dir%%/*}"
  verify_mf_remote_entry "${deploy_name}" "${dist_dir}"
}

build_presentation_viewer() {
  local presentation_build_dir

  presentation_build_dir="$(mktemp -d "${TMPDIR:-/tmp}/presentation-viewer-build.XXXXXX")"
  trap cleanup_presentation_build_dir EXIT

  rsync -a --exclude=.git "${PRESENTATION_VIEWER_DIR}/" "${presentation_build_dir}/"

  # Merges the package manifests and renames ownclouders -> opencloud-eu; runs in
  # the build directory. The pnpm command differs between container and native.
  local prepare_script="
      set -euo pipefail
      jq -s '.[0] * .[1]' package-common.json package-opencloud.json \
        | jq '.devDependencies.vite = \"^8.0.0\" | .devDependencies.vitest = \"^4.0.0\"
          | .devDependencies[\"@opencloud-eu/extension-sdk\"] = \"8.3.0\"
          | .peerDependencies[\"@opencloud-eu/web-client\"] = \"^8.3.0\"
          | .peerDependencies[\"@opencloud-eu/web-pkg\"] = \"^8.3.0\"' \
        > package.json
      jq '.id = \"mdpresentation-viewer\"' public/manifest.json > public/manifest.json.tmp \
        && mv public/manifest.json.tmp public/manifest.json
      find . -type f \\( -name '*.ts' -o -name '*.vue' -o -name '*.prettierrc' \\) -not \\( -path './node_modules/*' -o -path './dist/*' \\) -print0 | xargs -0 sed -i 's/ownclouders/opencloud-eu/g'
  "

  if [[ "${NATIVE}" == true ]]; then
    echo "Building standalone extension ${PRESENTATION_VIEWER_APP} natively..."
    (
      cd "${presentation_build_dir}"
      export CI=true
      bash -c "${prepare_script}"
      # pnpm 8 only for this build, without replacing the pnpm of the machine.
      npx --yes pnpm@8.15.1 install
      npx --yes pnpm@8.15.1 build
    )
  else
    echo "Building standalone extension ${PRESENTATION_VIEWER_APP} in ${PRESENTATION_IMAGE} container..."
    docker run --rm \
      -e CI=true \
      -e HOME=/work \
      -v "${presentation_build_dir}:/work" \
      -w /work \
      "${PRESENTATION_IMAGE}" \
      bash -c "
        set -euo pipefail
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git jq
        corepack enable
        corepack prepare pnpm@8.15.1 --activate
        ${prepare_script}
        pnpm install
        pnpm build
      "
  fi

  PRESENTATION_VIEWER_DIST="${presentation_build_dir}/dist/${PRESENTATION_VIEWER_APP}"
  verify_mf_remote_entry "${PRESENTATION_VIEWER_APP}" "${PRESENTATION_VIEWER_DIST}"
}

PRESENTATION_VIEWER_DIST=""
presentation_build_dir=""

cleanup_presentation_build_dir() {
  [[ -n "${presentation_build_dir}" && -d "${presentation_build_dir}" ]] || return 0
  if [[ "${NATIVE}" == true ]]; then
    rm -rf "${presentation_build_dir}"
    return 0
  fi
  docker run --rm -v "${presentation_build_dir}:/work" "${PNPM_IMAGE}" rm -rf /work >/dev/null 2>&1 || true
  rmdir "${presentation_build_dir}" 2>/dev/null || true
}

SELECTED_APPS=()
BUILD_ALL=false
RESOLVE_ONLY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    -l | --list)
      list_available_apps
      exit 0
      ;;
    -r | --resolve)
      RESOLVE_ONLY=true
      shift
      ;;
    -a | --all)
      BUILD_ALL=true
      shift
      ;;
    -N | --native)
      NATIVE=true
      shift
      ;;
    --)
      shift
      SELECTED_APPS+=("$@")
      break
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      SELECTED_APPS+=("$1")
      shift
      ;;
  esac
done

MONOREPO_APPS=()
STANDALONE_PNPM_APPS=()
BUILD_PRESENTATION=false

if [[ "${RESOLVE_ONLY}" == true ]]; then
  if [[ ${#SELECTED_APPS[@]} -eq 0 ]]; then
    echo "--resolve needs at least one app name." >&2
    exit 1
  fi
  for raw_app in "${SELECTED_APPS[@]}"; do
    add_app_from_input "${raw_app}"
  done
  printf '%s\n' "${MONOREPO_APPS[@]}" "${STANDALONE_PNPM_APPS[@]}"
  [[ "${BUILD_PRESENTATION}" == true ]] && echo "${PRESENTATION_VIEWER_APP}"
  exit 0
fi

if [[ "${BUILD_ALL}" == true ]]; then
  add_monorepo_apps_for_all
  for entry in "${STANDALONE_PNPM_SUBMODULES[@]}"; do
    STANDALONE_PNPM_APPS+=("${entry%%|*}")
  done
  BUILD_PRESENTATION=true
elif [[ ${#SELECTED_APPS[@]} -gt 0 ]]; then
  for raw_app in "${SELECTED_APPS[@]}"; do
    add_app_from_input "${raw_app}"
  done
else
  # No arguments: build exactly the apps listed in OC_WEB_APPS (.env).
  # The list accepts every app name/alias that works as a CLI argument -
  # monorepo apps and standalone extensions alike.
  if [[ -n "${OC_WEB_APPS:-}" ]]; then
    IGNORE_UNKNOWN=true
    OC_WEB_APPS="${OC_WEB_APPS//,/ }"
    for app in ${OC_WEB_APPS}; do
      [[ -n "${app}" ]] || continue
      add_app_from_input "${app}"
    done
    if [[ ${#SKIPPED_APPS[@]} -gt 0 ]]; then
      echo "Not built here (other pipelines): ${SKIPPED_APPS[*]}"
    fi
  fi
fi

DEPLOY_APPS=("${MONOREPO_APPS[@]}" "${STANDALONE_PNPM_APPS[@]}")
if [[ "${BUILD_PRESENTATION}" == true ]]; then
  DEPLOY_APPS+=("${PRESENTATION_VIEWER_APP}")
fi

if [[ ${#DEPLOY_APPS[@]} -eq 0 ]]; then
  if [[ ${#SKIPPED_APPS[@]} -gt 0 ]]; then
    echo "OC_WEB_APPS only lists apps of other pipelines - nothing to build here."
    exit 0
  fi
  echo "No apps selected to build." >&2
  echo "Set OC_WEB_APPS in .env, pass app names, or use --all." >&2
  exit 1
fi

if [[ "${NATIVE}" == true ]]; then
  for tool in node pnpm git jq rsync; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      echo "Native build (OC_BUILD_NATIVE / --native) needs ${tool} on this machine." >&2
      exit 1
    fi
  done
elif ! command -v docker >/dev/null 2>&1; then
  echo "Docker is required to build web extensions in a pnpm container (or use --native)." >&2
  exit 1
fi

if [[ ${#MONOREPO_APPS[@]} -gt 0 ]]; then
  if [[ ! -d "${WEB_EXTENSIONS_DIR}/packages" ]]; then
    echo "web-extensions submodule not found. Run: git submodule update --init --recursive" >&2
    exit 1
  fi

  for app in "${MONOREPO_APPS[@]}"; do
    if ! is_monorepo_app "${app}"; then
      echo "Unknown web-extensions app: ${app}" >&2
      exit 1
    fi
    if [[ ! -d "$(monorepo_package_dir "${app}")" ]]; then
      echo "Unknown web-extensions app: ${app}" >&2
      exit 1
    fi
  done
fi

for deploy_name in "${STANDALONE_PNPM_APPS[@]}"; do
  relative_dir="$(standalone_relative_dir "${deploy_name}")"
  if [[ ! -d "${SUBMODULES_DIR}/${relative_dir}" ]]; then
    echo "Standalone submodule not found: ${relative_dir}. Run: git submodule update --init --recursive" >&2
    exit 1
  fi
done

PRESENTATION_VIEWER_DIR="${SUBMODULES_DIR}/web-app-presentation-viewer"
if [[ "${BUILD_PRESENTATION}" == true && ! -d "${PRESENTATION_VIEWER_DIR}" ]]; then
  echo "Standalone submodule not found: web-app-presentation-viewer. Run: git submodule update --init --recursive" >&2
  exit 1
fi

echo "Deploy target: ${APPS_DIR} (OC_APPS_DIR)"
echo "Selected apps: ${DEPLOY_APPS[*]}"
clean_app_targets "${DEPLOY_APPS[@]}"

if [[ ${#MONOREPO_APPS[@]} -gt 0 ]]; then
  build_monorepo_apps
fi

for deploy_name in "${STANDALONE_PNPM_APPS[@]}"; do
  build_standalone_pnpm_app "${deploy_name}"
done

if [[ "${BUILD_PRESENTATION}" == true ]]; then
  build_presentation_viewer
fi

for app in "${MONOREPO_APPS[@]}"; do
  deploy_dist "${app}" "$(monorepo_package_dir "${app}")/dist"
done

for deploy_name in "${STANDALONE_PNPM_APPS[@]}"; do
  deploy_dist "${deploy_name}" "$(standalone_dist_dir "${deploy_name}")"
done

if [[ "${BUILD_PRESENTATION}" == true ]]; then
  deploy_dist "${PRESENTATION_VIEWER_APP}" "${PRESENTATION_VIEWER_DIST}"
fi

echo "Done. Built extensions are available under ${APPS_DIR} (OC_APPS_DIR)."
