#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Build (optional) and deploy dev.idroid.ext.appleauth .deb to a connected iDroid device,
# picking the package for the bootstrap (RootHide or rootless) installed there. ElleKit has
# to be installed already: dpkg does not download dependencies.
#
# Usage:
#   ./deploy.sh [--build] [--no-launch]
#   ANDROID_SERIAL=<serial> ./deploy.sh --build
set -eu

DIR="$(cd "$(dirname "$0")" && pwd)"
DO_BUILD=0
DO_LAUNCH=1

for arg in "$@"; do
  case "$arg" in
    --build) DO_BUILD=1 ;;
    --no-launch) DO_LAUNCH=0 ;;
    -h|--help)
      echo "Usage: [ANDROID_SERIAL=<serial>] $0 [--build] [--no-launch]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [ "$DO_BUILD" -eq 1 ]; then
  "$DIR/build.sh"
fi

VERSION="$(sed -n 's/^Version:[[:space:]]*//p' "$DIR/DEBIAN/control" | head -n1)"

ADB="adb"
if [ -n "${ANDROID_SERIAL:-}" ]; then
  ADB="adb -s $ANDROID_SERIAL"
fi

if $ADB shell "run-as dev.idroid.panel true" >/dev/null 2>&1; then
  RUN_AS_PANEL() { $ADB shell "run-as dev.idroid.panel sh -c '$1'"; }
else
  echo "==> dev.idroid.panel is not debuggable; falling back to su..."
  PANEL_UID="$($ADB shell "su -c 'stat -c %u /data/user/0/dev.idroid.panel/files'" | tr -d '\r\n')"
  RUN_AS_PANEL() { $ADB shell "su $PANEL_UID -c 'cd /data/user/0/dev.idroid.panel && $1'"; }
fi

# The bootstrap's root inside the guest; empty when there is none.
JBROOT="$(RUN_AS_PANEL '
  if grep -q "/\.jbroot-" files/root/private/var/db/idroid/bootstrap.plist 2>/dev/null; then
    for d in files/root/private/var/containers/Bundle/Application/.jbroot-*; do
      echo "${d#files/root}"
      break
    done
  elif [ -d files/root/var/jb/usr ]; then
    echo /var/jb
  fi
' | tr -d '\r\n')"
case "$JBROOT" in
  /var/jb) ARCH=iphoneos-arm64; PREFIX=/var/jb ;;
  */.jbroot-*) ARCH=iphoneos-arm64e; PREFIX="" ;;  # its dpkg sees paths from inside the root
  *)
    echo "error: no bootstrap in the guest; install one in iDroid's settings (Device)" >&2
    exit 1
    ;;
esac

DEB="$DIR/out/dev.idroid.ext.appleauth_${VERSION}_${ARCH}.deb"
if [ ! -f "$DEB" ]; then
  echo "error: package not found: $DEB (run ./build.sh or pass --build)" >&2
  exit 1
fi
echo "==> Pushing $(basename "$DEB") for $JBROOT..."
$ADB push "$DEB" /data/local/tmp/appleauth.deb

echo "==> Stopping running iDroid app & guest processes..."
$ADB shell am force-stop dev.idroid.panel
RUN_AS_PANEL '
  for p in $(ps -o pid= -u $(id -u)); do
    [ "$p" = "$$" ] && continue
    [ "$p" = "$PPID" ] && continue
    comm=$(cat /proc/$p/comm 2>/dev/null || true)
    case "$comm" in
      sh|run-as|su|ps|cat|grep) continue ;;
      *libikernel*|*ikernel*|launchd|idroid-anisette*|idroid-nacd*|idroid-fairplay*)
        kill -9 $p 2>/dev/null || true
        ;;
    esac
  done
' 2>/dev/null || true

echo "==> Installing package via guest dpkg..."
RUN_AS_PANEL '
  set -e
  jbroot='"$JBROOT"'
  prefix='"$PREFIX"'
  tmp=files/root$jbroot/tmp
  mkdir -p files/dev/dpkg
  [ -d $tmp ] || { mkdir -p $tmp; chmod 1777 $tmp; }
  LIB=$(dirname $(pm path dev.idroid.panel | sed s/package://))/lib/arm64
  # The switch was --sileo up to iDroid 0.12.0; an unknown one makes ikernel exit.
  packages=--packages
  grep -q -e --packages "$LIB/libikernel.so" || packages=--sileo
  dpkg() {
    "$LIB/libikernel.so" --root files/root --scratch files/dev/dpkg --panel-port 0 $packages \
      $jbroot/usr/bin/dpkg "$@"
  }
  if ! dpkg -s ellekit 2>/dev/null | grep -q "^Status: install ok installed"; then
    echo "error: ElleKit is not installed; install it in Irisin first" >&2
    exit 1
  fi
  cp /data/local/tmp/appleauth.deb $tmp/appleauth.deb
  dpkg --no-triggers -i $prefix/tmp/appleauth.deb
  dpkg -s dev.idroid.ext.appleauth | grep -E "^(Package|Status|Version|Architecture):"
  rm -f $tmp/appleauth.deb
'
$ADB shell rm -f /data/local/tmp/appleauth.deb

if [ "$DO_LAUNCH" -eq 1 ]; then
  echo "==> Relaunching dev.idroid.panel..."
  $ADB shell am start -n dev.idroid.panel/.MainActivity >/dev/null
fi
echo "==> Done (v$VERSION deployed)."
