#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/opt/curl/bin" "$fixture/bin" "$fixture/config/homebrew"

cat >"$fixture/opt/curl/bin/curl" <<'EOF'
#!/bin/bash
# The capability probe is separate from a curl download fallback.
# Repeated options: curl keeps the last value, so only write the final dump path.
dump=""
for ((i = 1; i <= $#; i++)); do
  [ "${!i}" != --dump-header ] || { j=$((i + 1)); dump="${!j}"; }
done
if [[ " $* " == *" --head "* ]]; then
  [ "${TEST_CURL_HEAD_FAIL:-0}" = 0 ] || exit 52
  [ -z "$dump" ] || printf 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n' >"$dump"
  printf '200\nhttps://example.test/file'
  exit 0
fi
if [[ " $* " == *" --range 0-0 "* ]]; then
  output=""
  for ((i = 1; i <= $#; i++)); do
    [ "${!i}" != --output ] || { j=$((i + 1)); output="${!j}"; }
  done
  [ -z "$dump" ] || printf 'HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/100\r\n\r\n' >"$dump"
  [ -z "$output" ] || printf x >"$output"
  printf '206\nhttps://example.test/file'
  exit 0
fi
printf '%s\n' "$@" >"$TEST_CURL_ARGS"
[ "${TEST_CURL_FAIL:-0}" = 0 ] || exit 22
while [ $# -gt 0 ]; do
  case "$1" in
    --output|-o) printf 'curl result' >"$2"; break ;;
  esac
  shift
done
EOF
cat >"$fixture/bin/aria2c" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >"$TEST_ARIA2_ARGS"
dir="" out=""
for arg in "$@"; do
  case "$arg" in
    --dir=*) dir="${arg#--dir=}" ;;
    --out=*) out="${arg#--out=}" ;;
  esac
done
if [ "${TEST_ARIA2_FAIL:-0}" = 1 ]; then
  printf 'partial' >"$dir/$out"
  printf 'state' >"$dir/$out.aria2"
  exit 1
fi
rm -f "$dir/$out.aria2"
printf 'aria2 result' >"$dir/$out"
EOF
chmod +x "$fixture/opt/curl/bin/curl" "$fixture/bin/aria2c"

mkdir -p "$fixture/home" "$fixture/Library/Homebrew/utils"
export HOME="$fixture/home"
cp "$repo/test/fixtures/homebrew-curl.sh" "$fixture/Library/Homebrew/utils/curl.sh"
cat >"$fixture/bin/brew" <<'EOF'
#!/bin/bash
case "$1" in
  --repository|--prefix) printf '%s\n' "${TEST_PREFIX:-$HOMEBREW_PREFIX}" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$fixture/bin/brew"
export HOMEBREW_PREFIX="$fixture"
export XDG_CONFIG_HOME="$fixture/config"
export PATH="$fixture/bin:$PATH"
export TEST_PREFIX="$fixture"
export TEST_CURL_ARGS="$fixture/curl.args"
export TEST_ARIA2_ARGS="$fixture/aria2.args"
shim="$repo/libexec/curl-aria2"
ctl="$repo/bin/brew-curl-aria2"

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
reset() { rm -rf "$fixture/.brew-curl-aria2/out"; rm -f "$TEST_CURL_ARGS" "$TEST_ARIA2_ARGS" "$fixture/out" "$fixture/out.aria2"; }
assert_aria2() { [ -f "$TEST_ARIA2_ARGS" ] && [ ! -f "$TEST_CURL_ARGS" ] || fail "$1"; }
assert_curl() { [ -f "$TEST_CURL_ARGS" ] && [ ! -f "$TEST_ARIA2_ARGS" ] || fail "$1"; }

reset
"$shim" --disable --cookie /dev/null --output "$fixture/out" --location https://example.test/file
assert_aria2 'ordinary Homebrew download should use aria2c'
[ "$(cat "$fixture/out")" = 'aria2 result' ] || fail 'aria2c output missing'
grep -q '^--show-console-readout=true$' "$TEST_ARIA2_ARGS" || fail 'default download hides progress'
grep -q '^--load-cookies=$' "$TEST_ARIA2_ARGS" || fail 'empty cookie jar not forwarded'
grep -q '^--no-conf=true$' "$TEST_ARIA2_ARGS" || fail 'user aria2.conf not isolated'
grep -q '^--no-netrc=true$' "$TEST_ARIA2_ARGS" || fail 'user .netrc not isolated'

# Homebrew pipes child output even when its own terminal shows progress.
# These invocations run without a PTY, reproducing the missing meter.
reset
"$shim" --progress-bar --output "$fixture/out" --location https://example.test/file
assert_aria2 'piped download should use aria2c'
grep -q '^--show-console-readout=true$' "$TEST_ARIA2_ARGS" || fail 'piped download hides progress'
for option in '--silent' '--no-progress-meter' '--silent --progress-bar'; do
  reset
  read -r -a extra <<<"$option"
  "$shim" --output "$fixture/out" --location "${extra[@]}" https://example.test/file
  grep -q '^--show-console-readout=false$' "$TEST_ARIA2_ARGS" || fail 'quiet download shows progress'
done
reset
HOMEBREW_BREW_CURL_ARIA2_PROGRESS=1 "$shim" --silent --output "$fixture/out" --location https://example.test/file
grep -q '^--show-console-readout=true$' "$TEST_ARIA2_ARGS" || fail 'forced progress not enabled'
reset
HOMEBREW_BREW_CURL_ARIA2_PROGRESS=0 "$shim" --progress-bar --output "$fixture/out" --location https://example.test/file
grep -q '^--show-console-readout=false$' "$TEST_ARIA2_ARGS" || fail 'progress override not disabled'

for option in '--proxy http://proxy.test' '--cookie session=secret' '--proto-redir =https' '--ipv4' '--compressed' '--max-time 20' '--continue-at 12'; do
  reset
  # Deliberately split each fixed fixture argument into words.
  read -r -a extra <<<"$option"
  "$shim" --output "$fixture/out" --location "${extra[@]}" https://example.test/file
  assert_curl "$option should use curl"
done

reset
"$shim" --output "$fixture/out" --location https://example.test/one https://example.test/two
assert_curl 'multiple URLs should use curl'

# Homebrew passes --dump-header next to --output when it wants the response
# headers of a real download (deferred filename and size). The body must still
# reach aria2c, and the named file must receive the response header chain.
dump="$fixture/headers.txt"
reset
rm -f "$dump"
"$shim" --silent --show-error --fail --output "$fixture/out" --location \
  --dump-header "$dump" https://example.test/file
assert_aria2 'download with --dump-header should still use aria2c'
[ "$(cat "$fixture/out")" = 'aria2 result' ] || fail 'aria2c output missing with header dump'
grep -q '^HTTP/1.1 200 OK' "$dump" || fail 'header dump not satisfied from the probe'
grep -qi '^Content-Length: 100' "$dump" || fail 'header dump lost the response metadata'

# A dump to stdout, or a HEAD request, stays a header query for curl.
reset
"$shim" --dump-header - --output "$fixture/out" --location https://example.test/file
assert_curl 'header dump to stdout should use curl'

reset
"$shim" --head --dump-header "$dump" https://example.test/file
[ ! -e "$TEST_ARIA2_ARGS" ] || fail 'HEAD with a header dump must not use aria2c'

# Without a usable chain the whole request belongs to curl; never fabricate a
# header block for Homebrew to parse as fact.
reset
rm -f "$dump"
TEST_CURL_HEAD_FAIL=1 "$shim" --silent --output "$fixture/out" --location \
  --dump-header "$dump" https://example.test/file
assert_curl 'unusable header chain should fall back to curl'
[ ! -e "$dump" ] || fail 'failed probe fabricated a header dump'

reset
printf 'existing' >"$fixture/out"
"$shim" --output "$fixture/out" --location https://example.test/file
assert_curl 'existing destination should use curl'

reset
printf 'existing' >"$fixture/out"
"$shim" --output "$fixture/out" --location --continue-at - https://example.test/file
assert_aria2 'automatic curl resume should use aria2c'
[ "$(cat "$fixture/out")" = 'aria2 result' ] || fail 'resumed file not published'
[ ! -e "$fixture/.brew-curl-aria2/out" ] || fail 'successful resume left workdir'

reset
printf 'existing' >"$fixture/out"
TEST_ARIA2_FAIL=1 TEST_CURL_FAIL=1 "$shim" --output "$fixture/out" --location -C - https://example.test/file && fail 'failed download returned success'
[ "$(cat "$fixture/out")" = 'existing' ] || fail 'aria2 modified original curl partial'
[ -f "$fixture/.brew-curl-aria2/out/data.aria2" ] || fail 'failed download lost aria2 pieces'
rm -f "$TEST_ARIA2_ARGS" "$TEST_CURL_ARGS"
"$shim" --output "$fixture/out" --location -C - https://example.test/file
assert_aria2 'saved pieces should use aria2c on retry'
[ "$(cat "$fixture/out")" = 'aria2 result' ] || fail 'saved pieces not published'

reset
TEST_ARIA2_FAIL=1 TEST_CURL_FAIL=1 "$shim" --output "$fixture/out" --location https://example.test/file && fail 'failed fresh download returned success'
[ ! -e "$fixture/out" ] || fail 'sparse file exposed to Homebrew'
rm -f "$TEST_ARIA2_ARGS" "$TEST_CURL_ARGS"
"$shim" --output "$fixture/out" --location https://example.test/file
assert_aria2 'fresh retry should resume saved pieces'

reset
printf 'legacy pieces' >"$fixture/out"
printf 'state' >"$fixture/out.aria2"
TEST_ARIA2_FAIL=1 "$shim" --output "$fixture/out" --location -C - https://example.test/file && fail 'failed legacy resume returned success'
[ ! -e "$TEST_CURL_ARGS" ] || fail 'curl tried to resume legacy pieces'
[ "$(cat "$fixture/out")" = 'legacy pieces' ] || fail 'legacy pieces changed before publication'
"$shim" --output "$fixture/out" --location -C - --ipv4 https://example.test/file && fail 'unsupported legacy resume returned success'
[ ! -e "$TEST_CURL_ARGS" ] || fail 'unsupported request sent legacy pieces to curl'
"$shim" --output "$fixture/out" --location -C - https://example.test/file
[ ! -e "$fixture/out.aria2" ] || fail 'successful legacy resume left stale state'

reset
TEST_ARIA2_FAIL=1 "$shim" --output "$fixture/out" --location https://example.test/file
[ -f "$TEST_CURL_ARGS" ] && [ -f "$TEST_ARIA2_ARGS" ] || fail 'aria2c failure should retry curl'
[ "$(cat "$fixture/out")" = 'curl result' ] || fail 'curl did not replace failed aria2c output'
[ ! -e "$fixture/out.aria2" ] || fail 'failed aria2c state left behind'

# File/stdin headers must retain stdin for real curl; never forward @- literally.
reset
printf 'Authorization: Bearer ***' | "$shim" --header @- --output "$fixture/out" --location https://example.test/file
assert_curl 'stdin headers must safely pass through real curl'
grep -q '^@-$' "$TEST_CURL_ARGS" || fail 'stdin header option changed'

reset
"$shim" --header 'Authorization: Bearer ***' --output "$fixture/out" --location https://example.test/file
assert_curl 'authorization must preserve curl redirect policy'

# Homebrew bundle-parent injection without hashed CA roots is compatible.
reset
mkdir -p "$fixture/certs"
printf 'test CA bundle' >"$fixture/certs/ca.pem"
"$shim" --cacert "$fixture/certs/ca.pem" --capath "$fixture/certs" --output "$fixture/out" --location https://example.test/file
assert_aria2 'bundle-parent CA directory should use aria2'
grep -q -- "--ca-certificate=$fixture/certs/ca.pem" "$TEST_ARIA2_ARGS" || fail 'CA bundle was dropped'
reset
: >"$fixture/certs/1234abcd.0"
"$shim" --cacert "$fixture/certs/ca.pem" --capath "$fixture/certs" --output "$fixture/out" --location https://example.test/file
assert_curl 'hashed CA directory must preserve curl trust semantics'

unset HOMEBREW_BREW_CURL_ARIA2_LANG
"$ctl" --help >"$fixture/ctl.out"
grep -q '^Usage$' "$fixture/ctl.out" || fail 'help should default to English'
HOMEBREW_BREW_CURL_ARIA2_LANG=zh "$ctl" --help >"$fixture/ctl.out"
grep -q '^用法:$' "$fixture/ctl.out" || fail 'Chinese help was not selected'

env_file="$XDG_CONFIG_HOME/homebrew/brew.env"
printf 'HOMEBREW_CURL_PATH=/another/curl\nOTHER_SETTING=1\n' >"$env_file"
"$ctl" enable >"$fixture/ctl.out" 2>"$fixture/ctl.err" && fail 'enable replaced another curl setting'
grep -Fq 'already sets HOMEBREW_CURL_PATH to another downloader' "$fixture/ctl.err" || fail 'conflicting config error should be English'
HOMEBREW_BREW_CURL_ARIA2_LANG=zh "$ctl" enable >"$fixture/ctl.out" 2>"$fixture/ctl.err" && fail 'enable replaced another curl setting in Chinese mode'
grep -Fq '已设置其他 HOMEBREW_CURL_PATH' "$fixture/ctl.err" || fail 'conflicting config error should be Chinese when requested'
[ ! -s "$fixture/ctl.out" ] || fail 'enable errors should stay on stderr'
grep -q '^HOMEBREW_CURL_PATH=/another/curl$' "$env_file" || fail 'enable changed existing curl setting'
"$ctl" disable >"$fixture/ctl.out"
grep -q '^HOMEBREW_CURL_PATH=/another/curl$' "$env_file" || fail 'disable removed another curl setting'

printf 'OTHER_SETTING=1\n' >"$env_file"
"$ctl" enable >"$fixture/ctl.out"
"$ctl" enable >"$fixture/ctl.out"
[ "$(grep -c '^HOMEBREW_CURL_PATH=' "$env_file")" = 1 ] || fail 'enable duplicated curl setting'
"$ctl" disable >"$fixture/ctl.out"
grep -q '^OTHER_SETTING=1$' "$env_file" || fail 'disable removed another setting'
! grep -q '^HOMEBREW_CURL_PATH=' "$env_file" || fail 'disable left its curl setting'

# Prefix resolution: the install the script belongs to outranks the environment,
# a stale HOMEBREW_PREFIX falls through, and --help works without any prefix.
want="$(cd -P "$fixture" && pwd -P)"
keg="$fixture/Cellar/brew-curl-aria2/9.9.9/bin/brew-curl-aria2"
mkdir -p "$(dirname "$keg")"
cp "$ctl" "$keg"
chmod +x "$keg"
[ "$(env -u HOMEBREW_PREFIX "$keg" prefix)" = "$want" ] ||
  fail 'a keg install should resolve its own Homebrew'
[ "$(HOMEBREW_PREFIX="$fixture/elsewhere" "$keg" prefix)" = "$want" ] ||
  fail 'a foreign HOMEBREW_PREFIX must not outrank the install the script belongs to'

cp "$ctl" "$fixture/loose-control"
[ "$(HOMEBREW_PREFIX="$fixture/missing" "$fixture/loose-control" prefix)" = "$want" ] ||
  fail 'a stale HOMEBREW_PREFIX should fall through to brew on PATH'

env -u HOMEBREW_PREFIX PATH=/usr/bin:/bin "$fixture/loose-control" --help >/dev/null ||
  fail 'help must work without a resolvable prefix'

standard=""
for candidate in /opt/homebrew /usr/local /home/linuxbrew/.linuxbrew; do
  [ -x "$candidate/bin/brew" ] && standard="$candidate" && break
done
if [ -z "$standard" ]; then
  env -u HOMEBREW_PREFIX PATH=/usr/bin:/bin "$fixture/loose-control" prefix >"$fixture/prefix.out" 2>&1 &&
    fail 'an unresolvable prefix returned success'
  grep -q 'HOMEBREW_PREFIX' "$fixture/prefix.out" || fail 'the failure should name HOMEBREW_PREFIX'
  [ ! -e "$fixture/config/homebrew/brew-curl-aria2.json" ] ||
    grep -q "\"repository\": \"$(cd -P "$fixture" && pwd -P)\"" "$fixture/config/homebrew/brew-curl-aria2.json" ||
    fail 'an unresolvable prefix must not record state'
else
  printf 'note: unresolvable-prefix case skipped (%s exists)\n' "$standard"
fi

# Legacy state must leave Homebrew's hash-prefix cache namespace, with all
# bytes preserved. A repeated repair must be harmless.
export TEST_CACHE="$fixture/cache"
mkdir -p "$TEST_CACHE/downloads"
cat >"$fixture/bin/brew" <<'EOF'
#!/bin/bash
case "$1" in
  --prefix) printf '%s\n' "${TEST_PREFIX:-$HOMEBREW_PREFIX}" ;;
  *) printf '%s\n' "$TEST_CACHE" ;;
esac
EOF
chmod +x "$fixture/bin/brew"
legacy_name="$(printf '%064d' 0)--file.dmg.incomplete.aria2-work"
legacy="$TEST_CACHE/downloads/$legacy_name"
mkdir "$legacy"
printf 'pieces' >"$legacy/data"
printf 'state' >"$legacy/data.aria2"
printf 'https://example.test/file' >"$legacy/url"
"$ctl" repair-cache >"$fixture/repair.out"
[ ! -e "$legacy" ] || fail 'legacy directory still matches Homebrew cache glob'
[ "$(cat "$TEST_CACHE/downloads/.brew-curl-aria2/${legacy_name%.aria2-work}/data")" = pieces ] || fail 'repair discarded pieces'
"$ctl" repair-cache >"$fixture/repair.out"
grep -q '0' "$fixture/repair.out" || fail 'repeated repair not harmless'

printf 'PASS: routing, fallback cleanup, and config preservation\n'

# --- installed layouts, upgrades and multiple Homebrew instances -------------
# Each scenario gets its own sandbox: a real fake Homebrew with its own brew,
# curl.sh and cache, so state, brew.env and rc files start empty and a second
# installation is genuinely valid rather than a nonexistent path.
make_homebrew() { # $1: root
  local root="$1"
  mkdir -p "$root/bin" "$root/Library/Homebrew/utils" "$root/cache" \
           "$root/home" "$root/config/homebrew" "$root/opt/curl/bin"
  # shellcheck disable=SC2016
  printf '#!/bin/bash\ncase "$1" in\n  --prefix|--repository) printf "%%s\\n" "%s" ;;\n  --cache) printf "%%s/cache\\n" "%s" ;;\n  *) exit 1 ;;\nesac\n' \
    "$root" "$root" >"$root/bin/brew"
  chmod +x "$root/bin/brew"
  cp "$repo/test/fixtures/homebrew-curl.sh" "$root/Library/Homebrew/utils/curl.sh"
  cp "$fixture/opt/curl/bin/curl" "$root/opt/curl/bin/curl"
  cp "$fixture/bin/aria2c" "$root/bin/aria2c"
}

install_keg() { # $1: root, $2: version
  local root="$1" version="$2" keg
  keg="$root/Cellar/brew-curl-aria2/$version"
  mkdir -p "$keg/bin" "$keg/libexec" "$root/opt"
  cp "$repo/bin/brew-curl-aria2" "$keg/bin/brew-curl-aria2"
  cp "$repo"/libexec/* "$keg/libexec/"
  chmod +x "$keg/bin/brew-curl-aria2"
  rm -f "$root/opt/brew-curl-aria2"
  ln -s "../Cellar/brew-curl-aria2/$version" "$root/opt/brew-curl-aria2"
  ln -sfn "../opt/brew-curl-aria2/bin/brew-curl-aria2" "$root/bin/brew-curl-aria2"
}

in_homebrew() { # $1: root, rest: command
  local root="$1"
  shift
  env HOMEBREW_PREFIX="$root" HOME="$root/home" XDG_CONFIG_HOME="$root/config" \
      XDG_CACHE_HOME="$root/cache" PATH="$root/bin:/usr/bin:/bin" "$@"
}

markers() { grep -c 'BEGIN brew-curl-aria2' "$1" 2>/dev/null || true; }

# 1. Installed through bin -> opt -> Cellar, enabled, then upgraded: the opt link
#    is repointed and the old keg deleted. Every recorded path must still work.
root="$fixture/keg"
make_homebrew "$root"
root="$(cd -P "$root" && pwd -P)"
install_keg "$root" 1.0.0
in_homebrew "$root" "$root/bin/brew-curl-aria2" enable >"$root/enable.out" 2>&1 ||
  { sed 's/^/    /' "$root/enable.out"; fail 'enable through the installed symlink failed'; }
shim="$(sed -n 's/^HOMEBREW_CURL_PATH=//p' "$root/config/homebrew/brew.env")"
case "$shim" in
  "$root"/opt/brew-curl-aria2/libexec/curl-aria2) ;;
  *) fail "brew.env should record the stable opt shim, got '$shim'" ;;
esac
grep -q "BREW_CURL_ARIA2_CONTROL=$root/opt/brew-curl-aria2/bin/brew-curl-aria2" "$root/home/.zshrc" ||
  fail 'the wrapper should call the stable control path'
grep -q "\"shim\": \"$root/opt/brew-curl-aria2/libexec/curl-aria2\"" "$root/config/homebrew/brew-curl-aria2.json" ||
  fail 'state should record the stable shim'

install_keg "$root" 2.0.0
rm -rf "$root/Cellar/brew-curl-aria2/1.0.0"
[ -x "$shim" ] || fail 'the recorded shim should survive an upgrade that deletes the old keg'
in_homebrew "$root" env BREW_CURL_ARIA2_DEBUG=1 "$shim" --fail --location --silent --show-error \
  --output "$root/after-upgrade" https://example.test/file 2>"$root/after-upgrade.log" ||
  fail 'the recorded shim should still download after an upgrade'
grep -q 'backend=aria2c' "$root/after-upgrade.log" || fail 'the post-upgrade download should use aria2c'
[ "$(cat "$root/after-upgrade")" = 'aria2 result' ] || fail 'the post-upgrade download payload is wrong'

# 2. Upgrading from an existing opt-based configuration, and from a state file
#    that still names the Cellar keg the opt link replaced.
root="$fixture/optconfig"
make_homebrew "$root"
root="$(cd -P "$root" && pwd -P)"
install_keg "$root" 1.0.0
opt_shim="$root/opt/brew-curl-aria2/libexec/curl-aria2"
printf 'HOMEBREW_CURL_PATH=%s\n' "$opt_shim" >"$root/config/homebrew/brew.env"
printf '{"enabled":true,"mode":"patched","brew":"%s","repository":"%s","shim":"%s","control":"%s","rc_files":[]}\n' \
  "$root/bin/brew" "$root" "$opt_shim" "$root/opt/brew-curl-aria2/bin/brew-curl-aria2" \
  >"$root/config/homebrew/brew-curl-aria2.json"
in_homebrew "$root" "$root/bin/brew-curl-aria2" enable >"$root/enable.out" 2>&1 ||
  { sed 's/^/    /' "$root/enable.out"; fail 'enable should accept an existing opt-based configuration'; }
grep -qx "HOMEBREW_CURL_PATH=$opt_shim" "$root/config/homebrew/brew.env" ||
  fail 'an existing opt-based configuration should be kept as is'

stale="$root/Cellar/brew-curl-aria2/0.9.0/libexec/curl-aria2"
printf 'HOMEBREW_CURL_PATH=%s\n' "$stale" >"$root/config/homebrew/brew.env"
printf '{"enabled":true,"mode":"patched","brew":"%s","repository":"%s","shim":"%s","control":"%s","rc_files":[]}\n' \
  "$root/bin/brew" "$root" "$stale" "$root/opt/brew-curl-aria2/bin/brew-curl-aria2" \
  >"$root/config/homebrew/brew-curl-aria2.json"
in_homebrew "$root" "$root/bin/brew-curl-aria2" enable >"$root/enable2.out" 2>&1 ||
  { sed 's/^/    /' "$root/enable2.out"; fail 'enable should migrate a deleted-keg path instead of refusing'; }
grep -qx "HOMEBREW_CURL_PATH=$opt_shim" "$root/config/homebrew/brew.env" ||
  fail 'a deleted-keg path should be rewritten to the opt shim'

# 3. A state file that describes another, valid Homebrew must not be modified.
a="$fixture/instance-a"
b="$fixture/instance-b"
make_homebrew "$a"
make_homebrew "$b"
a="$(cd -P "$a" && pwd -P)"
b="$(cd -P "$b" && pwd -P)"
install_keg "$a" 1.0.0
printf '{"enabled":true,"mode":"patched","brew":"%s","repository":"%s","shim":"%s","control":"%s","rc_files":[]}\n' \
  "$b/bin/brew" "$b" "$b/opt/brew-curl-aria2/libexec/curl-aria2" "$b/opt/brew-curl-aria2/bin/brew-curl-aria2" \
  >"$a/config/homebrew/brew-curl-aria2.json"
in_homebrew "$a" "$a/bin/brew-curl-aria2" enable >"$a/enable.out" 2>&1 &&
  fail 'enable should refuse to configure the installation the state file names'
grep -q "$b" "$a/enable.out" || fail 'the refusal should name the other installation'
grep -q 'refusing to change that installation' "$a/enable.out" || fail 'the refusal should say what it declined to do'
[ "$(markers "$b/Library/Homebrew/utils/curl.sh")" = 0 ] || fail 'the other Homebrew must stay unpatched'
grep -q '^HOMEBREW_CURL_PATH=' "$a/config/homebrew/brew.env" 2>/dev/null &&
  fail 'the selected Homebrew must not gain a downloader setting'

# A valid foreign environment must not override the installed entry point.
[ "$(in_homebrew "$a" env HOMEBREW_PREFIX="$b" "$a/bin/brew-curl-aria2" prefix)" = "$a" ] ||
  fail 'the owning keg must outrank another valid Homebrew'
# A recognized keg with an unusable owning brew must fail closed, even when
# another valid Homebrew is both on PATH and named by HOMEBREW_PREFIX.
mv "$a/bin/brew" "$a/bin/brew.saved"
in_homebrew "$a" env HOMEBREW_PREFIX="$b" PATH="$b/bin:/usr/bin:/bin" \
  "$a/bin/brew-curl-aria2" prefix >"$a/invalid-owner.out" 2>&1 &&
  fail 'an invalid owning keg must not fall back to another Homebrew'
grep -q 'refusing to choose another installation' "$a/invalid-owner.out" ||
  fail 'the invalid owning keg should explain the refusal'
mv "$a/bin/brew.saved" "$a/bin/brew"

# A linked Cellar may have a different physical name and a separate repository.
root="$fixture/linked-cellar"
make_homebrew "$root"
root="$(cd -P "$root" && pwd -P)"
install_keg "$root" 1.0.0
mv "$root/Cellar" "$fixture/packages"
ln -s "$fixture/packages" "$root/Cellar"
mkdir -p "$root/repo/bin"
mv "$root/Library" "$root/repo/Library"
mv "$root/bin/brew" "$root/repo/bin/brew"
cat >"$root/repo/bin/brew" <<EOF
#!/bin/bash
case "\$1" in
  --prefix) printf '%s\n' "$root" ;;
  --repository) printf '%s\n' "$root/repo" ;;
  --cellar) printf '%s\n' "$root/Cellar" ;;
  *) exit 1 ;;
esac
EOF
ln -s ../repo/bin/brew "$root/bin/brew"
in_homebrew "$root" env HOMEBREW_PREFIX="$b" HOMEBREW_REPOSITORY="$b" \
  "$root/bin/brew-curl-aria2" enable >"$root/enable.out" 2>&1 ||
  { sed 's/^/    /' "$root/enable.out"; fail 'linked Cellar with a separate repository did not enable'; }
grep -Fqx "HOMEBREW_CURL_PATH=$root/opt/brew-curl-aria2/libexec/curl-aria2" "$root/config/homebrew/brew.env" ||
  fail 'linked Cellar lost the stable opt path'
[ "$(markers "$root/repo/Library/Homebrew/utils/curl.sh")" = 1 ] || fail 'separate repository was not patched'
[ "$(markers "$b/Library/Homebrew/utils/curl.sh")" = 0 ] || fail 'inherited repository redirected the patch'

# 4. Failed resolution on enable: no brew.env, no state, no rc file.
root="$fixture/noprefix"
make_homebrew "$root"
root="$(cd -P "$root" && pwd -P)"
cp "$repo/bin/brew-curl-aria2" "$root/loose"
HOMEBREW_PREFIX="$root/nonexistent" HOME="$root/home" XDG_CONFIG_HOME="$root/config" \
  XDG_CACHE_HOME="$root/cache" PATH=/usr/bin:/bin "$root/loose" enable >"$root/enable.out" 2>&1 &&
  fail 'enable should fail when no Homebrew prefix can be resolved'
grep -q 'HOMEBREW_PREFIX' "$root/enable.out" || fail 'the failure should name HOMEBREW_PREFIX'
[ ! -e "$root/config/homebrew/brew.env" ] || fail 'a failed resolution must not create brew.env'
[ ! -e "$root/config/homebrew/brew-curl-aria2.json" ] || fail 'a failed resolution must not write state'
[ ! -e "$root/home/.zshrc" ] || fail 'a failed resolution must not touch shell rc files'

printf 'PASS: installed layouts, upgrades, and instance isolation\n'
