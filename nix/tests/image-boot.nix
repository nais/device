# Boots a GCE image file in QEMU and waits on its serial console until systemd starts the role's
# service. Outside GCE the service can't fetch its settings, and multi-user.target waits for it,
# so this only proves the image boots as far as starting the service.
{
  runCommand,
  qemu_kvm,
  gnutar,
  gzip,
  image,
  role,
}:
runCommand "gce-image-boot-${role}" {
  nativeBuildInputs = [qemu_kvm gnutar gzip];
  requiredSystemFeatures = ["kvm"];
} ''
  tar -xzf ${image}/*.raw.tar.gz
  touch console.log
  qemu-system-x86_64 -enable-kvm -cpu host -m 1024 -snapshot -no-reboot \
    -drive file=disk.raw,format=raw,if=virtio \
    -display none -monitor none -serial file:console.log 2> qemu.log &
  qemu=$!

  result="timed out after 300 seconds"
  for _ in $(seq 300); do
    if grep -q "Starting naisdevice ${role}" console.log; then
      kill $qemu
      touch $out
      exit 0
    fi
    if ! kill -0 $qemu 2>/dev/null; then
      wait $qemu && code=0 || code=$?
      result="QEMU exited with code $code"
      break
    fi
    sleep 1
  done

  kill $qemu 2>/dev/null || true
  echo "image did not start naisdevice ${role}: $result"
  echo "--- QEMU errors:"
  cat qemu.log
  echo "--- last 100 console lines (control characters shown):"
  tr -d '\r' < console.log | tail -n 100 | cat -v
  exit 1
''
