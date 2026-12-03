# Toolchain for packaging-check.yml, so every run skips the dnf install and the
# Zig download. Rebuilt by ci-image.yml only when this file changes.
FROM registry.fedoraproject.org/fedora:42

# pipefail: the checksum is piped into `sha256sum -c`.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Zig is pinned here rather than downloaded per run; raise both together.
ARG ZIG_VERSION=0.17.1
ARG ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a

# Set to 1 to download through a mirror in mainland China. The restore in the
# same layer puts Fedora's own sources back: this image runs on GitHub.
ARG CN_MIRROR=
COPY cn-mirror.sh /tmp/cn-mirror.sh

# binutils is for `ar`: package-check reads the deb payload with it. dpkg and
# rpm-build are the two archive writers; cpio is rpmbuild's.
RUN DSH_ADW_CN_MIRROR="$CN_MIRROR" sh /tmp/cn-mirror.sh apply \
    && dnf -y --setopt=install_weak_deps=False install \
        binutils blueprint-compiler cpio dpkg gettext git glib-networking \
        gtk4-devel just libadwaita-devel libsoup3-devel pkgconf-pkg-config \
        rpm-build tar webkitgtk6.0-devel xz \
    && sh /tmp/cn-mirror.sh restore \
    && curl -fsSL --retry 3 -o /tmp/zig.tar.xz \
        "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" \
    && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - \
    && mkdir -p /opt/zig \
    && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
    && rm /tmp/zig.tar.xz /tmp/cn-mirror.sh \
    && ln -s /opt/zig/zig /usr/local/bin/zig \
    && dnf clean all