# Toolchain for package-smoke.yml and the release pipeline, so every run skips
# the dnf install and the Zig download. Rebuilt by ci-image.yml only when this
# file changes.
FROM registry.fedoraproject.org/fedora:43

# pipefail: the checksum is piped into `sha256sum -c`.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Zig is pinned here rather than downloaded per run; raise both together.
ARG ZIG_VERSION=0.17.1
ARG ZIG_X86_64_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ARG ZIG_AARCH64_SHA256=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795

# Set to 1 to download through a mirror in mainland China. The restore in the
# same layer puts Fedora's own sources back: this image runs on GitHub.
ARG CN_MIRROR=
COPY cn-mirror.sh /tmp/cn-mirror.sh

# binutils is for `ar`: package::check reads the deb payload with it. dpkg and
# rpm-build are the two archive writers; cpio is rpmbuild's. uv and libatomic
# are for the smoke and built-in runtime caches the release pipeline prepares.
RUN arch=$(uname -m) \
    && case "$arch" in \
        x86_64) zig_sha=$ZIG_X86_64_SHA256 ;; \
        aarch64) zig_sha=$ZIG_AARCH64_SHA256 ;; \
        *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac \
    && DSH_ADW_CN_MIRROR="$CN_MIRROR" sh /tmp/cn-mirror.sh apply \
    && dnf -y --setopt=install_weak_deps=False install \
        binutils blueprint-compiler cpio dpkg gettext git glib-networking \
        gtk4-devel just libadwaita-devel libatomic libsoup3-devel \
        pkgconf-pkg-config rpm-build tar uv webkitgtk6.0-devel xz \
    && sh /tmp/cn-mirror.sh restore \
    && curl -fsSL --retry 3 -o /tmp/zig.tar.xz \
        "https://ziglang.org/download/${ZIG_VERSION}/zig-${arch}-linux-${ZIG_VERSION}.tar.xz" \
    && echo "${zig_sha}  /tmp/zig.tar.xz" | sha256sum -c - \
    && mkdir -p /opt/zig \
    && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
    && rm /tmp/zig.tar.xz /tmp/cn-mirror.sh \
    && ln -s /opt/zig/zig /usr/local/bin/zig \
    && dnf clean all