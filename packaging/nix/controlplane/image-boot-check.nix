# Boots a GCE image file in QEMU and waits on its serial console until systemd reaches
# multi-user.target and has tried to start the role's service. Without GCE metadata the
# service itself can't get its settings, so this only proves the image boots.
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
  qemu-system-x86_64 -enable-kvm -cpu host -m 1024 -snapshot -no-reboot \
    -drive file=disk.raw,format=raw,if=virtio \
    -display none -monitor none -serial file:console.log &
  qemu=$!

  for _ in $(seq 300); do
    if grep -q "Reached target.*Multi-User System" console.log && grep -q "naisdevice ${role}" console.log; then
      kill $qemu
      touch $out
      exit 0
    fi
    kill -0 $qemu || break
    sleep 1
  done

  echo "image did not boot to multi-user.target with naisdevice ${role}; console:"
  cat console.log
  exit 1
''
