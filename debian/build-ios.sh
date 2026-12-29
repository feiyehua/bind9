#!/usr/bin/env bash
set -euo pipefail

work="$RUNNER_TEMP/bind-ios"
deps="$work/deps"
libdir="$PREFIX/usr/lib/bind9-dnsutils"
trust="$PREFIX/usr/share/bind9-dnsutils/ssl"
sdk="$PWD/sdk/iPhoneOS16.5.sdk"
jobs=$(nproc)
mkdir -p "$deps" packages root/DEBIAN

export PATH="$(llvm-config --bindir):$PATH"
export CC=clang AR=llvm-ar RANLIB=llvm-ranlib NM=llvm-nm
export STRIP=llvm-strip CC_FOR_BUILD=cc
export LD="$(command -v ld64.lld)" OTOOL=llvm-otool
export CFLAGS=-Os CPPFLAGS= ASFLAGS=
export LDFLAGS="-fuse-ld=$LD -Wl,-platform_version,ios,$MIN,16.5,-headerpad_max_install_names"
export PKG_CONFIG_LIBDIR="$deps/lib/pkgconfig" PKG_CONFIG_PATH=
cross=(--build="$(dpkg-architecture -qDEB_BUILD_GNU_TYPE)" --host=aarch64-apple-darwin)

fetch_source() {
    mkdir -p "$work/$1"
    curl -fsSL --retry 3 "$2" -o "$work/$1.tar"
    tar -xf "$work/$1.tar" -C "$work/$1" --strip-components=1
}

fetch_source openssl https://github.com/openssl/openssl/releases/download/openssl-3.5.5/openssl-3.5.5.tar.gz
fetch_source uv https://dist.libuv.org/dist/v1.51.0/libuv-v1.51.0.tar.gz
fetch_source urcu https://lttng.org/files/urcu/userspace-rcu-0.15.2.tar.bz2
fetch_source nghttp2 https://github.com/nghttp2/nghttp2/releases/download/v1.68.0/nghttp2-1.68.0.tar.xz

(
    cd "$work/openssl"
    target="--target=arm64-apple-ios$MIN -isysroot$sdk"
    export CFLAGS="$target $CFLAGS" CPPFLAGS="$target" ASFLAGS="$target"
    export LDFLAGS="$target $LDFLAGS"
    ./Configure ios64-xcrun CC="$CC" AR="$AR" RANLIB="$RANLIB" \
        --prefix="$deps" --libdir=lib --openssldir="$trust" \
        shared no-tests no-apps
    make -j"$jobs" build_libs
    make install_dev
)

# Libtool drops --target when linking shared libraries. Keep the iOS
# target and SDK in the compiler driver, leaving CC_FOR_BUILD native.
export CC="$work/ios-clang" CXX="$work/ios-clang++" CXXFLAGS=-Os
for driver in clang clang++; do
    cat > "$work/ios-$driver" <<EOF
#!/bin/sh
exec $driver --target=arm64-apple-ios$MIN -isysroot "$sdk" "\$@"
EOF
    chmod +x "$work/ios-$driver"
done

for name in uv urcu nghttp2; do
    (
        cd "$work/$name"
        options=()
        case "$name" in
            uv) test -f configure || sh autogen.sh ;;
            nghttp2) options+=(--enable-lib-only) ;;
        esac
        ./configure "${cross[@]}" --prefix="$deps" --disable-static "${options[@]}"
        if [[ $name == urcu ]]; then
            # The top-level install also builds liburcu's test executables.
            make -j"$jobs" -C include install
            make -j"$jobs" -C src install
        else
            make -j"$jobs" install
        fi
    )
done

autoreconf -fi
# Avoid probing Ubuntu's krb5-config and LMDB installation while cross-building.
./configure "${cross[@]}" --prefix="$PREFIX/usr" --libdir="$libdir" \
    --sysconfdir="$PREFIX/etc" --localstatedir="$PREFIX/var" \
    --without-gssapi --without-lmdb

# dig's HTTPS transport is conditional on libnghttp2.
grep -qx '#define HAVE_LIBNGHTTP2 1' config.h

make bind.keys.h
for dir in isc dns ns isccfg; do
    make -j"$jobs" -C "lib/$dir"
    # ld64.lld ignores libtool's -dylib_file mapping. Give dependent
    # links a resolvable install name until the packaging pass below.
    dylib=$(realpath "lib/$dir/.libs/lib$dir.dylib")
    llvm-install-name-tool -id "$dylib" "$dylib"
done

clients=(dig/dig dig/host dig/nslookup tools/mdig delv/delv nsupdate/nsupdate tools/arpaname)
bindir="root$PREFIX/usr/bin"
mkdir -p "$bindir" "root$libdir"
for client in "${clients[@]}"; do
    tool=${client#*/}
    dir="bin/${client%/*}"
    make -j"$jobs" -C "$dir" "$tool"
    # The file beside .libs may be a libtool wrapper script.
    binary="$dir/.libs/$tool"
    [[ -f $binary ]] || binary="$dir/$tool"
    install -m755 "$binary" "$bindir/"
done

# Follow the Mach-O load commands, including dependencies of dependencies.
# Each packaged library gets its own device path, independent of other packages.
queue=("$bindir"/*)
for ((i=0; i<${#queue[@]}; i++)); do
    binary=${queue[i]}
    edits=()
    if [[ $binary == *.dylib ]]; then
        edits+=(-id "$libdir/${binary##*/}")
    fi
    "$OTOOL" -L "$binary" > "$work/loads"
    while read -r dep _; do
        case "$dep" in
            "$libdir"/*|"$deps"/lib/*|@rpath/*|"$PWD"/lib/*/.libs/*|lib*.dylib) ;;
            /usr/lib/*|/System/Library/*) continue ;;
            *) echo "Unexpected dependency of $binary: $dep" >&2; exit 1 ;;
        esac
        name=${dep##*/}
        dest="$libdir/$name"
        if [[ ! -f root$dest ]]; then
            source="$deps/lib/$name"
            for candidate in lib/{isc,dns,ns,isccfg}/.libs/"$name"; do
                if [[ -f $candidate ]]; then source=$candidate; break; fi
            done
            install -m755 "$source" "root$dest"
            queue+=("root$dest")
        fi
        [[ $dep == "$dest" ]] || edits+=(-change "$dep" "$dest")
    done < <(awk -v dylib="$binary" 'NR > 1 && !(NR == 2 && dylib ~ /\.dylib$/)' "$work/loads")
    if ((${#edits[@]})); then
        llvm-install-name-tool "${edits[@]}" "$binary"
    fi
    "$STRIP" -x "$binary"
    ./ldid -S "$binary"
done

# Verify the final install names and the complete set of device-side paths.
for binary in "${queue[@]}"; do
    "$OTOOL" -L "$binary" > "$work/loads"
    while read -r dep _; do
        case "$dep" in
            "$libdir"/*) test -f "root$dep" ;;
            /usr/lib/*|/System/Library/*) ;;
            *) echo "Unresolved dependency of $binary: $dep" >&2; exit 1 ;;
        esac
    done < <(tail -n +2 "$work/loads")
done

doc="root$PREFIX/usr/share/doc/bind9-dnsutils"
mkdir -p "$doc"
install -m644 LICENSE COPYRIGHT "$doc/"
install -m644 "$work/openssl/LICENSE.txt" "$doc/OpenSSL.LICENSE"
install -m644 "$work/uv/LICENSE" "$doc/libuv.LICENSE"
mkdir -p "$doc/liburcu"
find "$work/urcu" -maxdepth 1 -type f \( -name 'LICENSE*' -o -name 'COPYING*' \) \
    -exec install -m644 -t "$doc/liburcu" {} +
if [[ -d "$work/urcu/LICENSES" ]]; then
    cp -R "$work/urcu/LICENSES" "$doc/liburcu/"
fi
install -m644 "$work/nghttp2/COPYING" "$doc/nghttp2.COPYING"

# OpenSSL does not use the iOS Keychain. Include only enabled Mozilla roots,
# excluding any private CAs installed on the runner.
mkdir -p "root$trust"
grep '^mozilla/.*\.crt$' /etc/ca-certificates.conf |
    while IFS= read -r cert; do
        cat "/usr/share/ca-certificates/$cert"
        echo
    done > "root$trust/cert.pem"
install -m644 /usr/share/doc/ca-certificates/copyright "$doc/ca-certificates.copyright"

if [[ $GITHUB_REF_TYPE == tag ]]; then
    VERSION=${GITHUB_REF_NAME#v}
else
    VERSION="$(sed -n 's/^PACKAGE_VERSION = //p' Makefile | tr '-' '~')~ci$GITHUB_RUN_NUMBER"
fi
export VERSION
envsubst '$VERSION $ARCH $MIN' < debian/control > root/DEBIAN/control
dpkg-deb --root-owner-group -Zgzip -b root packages/
