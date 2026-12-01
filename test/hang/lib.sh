pw=omarchy
fw=/usr/share/edk2/x64/OVMF_CODE.4m.fd
vm_up() { # dir disk vars port [extra qemu args]
  local d=$1 disk=$2 vars=$3 port=$4; shift 4
  : >"$d/serial.log"
  qemu-system-x86_64 -cpu host -enable-kvm -machine q35,accel=kvm -smp 4 -m 8G \
    -drive "if=pflash,format=raw,readonly=on,file=$fw" -drive "if=pflash,format=raw,file=$vars" \
    -drive "file=$disk,format=qcow2,if=none,id=d0" -device virtio-blk-pci,drive=d0 \
    -device virtio-vga -device virtio-rng-pci -display none -usb -device usb-kbd -serial "file:$d/serial.log" \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0 \
    -qmp "unix:$d/qmp.sock,server,nowait" -pidfile "$d/qemu.pid" -daemonize "$@"
}
sshc() { ssh -i "$KEY" -p "$PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3 omarchy@127.0.0.1 "$@"; }
guest() { sshc "bash -lc $(printf %q "$1")" </dev/null; }
qmp() { python3 - "$VM/qmp.sock" "$@" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(20); s.connect(sys.argv[1]); f = s.makefile("rw"); f.readline()
def run(c):
    f.write(json.dumps(c) + "\n"); f.flush()
    while "return" not in (r := json.loads(f.readline())):
        if "error" in r: sys.exit(r["error"]["desc"])
run({"execute": "qmp_capabilities"})
if sys.argv[2] == "shot": run({"execute": "screendump", "arguments": {"filename": sys.argv[3], "format": "png"}})
else:
    for k in sys.argv[3:]: run({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": k}]}})
PY
}
type_pw() { qmp key o m a r c h y ret; }
wait_ssh() { local s=$SECONDS n=15
  until sshc true </dev/null 2>/dev/null; do
    kill -0 "$(cat "$VM/qemu.pid")" 2>/dev/null || return 2
    (( SECONDS - s < $1 )) || return 1
    if [[ ${2:-} == unlock ]] && (( SECONDS - s >= n )); then type_pw || true; (( n += 15 )); fi
    sleep 1
  done; }
