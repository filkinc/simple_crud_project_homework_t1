#!/usr/bin/env bash
#
# release.sh — релизные и фикс-сборки многомодульного Maven-проекта.
#
#   Релиз (по умолчанию):  ./release.sh -v 6.19.0 [-p]
#     1. ветка release-6.19.0 от develop
#     2. версия во всех pom.xml -> 6.19.0.0
#     3. коммит "up version, release 6.19.0"
#     4. тег 6.19.0.0
#     5. merge release-6.19.0 -> develop
#     6. версия в develop -> 6.20.0-SNAPSHOT (+ коммит)
#
#   Фикс:                  ./release.sh -f -v 6.19.0 [-p]
#     1. (фикс уже закоммичен в develop)
#     2. merge develop -> release-6.19.0
#     3. версия -> 6.19.0.X (X = последний тег 6.19.0.* + 1)
#     4. коммит "up version, fix 6.19.0.X"
#     5. тег 6.19.0.X
#
#   Проверили локально и всё ок  -> ./release.sh [-f] -v 6.19.0 --publish
#   Передумали (ещё не пушили)   -> ./release.sh [-f] -v 6.19.0 --rollback
#
set -Eeuo pipefail

# ---------- настройки (можно переопределить через env) ----------
REMOTE="${REMOTE:-origin}"
DEVELOP_BRANCH="${DEVELOP_BRANCH:-develop}"
RELEASE_PREFIX="${RELEASE_PREFIX:-release-}"
VERSION_TOOL="${VERSION_TOOL:-auto}"   # auto | maven | sed
COMMIT_PREFIX="${COMMIT_PREFIX:-up version}"

# ---------- параметры ----------
MODE="release"
ACTION="run"        # run | publish | rollback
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
      --publish         запушить уже собранный локально релиз/фикс (ничего не пересобирая)
  -r, --rollback        откатить локальный, ещё не запушенный релиз/фикс
      --next X.Y.Z-SNAPSHOT
                        следующая dev-версия для develop (по умолчанию X.(Y+1).0-SNAPSHOT)
  -n, --dry-run         только показать, что будет сделано
  -y, --yes             не спрашивать подтверждение
  -h, --help            эта справка

Переменные окружения:
  REMOTE=$REMOTE  DEVELOP_BRANCH=$DEVELOP_BRANCH  RELEASE_PREFIX=$RELEASE_PREFIX
  VERSION_TOOL=$VERSION_TOOL  (auto: mvnw/mvn versions:set, иначе sed; maven; sed)
  COMMIT_PREFIX="$COMMIT_PREFIX"

Примеры:
  $(basename "$0") -v 6.19.0                 релиз локально
  $(basename "$0") -v 6.19.0 --publish       запушить его после проверки
  $(basename "$0") -v 6.19.0 --rollback      или откатить
  $(basename "$0") -f -v 6.19.0 -p           фикс сразу с push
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
  if [[ "$ACTION" == run ]] && ! $PUSH; then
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
    --publish)     ACTION="publish"; shift ;;
    -r|--rollback) ACTION="rollback"; shift ;;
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
if [[ -n "$NEXT_VERSION" && ( "$MODE" == "fix" || "$ACTION" != run ) ]]; then
  die "--next имеет смысл только при сборке релиза"
fi
if [[ "$ACTION" == rollback ]] && $PUSH; then
  die "--rollback и --push несовместимы"
fi
[[ "$ACTION" == publish ]] && PUSH=true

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
if $PUSH && ! $HAS_REMOTE; then die "Нужен push, но remote '$REMOTE' не настроен"; fi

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
# есть ли ref на сервере (спрашиваем сам remote, а не локальный кэш)
remote_has_ref()       { $HAS_REMOTE && git ls-remote --exit-code "$REMOTE" "$1" >/dev/null 2>&1; }
parent_count()         { git rev-list --parents -n1 "$1" | awk '{print NF-1}'; }
is_ancestor()          { git merge-base --is-ancestor "$1" "$2"; }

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

last_fix_number() {
  local last
  last="$(git tag -l "${VERSION}.*" | grep -E "^${VERSION//./\\.}\.[0-9]+$" |
          awk -F. '{print $NF}' | sort -n | tail -1 || true)"
  [[ -n "$last" ]] || die "Не найдено ни одного тега ${VERSION}.* — сначала сделайте релиз"
  echo "$last"
}
next_fix_number() { echo $(( $(last_fix_number) + 1 )); }

# ---------- проверки ----------
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || die "Есть незакоммиченные изменения в отслеживаемых файлах — закоммитьте или уберите их в stash"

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
    версия:       $tag  (коммит "$COMMIT_PREFIX, release $VERSION")
    тег:          $tag
    develop:      merge $REL_BRANCH, затем версия $NEXT_VERSION
    push:         $($PUSH && echo "да ($REMOTE)" || echo "нет, только локально")

EOF
  confirm

  checkout_synced "$DEVELOP_BRANCH"
  run git checkout -q -b "$REL_BRANCH"
  set_version "$tag"
  commit_poms "$COMMIT_PREFIX, release $VERSION"
  run git tag -a "$tag" -m "Release $tag"

  run git checkout -q "$DEVELOP_BRANCH"
  merge_into_current "$REL_BRANCH"
  set_version "$NEXT_VERSION"
  commit_poms "$COMMIT_PREFIX, next development $NEXT_VERSION"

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
    версия:       $tag  (коммит "$COMMIT_PREFIX, fix $tag")
    тег:          $tag
    push:         $($PUSH && echo "да ($REMOTE)" || echo "нет, только локально")

EOF
  confirm

  checkout_synced "$DEVELOP_BRANCH"
  checkout_synced "$REL_BRANCH"
  merge_into_current "$DEVELOP_BRANCH"
  set_version "$tag"
  commit_poms "$COMMIT_PREFIX, fix $tag"
  run git tag -a "$tag" -m "Fix $tag"

  if $PUSH; then
    log "Push в $REMOTE"
    run git push --atomic -u "$REMOTE" "$REL_BRANCH" "refs/tags/$tag"
  fi
  RESULT_TAG="$tag"
}

# ---------- публикация собранного локально ----------
do_publish() {
  local tag refs
  branch_exists_local "$REL_BRANCH" || die "Локальной ветки $REL_BRANCH нет — публиковать нечего"
  if [[ "$MODE" == release ]]; then
    tag="${VERSION}.0"
    tag_exists "$tag" || die "Локального тега $tag нет — сначала соберите релиз"
    is_ancestor "$REL_BRANCH" "$DEVELOP_BRANCH" ||
      die "$REL_BRANCH ещё не влита в $DEVELOP_BRANCH — релиз собран не до конца"
    refs=("$REL_BRANCH" "$DEVELOP_BRANCH" "refs/tags/$tag")
  else
    tag="${VERSION}.$(last_fix_number)"
    [[ "$tag" != "${VERSION}.0" ]] || die "Фиксов для $VERSION ещё не было"
    refs=("$REL_BRANCH" "refs/tags/$tag")
  fi
  if remote_has_ref "refs/tags/$tag"; then die "Тег $tag уже есть в $REMOTE — уже опубликовано"; fi

  printf '\n  PUBLISH %s -> %s:  %s\n\n' "$tag" "$REMOTE" "${refs[*]}"
  confirm
  run git push --atomic -u "$REMOTE" "${refs[@]}"
  RESULT_TAG="$tag"
}

# ---------- откат локального релиза ----------
rollback_release() {
  local tag="${VERSION}.0" rel_tip merge target="" reset_dev=false
  branch_exists_local "$REL_BRANCH" || die "Локальной ветки $REL_BRANCH нет — откатывать нечего"
  if remote_has_ref "refs/heads/$REL_BRANCH" || remote_has_ref "refs/tags/$tag"; then
    die "$REL_BRANCH или тег $tag уже есть в $REMOTE — локальный откат небезопасен"
  fi
  rel_tip="$(git rev-parse "$REL_BRANCH")"

  # Если релиз уже влит в develop, develop должен выглядеть ровно так:
  #   develop   = коммит со SNAPSHOT-версией
  #   develop~1 = merge, второй родитель которого = вершина release-ветки
  if is_ancestor "$rel_tip" "$DEVELOP_BRANCH"; then
    merge="$(git rev-parse "$DEVELOP_BRANCH~1" 2>/dev/null || true)"
    if [[ -z "$merge" || "$(parent_count "$merge")" != 2 ||
          "$(git rev-parse "$merge^2")" != "$rel_tip" ]]; then
      die "$DEVELOP_BRANCH не в ожидаемом состоянии (после релиза уже были коммиты?) — откатите вручную"
    fi
    if branch_exists_remote "$DEVELOP_BRANCH" && is_ancestor "$merge" "$REMOTE/$DEVELOP_BRANCH"; then
      die "$DEVELOP_BRANCH с релизом уже запушен — локальный откат небезопасен"
    fi
    target="$(git rev-parse "$DEVELOP_BRANCH~2")"
    reset_dev=true
  fi

  printf '\n  ROLLBACK релиза %s (локально)\n' "$VERSION"
  $reset_dev && printf '    %-12s reset --hard на %s (убрать merge и SNAPSHOT-коммит)\n' "$DEVELOP_BRANCH:" "$(git log -1 --format='%h %s' "$target")"
  tag_exists "$tag" && printf '    %-12s удалить\n' "тег $tag:"
  printf '    %-12s удалить\n\n' "$REL_BRANCH:"
  confirm

  run git checkout -q "$DEVELOP_BRANCH"
  $reset_dev && run git reset -q --hard "$target"
  if tag_exists "$tag"; then run git tag -d "$tag" >/dev/null; fi
  run git branch -q -D "$REL_BRANCH"
  RESULT_TAG="откат $tag"
}

# ---------- откат локального фикса ----------
rollback_fix() {
  local n tag tag_commit prev target
  branch_exists_local "$REL_BRANCH" || die "Локальной ветки $REL_BRANCH нет — откатывать нечего"
  n="$(last_fix_number)"
  [[ "$n" -ge 1 ]] || die "Фиксов для $VERSION нет — откатывать нечего"
  tag="${VERSION}.${n}"
  if remote_has_ref "refs/tags/$tag"; then die "Тег $tag уже есть в $REMOTE — локальный откат небезопасен"; fi

  tag_commit="$(git rev-parse "$tag^{commit}")"
  [[ "$tag_commit" == "$(git rev-parse "$REL_BRANCH")" ]] ||
    die "Тег $tag не на вершине $REL_BRANCH (после него были коммиты) — откатите вручную"
  if branch_exists_remote "$REL_BRANCH" && is_ancestor "$tag_commit" "$REMOTE/$REL_BRANCH"; then
    die "$REL_BRANCH с фиксом уже запушена — локальный откат небезопасен"
  fi

  # tag_commit = смена версии; перед ним обычно merge develop -> release
  prev="$(git rev-parse "$tag_commit~1")"
  if [[ "$(parent_count "$prev")" == 2 ]] && is_ancestor "$prev^2" "$DEVELOP_BRANCH"; then
    target="$(git rev-parse "$prev^1")"
  else
    target="$prev"
  fi

  printf '\n  ROLLBACK фикса %s (локально)\n' "$tag"
  printf '    %-16s reset --hard на %s\n' "$REL_BRANCH:" "$(git log -1 --format='%h %s' "$target")"
  printf '    %-16s удалить\n\n' "тег $tag:"
  confirm

  run git checkout -q "$REL_BRANCH"
  run git reset -q --hard "$target"
  run git tag -d "$tag" >/dev/null
  RESULT_TAG="откат $tag"
}

RESULT_TAG=""
case "$ACTION:$MODE" in
  run:release)      do_release ;;
  run:fix)          do_fix ;;
  publish:*)        do_publish ;;
  rollback:release) rollback_release ;;
  rollback:fix)     rollback_fix ;;
esac

# вернуться туда, откуда стартовали (если ветка ещё существует)
if [[ -n "$START_BRANCH" && "$(git branch --show-current)" != "$START_BRANCH" ]] &&
   branch_exists_local "$START_BRANCH"; then
  run git checkout -q "$START_BRANCH"
fi

if [[ "$ACTION" == run ]] && ! $PUSH; then
  log "Готово: $RESULT_TAG (локально). Опубликовать: --publish, откатить: --rollback"
else
  log "Готово: $RESULT_TAG"
fi
