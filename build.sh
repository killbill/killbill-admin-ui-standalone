#!/usr/bin/env bash
set -e

ruby_version="$(ruby -v 2>/dev/null || echo 'Ruby not found')"
if ruby -e 'exit RUBY_ENGINE == "jruby" && Gem::Version.new(JRUBY_VERSION) >= Gem::Version.new("10.0.0.0")' 2>/dev/null; then
  # Good
  echo "Detected JRuby: ${ruby_version}"
else
  echo "Unable to build: make sure to use JRuby >= 10.0.0.0 (found ${ruby_version})"
  exit 1
fi

# Get the version from the pom and then store it on a file on the root
VERSION=`grep -E '<version>([0-9]+\.[0-9]+\.[0-9]+)</version>' pom.xml | sed 's/[\t \n]*<version>\(.*\)<\/version>[\t \n]*/\1/'`
echo 'version: '$VERSION > version.yml

export RAILS_ENV=production
export SECRET_KEY_BASE=$(head -c 1024 /dev/urandom | base64 | tr -cd "[:upper:][:digit:]" | head -c 129)
chmod 600 config/keys/dummy_production.key

# Lock both JVM platforms so the war boots on Java 11 and Java 21 Tomcats,
# regardless of the JDK used to build it
bundle lock --add-platform universal-java-11 universal-java-21
bundle install

# llhttp-ffi (http gem <- ld-eventsource 2.x <- killbill-kpm-ui) compiles its native
# library at install time, for the build machine's OS only. Cross-compile the Windows
# DLL as well so the same war boots on Windows Tomcats: at runtime ffi-compiler looks
# for ext/x86_64-windows/llhttp-ext.dll inside the gem, and warbler packages that folder.
# Needs MinGW-w64 (Debian/Ubuntu: gcc-mingw-w64-x86-64, Homebrew: mingw-w64); override
# the compiler with MINGW_CC. SKIP_WINDOWS_NATIVE=1 builds a war that won't boot on Windows.
build_llhttp_windows_dll() {
  if [[ "${SKIP_WINDOWS_NATIVE:-}" == "1" ]]; then
    echo "WARNING: SKIP_WINDOWS_NATIVE=1, not building llhttp-ext.dll: this war will not boot on Windows"
    return 0
  fi

  local gem_dir
  if ! gem_dir="$(bundle info --path llhttp-ffi 2>/dev/null)"; then
    echo "llhttp-ffi is not in the bundle: no Windows native library to build"
    return 0
  fi

  local cc="${MINGW_CC:-x86_64-w64-mingw32-gcc}"
  if ! command -v "$cc" >/dev/null 2>&1; then
    echo "Unable to build: ${cc} not found, it is needed to build llhttp-ext.dll for Windows."
    echo "Install MinGW-w64 (apt-get install gcc-mingw-w64-x86-64, or brew install mingw-w64),"
    echo "or set SKIP_WINDOWS_NATIVE=1 to build a war that will not boot on Windows."
    exit 1
  fi

  local src_dir="${gem_dir}/ext/llhttp"
  local out_dir="${gem_dir}/ext/x86_64-windows"
  local obj_dir
  obj_dir="$(mktemp -d)"

  local src
  for src in "${src_dir}"/*.c; do
    "$cc" -fexceptions -O2 -fno-omit-frame-pointer -fno-strict-aliasing -I"${src_dir}" \
      -c "${src}" -o "${obj_dir}/$(basename "${src%.c}").o"
  done
  mkdir -p "${out_dir}"
  # -static-libgcc: depend on system DLLs only (KERNEL32, msvcrt), nothing to install on the server
  "$cc" -shared -s -static-libgcc -o "${out_dir}/llhttp-ext.dll" "${obj_dir}"/*.o
  rm -rf "${obj_dir}"
  echo "Built ${out_dir}/llhttp-ext.dll"
  WINDOWS_DLL_BUILT=1
}
build_llhttp_windows_dll

BUNDLE="bundle exec"
RAILS="./bin/rails"

$RAILS assets:clobber log:clear tmp:clear

# We cannot pre-compile assets unfortunately as it breaks Tomcat deployments in sub-directories
# $RAILS assets:precompile

$BUNDLE warble

# For quick testing:
#$BUNDLE warble executable war

if [[ ! -f killbill-admin-ui-standalone.war ]]; then
    printf 'war was not created!\n'
    exit 99
fi

if [[ "${WINDOWS_DLL_BUILT:-}" == "1" ]] && ! jar tf killbill-admin-ui-standalone.war | grep -q '/ext/x86_64-windows/llhttp-ext.dll$'; then
    printf 'llhttp-ext.dll was built but is missing from the war!\n'
    exit 99
fi
