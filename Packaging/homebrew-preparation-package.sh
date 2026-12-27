# Sourced by protected releases and the unsigned packaging check.
build_homebrew_preparation_package() (
    set -eu
    preparation_scripts=$1
    preparation_lifecycle=$2
    preparation_identifier=$3.homebrew-preparation
    preparation_version=$4
    preparation_output=$5
    shift 5

    /bin/mkdir -m 700 "$preparation_scripts"
    /usr/bin/install -m 755 "$preparation_lifecycle" "$preparation_scripts/brewmdm-install-lifecycle"
    /bin/cat > "$preparation_scripts/postinstall" <<'EOF'
#!/bin/sh
set -eu

[ "${3:-}" = / ] || exit 64
[ "$(/usr/bin/id -u)" = 0 ] || exit 77
scripts=$(CDPATH= cd -- "$(/usr/bin/dirname -- "$0")" && pwd -P)
exec "$scripts/brewmdm-install-lifecycle" prepare-homebrew
EOF
    /bin/chmod 755 "$preparation_scripts/postinstall"

    # ManagedAppDistribution reads Distribution before it starts a component.
    # Use the agent's arm64 system-volume template in a separate directory so
    # its component name cannot resolve to the agent payload.
    preparation_product="$preparation_scripts.product"
    /bin/mkdir -m 700 "$preparation_product"
    /usr/bin/sed \
        -e "s/__BREWMDM_PACKAGE_IDENTIFIER__/$preparation_identifier/g" \
        -e "s/__BREWMDM_PACKAGE_VERSION__/$preparation_version/g" \
        "$repo_root/Packaging/Distribution.xml" > "$preparation_product/Distribution.xml"
    if [ "$#" -gt 0 ]; then
        run_builder() { brewmdm_run_timestamped_signing "$@"; }
    else
        run_builder() { "$@"; }
    fi
    run_builder /usr/bin/pkgbuild --nopayload --scripts "$preparation_scripts" \
        --identifier "$preparation_identifier" --version "$preparation_version" \
        "$@" "$preparation_product/BrewMDMAgent.pkg"
    run_builder /usr/bin/productbuild --distribution "$preparation_product/Distribution.xml" \
        --package-path "$preparation_product" "$@" "$preparation_output"
)

notarise_homebrew_preparation_package() {
    printf '%s\n' '[release-package] Notarise Homebrew preparation package'
    /usr/bin/xcrun notarytool submit "$1" \
        --key "$BREWMDM_NOTARY_KEY" \
        --key-id "$BREWMDM_NOTARY_KEY_ID" \
        --issuer "$BREWMDM_NOTARY_ISSUER" \
        --wait
    printf '%s\n' '[release-package] Staple Homebrew preparation package'
    /usr/bin/xcrun stapler staple "$1"
    printf '%s\n' '[release-package] Assess Homebrew preparation package with Gatekeeper'
    /usr/sbin/spctl --assess --type install --verbose=4 "$1"
}
