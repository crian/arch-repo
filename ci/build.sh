#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT/build"
SENTINEL="$BUILD_DIR/.build-complete"
PACKAGES_DIR="$ROOT/packages"
PACKAGES_FILE="$ROOT/packages.txt"
REPO_DIR="$ROOT/repo/x86_64"
AUR_URL="https://aur.archlinux.org"
DB_NAME="crian"
DB_PATH="$REPO_DIR/$DB_NAME.db.tar.zst"
FILES_DB_PATH="$REPO_DIR/$DB_NAME.files.tar.zst"
# Test-only override: direct pacman calls receive --config; makepkg --syncdeps still reads /etc/pacman.conf.
PACMAN_CONF="${PACMAN_CONF:-/etc/pacman.conf}"

export CCACHE_DIR="${CCACHE_DIR:-$ROOT/.ccache}"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-2G}"

owner="${GITHUB_REPOSITORY_OWNER:-USER}"
name="${GITHUB_REPOSITORY:-$owner/arch-repo}"
name="${name#*/}"
if [[ "${name,,}" == "${owner,,}.github.io" ]]; then
  url="https://${owner,,}.github.io"
else
  url="https://${owner,,}.github.io/${name}"
fi

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '\n==> %s\n' "$*"
}

valid_pkg_name() {
  local name="$1"
  [[ "$name" =~ ^[a-z0-9@_+][a-z0-9@._+-]*$ ]] || return 1
  [[ "$name" != *..* ]] || return 1
}

valid_repo_filename() {
  local fname="$1"
  [[ "$fname" =~ ^[A-Za-z0-9@_+][A-Za-z0-9@._+:-]*$ ]] || return 1
  [[ "$fname" != *..* ]] || return 1
}

# Writes "name<TAB>filename" entries from a database archive into $db_entries_file.
load_db_entries() {
  local db="$1" tmp
  local -a descs
  tmp="$(mktemp -d)"
  if ! bsdtar -xf "$db" -C "$tmp" '*/desc' 2>/dev/null; then
    rm -rf -- "$tmp"
    return 1
  fi
  mapfile -t descs < <(find "$tmp" -type f -name desc | sort)
  if ((${#descs[@]} == 0)); then
    rm -rf -- "$tmp"
    return 1
  fi
  if [[ -z "$db_entries_file" ]]; then
    db_entries_file="$(mktemp)"
  fi
  if ! awk '
    FNR == 1 { if (name != "" || fname != "") print name "\t" fname; name = ""; fname = ""; field = "" }
    $0 == "%NAME%" { field = "name"; next }
    $0 == "%FILENAME%" { field = "fname"; next }
    /^%.*%$/ { field = ""; next }
    $0 == "" { field = ""; next }
    field == "name" { name = $0 }
    field == "fname" { fname = $0 }
    END { if (name != "" || fname != "") print name "\t" fname }
  ' "${descs[@]}" > "$db_entries_file"; then
    rm -rf -- "$tmp"
    return 1
  fi
  rm -rf -- "$tmp"
  [[ -s "$db_entries_file" ]]
}

load_db_entries_or_die() {
  local db="$1"
  if ! load_db_entries "$db"; then
    die "invalid or corrupted repository database: $db"
  fi
}

# Returns 0 on success, 2 on HTTP 404, 1 on any other failure.
download_file() {
  local remote="$1" dest="$2" code rc=0
  code="$(curl -sSL -o "$dest.download" -w '%{http_code}' "$remote")" || rc=$?
  if ((rc == 0)) && [[ "$code" == 200 && -s "$dest.download" ]]; then
    if mv -f -- "$dest.download" "$dest"; then
      return 0
    fi
    rm -f -- "$dest.download"
    return 1
  fi
  rm -f -- "$dest.download"
  if ((rc == 0)) && [[ "$code" == 404 ]]; then
    return 2
  fi
  return 1
}

# True when the [crian] section already points at the local repository.
pacman_conf_has_local_repo() {
  awk -v db="$DB_NAME" -v srv="file://$REPO_DIR" '
    /^\[/ {
      header = $0
      sub(/#.*/, "", header)
      sub(/[ \t]+$/, "", header)
      in_repo = (header == "[" db "]")
      next
    }
    in_repo {
      line = $0
      sub(/#.*/, "", line)
      if (line ~ /^[ \t]*Server[ \t]*=/) {
        sub(/^[ \t]*Server[ \t]*=[ \t]*/, "", line)
        sub(/[ \t]+$/, "", line)
        if (line == srv) found = 1
      }
    }
    END { exit !found }
  ' "$PACMAN_CONF"
}

pacman_conf_backup=""
pacman_conf_changed=0
tmp_conf=""
db_download=""
db_entries_file=""

cleanup() {
  local status=$?
  if [[ -n "$tmp_conf" ]]; then
    rm -f -- "$tmp_conf"
  fi
  if [[ -n "$db_download" ]]; then
    rm -f -- "$db_download" "$db_download.download"
  fi
  if [[ -n "$db_entries_file" ]]; then
    rm -f -- "$db_entries_file"
  fi
  if ((pacman_conf_changed)); then
    if sudo cp -- "$pacman_conf_backup" "$PACMAN_CONF"; then
      rm -f -- "$pacman_conf_backup"
    else
      printf 'error: failed to restore %s; backup kept at %s\n' "$PACMAN_CONF" "$pacman_conf_backup" >&2
      status=1
    fi
  elif [[ -n "$pacman_conf_backup" ]]; then
    rm -f -- "$pacman_conf_backup"
  fi
  exit "$status"
}

trap cleanup EXIT

trap 'exit 130' INT
trap 'exit 143' TERM

# Remove stale markers from an earlier run before any early failure can leave them behind.
rm -f -- "$SENTINEL" "$ROOT/repo/.build-complete"

ensure_db_links() {
  [[ -e "$DB_PATH" ]] || return 0
  ln -sfn "$DB_NAME.db.tar.zst" "$REPO_DIR/$DB_NAME.db"
  if [[ -e "$FILES_DB_PATH" ]]; then
    ln -sfn "$DB_NAME.files.tar.zst" "$REPO_DIR/$DB_NAME.files"
  fi
}

[[ $EUID -ne 0 ]] || die "run as a normal user"

for cmd in makepkg repo-add repo-remove git sudo fakeroot gcc make curl bsdtar realpath; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing command: $cmd"
done

[[ -f "$PACKAGES_FILE" ]] || die "missing package list: $PACKAGES_FILE"

mode="all"
ONLY=()
if (($# > 0)); then
  case "$1" in
    --all)
      (($# == 1)) || die "usage: $0 [--all | --only <pkg>...]"
      ;;
    --only)
      shift
      (($# > 0)) || die "usage: $0 [--all | --only <pkg>...]"
      mode="only"
      ONLY=("$@")
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
fi

for requested in "${ONLY[@]}"; do
  valid_pkg_name "$requested" || die "invalid package name: $requested"
done

PACKAGES=()
declare -A seen=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"
  read -r -a words <<< "$line"
  if ((${#words[@]} == 0)); then
    continue
  fi
  ((${#words[@]} == 1)) || die "expected one package name per line: $line"
  name="${words[0]}"
  valid_pkg_name "$name" || die "invalid package name: $name"
  [[ -z "${seen[$name]:-}" ]] || die "duplicate package in packages.txt: $name"
  seen["$name"]=1
  PACKAGES+=("$name")
done < "$PACKAGES_FILE"

if [[ $mode == only ]]; then
  for requested in "${ONLY[@]}"; do
    found=0
    for pkg in "${PACKAGES[@]}"; do
      if [[ "$pkg" == "$requested" ]]; then
        found=1
        break
      fi
    done
    ((found)) || die "package not in packages.txt: $requested"
  done
fi

is_selected() {
  local pkg="$1" requested
  if [[ $mode == all ]]; then
    return 0
  fi
  for requested in "${ONLY[@]}"; do
    if [[ "$requested" == "$pkg" ]]; then
      return 0
    fi
  done
  return 1
}

mkdir -p "$BUILD_DIR" "$REPO_DIR"
BUILD_DIR_REAL="$(realpath -m -- "$BUILD_DIR")"
REPO_DIR_REAL="$(realpath -m -- "$REPO_DIR")"

validate_db_entry() {
  local name="$1" fname="$2"
  valid_pkg_name "$name" || die "invalid package name in repository database: $name"
  [[ -n "$fname" ]] || die "missing filename in repository database for package: $name"
  valid_repo_filename "$fname" || die "invalid filename in repository database: $fname"
  case "$(realpath -m -- "$REPO_DIR/$fname")" in
    "$REPO_DIR_REAL"/*) ;;
    *) die "repository path escapes repository directory: $fname" ;;
  esac
}

log "Fetching repository database from $url"
db_download="$(mktemp "$BUILD_DIR/.db.tar.zst.XXXXXX")"
rc=0
download_file "$url/x86_64/$DB_NAME.db.tar.zst" "$db_download" || rc=$?
if ((rc == 1)); then
  [[ -e "$DB_PATH" ]] || die "failed to download $DB_NAME.db.tar.zst from $url"
  log "Download failed, using local $DB_NAME.db.tar.zst"
elif ((rc == 2)); then
  if [[ -e "$DB_PATH" ]]; then
    log "No database at $url, using local $DB_NAME.db.tar.zst"
  elif [[ $mode == only ]]; then
    die "repository database not found at $url/x86_64/$DB_NAME.db.tar.zst; run --all first"
  else
    log "No existing database at $url, likely the first run"
  fi
else
  if ! load_db_entries "$db_download"; then
    die "downloaded invalid or corrupted repository database: $url/x86_64/$DB_NAME.db.tar.zst"
  fi
  mv -f -- "$db_download" "$DB_PATH"
fi
rm -f -- "$db_download" "$db_download.download"
db_download=""

rc=0
download_file "$url/x86_64/$DB_NAME.files.tar.zst" "$FILES_DB_PATH" || rc=$?
if ((rc == 1)); then
  [[ -e "$FILES_DB_PATH" ]] || die "failed to download $DB_NAME.files.tar.zst from $url"
  log "Download failed, using local $DB_NAME.files.tar.zst"
fi

# The published Pages artifact only contains repo/, so re-fetch the packages
# already listed in the database before modifying it.
declare -A existing_filenames=() existing_pkg_of_file=()
if [[ -e "$DB_PATH" ]]; then
  log "Downloading existing packages"
  load_db_entries_or_die "$DB_PATH"
  while IFS=$'\t' read -r name fname; do
    validate_db_entry "$name" "$fname"
    existing_filenames["$fname"]=1
    existing_pkg_of_file["$fname"]="$name"
    if [[ -e "$REPO_DIR/$fname" ]]; then
      continue
    fi
    rc=0
    download_file "$url/x86_64/$fname" "$REPO_DIR/$fname" || rc=$?
    if ((rc != 0)); then
      die "failed to download $fname"
    fi
  done < "$db_entries_file"
fi

ensure_db_links

if [[ $mode == only && -e "$DB_PATH" ]]; then
  log "Registering local [$DB_NAME] repository"
  if sudo -n true 2>/dev/null; then
    if ! pacman_conf_has_local_repo; then
      pacman_conf_backup="$(mktemp)"
      cp -- "$PACMAN_CONF" "$pacman_conf_backup"
      tmp_conf="$(mktemp)"
      {
        printf '[%s]\nSigLevel = Optional TrustAll\nServer = file://%s\n' "$DB_NAME" "$REPO_DIR"
        awk -v db="$DB_NAME" '
          /^\[/ {
            header = $0
            sub(/#.*/, "", header)
            sub(/[ \t]+$/, "", header)
            skip = (header == "[" db "]")
          }
          !skip { print }
        ' "$PACMAN_CONF"
      } > "$tmp_conf"
      if ! sudo cp -- "$tmp_conf" "$PACMAN_CONF"; then
        die "failed to update $PACMAN_CONF"
      fi
      pacman_conf_changed=1
      rm -f -- "$tmp_conf"
      tmp_conf=""
    fi
    sudo pacman --config "$PACMAN_CONF" -Sy --noconfirm
  else
    log "Skipping local [$DB_NAME] registration: passwordless sudo unavailable"
  fi
fi

BUILT=()
FAILED=()
SKIPPED=()

for pkg in "${PACKAGES[@]}"; do
  is_selected "$pkg" || continue
  dir="$BUILD_DIR/$pkg"
  case "$(realpath -m -- "$dir")" in
    "$BUILD_DIR_REAL"/*) ;;
    *) die "package path escapes build directory: $pkg" ;;
  esac

  if [[ -f "$PACKAGES_DIR/$pkg/PKGBUILD" ]]; then
    log "Using local PKGBUILD for $pkg"
    rm -rf -- "$dir"
    mkdir -p -- "$dir"
    cp -a -- "$PACKAGES_DIR/$pkg/." "$dir/"
  elif [[ -d "$dir/.git" ]]; then
    log "Updating $pkg from AUR"
    if ! git -C "$dir" checkout --quiet -- . || ! git -C "$dir" pull --ff-only --quiet; then
      log "Failed to update $pkg"
      FAILED+=("$pkg")
      continue
    fi
  else
    log "Cloning $pkg from AUR"
    rm -rf -- "$dir"
    if ! git clone --quiet "$AUR_URL/$pkg.git" "$dir"; then
      log "Failed to clone $pkg"
      FAILED+=("$pkg")
      continue
    fi
  fi

  rm -f -- "$dir"/*.pkg.tar.*

  log "Building $pkg"
  if ! (
    cd "$dir"
    makepkg --syncdeps --force --cleanbuild --noconfirm
  ); then
    log "Failed to build $pkg"
    FAILED+=("$pkg")
    continue
  fi

  if ! pkglist="$(cd "$dir" && makepkg --packagelist)"; then
    log "Failed to list package files for $pkg"
    FAILED+=("$pkg")
    continue
  fi

  files=()
  missing=0
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    [[ "$f" = /* ]] || f="$dir/$f"
    if [[ ! -f "$f" ]]; then
      log "Missing package file for $pkg: $f"
      missing=1
      break
    fi
    files+=("$f")
  done <<< "$pkglist"

  if ((missing)) || ((${#files[@]} == 0)); then
    log "No complete package files produced for $pkg"
    FAILED+=("$pkg")
    continue
  fi

  log "Installing ${files[*]##*/}"
  if ! sudo pacman --config "$PACMAN_CONF" -U --needed --noconfirm "${files[@]}"; then
    log "Failed to install $pkg"
    FAILED+=("$pkg")
    continue
  fi

  if [[ $mode == all ]]; then
    unchanged=1
    for f in "${files[@]}"; do
      if [[ -z "${existing_filenames[$(basename -- "$f")]:-}" ]]; then
        unchanged=0
        break
      fi
    done
    if ((unchanged)); then
      log "$pkg unchanged, skipping publish"
      for f in "${files[@]}"; do
        SKIPPED+=("$(basename -- "$f")")
      done
      continue
    fi
  fi

  for f in "${files[@]}"; do
    cp -- "$f" "$REPO_DIR/"
    BUILT+=("$REPO_DIR/$(basename -- "$f")")
  done
done

declare -A referenced=() pkg_of_file=()

if ((${#BUILT[@]} > 0)); then
  log "Updating $DB_NAME.db.tar.zst"
  if [[ $mode == all ]]; then
    repo-add --remove "$DB_PATH" "${BUILT[@]}"
  else
    repo-add "$DB_PATH" "${BUILT[@]}"
  fi
  rm -f -- "$REPO_DIR"/*.old

  load_db_entries_or_die "$DB_PATH"
  while IFS=$'\t' read -r name fname; do
    validate_db_entry "$name" "$fname"
    referenced["$fname"]=1
    pkg_of_file["$fname"]="$name"
  done < "$db_entries_file"

  # Pruning of old versions only happens in --all mode.
  if [[ $mode == all ]]; then
    shopt -s nullglob
    for f in "${BUILT[@]}"; do
      pkgname="${pkg_of_file[$(basename -- "$f")]:-}"
      [[ -n "$pkgname" ]] || continue
      for old in "$REPO_DIR/$pkgname"-*.pkg.tar.*; do
        if [[ -n "${referenced[$(basename -- "$old")]:-}" ]]; then
          continue
        fi
        log "Removing stale file $(basename -- "$old")"
        rm -f -- "$old"
      done
    done
    shopt -u nullglob
  fi
fi

if [[ $mode == all && -e "$DB_PATH" ]]; then
  # Skip DB pruning when a package failed: its pkgname may differ from its directory name.
  if ((${#FAILED[@]} == 0)); then
    declare -A tracked=()
    for pkg in "${PACKAGES[@]}"; do
      tracked["$pkg"]=1
    done
    # A local PKGBUILD may produce a pkgname different from its directory name.
    for f in "${BUILT[@]}"; do
      pkgname="${pkg_of_file[$(basename -- "$f")]:-}"
      if [[ -n "$pkgname" ]]; then
        tracked["$pkgname"]=1
      fi
    done
    for f in "${SKIPPED[@]}"; do
      pkgname="${existing_pkg_of_file[$f]:-}"
      if [[ -n "$pkgname" ]]; then
        tracked["$pkgname"]=1
      fi
    done

    load_db_entries_or_die "$DB_PATH"
    while IFS=$'\t' read -r name fname; do
      validate_db_entry "$name" "$fname"
      if [[ -n "${tracked[$name]:-}" ]]; then
        continue
      fi
      log "Pruning $name"
      repo-remove "$DB_PATH" "$name"
      rm -f -- "$REPO_DIR/$fname"
    done < "$db_entries_file"
    rm -f -- "$REPO_DIR"/*.old
  fi

  referenced=()
  load_db_entries_or_die "$DB_PATH"
  while IFS=$'\t' read -r name fname; do
    validate_db_entry "$name" "$fname"
    referenced["$fname"]=1
  done < "$db_entries_file"

  shopt -s nullglob
  for f in "$REPO_DIR"/*.pkg.tar.*; do
    base="$(basename -- "$f")"
    if [[ -z "${referenced[$base]:-}" ]]; then
      log "Removing unreferenced file $base"
      rm -f -- "$f"
    fi
  done
  shopt -u nullglob
fi

ensure_db_links

if [[ -e "$DB_PATH" ]]; then
log "Writing repo/index.html"
{
  cat <<EOF
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$DB_NAME - Arch repository</title>
<style>
  body { font-family: system-ui, sans-serif; max-width: 46rem; margin: 3rem auto; padding: 0 1rem; line-height: 1.5; }
  pre { background: #f4f4f4; padding: 1rem; overflow-x: auto; }
  code { font-family: ui-monospace, monospace; }
</style>
<h1>$DB_NAME</h1>
<p>Personal Arch Linux package repository. Last build: $(date -u '+%Y-%m-%d %H:%M UTC')</p>
<pre>[$DB_NAME]
SigLevel = Optional TrustAll
Server = $url/\$arch</pre>
<p>Packages:</p>
<ul>
EOF

  declare -A listed=()
  load_db_entries_or_die "$DB_PATH"
  while IFS=$'\t' read -r name fname; do
    validate_db_entry "$name" "$fname"
    listed["$fname"]=1
  done < "$db_entries_file"
  shopt -s nullglob
  repo_files=("$REPO_DIR"/*.pkg.tar.*)
  shopt -u nullglob
  mapfile -t entries < <(
    for f in "${repo_files[@]}"; do
      base="$(basename -- "$f")"
      [[ "$f" != *.sig ]] || continue
      [[ -n "${listed[$base]:-}" ]] || continue
      printf '%s\n' "$base"
    done | sort
  )
  for base in "${entries[@]}"; do
    printf '  <li><a href="x86_64/%s">%s</a></li>\n' "$base" "$base"
  done

  cat <<EOF
</ul>
</html>
EOF
} > "$ROOT/repo/index.html"

# Marks publishable state; the workflow uploads repo/ only when this exists.
: > "$SENTINEL"
else
  rm -f -- "$ROOT/repo/index.html"
fi

log "Summary"
printf '    built (%d):\n' "${#BUILT[@]}"
for f in "${BUILT[@]}"; do
  printf '      %s\n' "$(basename -- "$f")"
done
if ((${#FAILED[@]} > 0)); then
  printf '    failed (%d):\n' "${#FAILED[@]}"
  for pkg in "${FAILED[@]}"; do
    printf '      %s\n' "$pkg"
  done
  exit 1
fi
