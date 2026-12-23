#!/usr/bin/env bash
#
# release.sh — релизные и фикс-сборки многомодульного Maven-проекта.
#
#   Релиз (по умолчанию):  ./release.sh -v 6.19.0 [-p]
#     1. ветка release-6.19.0 от develop
#     2. версия во всех pom.xml -> 6.19.0.0
#     3. коммит "ap version, release 6.19.0"
#     4. тег 6.19.0.0
#     5. merge release-6.19.0 -> develop
#     6. версия в develop -> 6.20.0-SNAPSHOT (+ коммит)
#
#   Фикс:                  ./release.sh -f -v 6.19.0 [-p]
#     1. (фикс уже закоммичен в develop)
#     2. merge develop -> release-6.19.0
#     3. версия -> 6.19.0.X (X = последний тег 6.19.0.* + 1)
#     4. коммит "ap version, fix 6.19.0.X"
#     5. тег 6.19.0.X
#
set -Eeuo pipefail

# ---------- настройки (можно переопределить через env) ----------
REMOTE="${REMOTE:-origin}"
DEVELOP_BRANCH="${DEVELOP_BRANCH:-develop}"
RELEASE_PREFIX="${RELEASE_PREFIX:-release-}"
VERSION_TOOL="${VERSION_TOOL:-auto}"   # auto | maven | sed

# ---------- параметры ----------
MODE="release"
VERSION=""
NEXT_VERSION=""
PUSH=false
DRY_RUN=false
ASSUME_YES=false
START_BRANCH=""

usage() {
  cat <<EOF
Использование: $(basename "$0") -v <X.Y.Z> [опции]

Обязательно:
  -v, --version X.Y.Z   версия релиза (например 6.19.0)

Опции:
  -f, --fix             фикс-сборка вместо релиза
  -p, --push            запушить ветки и тег в $REMOTE (иначе всё остаётся локально)
      --next X.Y.Z-SNAPSHOT
                        следующая dev-версия для develop (по умолчанию X.(Y+1).0-SNAPSHOT)
  -n, --dry-run         только показать, что будет сделано
  -y, --yes             не спрашивать подтверждение
  -h, --help            эта справка

Переменные окружения:
  REMOTE=$REMOTE  DEVELOP_BRANCH=$DEVELOP_BRANCH  RELEASE_PREFIX=$RELEASE_PREFIX
  VERSION_TOOL=$VERSION_TOOL  (auto: mvnw/mvn versions:set, иначе sed; maven; sed)
EOF
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

run() {
  if $DRY_RUN; then
    printf '\033[2m[dry-run]\033[0m'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

on_error() {
  local code=$? line=$1
  warn "Ошибка (код $code) на строке $line. Текущая ветка: $(git branch --show-current 2>/dev/null || echo '?')"
  if ! $PUSH; then
    warn "Ничего не запушено — всё можно откатить локально (git reset / git tag -d / git branch -D)."
  fi
  exit "$code"
}
trap 'on_error $LINENO' ERR

# ---------- разбор аргументов ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--fix)      MODE="fix"; shift ;;
    -p|--push)     PUSH=true; shift ;;
    -n|--dry-run)  DRY_RUN=true; shift ;;
    -y|--yes)      ASSUME_YES=true; shift ;;
    -v|--version)  [[ $# -ge 2 ]] || die "После $1 нужна версия"; VERSION="$2"; shift 2 ;;
    --version=*)   VERSION="${1#*=}"; shift ;;
    --next)        [[ $# -ge 2 ]] || die "После $1 нужна версия"; NEXT_VERSION="$2"; shift 2 ;;
    --next=*)      NEXT_VERSION="${1#*=}"; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage >&2; die "Неизвестный аргумент: $1" ;;
  esac
done

[[ -n "$VERSION" ]] || { usage >&2; die "Не указана версия (-v X.Y.Z)"; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Версия должна быть вида X.Y.Z, получено: $VERSION"
if [[ -n "$NEXT_VERSION" && "$MODE" == "fix" ]]; then
  die "--next имеет смысл только для релиза"
fi

# ---------- окружение ----------
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Запускать нужно внутри git-репозитория"
cd "$(git rev-parse --show-toplevel)"
[[ -f pom.xml ]] || die "В корне репозитория нет pom.xml"

MVN=""
case "$VERSION_TOOL" in
  auto|maven)
    if [[ -x ./mvnw ]]; then MVN="./mvnw"
    elif command -v mvn >/dev/null 2>&1; then MVN="mvn"
    elif [[ "$VERSION_TOOL" == maven ]]; then die "VERSION_TOOL=maven, но ни mvnw, ни mvn не найдены"
    fi ;;
  sed) ;;
  *) die "VERSION_TOOL должен быть auto, maven или sed" ;;
esac

HAS_REMOTE=false
git remote get-url "$REMOTE" >/dev/null 2>&1 && HAS_REMOTE=true
if $PUSH && ! $HAS_REMOTE; then die "Указан --push, но remote '$REMOTE' не настроен"; fi

# ---------- helpers ----------
# Версия корневого pom.xml (первый <version> вне блока <parent>)
current_version() {
  awk '/<parent>/{p=1} /<\/parent>/{p=0; next}
       !p && /<version>/ { gsub(/.*<version>|<\/version>.*/, ""); print; exit }' pom.xml
}

set_version() {
  local new="$1" old
  old="$(current_version)"
  log "Версия: $old -> $new"
  if [[ -n "$MVN" ]]; then
    run "$MVN" -q -B versions:set -DnewVersion="$new" \
        -DprocessAllModules=true -DgenerateBackupPoms=false
  else
    warn "Меняю <version>$old</version> во всех pom.xml через sed"
    local old_re="${old//./\\.}"
    if $DRY_RUN; then
      run sed -i "s|<version>${old_re}</version>|<version>${new}</version>|g" '**/pom.xml'
    else
      find . -name pom.xml -not -path '*/target/*' -not -path '*/node_modules/*' -print0 |
        xargs -0 sed -i.bak "s|<version>${old_re}</version>|<version>${new}</version>|g"
      find . -name 'pom.xml.bak' -not -path '*/target/*' -delete
    fi
  fi
}

commit_poms() {
  run git add -u
  run git commit -q -m "$1"
}

branch_exists_local()  { git show-ref --verify --quiet "refs/heads/$1"; }
branch_exists_remote() { $HAS_REMOTE && git show-ref --verify --quiet "refs/remotes/$REMOTE/$1"; }
tag_exists()           { git show-ref --verify --quiet "refs/tags/$1"; }

# checkout + fast-forward до состояния на remote
checkout_synced() {
  local b="$1"
  if branch_exists_local "$b"; then
    run git checkout -q "$b"
  elif branch_exists_remote "$b"; then
    run git checkout -q -b "$b" --track "$REMOTE/$b"
  else
    die "Ветка '$b' не найдена ни локально, ни в $REMOTE"
  fi
  if branch_exists_remote "$b"; then
    run git merge -q --ff-only "$REMOTE/$b" ||
      die "Ветка '$b' разошлась с $REMOTE/$b — синхронизируйте вручную"
  fi
}

merge_into_current() {
  local src="$1"
  if ! run git merge --no-ff -q "$src" -m "Merge branch '$src' into $(git branch --show-current)"; then
    die "Конфликт при merge '$src'. Разрешите конфликты, сделайте git commit и запустите скрипт ещё раз."
  fi
}

confirm() {
  $ASSUME_YES && return 0
  $DRY_RUN && return 0
  [[ -t 0 ]] || die "Нет терминала для подтверждения — используйте -y"
  local ans
  read -r -p "Продолжить? [y/N] " ans
  [[ "$ans" =~ ^[YyДд]$ ]] || die "Отменено"
}

next_fix_number() {
  local last
  last="$(git tag -l "${VERSION}.*" | grep -E "^${VERSION//./\\.}\.[0-9]+$" |
          awk -F. '{print $NF}' | sort -n | tail -1 || true)"
  [[ -n "$last" ]] || die "Не найдено ни одного тега ${VERSION}.* — сначала сделайте релиз"
  echo $((last + 1))
}

# ---------- проверки ----------
[[ -z "$(git status --porcelain)" ]] || die "Есть незакоммиченные изменения — закоммитьте или уберите их в stash"

START_BRANCH="$(git branch --show-current)"
if $HAS_REMOTE; then
  log "git fetch $REMOTE"
  git fetch -q --tags --prune "$REMOTE"
fi

REL_BRANCH="${RELEASE_PREFIX}${VERSION}"

# ---------- релиз ----------
do_release() {
  local tag="${VERSION}.0"
  if [[ -z "$NEXT_VERSION" ]]; then
    local major minor _patch
    IFS=. read -r major minor _patch <<<"$VERSION"
    NEXT_VERSION="${major}.$((minor + 1)).0-SNAPSHOT"
  fi

  if branch_exists_local "$REL_BRANCH" || branch_exists_remote "$REL_BRANCH"; then
    die "Ветка $REL_BRANCH уже существует"
  fi
  if tag_exists "$tag"; then die "Тег $tag уже существует"; fi

  cat <<EOF

  РЕЛИЗ $VERSION
    ветка:        $DEVELOP_BRANCH -> $REL_BRANCH
    версия:       $tag  (коммит "ap version, release $VERSION")
    тег:          $tag
    develop:      merge $REL_BRANCH, затем версия $NEXT_VERSION
    push:         $($PUSH && echo "да ($REMOTE)" || echo "нет, только локально")

EOF
  confirm

  checkout_synced "$DEVELOP_BRANCH"
  run git checkout -q -b "$REL_BRANCH"
  set_version "$tag"
  commit_poms "ap version, release $VERSION"
  run git tag -a "$tag" -m "Release $tag"

  run git checkout -q "$DEVELOP_BRANCH"
  merge_into_current "$REL_BRANCH"
  set_version "$NEXT_VERSION"
  commit_poms "ap version, next development $NEXT_VERSION"

  if $PUSH; then
    log "Push в $REMOTE"
    run git push --atomic -u "$REMOTE" "$REL_BRANCH" "$DEVELOP_BRANCH" "refs/tags/$tag"
  fi
  RESULT_TAG="$tag"
}

# ---------- фикс ----------
do_fix() {
  if ! branch_exists_local "$REL_BRANCH" && ! branch_exists_remote "$REL_BRANCH"; then
    die "Ветка $REL_BRANCH не найдена — сначала сделайте релиз $VERSION"
  fi

  local n tag
  n="$(next_fix_number)"
  tag="${VERSION}.${n}"
  if tag_exists "$tag"; then die "Тег $tag уже существует"; fi

  cat <<EOF

  ФИКС $tag
    merge:        $DEVELOP_BRANCH -> $REL_BRANCH
    версия:       $tag  (коммит "ap version, fix $tag")
    тег:          $tag
    push:         $($PUSH && echo "да ($REMOTE)" || echo "нет, только локально")

EOF
  confirm

  checkout_synced "$DEVELOP_BRANCH"
  checkout_synced "$REL_BRANCH"
  merge_into_current "$DEVELOP_BRANCH"
  set_version "$tag"
  commit_poms "ap version, fix $tag"
  run git tag -a "$tag" -m "Fix $tag"

  if $PUSH; then
    log "Push в $REMOTE"
    run git push --atomic -u "$REMOTE" "$REL_BRANCH" "refs/tags/$tag"
  fi
  RESULT_TAG="$tag"
}

RESULT_TAG=""
case "$MODE" in
  release) do_release ;;
  fix)     do_fix ;;
esac

# вернуться туда, откуда стартовали
if [[ -n "$START_BRANCH" && "$(git branch --show-current)" != "$START_BRANCH" ]]; then
  run git checkout -q "$START_BRANCH"
fi

log "Готово: $RESULT_TAG$($PUSH || echo ' (локально, для публикации запустите git push или используйте -p)')"
