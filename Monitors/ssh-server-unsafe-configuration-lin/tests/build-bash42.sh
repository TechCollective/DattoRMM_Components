#!/bin/bash
# Build GNU bash 4.2 from the GNU release (sha256 checked) into /opt/tc-bash42,
# the oldest bash the monitor must run under. Same build as the Docker monitors' tests.
set -e
d=$(mktemp -d); cd "$d"
for u in https://ftp.gnu.org/gnu/bash/bash-4.2.tar.gz https://ftpmirror.gnu.org/bash/bash-4.2.tar.gz; do
  curl -fsSL --retry 3 -o bash-4.2.tar.gz "$u" && break
done
echo 'a27a1179ec9c0830c65c6aa5d7dab60f7ce1a2a608618570f96bfa72e95ab3d8  bash-4.2.tar.gz' | sha256sum -c -
tar xzf bash-4.2.tar.gz
cd bash-4.2
# 2011 C: -std=gnu89 goes in CC so it also reaches the build-time tools (CC_FOR_BUILD), which a
# newer gcc defaulting to C23 otherwise refuses; the old-style warnings stay warnings.
W='-O1 -fpermissive -Wno-implicit-function-declaration -Wno-implicit-int -Wno-int-conversion -Wno-incompatible-pointer-types -Wno-return-mismatch'
gcc --version | head -n 1
CC='gcc -std=gnu89' CFLAGS="$W" CFLAGS_FOR_BUILD="$W" ./configure --without-bash-malloc --disable-nls >configure.log 2>&1 || { tail -n 30 configure.log; exit 1; }
make -j"$(nproc)" >make.log 2>&1 || { grep -m 20 'error:' make.log; tail -n 30 make.log; exit 1; }
install -D -m 755 bash /opt/tc-bash42/bin/bash
/opt/tc-bash42/bin/bash -c 'echo "built bash $BASH_VERSION"'
/opt/tc-bash42/bin/bash -c 'set -u; a=(); echo "${a[@]}"' 2>&1 || true
