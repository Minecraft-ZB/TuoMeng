// Must match the Inno Setup OutputBaseFilename in packaging/windows/tuomeng.iss.
export function windowsInstallerName(version) {
  return `TuoMeng-${version}-windows-x64-setup.exe`;
}

export function isWindowsInstaller(entry) {
  if (entry?.installerType !== 'inno-setup' || typeof entry.url !== 'string') return false;
  const filename = entry.url.split(/[?#]/, 1)[0].split('/').at(-1);
  return Boolean(entry.version) && filename === windowsInstallerName(entry.version);
}
