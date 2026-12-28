FROM registry.fedoraproject.org/fedora:44@sha256:a72f477f7aab1348dfba1ecfee1662f55e7ffe1de50ca48f25d5ea2dd69c06ac

# Set to 1 to download through a mirror in mainland China. The restore in the
# same layer puts Fedora's own sources back: this image runs on GitHub.
ARG CN_MIRROR=
# cn-mirror.sh is the same one the packaging check and just package::build use.
COPY scripts/ci/cn-mirror.sh /tmp/cn-mirror.sh

RUN DSH_ADW_CN_MIRROR="$CN_MIRROR" sh /tmp/cn-mirror.sh apply \
    && dnf -y --setopt=install_weak_deps=False install \
        at-spi2-core blueprint-compiler bubblewrap ca-certificates curl dbus-daemon \
        dbus-tools dejavu-sans-fonts findutils gettext git-core glib-networking \
        glib2-devel glibc-langpack-en gnome-shell gstreamer1 \
        gstreamer1-plugins-base gstreamer1-plugins-good gtk4-devel gzip \
        libadwaita-devel libatomic libsoup3-devel mesa-dri-drivers \
        mutter-devkit pipewire pipewire-gstreamer pkgconf-pkg-config python3.15 \
        tar uv webkitgtk6.0-devel weston wireplumber xz zbar zstd \
    && sh /tmp/cn-mirror.sh restore \
    && dnf clean all

RUN set -eu; arch=$(uname -m); case "$arch" in \
      x86_64) sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;; \
      aarch64) sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;; \
      *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 3 "https://ziglang.org/download/0.17.1/zig-$arch-linux-0.17.1.tar.xz" -o /tmp/zig.tar.xz; \
    echo "$sha  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir /opt/zig; tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    rm /tmp/zig.tar.xz

ENV PATH=/opt/zig:$PATH

WORKDIR /opt/e2e
COPY pyproject.toml uv.lock ./
# The test runner does not need the two Git-backed development tools.
RUN UV_PROJECT_ENVIRONMENT=/opt/e2e-venv UV_PYTHON_DOWNLOADS=never \
    uv sync --locked --python /usr/bin/python3.15 --no-install-project --no-cache \
    --no-install-package code-health --no-install-package worktree-helper