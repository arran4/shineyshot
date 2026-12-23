#!/usr/bin/env bash
set -euo pipefail

candidate=$(realpath -- "${1:?candidate directory}")
version=${2:?stable version}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
pkg="shineyshot-bin-$version"
work=$(mktemp -d)
portage_container=
cleanup() {
  if [[ -n "$portage_container" ]]; then docker rm -v "$portage_container" >/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
overlay="$work/overlay"
distfiles="$work/distfiles"
mkdir -p "$overlay/profiles" "$overlay/metadata" "$overlay/app-misc/shineyshot-bin" "$distfiles" "$work/native"
printf '%s\n' shineyshot-smoke > "$overlay/profiles/repo_name"
printf '%s\n' 8 > "$overlay/profiles/eapi"
printf '%s\n' app-misc > "$overlay/profiles/categories"
printf '%s\n' 'masters = gentoo' 'thin-manifests = true' 'manifest-hashes = BLAKE2B SHA512' 'manifest-required-hashes = BLAKE2B SHA512' > "$overlay/metadata/layout.conf"
recipe="$candidate/$pkg.ebuild"
cp -- "$recipe" "$overlay/app-misc/shineyshot-bin/"
bash -n "$recipe"
checksums=shineyshot_checksums.txt
if [[ ! -f "$candidate/$checksums" ]]; then
  gh release download "v$version" --repo arran4/shineyshot --pattern "$checksums" --dir "$candidate"
fi
for arch in x86_64 armv7 arm64 i386; do
  archive="shineyshot_${version}_Linux_${arch}.tar.gz"
  case "$arch" in
    x86_64) keyword=amd64 ;;
    armv7) keyword=arm ;;
    arm64) keyword=arm64 ;;
    i386) keyword=x86 ;;
  esac
  grep -F "$keyword? (" "$recipe" | grep -F "$archive"
  if [[ ! -f "$candidate/$archive" ]]; then
    gh release download "v$version" --repo arran4/shineyshot --pattern "$archive" --dir "$candidate"
  fi
  (cd "$candidate"; awk -v file="$archive" '$2 == file {print}' "$checksums" | sha256sum --check --strict -)
  inventory=$(tar -tzf "$candidate/$archive")
  for member in shineyshot Makefile README.md assets/shineyshot.desktop assets/icons/shineyshot.svg docs/shineyshot.1; do
    grep -Fx "$member" <<< "$inventory"
  done
  if [[ "$version" != 1.0.9 ]]; then
    grep -Fx LICENSE <<< "$inventory"
  fi
  cp -- "$candidate/$archive" "$distfiles/$pkg-$archive"
done
! grep -Fq 'Linux_armv6.tar.gz' "$recipe"
tar -xzf "$candidate/shineyshot_${version}_Linux_x86_64.tar.gz" -C "$work/native"
stage3=gentoo/stage3@sha256:b49a69efcf22e141a2cc5e6a08fe75d651463d8ecec0ec055c2da4b97056ec89
portage=gentoo/portage@sha256:ba123797c5c0f8b5c3de0af4cddbaf5878e9d277161dbdb45e740c7d449f7058
portage_container=$(docker create -v /var/db/repos/gentoo "$portage" /bin/true)
docker run --rm --network none --volumes-from "$portage_container:ro" \
  --mount "type=bind,src=$overlay,dst=/candidate-overlay,readonly" \
  --mount "type=bind,src=$distfiles,dst=/candidate-distfiles,readonly" \
  --mount "type=bind,src=$work/native,dst=/native,readonly" \
  "$stage3" /bin/bash -euc '
    pkg=$1
    mkdir -p /etc/portage/repos.conf /etc/portage/package.accept_keywords /etc/portage/package.use
    printf "%s\n" "[gentoo]" "location = /var/db/repos/gentoo" "auto-sync = no" > /etc/portage/repos.conf/gentoo.conf
    printf "%s\n" "[shineyshot-smoke]" "location = /var/db/repos/smoke" "masters = gentoo" "auto-sync = no" > /etc/portage/repos.conf/smoke.conf
    printf "%s\n" "app-misc/shineyshot-bin ~amd64" > /etc/portage/package.accept_keywords/shineyshot
    mkdir -p /var/db/repos/smoke /var/cache/distfiles
    cp -R /candidate-overlay/. /var/db/repos/smoke/
    cp -R /candidate-distfiles/. /var/cache/distfiles/
    chown -R portage:portage /var/cache/distfiles /var/db/repos/smoke/app-misc/shineyshot-bin
    ebuild "/var/db/repos/smoke/app-misc/shineyshot-bin/$pkg.ebuild" manifest
    for doc in -doc doc; do
      printf "app-misc/shineyshot-bin %s\n" "$doc" >/etc/portage/package.use/shineyshot
      emerge --color=n --ask=n --oneshot "=app-misc/$pkg::shineyshot-smoke"
      cmp /usr/bin/shineyshot /native/shineyshot
      test "$(readlink -f /opt/bin/shineyshot)" = /usr/bin/shineyshot
      cmp /usr/share/applications/shineyshot.desktop /native/assets/shineyshot.desktop
      cmp /usr/share/icons/hicolor/scalable/apps/shineyshot.svg /native/assets/icons/shineyshot.svg
      manpage=$(find /usr/share/man/man1 -name "shineyshot.1*" -print -quit)
      test -n "$manpage"
      /usr/bin/shineyshot --help
      if [[ "$doc" == doc ]]; then
        test -n "$(find "/usr/share/doc/$pkg" -name "README.md*" -print -quit)"
      else
        if [[ -d "/usr/share/doc/$pkg" ]]; then
          test -z "$(find "/usr/share/doc/$pkg" -name "README.md*" -print -quit)"
        fi
      fi
    done
  ' bash "$pkg"
desktop-file-validate "$work/native/assets/shineyshot.desktop"
# Exercise the same executable bytes verified inside Gentoo.
XDG_SESSION_TYPE=x11 dbus-run-session -- xvfb-run -a bash -euc '
  exe=$1
  "$exe" editor &
  pid=$!
  trap "kill $pid 2>/dev/null || true" EXIT
  for attempt in {1..30}; do
    kill -0 "$pid"
    tree=$(xwininfo -root -tree)
    window=$(awk "/ShineyShot - Editor/ {print \$1; exit}" <<< "$tree")
    if [[ -n "$window" ]] && xwininfo -id "$window" | grep -F "Map State: IsViewable"; then
      echo "Opened ShineyShot editor window $window"
      exit 0
    fi
    sleep 1
  done
  xwininfo -root -tree >&2
  echo "No viewable ShineyShot editor window appeared" >&2
  exit 1
' bash "$work/native/shineyshot"
