#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run a GitHub Actions step script under ZIRMETO_CI_ARCH without taking the
# shared host lock. GitHub Actions splits custom `shell:` templates on
# whitespace without single-quote parsing, so matrix steps delegate here.
set -euo pipefail
arch_name="${ZIRMETO_CI_ARCH:?Missing ZIRMETO_CI_ARCH}"
case "$arch_name" in
  arm64|x86_64) ;;
  *) echo "Unsupported ZIRMETO_CI_ARCH: $arch_name" >&2; exit 1 ;;
esac
script="${1:?Missing step script path}"
exec arch "-$arch_name" /bin/bash --noprofile --norc -eo pipefail "$script"
