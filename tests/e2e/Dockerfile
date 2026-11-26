FROM registry.fedoraproject.org/fedora:44@sha256:34e4a13a72b22d77fdc6c03f73a0943fa415c1414ab8e03c9a8ed27954c96a87

RUN dnf -y --setopt=install_weak_deps=False install \
    at-spi2-core blueprint-compiler bubblewrap ca-certificates curl dbus-daemon \
    dbus-tools dejavu-sans-fonts gettext glib2-devel glibc-langpack-en gnome-shell \
    gtk4-devel libadwaita-devel libatomic libsoup3-devel mesa-dri-drivers mutter-devkit \
    pipewire pipewire-gstreamer pkgconf-pkg-config python3.15 tar uv webkitgtk6.0-devel \
    wireplumber xz && dnf clean all

RUN set -eu; arch=$(uname -m); case "$arch" in \
      x86_64) sha=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026 ;; \
      aarch64) sha=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8 ;; \
      *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 3 "https://ziglang.org/download/0.17.0/zig-$arch-linux-0.17.0.tar.xz" -o /tmp/zig.tar.xz; \
    echo "$sha  /tmp/zig.tar.xz" | sha256sum -c -; \
    mkdir /opt/zig; tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1; \
    rm /tmp/zig.tar.xz

ENV PATH=/opt/zig:$PATH

WORKDIR /opt/e2e
COPY pyproject.toml uv.lock ./
RUN UV_PROJECT_ENVIRONMENT=/opt/e2e-venv UV_PYTHON_DOWNLOADS=never \
    uv sync --locked --python /usr/bin/python3.15 --no-install-project --no-cache
