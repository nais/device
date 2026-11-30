# Each naisdevice binary starts and prints its usage.
{
  naisdevice,
  runCommand,
}:
runCommand "naisdevice-help-text" {} ''
  for bin in agent systray helper; do
    ${naisdevice}/bin/naisdevice-$bin --help 2>&1 | grep -q "Usage of ${naisdevice}/bin/naisdevice-$bin:"
  done
  touch $out
''
