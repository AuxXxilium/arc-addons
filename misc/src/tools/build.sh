#!/bin/sh
# Builds ttyd and dufs, static, for the recovery system (misc/all/usr/sbin), and
# yq (misc/all/usr/bin). Arc Control ships the same ttyd (src/bin/ttyd), the Arc
# loader the same yq (buildroot/board/arc/overlayfs/usr/bin).
#
#   A=alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
#   G=golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa
#   docker run --rm -v "$PWD":/s:ro -v <folder>:/out $A sh /s/build.sh ttyd
#   docker run --rm -v "$PWD":/s:ro -v <folder>:/out $A sh /s/build.sh dufs
#   docker run --rm -v "$PWD":/s:ro -v <folder>:/out $G sh /s/build.sh yq
#
# Nothing is taken as "latest": images by digest, tarballs by checksum, git
# sources by their full commit, libraries by the lock file (dufs' own
# Cargo.lock; yq's go.mod and go.sum here in yq/, which raise golang.org/x/net
# and x/text over yq's own). Two builds give the same bytes. For ttyd and dufs
# that holds as long as Alpine 3.24 has the same compilers: it keeps no older packages
# to name here, so the build prints the versions it used (on 2026-12-30: gcc
# 15.2.0-r5, binutils 2.45.1-r1, musl 1.2.6-r5, rust 1.96.1-r0). SHA-256 then:
#   ttyd f96436d757e026c91f788f08cbdb7370549ed9838201e1ec27ea1ffc5229f2d3
#   dufs a6999903856fe66b2306db3a8604ec8cf45995051c3b4a342d6af0f639ced6f2
#   yq   2a892b9d6179c891fc36080ff17cdfdd81b57e4e6f8133e9c0b103b2ef1ee71b
#
# ttyd and dufs only ever listen on a unix socket behind a server of ours (arc-recovery,
# DSM's nginx) that signs people in and speaks HTTP/1.1 to them. So ttyd is
# built without TLS, HTTP/2, compression and the client half of libwebsockets,
# and dufs without TLS: what is not in the file cannot be attacked.
#
# libwebsockets has to be 5.0.0 or newer: the HTTP/2 fix for CVE-2026-19773 is
# in no 4.x release. Checksums: Buildroot's package/<name>/<name>.hash; dufs is
# built from the commit its release tag names, with its own Cargo.lock.
set -eu
TTYD=1.7.7;  TTYD_SUM=039dd995229377caee919898b7bd54484accec3bba49c118e2d5cd6ec51e3650
LWS=5.1.0;   LWS_SUM=9acbba00aaa9e6178ae09c6f920d95449b527c1417e81d2cdd4103bc6d64d13f
UV=1.53.0;   UV_SUM=21425fa398be98b51181a1885df31428092d5435c4373a396351e427322e5f1b
JSONC=0.19;  JSONC_SUM=37ad0249902e301bd9052bf712e511fcc6acff4ecaad4b5900aad9ce564e26de
ZLIB=1.4;    ZLIB_SUM=4f11c512053d7bab8d9e9b89bde3575add3e4c50a383b42ef6cb837035fc5a7c
DUFS=v0.49.0; DUFS_COMMIT=6af96977e1e920c98f1dcc401b3279bbab3119e9
YQ=v4.55.1; YQ_COMMIT=c445872bc57a912fb752f753abb620fd249f8f09
J=${JOBS:-8}
W=/tmp/build; P=$W/root; mkdir -p "$W" "$P"; cd "$W"

get() { # url file sha256 folder
	wget -q -O "$2" "$1"
	echo "$3  $2" | sha256sum -c -
	mkdir "$4"; tar xf "$2" -C "$4" --strip-components=1
}
cm() { # folder, options
	d=$1; shift
	cmake -S "$d" -B "$d/b" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$P" \
		-DCMAKE_PREFIX_PATH="$P" -DCMAKE_FIND_LIBRARY_SUFFIXES=.a -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
		-DCMAKE_C_FLAGS="-Os -ffunction-sections -fdata-sections -fstack-protector-strong -D_FORTIFY_SOURCE=2" "$@" >"$d.log" 2>&1 \
		|| { tail -40 "$d.log"; exit 1; }
	cmake --build "$d/b" -j"$J" >>"$d.log" 2>&1 || { tail -40 "$d.log"; exit 1; }
	cmake --install "$d/b" >>"$d.log" 2>&1
}

build_ttyd() {
	apk add -q build-base cmake linux-headers xz perl
	apk list -I 2>/dev/null | grep -E '^(gcc|binutils|musl-dev|cmake)-[0-9]'
	get "https://github.com/madler/zlib/releases/download/v$ZLIB/zlib-$ZLIB.tar.xz" z.txz "$ZLIB_SUM" z
	get "https://s3.amazonaws.com/json-c_releases/releases/json-c-$JSONC.tar.gz" j.tgz "$JSONC_SUM" j
	get "https://dist.libuv.org/dist/v$UV/libuv-v$UV-dist.tar.gz" u.tgz "$UV_SUM" u
	get "https://github.com/warmcat/libwebsockets/archive/v$LWS.tar.gz" l.tgz "$LWS_SUM" l
	get "https://github.com/tsl0922/ttyd/archive/$TTYD.tar.gz" t.tgz "$TTYD_SUM" t

	# libwebsockets 5 comes back from lws_service() after every turn of the
	# loop, before that only at the end: ttyd left at once.
	sed -i 's/^  lws_service(context, 0);$/  while (!force_exit \&\& lws_service(context, 0) >= 0) {}/' t/src/server.c
	grep -q 'while (!force_exit' t/src/server.c

	(cd z && CHOST= CFLAGS="-Os" ./configure --static --prefix="$P" && make -j"$J" install) >z.log 2>&1 || { tail -30 z.log; exit 1; }
	cm j -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DBUILD_APPS=OFF -DDISABLE_THREAD_LOCAL_STORAGE=ON
	(cd u && CFLAGS="-Os -ffunction-sections -fdata-sections" ./configure --disable-shared --prefix="$P" && make -j"$J" install) >u.log 2>&1 || { tail -30 u.log; exit 1; }
	cm l -DLWS_WITH_SHARED=OFF -DLWS_WITH_STATIC=ON -DLWS_WITHOUT_TESTAPPS=ON -DLWS_WITHOUT_TEST_SERVER=ON \
		-DLWS_WITH_SSL=OFF -DLWS_WITH_HTTP2=OFF -DLWS_WITHOUT_CLIENT=ON -DLWS_WITHOUT_EXTENSIONS=ON \
		-DLWS_WITH_LIBUV=ON -DLWS_UNIX_SOCK=ON -DLWS_IPV6=ON -DLWS_ROLE_RAW_FILE=OFF -DLWS_WITH_UDP=OFF \
		-DLWS_WITH_HTTP_BASIC_AUTH=OFF -DLWS_WITH_LEJP=OFF -DLWS_WITH_LEJP_CONF=OFF -DLWS_WITH_LWSAC=OFF \
		-DLWS_WITH_SEQUENCER=OFF -DLWS_WITH_LIBCAP=OFF -DDISABLE_WERROR=ON
	cm t -DCMAKE_EXE_LINKER_FLAGS="-L$P/lib -static -no-pie -Wl,-s -Wl,--gc-sections"
	install -m 755 "$P/bin/ttyd" /out/ttyd
	/out/ttyd --version; ls -l /out/ttyd
}

build_dufs() {
	apk add -q build-base cargo rust git
	apk list -I 2>/dev/null | grep -E '^(gcc|binutils|musl-dev|rust|cargo)-[0-9]'
	git clone -q --depth 1 -b "$DUFS" https://github.com/sigoden/dufs d
	[ "$(git -C d rev-parse HEAD)" = "$DUFS_COMMIT" ] || { echo "dufs $DUFS is not $DUFS_COMMIT"; exit 1; }
	cd d
	# Named, although it is this machine: without it the static flag would also
	# go to the compiler's own plug-ins, which have to be shared objects.
	host=$(rustc -vV | sed -n 's/^host: //p')
	CARGO_PROFILE_RELEASE_OPT_LEVEL=z CARGO_PROFILE_RELEASE_LTO=true CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
		CARGO_PROFILE_RELEASE_PANIC=abort CARGO_PROFILE_RELEASE_STRIP=symbols RUSTFLAGS="-C target-feature=+crt-static" \
		cargo build -q --release --locked --no-default-features -j"$J" --target "$host"
	install -m 755 "target/$host/release/dufs" /out/dufs
	/out/dufs --version; ls -l /out/dufs
}

build_yq() {
	apk add -q git
	git clone -q --depth 1 -b "$YQ" https://github.com/mikefarah/yq y
	[ "$(git -C y rev-parse HEAD)" = "$YQ_COMMIT" ] || { echo "yq $YQ is not $YQ_COMMIT"; exit 1; }
	cd y
	cp /s/yq/go.mod /s/yq/go.sum .
	# YAML, JSON, XML and the like stay; Lua, HCL, TOML and INI are a fifth of it.
	CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOTOOLCHAIN=local go build -mod=readonly -trimpath -ldflags="-s -w" \
		-tags "yq_nolua yq_nohcl yq_notoml yq_noini" -o /out/yq .
	/out/yq --version; ls -l /out/yq
}
"build_$1"
