#!/bin/bash
# Build the Debian packages of this checkout for ddimension/debian_repository.
#
#   debian-build.sh <outdir> [full|binary]
#
# full:   source package + binary packages of this architecture (one job does
#         this; the source package must exist exactly once)
# binary: binary packages only (the other architectures)
#
# The version comes from the commit: <CMake project version>+git<UTC commit
# time>.<sha>-0~av1, the project version being the one the binaries report
# (the last release; develop bumps it when releasing). "+git" sorts above that
# release and below the next one, the commit time keeps successive snapshots
# in order. The upstream tarball is
# `git archive HEAD`, snapweb is a second upstream component (orig-snapweb)
# installed into snapserver's document root. The packaging is upstream's
# extras/package/debian with a generated changelog, our maintainer and the
# build options in debian/rules. Runs as root in debian:<dist> (installs the
# build dependencies itself) or as a user with them installed.
#
# Env: DIST (default trixie), SNAPWEB_VERSION (default v0.9.2)
# Prints the version and, under GitHub Actions, outputs version= and tag=.
# shellcheck disable=SC2016  # $(...) in single quotes: make variables
set -euo pipefail
OUT=$(realpath -m "$1"); MODE=${2:-full}
DIST=${DIST:-trixie}
SNAPWEB_VERSION=${SNAPWEB_VERSION:-v0.9.2}
MAINTAINER="André Valentin <a.valentin@ddimension.net>"
ROOT=$(git rev-parse --show-toplevel)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

up=$(sed -n '/^project(/,/)/s/.*VERSION \([0-9][0-9.]*\).*/\1/p' "$ROOT/CMakeLists.txt" | head -n1)
[ -n "$up" ] || { echo "no project VERSION in CMakeLists.txt" >&2; exit 1; }
ts=$(TZ=UTC git -C "$ROOT" show -s --format=%cd --date=format-local:%Y%m%d%H%M%S HEAD)
sha=$(git -C "$ROOT" rev-parse --short=8 HEAD)
UPVER="$up+git$ts.$sha"
VERSION="$UPVER-0~av1"
TAG="debian/$(echo "$VERSION" | tr ':~' '%_')"
echo "snapcast $VERSION for $DIST ($MODE), tag $TAG"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
	{ echo "version=$VERSION"; echo "tag=$TAG"; } >> "$GITHUB_OUTPUT"
fi

echo "::group::upstream tarballs"
git -C "$ROOT" archive --format=tar --prefix="snapcast-$UPVER/" HEAD \
	| gzip -9n > "$WORK/snapcast_$UPVER.orig.tar.gz"
mkdir -p "$WORK/snapweb/snapweb"
curl -fsSL -o "$WORK/snapweb.zip" \
	"https://github.com/snapcast/snapweb/releases/download/$SNAPWEB_VERSION/snapweb.zip"
(cd "$WORK/snapweb/snapweb" && unzip -q "$WORK/snapweb.zip")
tar -C "$WORK/snapweb" --sort=name --owner=0 --group=0 --numeric-owner \
	--mtime="@$(git -C "$ROOT" show -s --format=%ct HEAD)" -cf - snapweb \
	| gzip -9n > "$WORK/snapcast_$UPVER.orig-snapweb.tar.gz"
echo "::endgroup::"

SRC="$WORK/snapcast-$UPVER"
tar -C "$WORK" -xzf "$WORK/snapcast_$UPVER.orig.tar.gz"
mkdir "$SRC/snapweb"
tar -C "$SRC/snapweb" --strip-components=1 -xzf "$WORK/snapcast_$UPVER.orig-snapweb.tar.gz"
cp -R "$SRC/extras/package/debian" "$SRC/debian"
rm -f "$SRC/debian/changelog_md2deb.py"

# packaging: our maintainer, the build dependencies CMake needs, the options
# (the $(...) in single quotes are make variables of debian/rules)
sed -i -e "s/^Maintainer: .*/Maintainer: $MAINTAINER/" \
	-e '/^Vcs-/d' \
	-e 's|^Build-Depends: debhelper (>= 10~),|Build-Depends: debhelper (>= 10~), cmake, pkgconf, libboost-dev, libexpat1-dev,|' \
	"$SRC/debian/control"
sed -i 's|dh_auto_configure -- $(CMAKEFLAGS)|dh_auto_configure -- -DCMAKE_BUILD_TYPE=Release -DREVISION=$(REVISION) -DSNAPWEB_DIR=$(CURDIR)/snapweb $(CMAKEFLAGS)|' \
	"$SRC/debian/rules"
sed -i "/^export DEB_BUILD_OPTIONS/a REVISION = $sha" "$SRC/debian/rules"
grep -q 'SNAPWEB_DIR=$(CURDIR)/snapweb' "$SRC/debian/rules" || { echo "debian/rules: configure line not found" >&2; exit 1; }
cat > "$SRC/debian/changelog" <<EOF
snapcast ($VERSION) $DIST; urgency=medium

  * Snapshot of ddimension/snapcast branch feature/mptcp at $sha:
    snapcast develop with Multipath TCP support for server and client
    (snapcast/snapcast#1552). MPTCP is off by default: snapserver.conf
    [tcp-streaming] mptcp = true, snapclient --mptcp.
  * snapweb $SNAPWEB_VERSION as upstream component (orig-snapweb).

 -- $MAINTAINER  $(date -R -d "@$(git -C "$ROOT" show -s --format=%ct HEAD)")
EOF

if [ "$(id -u)" = 0 ]; then
	echo "::group::build dependencies"
	apt-get update -q
	(cd "$SRC" && mk-build-deps --install --remove \
		--tool 'apt-get -y -q --no-install-recommends' debian/control)
	echo "::endgroup::"
fi

echo "::group::dpkg-buildpackage ($MODE)"
case $MODE in
full) opts=(-F -sa) ;;
binary) opts=(-B) ;;
*) echo "mode: full or binary" >&2; exit 1 ;;
esac
(cd "$SRC" && dpkg-buildpackage -us -uc -j"$(nproc)" "${opts[@]}")
echo "::endgroup::"

mkdir -p "$OUT"
find "$WORK" -maxdepth 1 \( -name '*.deb' -o -name '*.ddeb' -o -name '*.dsc' \
	-o -name '*.tar.*' -o -name '*.changes' -o -name '*.buildinfo' \) \
	-exec cp -L {} "$OUT/" \;
# binary mode: the upstream tarballs belong to the full build only
[ "$MODE" = full ] || rm -f "$OUT"/*.orig*.tar.* "$OUT"/*.debian.tar.*
ls -la "$OUT"
