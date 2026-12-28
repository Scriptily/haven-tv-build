#!/bin/bash
# Everything the simulated test needs next to the simulator: a certificate only that simulator trusts, three short made-up
# "aerials" and the stand-in Home Assistant. usage: setup.sh <work dir> <simulator id>
set -euo pipefail
W="$1"; SIM="$2"; HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$W/videos" "$W/out"; cd "$W"
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 300 -subj "/CN=Simulated test CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout key.pem -out s.csr -subj "/CN=fake.local" 2>/dev/null
printf "subjectAltName=DNS:fake.local,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n" > ext
openssl x509 -req -in s.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out leaf.pem -days 200 -extfile ext 2>/dev/null
cat leaf.pem ca.pem > cert.pem
xcrun simctl keychain "$SIM" add-root-cert ca.pem
i=0
for V in "harbor:mandelbrot=s=1920x1080:r=30" "mountains:gradients=s=1920x1080:r=30:speed=0.03:seed=6:c0=0x204060:c1=0xd08040" "coast:testsrc2=s=1920x1080:r=30"; do
  ffmpeg -loglevel error -y -f lavfi -i "${V#*:}" -t 14 -pix_fmt yuv420p -c:v libx264 -preset veryfast "videos/${V%%:*}.mov"
done
python3 -m venv venv && ./venv/bin/pip -q install aiohttp pillow
SIM="$SIM" nohup ./venv/bin/python "$HERE/fake_ha.py" cert.pem key.pem videos out > server.log 2>&1 &
for _ in $(seq 1 30); do curl -sk https://127.0.0.1:8123/test/spec > /dev/null && { echo "the stand-in Home Assistant is up"; exit 0; }; sleep 1; done
cat server.log; exit 1
