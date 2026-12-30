import {accessSync, constants, realpathSync, statSync} from "node:fs";
import {homedir} from "node:os";
import * as path from "node:path";

export interface ResolvedCli {
  command: string;
  needsShell: boolean;
  found: boolean;
  searched: string[];
  nonExecutable?: string[];
}

function isFile(filePath: string): boolean {
  try {
    return statSync(filePath).isFile();
  } catch {
    return false;
  }
}

function defaultExists(filePath: string, platform: NodeJS.Platform): boolean {
  if (!isFile(filePath)) return false;
  if (platform !== "win32") {
    try {
      accessSync(filePath, constants.X_OK);
    } catch {
      return false;
    }
  }
  return true;
}

export function resolveSymlinkTarget(filePath: string): string | undefined {
  try {
    const real = realpathSync(filePath);
    return real !== filePath ? real : undefined;
  } catch {
    return undefined;
  }
}

function getEnv(env: NodeJS.ProcessEnv, name: string, platform: NodeJS.Platform): string | undefined {
  if (env[name] !== undefined) return env[name];
  if (platform === "win32") {
    const target = name.toLowerCase();
    for (const key of Object.keys(env)) {
      if (key.toLowerCase() === target) return env[key];
    }
  }
  return undefined;
}

function getHomeDir(env: NodeJS.ProcessEnv, platform: NodeJS.Platform): string | undefined {
  if (platform === "win32") {
    const profile = getEnv(env, "USERPROFILE", platform);
    if (profile) return profile;
    const drive = getEnv(env, "HOMEDRIVE", platform);
    const homePath = getEnv(env, "HOMEPATH", platform);
    if (drive && homePath) return `${drive}${homePath}`;
    const home = getEnv(env, "HOME", platform);
    if (home) return home;
  } else {
    const home = getEnv(env, "HOME", platform);
    if (home) return home;
  }
  return env === process.env ? homedir() : undefined;
}

function expandPath(
  raw: string,
  env: NodeJS.ProcessEnv,
  platform: NodeJS.Platform,
  pathMod: typeof path.posix | typeof path.win32
): string {
  let expanded = platform === "win32"
    ? raw.replace(/%([^%]+)%/g, (match, name: string) => getEnv(env, name, platform) ?? match)
    : raw;
  expanded = expanded.replace(
    /\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/g,
    (match, braced: string | undefined, bare: string | undefined) => getEnv(env, braced ?? bare ?? "", platform) ?? match
  );
  if (expanded === "~" || expanded.startsWith("~/") || (platform === "win32" && expanded.startsWith("~\\"))) {
    const home = getHomeDir(env, platform);
    if (home) {
      expanded = expanded === "~" ? home : pathMod.join(home, expanded.slice(2));
    }
  }
  return expanded;
}

function getWindowsExtensions(env: NodeJS.ProcessEnv): string[] {
  const preferred = [".exe", ".cmd", ".bat"];
  const raw = getEnv(env, "PATHEXT", "win32");
  if (!raw) return preferred;
  const parsed = raw
    .split(";")
    .map(ext => ext.trim().toLowerCase())
    .filter(ext => ext.startsWith("."));
  const ordered: string[] = [];
  for (const ext of preferred) {
    if (parsed.includes(ext)) ordered.push(ext);
  }
  for (const ext of parsed) {
    if (!ordered.includes(ext)) ordered.push(ext);
  }
  for (const ext of preferred) {
    if (!ordered.includes(ext)) ordered.push(ext);
  }
  return ordered;
}

function isBatchScript(command: string, platform: NodeJS.Platform): boolean {
  return platform === "win32" && /\.(cmd|bat)$/i.test(command);
}

export function resolveCli(
  configuredPath: string,
  workspaceFolders: readonly string[] = [],
  env: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform = process.platform,
  exists?: (p: string) => boolean
): ResolvedCli {
  const pathMod = platform === "win32" ? path.win32 : path.posix;
  const usingDefaultExists = exists === undefined;
  const checkExists = exists ?? ((p: string) => defaultExists(p, platform));
  const trimmed = configuredPath.trim();
  const effective = trimmed || "haxeon";
  const expanded = expandPath(effective, env, platform, pathMod);
  const winExts = platform === "win32" ? getWindowsExtensions(env) : [];

  const searched: string[] = [];
  const nonExecutable: string[] = [];
  const seen = new Set<string>();

  const tryCandidate = (candidate: string): ResolvedCli | undefined => {
    const key = platform === "win32" ? candidate.toLowerCase() : candidate;
    if (seen.has(key)) return undefined;
    seen.add(key);
    searched.push(candidate);
    if (checkExists(candidate)) {
      return {
        command: candidate,
        needsShell: isBatchScript(candidate, platform),
        found: true,
        searched
      };
    }
    if (usingDefaultExists && platform !== "win32" && isFile(candidate)) {
      nonExecutable.push(candidate);
    }
    return undefined;
  };

  const tryWithExtensions = (basePath: string, exactFirst: boolean): ResolvedCli | undefined => {
    if (platform !== "win32") return tryCandidate(basePath);
    if (pathMod.extname(basePath)) return tryCandidate(basePath);
    if (exactFirst) {
      const exact = tryCandidate(basePath);
      if (exact) return exact;
    }
    for (const ext of winExts) {
      const hit = tryCandidate(`${basePath}${ext}`);
      if (hit) return hit;
    }
    if (!exactFirst) {
      const exact = tryCandidate(basePath);
      if (exact) return exact;
    }
    return undefined;
  };

  const hasSeparator = expanded.includes("/") || expanded.includes("\\");
  if (hasSeparator) {
    if (pathMod.isAbsolute(expanded)) {
      const hit = tryWithExtensions(pathMod.normalize(expanded), true);
      if (hit) return hit;
    } else if (workspaceFolders.length > 0) {
      for (const folder of workspaceFolders) {
        const hit = tryWithExtensions(pathMod.resolve(folder, expanded), true);
        if (hit) return hit;
      }
    } else {
      const hit = tryWithExtensions(pathMod.normalize(expanded), true);
      if (hit) return hit;
    }
    return {
      command: configuredPath,
      needsShell: isBatchScript(configuredPath, platform),
      found: false,
      searched,
      ...(nonExecutable.length > 0 ? {nonExecutable} : {})
    };
  }

  // 1. Search PATH (case-insensitive on Windows).
  const pathValue = getEnv(env, "PATH", platform);
  if (pathValue) {
    const delimiter = platform === "win32" ? ";" : ":";
    for (const rawDir of pathValue.split(delimiter)) {
      let dir = rawDir.trim();
      if (platform === "win32" && dir.length >= 2 && dir.startsWith("\"") && dir.endsWith("\"")) {
        dir = dir.slice(1, -1);
      }
      if (!dir) continue;
      dir = expandPath(dir, env, platform, pathMod);
      const hit = tryWithExtensions(pathMod.join(dir, expanded), false);
      if (hit) return hit;
    }
  }

  // 2. Fall back to standard Haxeon install locations for the default binary name.
  const lowerName = expanded.toLowerCase();
  const isDefaultName = lowerName === "haxeon"
    || (platform === "win32" && (lowerName === "haxeon.exe" || lowerName === "haxeon.cmd" || lowerName === "haxeon.bat"));
  if (isDefaultName) {
    const home = getHomeDir(env, platform);
    const fallbacks: string[] = [];
    if (platform === "win32") {
      const localAppData = getEnv(env, "LOCALAPPDATA", platform);
      if (localAppData) fallbacks.push(pathMod.join(localAppData, "haxeon", "bin", "haxeon.exe"));
      if (home) {
        fallbacks.push(pathMod.join(home, ".haxeon", "bin", "haxeon.exe"));
        fallbacks.push(pathMod.join(home, ".local", "bin", "haxeon.exe"));
      }
      for (const folder of workspaceFolders) {
        fallbacks.push(pathMod.join(folder, "out", "sdk", "bin", "haxeon.exe"));
        fallbacks.push(pathMod.join(folder, "scripts", "haxeon.cmd"));
      }
    } else {
      if (home) {
        fallbacks.push(pathMod.join(home, ".local", "bin", "haxeon"));
        fallbacks.push(pathMod.join(home, ".haxeon", "bin", "haxeon"));
      }
      fallbacks.push("/usr/local/bin/haxeon");
      fallbacks.push("/opt/homebrew/bin/haxeon");
      for (const folder of workspaceFolders) {
        fallbacks.push(pathMod.join(folder, "out", "sdk", "bin", "haxeon"));
        fallbacks.push(pathMod.join(folder, "scripts", "haxeon"));
      }
    }
    for (const candidate of fallbacks) {
      const hit = tryCandidate(candidate);
      if (hit) return hit;
    }
  }

  return {
    command: configuredPath,
    needsShell: isBatchScript(configuredPath, platform),
    found: false,
    searched,
    ...(nonExecutable.length > 0 ? {nonExecutable} : {})
  };
}
