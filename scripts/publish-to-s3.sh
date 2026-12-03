#!/bin/bash
# Sign packages, build RPM/DEB repositories, and upload to S3.
# Usage: publish-to-s3.sh <version> <gpg_fingerprint> <artifacts_dir> <s3_bucket> <s3_region>
#
# AWS credentials are expected to be configured via OIDC
# (aws-actions/configure-aws-credentials) before calling this script.
set -euo pipefail

VERSION="$1"
GPG_KEY="$2"
ARTIFACTS_DIR="$3"
S3_BUCKET="$4"
S3_REGION="$5"

MAJOR="${VERSION%%.*}"
MINOR_PART="${VERSION#*.}"
MINOR="${MINOR_PART%%.*}"
REPO_NAME="valkey-${MAJOR}.${MINOR}"
STAGING="staging"

echo "Publishing to S3: version=${VERSION}, major=${MAJOR}, minor=${MINOR}, repo=${REPO_NAME}"
echo "  Bucket: ${S3_BUCKET}, Region: ${S3_REGION}"

mkdir -p "${STAGING}"

################################################################################
# Build RPM repositories
################################################################################

# Import GPG key into RPM database (needed for rpmsign)
echo "Importing GPG key into RPM database..."
gpg --armor --export "$GPG_KEY" > /tmp/gpg-key-valkey.asc
sudo rpm --import /tmp/gpg-key-valkey.asc

for dir in "${ARTIFACTS_DIR}"/valkey-rpms-*/; do
  [ -d "$dir" ] || continue
  artifact=$(basename "$dir" | sed 's/valkey-rpms-//')
  arch="${artifact##*-}"
  platform="${artifact%-*}"
  dest="${STAGING}/${REPO_NAME}/rpm/${platform}/${arch}"

  echo "=== RPM repo: ${REPO_NAME}/${platform}/${arch} ==="
  mkdir -p "$dest"

  # Hydrate the packages this repository already serves. The indexes are
  # regenerated from the staging directory, so without this a patch release
  # would publish metadata listing only itself and delist every earlier
  # patch from yum, even though their files remain in the bucket. Packages
  # only: the metadata is rebuilt below over the union. Fails closed - a
  # listing error must not regenerate indexes from a partial set.
  aws s3 sync "s3://${S3_BUCKET}/packaging/${REPO_NAME}/rpm/${platform}/${arch}/" "$dest/" \
    --exclude "*" --include "*.rpm" --region "$S3_REGION"

  cp "$dir"/*.rpm "$dest/" 2>/dev/null || true

  # Sign only this run's packages (required for gpgcheck=1). Hydrated
  # packages were signed at their own publication; re-signing DEBs is not
  # idempotent, so the same only-new rule is used for both families.
  echo "  Signing RPM packages..."
  for src_file in "$dir"/*.rpm; do
    [ -f "$src_file" ] || continue
    rpmsign --define "%_gpg_name ${GPG_KEY}" \
            --define "%__gpg /usr/bin/gpg" \
            --define "%_gpg_digest_algo sha256" \
            --addsign "${dest}/$(basename "$src_file")"
  done

  createrepo_c --update "$dest"

  gpg --batch --yes --detach-sign --armor \
      --default-key "$GPG_KEY" \
      "$dest/repodata/repomd.xml"

  echo "  Done: $(ls "$dest"/*.rpm 2>/dev/null | wc -l) RPMs"
done

################################################################################
# Build DEB repositories
################################################################################
generate_release() {
  local dir="$1"
  local arch="$2"

  # The sources.list line points at a flat repository ("deb <uri> <arch>/"),
  # so apt takes "<arch>/" as the distribution and checks it against Suite
  # or Codename. With neither set, every apt-get update warns
  # "Conflicting distribution ... (expected <arch>/ but got )".
  # Set Suite only: apt treats a Codename, Origin or Label that appears on an
  # already-published repo as a release-info change and refuses to update
  # until each user runs apt-get update --allow-releaseinfo-change.
  echo "Archive: stable"
  echo "Suite: ${arch}"
  echo "Component: main"
  echo "Architecture: ${arch}"
  echo "Date: $(date -Ru)"

  for algo_name in MD5Sum SHA1 SHA256; do
    case "$algo_name" in
      MD5Sum) cmd="md5sum" ;;
      SHA1)   cmd="sha1sum" ;;
      SHA256) cmd="sha256sum" ;;
    esac
    echo "${algo_name}:"
    for f in Packages Packages.gz; do
      if [ -f "${dir}/${f}" ]; then
        local size hash
        size=$(stat -c%s "${dir}/${f}")
        hash=$($cmd "${dir}/${f}" | cut -d' ' -f1)
        printf " %s %16d %s\n" "$hash" "$size" "$f"
      fi
    done
  done
}

for dir in "${ARTIFACTS_DIR}"/valkey-debs-*/; do
  [ -d "$dir" ] || continue
  artifact=$(basename "$dir" | sed 's/valkey-debs-//')
  arch="${artifact##*-}"
  platform="${artifact%-*}"
  dest="${STAGING}/${REPO_NAME}/deb/${platform}/${arch}"

  echo "=== DEB repo: ${REPO_NAME}/${platform}/${arch} ==="
  mkdir -p "$dest"

  # Hydrate existing packages before regenerating Packages/Release, for the
  # same reason as the RPM loop above: apt only sees what the index lists.
  aws s3 sync "s3://${S3_BUCKET}/packaging/${REPO_NAME}/deb/${platform}/${arch}/" "$dest/" \
    --exclude "*" --include "*.deb" --region "$S3_REGION"

  cp "$dir"/*.deb "$dest/" 2>/dev/null || true

  # Sign only this run's packages: debsigs is not idempotent, and hydrated
  # packages carry the signature from their own publication.
  echo "  Signing DEB packages..."
  for src_file in "$dir"/*.deb; do
    [ -f "$src_file" ] || continue
    debsigs --sign=origin --default-key="${GPG_KEY}" "${dest}/$(basename "$src_file")"
  done

  cd "$dest"
  # dpkg-scanpackages writes Filename relative to the directory it scans, but
  # apt resolves Filename against the sources.list URI -- the platform
  # directory, one level up. Scan from there so the paths line up.
  # --multiversion is what makes hydration mean anything for apt: without
  # it dpkg-scanpackages keeps only the newest version of each package and
  # the index delists every earlier patch despite their files being present.
  ( cd .. && dpkg-scanpackages --multiversion --arch "$arch" "$arch" ) > Packages
  gzip -9 -k -f Packages

  generate_release "$(pwd)" "$arch" > Release

  gpg --batch --yes --detach-sign --armor \
      --default-key "$GPG_KEY" \
      --output Release.gpg Release
  gpg --batch --yes --clearsign \
      --default-key "$GPG_KEY" \
      --output InRelease Release

  echo "  Done: $(ls *.deb 2>/dev/null | wc -l) DEBs"
  cd - > /dev/null
done

################################################################################
# Export GPG public key
################################################################################
gpg --armor --export "$GPG_KEY" > "${STAGING}/GPG-KEY-valkey.asc"

################################################################################
# Upload to S3
################################################################################
echo ""
echo "Uploading to s3://${S3_BUCKET}/packaging/..."
# Sync without --delete: multiple patch versions (e.g. 9.0.2, 9.0.4)
# share the same repo directory (valkey-9.0/rpm/el9/x86_64/), so
# --delete would remove packages from other patch releases.
aws s3 sync "${STAGING}/" "s3://${S3_BUCKET}/packaging/"
echo "Upload complete."
echo "Packages available at: https://download.valkey.io/packaging"
