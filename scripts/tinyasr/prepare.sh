#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "${1:?Pass a temporary workspace with the pinned tinyasr repository in src}"
test "$(git -C src rev-parse HEAD)" = c2e03f26442ab2e4b9e14c3919a85eede2f86d84
cp "$here/main.m" src/include/tinyasr.h .
gzip -dc src/models/en-es-it-pt.tzf.gz >english.tzf
gzip -dc src/models/silero_vad.onnx.gz >silero.onnx
i=0
while IFS= read -r phrase; do
    i=$((i+1))
    say -v Samantha -o "$i.aiff" "$phrase"
    afconvert -f WAVE -d LEF32@16000 -c 1 "$i.aiff" "$i.wav"
    python3 - "$i" <<'PY'
from pathlib import Path
import sys
data = Path(sys.argv[1]+'.wav').read_bytes()
pos = 12
while pos + 8 <= len(data):
    n = int.from_bytes(data[pos+4:pos+8], 'little')
    if data[pos:pos+4] == b'data':
        assert n > 0 and n % 4 == 0 and pos+8+n <= len(data)
        Path(sys.argv[1]+'.pcm').write_bytes(data[pos+8:pos+8+n])
        break
    pos += 8+n+(n%2)
else:
    raise ValueError('No PCM')
PY
done <<'NOTES'
Remind me to call Dad tomorrow morning.
What if my Raspberry Pi could show which agents are waiting for me?
Upload build five to TestFlight and check the widget.
Pick up the film rolls on Friday.
NOTES
ruby "$here/project.rb"
