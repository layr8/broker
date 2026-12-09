#!/bin/sh
# layr8-broker installer (LAYR8-752). Pulls the single-file binary for this
# OS/arch from the public OCI registry (ghcr.io/layr8/broker) — anonymous, no
# Node/npm, no auth. The binary self-updates after this, forward only.
#
# Published from the public layr8/broker repository — layr8/mcp is private, so
# only that copy can be curled without a GitHub login:
#
#   curl -fsSL https://raw.githubusercontent.com/layr8/broker/main/install.sh | sh
#
# This file is the source; scripts/check-public-installer.mjs compares the
# published copy with it.
#
# Env:
#   LAYR8_BIN_DIR   install dir, default ~/.local/bin
#   LAYR8_VERSION   install exactly this version, e.g. 0.4.0-rc.1
#   LAYR8_CHANNEL   latest (default: newest stable) or next (newest release,
#                   prereleases included). A channel given here is saved to
#                   ~/.layr8/update.json, so the binary's own update check
#                   keeps following it.
#   LAYR8_NO_TELEMETRY, DO_NOT_TRACK
#                   set to anything but empty, 0 or false: send no install
#                   report, now or later (remembered in ~/.layr8/telemetry-off).
#   LAYR8_TOKEN     from the portal's install command; passed through to the
#                   install report, never stored or printed.
set -eu

REGISTRY="ghcr.io"
IMAGE="layr8/broker"
BIN="layr8-broker"
# oras' empty config ({} = 2 bytes); the manifest's OTHER sha256 is the binary.
EMPTY_CONFIG="44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"
MANIFEST_ACCEPT="application/vnd.oci.image.manifest.v1+json"

# ---------------------------------------------------------------------------
# The install report (LAYR8-4811). One POST, at the end, of broker_installed or
# broker_install_failed: OS, CPU type, version, a random install ID and, on a
# failure, which step stopped and a fixed code. Nothing else: no host name, no
# path, no error text. It never changes how the install goes: one try, 3 s at
# most, and every failure of it is ignored.
#
# FUNNEL_URL stays empty until the funnel has a host; until then nothing is
# sent, nothing is printed and no install ID is made, unless LAYR8_FUNNEL_URL
# names one. An opt-out is remembered either way.
FUNNEL_URL=""
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'

t_on=""          # set when the report will be sent
t_os=""
t_arch=""
t_id=""          # the install ID
t_step="preflight"
t_code=""        # set just before a named exit
t_url="${LAYR8_FUNNEL_URL:-$FUNNEL_URL}"

t_opted_out() {
  for v in "${LAYR8_NO_TELEMETRY:-}" "${DO_NOT_TRACK:-}"; do
    case "$v" in "" | 0 | false) : ;; *) return 0 ;; esac
  done
  return 1
}

# A lower-case UUIDv4, or nothing.
t_uuid() {
  u=""
  if command -v uuidgen >/dev/null 2>&1; then
    u="$(uuidgen 2>/dev/null | tr 'A-F' 'a-f')" || u=""
  fi
  if ! printf '%s' "$u" | grep -Eq "$UUID_RE" && [ -r /proc/sys/kernel/random/uuid ]; then
    u="$(cat /proc/sys/kernel/random/uuid 2>/dev/null)" || u=""
  fi
  if ! printf '%s' "$u" | grep -Eq "$UUID_RE"; then
    u="$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' \
      | sed -E 's/^(.{8})(.{4}).(.{3}).(.{3})(.{12})$/\1-\2-4\3-a\4-\5/')" || u=""
  fi
  printf '%s' "$u" | grep -Eq "$UUID_RE" && printf '%s' "$u"
}

t_is_id() { printf '%s' "$1" | grep -Eq "$UUID_RE"; }

# ~/.layr8/install-id holds the install ID. An ID in it is never removed or
# overwritten. Only a file read whole and found to hold no ID, or no file at
# all, is replaced, and only under the lock ~/.layr8/install-id.lock (a folder:
# mkdir either makes it or fails), after reading the file again inside it, so a
# run that started earlier cannot undo an ID another run wrote meanwhile. The
# new file is written whole beside it and renamed into place, so no reader ever
# sees half of it. A read that failed is not a read that found no ID: a run that
# cannot read the file (a folder, no permission, an I/O error), or finds the
# lock taken, sends nothing and leaves the file as it is. Any other writer (the
# broker) must keep to the same lock and rename.

# t_read_id: id= the file's first line. Returns 0 when it was read, 1 when there
# is no file, 2 when there is one that was not read.
t_read_id() {
  id=""
  { [ -e "$f" ] || [ -L "$f" ]; } || return 1
  id="$(head -n 1 "$f" 2>/dev/null)" && return 0
  id=""
  return 2
}

t_unlock() {
  trap - HUP INT TERM
  rm -f "$tmp" 2>/dev/null
  rmdir "$f.lock" 2>/dev/null
}

t_install_id() {
  f="$HOME/.layr8/install-id"
  r=0; t_read_id || r=$?
  [ "$r" -eq 2 ] && return 1
  [ "$r" -eq 0 ] && t_is_id "$id" && { printf '%s' "$id"; return 0; }
  new="$(t_uuid)" || return 1
  mkdir -p "$HOME/.layr8" 2>/dev/null || return 1
  # Only a run that decides the ID under the lock may report one. A run that
  # finds the lock taken, or whose read under it fails, is done: it does not
  # look again, even if another run has published an ID by then (LAYR8-4860).
  mkdir "$f.lock" 2>/dev/null || return 1
  # t_unlock is the one way out of the lock: it removes the temporary file
  # and the lock, after a rename, a failure or a HUP, INT or TERM. (SIGKILL
  # and power loss cannot be caught: they can leave both behind.)
  tmp="$HOME/.layr8/.install-id.$$"
  trap 't_unlock; exit 1' HUP INT TERM
  r=0; t_read_id || r=$?
  if [ "$r" -eq 2 ]; then
    t_unlock
    return 1
  fi
  if [ "$r" -eq 1 ] || ! t_is_id "$id"; then
    rm -f "$tmp" 2>/dev/null
    { (set -C; printf '%s\n' "$new" > "$tmp") && mv -f "$tmp" "$f"; } 2>/dev/null || :
    # Read back what is there now, still under the lock.
    t_read_id && t_is_id "$id" || id=""
  fi
  t_unlock
  [ -n "$id" ] && printf '%s' "$id"
}

t_setup() {
  [ -n "${HOME:-}" ] || return 0
  if t_opted_out; then
    [ -e "$HOME/.layr8/telemetry-off" ] || { mkdir -p "$HOME/.layr8" && : > "$HOME/.layr8/telemetry-off"; } 2>/dev/null || :
    return 0
  fi
  [ -e "$HOME/.layr8/telemetry-off" ] && return 0
  case "$t_url" in http://* | https://*) : ;; *) return 0 ;; esac
  t_id="$(t_install_id)" || return 0
  [ -n "$t_id" ] || return 0
  case "$(uname -s 2>/dev/null)" in Darwin) t_os=macos ;; Linux) t_os=linux ;; *) t_os=other ;; esac
  case "$(uname -m 2>/dev/null)" in
    arm64 | aarch64) t_arch=arm64 ;;
    x86_64 | amd64) t_arch=amd64 ;;
    *) t_arch=other ;;
  esac
  t_on=1
  echo "Layr8 records that this install happened (OS, CPU type, version and a random install ID). Turn it off: LAYR8_NO_TELEMETRY=1"
}

# t_report <event> <props JSON>: every value in it was checked against a fixed
# pattern first, so printf builds valid JSON. The body goes on stdin, not the
# command line, so LAYR8_TOKEN never shows in a process list. Exactly one
# request: -q (first, or curl ignores it) reads no ~/.curlrc, which could add
# retries, redirects or more URLs; -g sends braces and brackets in the URL as
# written instead of expanding them into several URLs; no -L, so a redirect is
# not followed.
t_report() {
  [ -n "$t_on" ] || return 0
  t_on=""
  eid="$(t_uuid)" || return 0
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || return 0
  # The token only when it is 1 to 512 of [A-Za-z0-9._-]. Not grep: macOS's
  # grep refuses a repeat count over 255, and would say so on stderr.
  t_head=""
  t_tok="${LAYR8_TOKEN:-}"
  case "$t_tok" in
    "" | *[!A-Za-z0-9._-]*) : ;;
    *) [ "${#t_tok}" -le 512 ] && t_head="\"install_token\":\"${t_tok}\"," ;;
  esac
  printf '{%s"events":[{"event":"%s","ts":"%s","event_id":"%s","anonymous_id":"%s","emitter":"broker","props":%s}]}' \
    "$t_head" "$1" "$ts" "$eid" "$t_id" "$2" \
    | curl -q -g -fsS -m 3 -o /dev/null -X POST -H 'Content-Type: application/json' \
      --data-binary @- --url "$t_url" >/dev/null 2>&1 || :
}

t_on_exit() {
  rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ]; then
    t_report broker_install_failed \
      "{\"step\":\"${t_step}\",\"error_code\":\"${t_code:-other}\",\"os\":\"${t_os}\",\"arch\":\"${t_arch}\"}" || :
  fi
  exit "$rc"
}

t_setup || :
trap t_on_exit EXIT
# ---------------------------------------------------------------------------

version="${LAYR8_VERSION:-}"
version="${version#v}"
channel="${LAYR8_UPDATE_CHANNEL:-}"

# A running Layr8 session exports LAYR8_CHANNEL=1 to mean "the bridge is on"
# (layr8/agents claude-code/bin/8claude), so a `curl … | sh` typed inside one
# arrives with LAYR8_CHANNEL=1 — a value that is not a channel. This installer
# used to exit 1 on it, which meant the documented one-liner failed for exactly
# the people most likely to run it: someone already in a session. Say so and
# carry on with the default. LAYR8_UPDATE_CHANNEL is the unambiguous spelling
# and wins when both are set; layr8/agents launcher/install.sh does the same.
if [ -z "$channel" ] && [ -n "${LAYR8_CHANNEL:-}" ]; then
  case "${LAYR8_CHANNEL}" in
    latest | next) channel="${LAYR8_CHANNEL}" ;;
    *)
      echo "NOTE: LAYR8_CHANNEL is '${LAYR8_CHANNEL}', which is not an update channel — a" >&2
      echo "      running Layr8 session exports LAYR8_CHANNEL=1 to mean something else." >&2
      echo "      Ignoring it. To choose a channel here, set LAYR8_UPDATE_CHANNEL=latest|next." >&2
      ;;
  esac
fi

if [ -n "$version" ] && [ -n "$channel" ]; then
  t_code=bad_args; echo "set LAYR8_VERSION or LAYR8_UPDATE_CHANNEL, not both" >&2; exit 1
fi
if [ -n "$version" ] && ! printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
  t_code=bad_args; echo "LAYR8_VERSION is not a version: ${version}" >&2; exit 1
fi
case "$channel" in
  "" | latest | next) : ;;
  *) t_code=bad_args; echo "LAYR8_UPDATE_CHANNEL must be latest or next (got ${channel})" >&2; exit 1 ;;
esac

os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
  Darwin) os="darwin" ;;
  Linux) os="linux" ;;
  *) t_code=unsupported_os; echo "unsupported OS: $os. Use: npm i -g @layr8/mcp" >&2; exit 1 ;;
esac
case "$arch" in
  arm64 | aarch64) arch="arm64" ;;
  x86_64 | amd64) arch="x64" ;;
  *) t_code=unsupported_arch; echo "unsupported arch: $arch. Use: npm i -g @layr8/mcp" >&2; exit 1 ;;
esac

api="https://${REGISTRY}/v2/${IMAGE}"

# 1. anonymous pull token (public package)
t_step=registry_token
token="$(curl -fsSL "https://${REGISTRY}/token?scope=repository:${IMAGE}:pull" \
  | tr ',' '\n' | grep '"token"' | head -1 | sed 's/.*"token":"//; s/".*//')"
[ -n "$token" ] || { t_code=no_token; echo "couldn't get a registry token" >&2; exit 1; }
auth="Authorization: Bearer ${token}"

fetch_manifest() {
  curl -fsSL -H "$auth" -H "Accept: ${MANIFEST_ACCEPT}" "${api}/manifests/$1"
}

# 2. the manifest: a version's own tag, or the channel's tag
t_step=manifest
if [ -n "$version" ]; then
  tag="${version}-${os}-${arch}"
  manifest="$(fetch_manifest "$tag")" || { t_code=no_manifest; echo "no published ${BIN} ${version} for ${os}-${arch} (${tag})" >&2; exit 1; }
elif [ "$channel" = "next" ]; then
  tag="next-${os}-${arch}"
  if ! manifest="$(fetch_manifest "$tag" 2>/dev/null)"; then
    # next-* is maintained from the first release after it was introduced;
    # until then the newest release of any kind is the stable one.
    echo "no ${tag} published yet; installing latest instead"
    tag="latest-${os}-${arch}"
    manifest="$(fetch_manifest "$tag")" || { t_code=no_manifest; echo "couldn't fetch the manifest for ${tag}" >&2; exit 1; }
  fi
else
  tag="latest-${os}-${arch}"
  manifest="$(fetch_manifest "$tag")" || { t_code=no_manifest; echo "couldn't fetch the manifest for ${tag}" >&2; exit 1; }
fi

published="$(printf '%s' "$manifest" | tr ',{}' '\n\n\n' \
  | grep '"org.opencontainers.image.version"' | head -1 | sed 's/.*"org.opencontainers.image.version":"//; s/".*//')"
if [ -n "$version" ] && [ "$published" != "$version" ]; then
  t_code=version_mismatch; echo "tag ${tag} carries version '${published}', not ${version} — aborting" >&2; exit 1
fi

# 3. the binary layer digest = the sha256 that isn't the empty config
digest="$(printf '%s' "$manifest" | grep -o '[0-9a-f]\{64\}' | grep -v "${EMPTY_CONFIG}" | head -1)"
[ -n "$digest" ] || { t_code=no_layer; echo "no binary layer in the manifest" >&2; exit 1; }

dest="${LAYR8_BIN_DIR:-$HOME/.local/bin}"
t_step=place
mkdir -p "$dest" || { rc=$?; t_code=write_failed; exit "$rc"; }
tmp="$(mktemp)"

echo "Installing ${BIN} ${published:-?} (${os}-${arch}, ${tag}) → ${dest}/${BIN}"
t_step=download
curl -fsSL -H "$auth" "${api}/blobs/sha256:${digest}" -o "$tmp" || { rc=$?; t_code=download_failed; exit "$rc"; }

# 4. verify the blob against its content digest (integrity for free)
t_step=verify
if command -v sha256sum >/dev/null 2>&1; then
  got="$(sha256sum "$tmp" | awk '{print $1}')"
else
  got="$(shasum -a 256 "$tmp" | awk '{print $1}')"
fi
if [ "$digest" != "$got" ]; then
  echo "checksum mismatch (want ${digest}, got ${got}) — aborting" >&2
  rm -f "$tmp"; t_code=checksum_mismatch; exit 1
fi

t_step=place
chmod +x "$tmp" || { rc=$?; t_code=write_failed; exit "$rc"; }
mv "$tmp" "${dest}/${BIN}" || { rc=$?; t_code=write_failed; exit "$rc"; }

echo "Installed ${dest}/${BIN} (sha256:${got})"

# 5. remember an explicitly chosen channel for the binary's own update check
if [ -n "$channel" ]; then
  mkdir -p "$HOME/.layr8"
  printf '{"channel":"%s"}\n' "$channel" > "$HOME/.layr8/update.json"
  echo "Update channel: ${channel} (saved to ~/.layr8/update.json)"
fi

# The binary is in place: report it, and a later line can no longer fail it.
version_prop=""
if printf '%s' "$published" | grep -Eq '^[0-9A-Za-z.+-]{1,32}$'; then
  version_prop=",\"version\":\"${published}\""
fi
t_report broker_installed \
  "{\"os\":\"${t_os}\",\"arch\":\"${t_arch}\"${version_prop},\"install_id\":\"${t_id}\"}" || :
trap - EXIT

case ":${PATH}:" in
  *":${dest}:"*) : ;;
  *) echo "NOTE: ${dest} is not on your PATH — add it, e.g.  export PATH=\"${dest}:\$PATH\"" ;;
esac
if "${dest}/${BIN}" --help >/dev/null 2>&1; then
  echo "OK. Next:"
  echo "  1. ${BIN} enrol --code <code> --at <stratus-url>   # from the portal"
  echo "  2. ${BIN} service install --env <label>            # always-on + auto-update"
fi
