set -ouex pipefail

if ! rpm -q --whatprovides /usr/bin/sh >/dev/null 2>&1; then
    echo "rpmdb file index is unusable, rebuilding it" >&2
    rpm --rebuilddb || true
    REBUILT="$(ls -d /usr/share/rpmrebuilddb.* 2>/dev/null | head -1 || true)"
    if [[ -z "$REBUILT" || ! -f "$REBUILT/rpmdb.sqlite" ]]; then
        echo "ERROR: rpm --rebuilddb produced no usable database." >&2
        exit 1
    fi
    rm -f /usr/share/rpm/rpmdb.sqlite \
          /usr/share/rpm/rpmdb.sqlite-shm \
          /usr/share/rpm/rpmdb.sqlite-wal
    cp "$REBUILT/rpmdb.sqlite" /usr/share/rpm/rpmdb.sqlite
    rm -rf "$REBUILT"
    # Fail loudly rather than carrying a half-repaired database into the image.
    rpm -q --whatprovides /usr/bin/sh >/dev/null
fi

RELEASE="$(rpm -E %fedora)"

# Fail on HTTP errors and retry everything, including 403/429 throttling and
# dropped connections. Always write to a file: a retry after a partial transfer
# would send the data twice down a pipe.
CURL=(curl -fsSL --retry 5 --retry-all-errors --retry-max-time 300)
# print a URL's content, for small files
fetch() {
    local out
    out="$(mktemp -p /tmp)"
    "${CURL[@]}" -o "$out" "$1" && cat "$out"
}

MOK_DER="/usr/local/etc/mok.der"
MOK_PRIV="/tmp/mok.priv"

# Require real MOK signing material. Refuse to build an unsigned (or
# throwaway-signed) evdi — such modules won't load under Secure Boot and
# silently shipping them would be worse than failing the build.
if [[ -z "${MOK_PRIV_B64:-}" ]]; then
  echo "ERROR: MOK_PRIV_B64 secret not provided — cannot sign evdi." >&2
  exit 1
fi
if [[ ! -f "$MOK_DER" ]]; then
  echo "ERROR: $MOK_DER missing — cannot sign evdi." >&2
  exit 1
fi

echo "$MOK_PRIV_B64" | base64 -d > "$MOK_PRIV"
if ! openssl rsa -in "$MOK_PRIV" -check -noout >/dev/null 2>&1; then
  echo "ERROR: MOK_PRIV_B64 did not decode to a valid RSA private key." >&2
  exit 1
fi

dnf install -y dkms

KERNEL_VER="$(ls /usr/src/kernels | sort -V | tail -1)"

mkdir -p /etc/dkms/framework.conf.d
cat > /etc/dkms/framework.conf.d/stblue-signing.conf <<EOF
mok_signing_key="$MOK_PRIV"
mok_certificate="$MOK_DER"
EOF

mkdir -p /usr/share/flatpak/remotes.d/ && \
    "${CURL[@]}" https://dl.flathub.org/repo/flathub.flatpakrepo -o /usr/share/flatpak/remotes.d/flathub.flatpakrepo
rm /usr/lib/systemd/system/flatpak-add-fedora-repos.service || true

# Install displaylink (userspace + evdi dkms source). tsflags=noscripts skips
# the %post systemctl invocations that fail in a container. displaylink.json is
# the latest release, fetched in the Containerfile's releases stage.
LATEST_RELEASE=$(cat /tmp/displaylink.json)
RPM_URL=$(echo "$LATEST_RELEASE" | grep -oP "https://github\.com/displaylink-rpm/displaylink-rpm/releases/download/[^/]+/fedora-${RELEASE}-[^\"]+\.x86_64\.rpm" || true)
if [[ -z "$RPM_URL" ]]; then
    RPM_URL=$(echo "$LATEST_RELEASE" | grep -oP "https://github\.com/displaylink-rpm/displaylink-rpm/releases/download/[^/]+/fedora-43-[^\"]+\.x86_64\.rpm" || true)
fi
if [[ -z "$RPM_URL" ]]; then
    echo "ERROR: could not determine latest displaylink rpm." >&2
    exit 1
fi
"${CURL[@]}" "$RPM_URL" -o /tmp/displaylink.rpm
dnf install -y --setopt=tsflags=noscripts /tmp/displaylink.rpm

# Build and install evdi. dkms handles signing (per framework.conf above)
# and xz-compressing the module into /lib/modules/$KERNEL_VER/extra/.
EVDI_VER="$(ls /usr/src | grep -oP '(?<=evdi-).+')"
dkms add -m evdi -v "$EVDI_VER"
dkms build -m evdi -v "$EVDI_VER" -k "$KERNEL_VER"
dkms autoinstall --verbose --kernelver "$KERNEL_VER"

MODULE_PATH_XZ="/lib/modules/$KERNEL_VER/extra/evdi.ko.xz"
if [[ ! -f "$MODULE_PATH_XZ" ]]; then
    echo "evdi module not found at $MODULE_PATH_XZ"
    exit 1
fi

shred -u "$MOK_PRIV"

chmod 755 /opt

pipx install --backend pip --system-site-packages --global solaar

# Load Logitech HID kernel modules on boot
"${CURL[@]}" https://raw.githubusercontent.com/pwr-Solaar/Solaar/refs/heads/master/rules.d-uinput/42-logitech-unify-permissions.rules -o /etc/udev/rules.d/42-logitech-unify-permissions.rules
echo "hid-logitech-dj" >> /etc/modules-load.d/logitech.conf && echo hid-logitech-hidpp >> /etc/modules-load.d/logitech.conf

# Fedora no longer ships oras, so fetch a pinned, checksum-verified binary just
# to pull the extras; the image's own oras comes from the extras below.
# renovate: datasource=github-releases depName=oras-project/oras versioning=semver extractVersion=^v(?<version>.+)$
ORAS_VERSION="1.5.0"
ORAS_ASSET="oras_${ORAS_VERSION}_linux_amd64.tar.gz"
ORAS_BASE="https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}"
mkdir -p /tmp/oras
"${CURL[@]}" "${ORAS_BASE}/${ORAS_ASSET}" -o "/tmp/oras/${ORAS_ASSET}"
fetch "${ORAS_BASE}/oras_${ORAS_VERSION}_checksums.txt" \
    | awk -v a="$ORAS_ASSET" '$2 == a' > /tmp/oras/checksums.txt
(cd /tmp/oras && sha256sum -c checksums.txt && tar -xzf "$ORAS_ASSET" oras)

GHCR="ghcr.io/toby-st/stblue/rpm"
TOOLS=(eza starship virtctl argocd cilium kubeseal velero lazyssh krew helm helmfile helm-diff kustomize talosctl oras etcdctl)
mkdir -p /tmp/extra-rpms
for tool in "${TOOLS[@]}"; do
    (cd /tmp/extra-rpms && /tmp/oras/oras pull "ghcr.io/toby-st/stblue/rpm/${tool}:latest")
done
mapfile -t rpms < <(find /tmp/extra-rpms -name '*.rpm')
dnf install -y "${rpms[@]}"
rm -rf /tmp/extra-rpms
#install azure-cli from Microsoft's package repo
rpm --import https://packages.microsoft.com/keys/microsoft.asc
cat > /etc/yum.repos.d/azure-cli.repo <<'EOF'
[azure-cli]
name=Azure CLI
baseurl=https://packages.microsoft.com/yumrepos/azure-cli
enabled=1
gpgcheck=1
gpgkey=https://packages.microsoft.com/keys/microsoft.asc
EOF
dnf install -y azure-cli


#install latest stable proton-pass
PROTON_PASS_JSON=$(fetch https://proton.me/download/PassDesktop/linux/x64/version.json)
PROTON_PASS_RPM_URL=$(echo "$PROTON_PASS_JSON" | jq -r '[.Releases[] | select(.CategoryName == "Stable")][0].File[] | select(.Identifier | contains("rpm")) | .Url')
PROTON_PASS_SHA512=$(echo "$PROTON_PASS_JSON" | jq -r '[.Releases[] | select(.CategoryName == "Stable")][0].File[] | select(.Identifier | contains("rpm")) | .Sha512CheckSum')
if [[ -z "$PROTON_PASS_RPM_URL" || -z "$PROTON_PASS_SHA512" ]]; then
    echo "ERROR: could not determine latest stable proton-pass rpm." >&2
    exit 1
fi
"${CURL[@]}" "$PROTON_PASS_RPM_URL" -o /tmp/proton-pass.rpm
echo "$PROTON_PASS_SHA512  /tmp/proton-pass.rpm" | sha512sum -c -
dnf install -y /tmp/proton-pass.rpm
rpm -q proton-pass

#install latest stable proton-pass-cli
PASS_CLI_JSON=$(fetch https://proton.me/download/pass-cli/versions.json)
PASS_CLI_URL=$(echo "$PASS_CLI_JSON" | jq -r '.passCliVersions.urls.linux.x86_64.url')
PASS_CLI_HASH=$(echo "$PASS_CLI_JSON" | jq -r '.passCliVersions.urls.linux.x86_64.hash')
if [[ -z "$PASS_CLI_URL" || -z "$PASS_CLI_HASH" ]]; then
    echo "ERROR: could not determine latest stable pass-cli binary." >&2
    exit 1
fi
"${CURL[@]}" "$PASS_CLI_URL" -o /usr/local/bin/pass-cli
echo "$PASS_CLI_HASH  /usr/local/bin/pass-cli" | sha256sum -c -
chmod +x /usr/local/bin/pass-cli


#install the coder cli
# coder marks its stable line as the latest release, not the newer mainline one.
# noscripts: %pre creates a coder user, which only the (disabled) server units need.
CODER_VERSION=$("${CURL[@]}" -I -o /dev/null -w '%{url_effective}' https://github.com/coder/coder/releases/latest)
if [[ "$CODER_VERSION" != */releases/tag/v* ]]; then
    echo "ERROR: could not determine latest coder release version." >&2
    exit 1
fi
CODER_VERSION="${CODER_VERSION##*/v}"
CODER_BASE="https://github.com/coder/coder/releases/download/v${CODER_VERSION}"
CODER_RPM="coder_${CODER_VERSION}_linux_amd64.rpm"
"${CURL[@]}" "$CODER_BASE/$CODER_RPM" -o "/tmp/$CODER_RPM"
fetch "$CODER_BASE/coder_${CODER_VERSION}_checksums.txt" \
    | awk -v a="$CODER_RPM" '$2 == a' > /tmp/coder-checksums.txt
(cd /tmp && sha256sum -c coder-checksums.txt)
dnf install -y --setopt=tsflags=noscripts "/tmp/$CODER_RPM"
coder version

#install eval
# only the tag is needed, so follow the redirect instead of using the rate-limited API
VERSION=$("${CURL[@]}" -I -o /dev/null -w '%{url_effective}' https://github.com/opendidac/opendidac_desktop_release/releases/latest)
if [[ "$VERSION" != */releases/tag/* ]]; then
    echo "ERROR: could not determine latest opendidac_desktop release version." >&2
    exit 1
fi
VERSION="${VERSION##*/}"
"${CURL[@]}" "https://github.com/opendidac/opendidac_desktop_release/releases/download/${VERSION}/opendidac_desktop-${VERSION#v}-1.x86_64.rpm" -o /tmp/opendidac_desktop.rpm
# upstream doesn't sign the rpm, and rpm 6 (F45+) refuses unsigned packages by default
rpm -i --replacefiles --nosignature /tmp/opendidac_desktop.rpm
rpm -q opendidac_desktop

#install latest staruml
STARUML_BASE="https://files.staruml.io/releases-v7"
STARUML_YML=$(fetch "$STARUML_BASE/latest-linux.yml")
STARUML_RPM=$(echo "$STARUML_YML" | grep -oP '^\s*- url: \K\S+\.x86_64\.rpm' || true)
STARUML_SHA512=$(echo "$STARUML_YML" | grep -A1 -F "$STARUML_RPM" | grep -oP '^\s*sha512: \K\S+' || true)
if [[ -z "$STARUML_RPM" || -z "$STARUML_SHA512" ]]; then
    echo "ERROR: could not determine latest staruml rpm." >&2
    exit 1
fi
"${CURL[@]}" "$STARUML_BASE/$STARUML_RPM" -o /tmp/staruml.rpm
# latest-linux.yml carries a base64-encoded sha512, not hex
if [[ "$(openssl dgst -sha512 -binary /tmp/staruml.rpm | base64 -w0)" != "$STARUML_SHA512" ]]; then
    echo "ERROR: staruml rpm checksum mismatch." >&2
    exit 1
fi
dnf install -y /tmp/staruml.rpm
rpm -q StarUML

#symlink terraform to opentofu
ln -s /usr/sbin/tofu /usr/bin/terraform

#add CUCurses.h to path
cp /usr/share/doc/CUnit/html/headers/CUCurses.h /usr/include/CUnit/CUCurses.h

#enable tailscale
systemctl enable tailscaled

#enable docker (socket-activated)
systemctl enable docker.socket

#fix read-only dir for global protect
mkdir /var/paloaltonetworks
ln -s /var/paloaltonetworks /opt/paloaltonetworks
#install global protect
dnf install -y /tmp/gp_ui.rpm

#install EVE-NG client tools
"${CURL[@]}" https://raw.githubusercontent.com/SmartFinn/eve-ng-integration/master/install.sh -o /tmp/eve-ng-install.sh
sh /tmp/eve-ng-install.sh

dnf install -y --setopt=tsflags=noscripts proton-vpn-gnome-desktop

#install HP's proprietary hplip plugin (needed for scanning on e.g. the
#LaserJet MFP M377dw). hp-plugin can't write to /usr on a booted bootc system,
#so it has to be baked into the image. The plugin version must match hplip.
HPLIP_VERSION="$(rpm -q --qf '%{VERSION}' hplip)"
HPLIP_PLUGIN="hplip-${HPLIP_VERSION}-plugin.run"
HPLIP_KEY="82FFA7C6AA7411D934BDE173AC69536A2CF3A243"
mkdir -p /tmp/hplip-plugin/gnupg
chmod 700 /tmp/hplip-plugin/gnupg
"${CURL[@]}" "https://www.openprinting.org/download/printdriver/auxfiles/HP/plugins/${HPLIP_PLUGIN}" -o "/tmp/hplip-plugin/${HPLIP_PLUGIN}"
"${CURL[@]}" "https://www.openprinting.org/download/printdriver/auxfiles/HP/plugins/${HPLIP_PLUGIN}.asc" -o "/tmp/hplip-plugin/${HPLIP_PLUGIN}.asc"
fetch "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${HPLIP_KEY}" \
    | gpg --homedir /tmp/hplip-plugin/gnupg --batch --import
gpg --homedir /tmp/hplip-plugin/gnupg --batch --status-fd 1 \
    --verify "/tmp/hplip-plugin/${HPLIP_PLUGIN}.asc" "/tmp/hplip-plugin/${HPLIP_PLUGIN}" \
    | grep "^\[GNUPG:\] VALIDSIG .*${HPLIP_KEY}" >/dev/null
sh "/tmp/hplip-plugin/${HPLIP_PLUGIN}" --noexec --nox11 --target /tmp/hplip-plugin/extracted
# installPlugin.py is the root half of hp-plugin; calling it directly skips the
# interactive license prompt and the su/sudo wrapper that fail in a container
(cd /tmp/hplip-plugin/extracted && python3 installPlugin.py)
# /usr/local is /var/usrlocal on bootc and never reaches existing installs
mv /usr/local/lib/libjpeg-x86_64.so.9.2.0 /usr/lib64/
ln -sf libjpeg-x86_64.so.9.2.0 /usr/lib64/libjpeg.so.9
rm -f /usr/lib/libjpeg.so.9 /usr/local/lib/libjpeg.so.9
# hplip reads the plugin state from /var, which bootc doesn't update; ship it in
# /usr and let tmpfiles.d link it into place. If a scriptlet already ran
# systemd-tmpfiles during the build, the link exists and installPlugin.py wrote
# through it, so the state is already in /usr.
if [[ -L /var/lib/hp/hplip.state ]]; then
    rm /var/lib/hp/hplip.state
else
    mv /var/lib/hp/hplip.state /usr/share/hplip/hplip.state
fi
test -s /usr/share/hplip/hplip.state
rm -rf /tmp/hplip-plugin

dnf -y autoremove
dnf clean all
