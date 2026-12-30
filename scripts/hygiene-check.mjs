#!/usr/bin/env node
/**
 * TuoMeng Open-Source Hygiene Scanner (Shift Left)
 *
 * Zero external dependencies (Node.js 24+ native ESM).
 * Modes:
 *   --staged                 Scan staged Git files (git diff --cached)
 *   --all                    Scan tracked + non-ignored workspace files
 *   --dir <path>             Scan a target directory (build artifacts, logs, staging)
 *
 * Optional flags:
 *   --root <path>            Override repository root
 *   --private-deny <path>    Override local private-deny.regex file path
 *   --json                   Emit machine-readable JSON report
 *   --quiet                  Suppress informational output when clean
 */

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_REPO_ROOT = path.resolve(SCRIPT_DIR, '..');

const BINARY_EXTENSIONS = new Set([
  '.png', '.jpg', '.jpeg', '.gif', '.webp', '.ico', '.icns', '.bmp', '.svgz',
  '.pdf', '.zip', '.tar', '.gz', '.tgz', '.7z', '.rar', '.xz', '.bz2',
  '.exe', '.dll', '.so', '.dylib', '.lib', '.a', '.o', '.obj', '.pdb', '.msi',
  '.apk', '.aab', '.ipa', '.jar', '.class', '.dex', '.node',
  '.woff', '.woff2', '.ttf', '.otf', '.eot',
  '.mp3', '.wav', '.ogg', '.flac', '.aac', '.m4a', '.mp4', '.mov', '.webm',
  '.sqlite', '.sqlite3', '.db',
  '.jks', '.keystore', '.p12', '.pfx', '.bin', '.dat',
]);

const IPV4_SKIP_BASENAMES = new Set([
  'package-lock.json',
  'pubspec.lock',
  'yarn.lock',
  'pnpm-lock.yaml',
  'Podfile.lock',
]);

const DEFAULT_WALK_SKIP_DIRS = new Set([
  '.git',
  'node_modules',
  '.dart_tool',
  '.pub-cache',
  'build',
  'dist',
  'out',
  'target',
  'coverage',
  'updates-staging',
  'updates-data',
  'deploy/local',
  'secrets',
  'caddy_data',
  'caddy_config',
]);

const FORBIDDEN_DIR_SEGMENTS = [
  /(?:^|\/)deploy\/local(?:\/|$)/i,
  /(?:^|\/)secrets(?:\/|$)/i,
  /(?:^|\/)updates-staging(?:\/|$)/i,
  /(?:^|\/)updates-data(?:\/|$)/i,
  /(?:^|\/)caddy_data(?:\/|$)/i,
  /(?:^|\/)caddy_config(?:\/|$)/i,
];

const FORBIDDEN_EXTENSIONS = new Set([
  '.jks',
  '.keystore',
  '.p12',
  '.pfx',
  '.pem',
  '.key',
  '.crt',
  '.mobileprovision',
  '.tfvars',
]);

const FORBIDDEN_SUFFIXES = [
  '.ed25519.key',
  '.priv.json',
];

const FORBIDDEN_EXACT_BASENAMES = new Set([
  'key.properties',
  'local.properties',
  'private-deny.regex',
  'compose.override.yml',
  'compose.override.yaml',
]);

const ALLOWED_ENV_BASENAMES = new Set([
  '.env.example',
  '.env.template',
  '.env.sample',
]);

// Content rules
const WINDOWS_ABS_PATH_RE = /(?<![A-Za-z0-9_])[A-Za-z]:(?:\\|\/)[A-Za-z0-9._\-\u4e00-\u9fff]/g;
const MAC_USER_PATH_RE = /(?<![A-Za-z0-9._-])\/Users\/[A-Za-z0-9._-]+/g;
const LINUX_HOME_PATH_RE = /(?<![A-Za-z0-9._-])\/home\/[A-Za-z0-9._-]+/g;
const WSL_MNT_PATH_RE = /(?<![A-Za-z0-9._-])\/mnt\/[a-z]\/[A-Za-z0-9._-]+/g;

const PRIVATE_KEY_HEADER_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----/g;

const KNOWN_TOKEN_RULES = [
  { name: 'github-token', re: /\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36}\b/g },
  { name: 'github-pat', re: /\bgithub_pat_[A-Za-z0-9_]{22,}\b/g },
  { name: 'aws-access-key', re: /\bAKIA[0-9A-Z]{16}\b/g },
  { name: 'slack-token', re: /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/g },
  { name: 'google-api-key', re: /\bAIza[0-9A-Za-z_-]{35}\b/g },
  { name: 'prefixed-secret-key', re: /\bsk-(?:proj-|live-)?[A-Za-z0-9_-]{24,}\b/g },
  { name: 'stripe-live-key', re: /\bsk_live_[A-Za-z0-9]{16,}\b/g },
  { name: 'jwt-token', re: /\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/g },
];

const SECRET_ASSIGNMENT_RE =
  /(?<!\$\{)\b(LIVEKIT_API_SECRET|JWT_SIGNING_KEY|SESSION_SIGNING_SECRET|SESSION_SECRET|ROOM_CREATE_SECRET|UPDATE_SIGNING_PRIVATE_KEY|ANDROID_KEYSTORE_BASE64|KEYSTORE_PASSWORD|KEY_PASSWORD|APPLE_CERTIFICATE_P12_BASE64|PRIVATE_KEY|API_SECRET|SECRET_KEY|CLIENT_SECRET|AUTH_TOKEN|ACCESS_TOKEN)\b\s*[:=]\s*(["']?)([^"'\s#,;`\])]+)\2/gi;

const PLACEHOLDER_VALUE_RE =
  /^(?:replace|change[_-]?me|your[_-]|example|placeholder|dummy|sample|test[_-]?only|dev[_-]?only|local[_-]?dev|devsecret|dev[_-]?secret|devkey|not[_-]?a[_-]?secret|fake|mock|todo|xxx|000|none|empty|unset|null|undefined|true|false)/i;

const EXPLICIT_DEV_PHRASE_RE =
  /(?:local[-_]dev|do[-_]not[-_]use|replace[-_]with|change[-_]me|example[-_]only|not[-_]for[-_]prod|dev[-_]default)/i;

const IPV4_RE =
  /(?<![0-9.])((?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![0-9.])/g;

const VERSION_CONTEXT_RE =
  /\b(?:FileVersion|ProductVersion|AssemblyVersion|AppVersion|versionName|CFBundleShortVersionString|xmlns|schemas\.|oid|OID)\b/;

const NETWORK_CONTEXT_RE =
  /(?::\/\/|\b(?:ip|host|server|endpoint|node_ip|public_ip|ssh|addr|address|dns|record)\b|:[0-9]{2,5}\b)/i;

export function normalizeRelPath(filePath) {
  return filePath.replace(/\\/g, '/').replace(/^\.\//, '');
}

/**
 * Returns true if the IPv4 literal is a routable public IPv4 address
 * (i.e. NOT private RFC 1918, NOT loopback, NOT link-local, NOT CGNAT,
 * NOT RFC 5737 documentation ranges, NOT multicast/reserved).
 */
export function isPublicIPv4(ip) {
  const parts = ip.split('.').map(Number);
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) {
    return false;
  }
  const [a, b, c] = parts;
  if (a === 0) return false; // 0.0.0.0/8 unspecified / software version
  if (a === 10) return false; // 10.0.0.0/8 RFC 1918
  if (a === 100 && b >= 64 && b <= 127) return false; // 100.64.0.0/10 CGNAT
  if (a === 127) return false; // 127.0.0.0/8 loopback
  if (a === 169 && b === 254) return false; // 169.254.0.0/16 link-local
  if (a === 172 && b >= 16 && b <= 31) return false; // 172.16.0.0/12 RFC 1918
  if (a === 192 && b === 0 && c === 0) return false; // 192.0.0.0/24 IETF protocol
  if (a === 192 && b === 0 && c === 2) return false; // 192.0.2.0/24 RFC 5737 TEST-NET-1
  if (a === 192 && b === 168) return false; // 192.168.0.0/16 RFC 1918
  if (a === 198 && (b === 18 || b === 19)) return false; // 198.18.0.0/15 benchmark
  if (a === 198 && b === 51 && c === 100) return false; // 198.51.100.0/24 RFC 5737 TEST-NET-2
  if (a === 203 && b === 0 && c === 113) return false; // 203.0.113.0/24 RFC 5737 TEST-NET-3
  if (a >= 224) return false; // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved & broadcast
  return true;
}

/**
 * Checks whether a relative file path represents a forbidden sensitive/local file.
 * Returns an array of violation objects (empty if allowed).
 */
export function checkForbiddenPath(rawRelPath) {
  const relPath = normalizeRelPath(rawRelPath);
  const base = path.posix.basename(relPath);
  const lowerBase = base.toLowerCase();
  const ext = path.posix.extname(lowerBase);
  const findings = [];

  for (const re of FORBIDDEN_DIR_SEGMENTS) {
    if (re.test(relPath)) {
      findings.push({
        rule: 'forbidden-path',
        file: relPath,
        line: 0,
        message: 'Forbidden private/staging directory path must never enter repository or release artifacts',
      });
      return findings;
    }
  }

  if ((lowerBase === '.env' || lowerBase.startsWith('.env.')) && !ALLOWED_ENV_BASENAMES.has(lowerBase)) {
    findings.push({
      rule: 'forbidden-path',
      file: relPath,
      line: 0,
      message: `Forbidden environment file "${base}" (only .env.example/.env.template/.env.sample allowed)`,
    });
    return findings;
  }

  if (FORBIDDEN_EXACT_BASENAMES.has(lowerBase)) {
    findings.push({
      rule: 'forbidden-path',
      file: relPath,
      line: 0,
      message: `Forbidden local/signing file "${base}"`,
    });
    return findings;
  }

  if (/^id_(?:rsa|ed25519|ecdsa|dsa)(?:\..+)?$/i.test(base)) {
    findings.push({
      rule: 'forbidden-path',
      file: relPath,
      line: 0,
      message: `Forbidden SSH key file "${base}"`,
    });
    return findings;
  }

  for (const suffix of FORBIDDEN_SUFFIXES) {
    if (lowerBase.endsWith(suffix)) {
      findings.push({
        rule: 'forbidden-path',
        file: relPath,
        line: 0,
        message: `Forbidden signing key file "${base}"`,
      });
      return findings;
    }
  }

  if (FORBIDDEN_EXTENSIONS.has(ext)) {
    findings.push({
      rule: 'forbidden-path',
      file: relPath,
      line: 0,
      message: `Forbidden certificate/keystore/key extension "${ext}"`,
    });
    return findings;
  }

  if (/\.local(?:\.[^/]+)?$/i.test(base) || /\.override\.ya?ml$/i.test(base)) {
    findings.push({
      rule: 'forbidden-path',
      file: relPath,
      line: 0,
      message: `Forbidden local override file "${base}"`,
    });
  }

  return findings;
}

/**
 * Loads local untracked private-deny regex rules (one pattern per line; # starts a comment).
 * Patterns are never echoed back in findings so private terms never leak into logs.
 */
export function loadPrivateDenyPatterns(filePath) {
  if (!filePath || !fs.existsSync(filePath)) {
    return { loaded: false, patterns: [], errors: [] };
  }
  const raw = fs.readFileSync(filePath, 'utf8');
  const patterns = [];
  const errors = [];
  const lines = raw.split(/\r?\n/);

  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i].trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    try {
      let regex;
      if (trimmed.startsWith('/') && trimmed.lastIndexOf('/') > 0) {
        const lastSlash = trimmed.lastIndexOf('/');
        const body = trimmed.slice(1, lastSlash);
        const flags = trimmed.slice(lastSlash + 1) || 'i';
        regex = new RegExp(body, flags.replace(/g/g, ''));
      } else {
        regex = new RegExp(trimmed, 'i');
      }
      patterns.push({ index: patterns.length + 1, line: i + 1, regex });
    } catch (err) {
      errors.push({ line: i + 1, message: err.message });
    }
  }
  return { loaded: true, patterns, errors };
}

function shannonEntropy(str) {
  const counts = new Map();
  for (const ch of str) {
    counts.set(ch, (counts.get(ch) || 0) + 1);
  }
  let entropy = 0;
  for (const count of counts.values()) {
    const p = count / str.length;
    entropy -= p * Math.log2(p);
  }
  return entropy;
}

function isLikelySecretValue(value, wasQuoted = false) {
  if (!value || value.length < 16) return false;
  if (value.includes('${') || value.includes('{{') || value.includes('<') || value.includes('>')) {
    return false;
  }
  // Ignore shell / Docker Compose parameter expansion tokens like ?VAR or :-default
  if (/^[?:+-][A-Za-z0-9_.-]+/.test(value)) return false;
  if (PLACEHOLDER_VALUE_RE.test(value)) return false;
  if (/^(.)\1+$/.test(value)) return false; // repeated single char like aaaaaaaaaaaaaaaa
  // Purely a path or URL without credentials
  if (/^https?:\/\/[^:@]+$/i.test(value)) return false;
  if (/^[./]/.test(value)) return false;

  // Unquoted code identifiers / expressions (e.g. DEV_LIVEKIT_API_SECRET, process.env.FOO, camelCaseVar)
  if (!wasQuoted) {
    if (/^[A-Z][A-Z0-9]*_[A-Z0-9_]+$/.test(value)) return false;
    if (/^[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)+(?:\(\))?$/.test(value)) return false;
    if (/^[A-Za-z_$][A-Za-z_$]*$/.test(value)) return false;
  }

  // Explicitly labeled English kebab/snake dev placeholders without digits (e.g. "tuomeng-local-dev-...-do-not-use-in-prod")
  if (!/[0-9]/.test(value) && /^[a-z]+(?:[-_][a-z]+)+$/.test(value) && EXPLICIT_DEV_PHRASE_RE.test(value)) {
    return false;
  }

  // Pure hex >= 32 chars (e.g. openssl rand -hex 16/32)
  if (/^[0-9a-f]{32,}$/i.test(value) && shannonEntropy(value) >= 2.8) return true;

  const hasLower = /[a-z]/.test(value);
  const hasUpper = /[A-Z]/.test(value);
  const hasDigit = /[0-9]/.test(value);
  const hasSymbol = /[^A-Za-z0-9]/.test(value);
  const classes = (hasLower ? 1 : 0) + (hasUpper ? 1 : 0) + (hasDigit ? 1 : 0) + (hasSymbol ? 1 : 0);

  // Require digit or >= 3 classes (mixed case + symbol/digit) with real entropy
  if ((hasDigit && (hasLower || hasUpper)) || classes >= 3) {
    return shannonEntropy(value) >= 3.2;
  }
  return false;
}

function redactSnippet(str) {
  if (str.length <= 10) return '[REDACTED]';
  return `${str.slice(0, 4)}...[REDACTED:${str.length}]`;
}

/**
 * Scans a single text file's content line-by-line for open-source hygiene violations.
 */
export function scanTextContent(rawRelPath, content, options = {}) {
  const relPath = normalizeRelPath(rawRelPath);
  const base = path.posix.basename(relPath);
  const privateDenyPatterns = options.privateDenyPatterns || [];
  const findings = [];

  // Check path against private-deny rules (never leak pattern/value)
  for (const entry of privateDenyPatterns) {
    if (entry.regex.test(relPath)) {
      findings.push({
        rule: 'private-deny',
        file: relPath,
        line: 0,
        message: `File path matched local private-deny rule #${entry.index} (details redacted)`,
      });
    }
  }

  const lines = content.split(/\r?\n/);

  for (let i = 0; i < lines.length; i += 1) {
    const lineNo = i + 1;
    const line = lines[i];
    if (!line) continue;

    // 1. Local private-deny patterns (redacted output)
    for (const entry of privateDenyPatterns) {
      if (entry.regex.test(line)) {
        findings.push({
          rule: 'private-deny',
          file: relPath,
          line: lineNo,
          message: `Matched local private-deny rule #${entry.index} (details redacted)`,
        });
      }
    }

    // 2. Private key headers
    PRIVATE_KEY_HEADER_RE.lastIndex = 0;
    if (PRIVATE_KEY_HEADER_RE.test(line)) {
      findings.push({
        rule: 'private-key-header',
        file: relPath,
        line: lineNo,
        message: 'Private key block header detected',
      });
    }

    // 3. Personal local absolute paths
    for (const { re, label } of [
      { re: WINDOWS_ABS_PATH_RE, label: 'Windows drive absolute path' },
      { re: MAC_USER_PATH_RE, label: 'macOS /Users absolute path' },
      { re: LINUX_HOME_PATH_RE, label: 'Linux /home absolute path' },
      { re: WSL_MNT_PATH_RE, label: 'WSL /mnt/<drive> absolute path' },
    ]) {
      re.lastIndex = 0;
      const m = re.exec(line);
      if (m) {
        findings.push({
          rule: 'local-abs-path',
          file: relPath,
          line: lineNo,
          message: `${label} detected (${redactSnippet(m[0])})`,
        });
      }
    }

    // 4. Known token formats
    for (const tokenRule of KNOWN_TOKEN_RULES) {
      tokenRule.re.lastIndex = 0;
      const m = tokenRule.re.exec(line);
      if (m) {
        findings.push({
          rule: 'suspected-secret',
          file: relPath,
          line: lineNo,
          message: `Suspected ${tokenRule.name} detected (${redactSnippet(m[0])})`,
        });
      }
    }

    // 5. High-entropy secret assignments
    SECRET_ASSIGNMENT_RE.lastIndex = 0;
    let assignMatch;
    while ((assignMatch = SECRET_ASSIGNMENT_RE.exec(line)) !== null) {
      const keyName = assignMatch[1];
      const wasQuoted = Boolean(assignMatch[2]);
      const rawVal = assignMatch[3];
      if (isLikelySecretValue(rawVal, wasQuoted)) {
        findings.push({
          rule: 'suspected-secret',
          file: relPath,
          line: lineNo,
          message: `Suspected real secret assigned to ${keyName} (${redactSnippet(rawVal)})`,
        });
      }
    }

    // 6. Public IPv4 literals (non-RFC5737, non-private)
    if (!IPV4_SKIP_BASENAMES.has(base)) {
      IPV4_RE.lastIndex = 0;
      let ipMatch;
      while ((ipMatch = IPV4_RE.exec(line)) !== null) {
        const ip = ipMatch[0];
        if (!isPublicIPv4(ip)) continue;

        const prevChar = ipMatch.index > 0 ? line[ipMatch.index - 1] : '';
        if (prevChar === 'v' || prevChar === 'V' || prevChar === '@') continue;
        if (VERSION_CONTEXT_RE.test(line) && !NETWORK_CONTEXT_RE.test(line)) continue;

        findings.push({
          rule: 'public-ipv4',
          file: relPath,
          line: lineNo,
          message: `Non-RFC5737 public IPv4 literal detected (${ip}); use RFC 5737 (e.g. 203.0.113.10) or example.com in open-source files`,
        });
      }
    }
  }

  return findings;
}

function isBinaryBuffer(filePath, buf) {
  const ext = path.extname(filePath).toLowerCase();
  if (BINARY_EXTENSIONS.has(ext)) return true;
  const checkLen = Math.min(buf.length, 8192);
  for (let i = 0; i < checkLen; i += 1) {
    if (buf[i] === 0) return true;
  }
  return false;
}

function tryExecGit(args, cwd) {
  try {
    return execFileSync('git', args, {
      cwd,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      maxBuffer: 32 * 1024 * 1024,
    });
  } catch {
    return null;
  }
}

function walkDirectory(rootDir, { skipDefaultDirs = false } = {}) {
  const results = [];
  function visit(currentDir) {
    const entries = fs.readdirSync(currentDir, { withFileTypes: true });
    for (const entry of entries) {
      const fullPath = path.join(currentDir, entry.name);
      const relPath = normalizeRelPath(path.relative(rootDir, fullPath));
      if (entry.isDirectory()) {
        if (entry.name === '.git') continue;
        if (
          skipDefaultDirs &&
          (DEFAULT_WALK_SKIP_DIRS.has(entry.name) || DEFAULT_WALK_SKIP_DIRS.has(relPath))
        ) {
          continue;
        }
        visit(fullPath);
      } else if (entry.isFile()) {
        results.push(relPath);
      }
    }
  }
  visit(rootDir);
  return results;
}

function collectFiles({ mode, rootDir, targetDir }) {
  if (mode === 'dir') {
    const absTarget = path.resolve(targetDir);
    if (!fs.existsSync(absTarget) || !fs.statSync(absTarget).isDirectory()) {
      throw new Error(`Target directory does not exist: ${absTarget}`);
    }
    return {
      baseDir: absTarget,
      source: 'dir',
      files: walkDirectory(absTarget, { skipDefaultDirs: false }),
    };
  }

  const absRoot = path.resolve(rootDir);
  const inGit = tryExecGit(['rev-parse', '--is-inside-work-tree'], absRoot)?.trim() === 'true';

  if (mode === 'staged') {
    if (!inGit) {
      throw new Error('--staged requires a Git working tree');
    }
    const raw = tryExecGit(['diff', '--cached', '--name-only', '--diff-filter=ACMR', '-z'], absRoot) || '';
    const files = raw.split('\0').filter(Boolean).map(normalizeRelPath);
    return { baseDir: absRoot, source: 'git-staged', files };
  }

  // mode === 'all'
  if (inGit) {
    const trackedRaw = tryExecGit(['ls-files', '-z'], absRoot) || '';
    const untrackedRaw = tryExecGit(['ls-files', '--others', '--exclude-standard', '-z'], absRoot) || '';
    const fileSet = new Set();
    for (const f of trackedRaw.split('\0')) {
      if (f) fileSet.add(normalizeRelPath(f));
    }
    for (const f of untrackedRaw.split('\0')) {
      if (f) fileSet.add(normalizeRelPath(f));
    }
    const files = Array.from(fileSet).filter((rel) => fs.existsSync(path.join(absRoot, rel)));
    return { baseDir: absRoot, source: 'git-all', files };
  }

  return {
    baseDir: absRoot,
    source: 'fs-walk',
    files: walkDirectory(absRoot, { skipDefaultDirs: true }),
  };
}

/**
 * Executes a full hygiene scan and returns a structured result object.
 */
export function runHygieneCheck(options = {}) {
  const mode = options.mode || 'all';
  const rootDir = path.resolve(options.rootDir || DEFAULT_REPO_ROOT);
  const targetDir = options.targetDir ? path.resolve(options.targetDir) : null;
  const privateDenyPath =
    options.privateDenyPath !== undefined
      ? options.privateDenyPath
      : path.join(rootDir, '.git', 'info', 'private-deny.regex');

  const privateDeny = loadPrivateDenyPatterns(privateDenyPath);
  const collected = options.explicitFiles
    ? { baseDir: targetDir || rootDir, source: 'explicit', files: options.explicitFiles.map(normalizeRelPath) }
    : collectFiles({ mode, rootDir, targetDir });

  const findings = [];
  let scannedTextFiles = 0;
  let skippedBinaryFiles = 0;

  for (const err of privateDeny.errors) {
    findings.push({
      rule: 'private-deny-syntax',
      file: '.git/info/private-deny.regex',
      line: err.line,
      message: `Invalid regex syntax in private-deny.regex: ${err.message}`,
    });
  }

  for (const relPath of collected.files) {
    const absPath = path.join(collected.baseDir, relPath);
    if (!fs.existsSync(absPath)) continue;
    const stat = fs.statSync(absPath);
    if (!stat.isFile()) continue;

    // 1. Check forbidden paths on ALL files (text & binary)
    const pathFindings = checkForbiddenPath(relPath);
    findings.push(...pathFindings);

    // 2. Check private-deny on filename even if binary
    const buf = fs.readFileSync(absPath);
    if (isBinaryBuffer(absPath, buf)) {
      skippedBinaryFiles += 1;
      for (const entry of privateDeny.patterns) {
        if (entry.regex.test(relPath)) {
          findings.push({
            rule: 'private-deny',
            file: relPath,
            line: 0,
            message: `Binary file path matched local private-deny rule #${entry.index} (details redacted)`,
          });
        }
      }
      continue;
    }

    scannedTextFiles += 1;
    const text = buf.toString('utf8');
    const contentFindings = scanTextContent(relPath, text, {
      privateDenyPatterns: privateDeny.patterns,
    });
    findings.push(...contentFindings);
  }

  return {
    ok: findings.length === 0,
    mode,
    source: collected.source,
    totalFiles: collected.files.length,
    scannedTextFiles,
    skippedBinaryFiles,
    privateDenyLoaded: privateDeny.loaded,
    privateDenyRuleCount: privateDeny.patterns.length,
    findings,
  };
}

function parseCliArgs(argv) {
  let mode = null;
  let targetDir = null;
  let rootDir = DEFAULT_REPO_ROOT;
  let privateDenyPath;
  let json = false;
  let quiet = false;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--staged') {
      mode = 'staged';
    } else if (arg === '--all') {
      mode = 'all';
    } else if (arg === '--dir') {
      mode = 'dir';
      targetDir = argv[++i];
      if (!targetDir) throw new Error('--dir requires a directory path');
    } else if (arg === '--root') {
      rootDir = argv[++i];
      if (!rootDir) throw new Error('--root requires a directory path');
    } else if (arg === '--private-deny') {
      privateDenyPath = argv[++i];
      if (!privateDenyPath) throw new Error('--private-deny requires a file path');
    } else if (arg === '--json') {
      json = true;
    } else if (arg === '--quiet') {
      quiet = true;
    } else if (arg === '-h' || arg === '--help') {
      console.log(
        [
          'Usage: node scripts/hygiene-check.mjs [--staged | --all | --dir <path>] [options]',
          '',
          'Options:',
          '  --staged                 Scan staged git files',
          '  --all                    Scan tracked + non-ignored repository files (default)',
          '  --dir <path>             Scan target directory (build outputs, logs, staging)',
          '  --root <path>            Override repository root',
          '  --private-deny <path>    Override local private-deny regex file',
          '  --json                   Output JSON report',
          '  --quiet                  Minimal output when clean',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return {
    mode: mode || 'all',
    targetDir,
    rootDir,
    privateDenyPath,
    json,
    quiet,
  };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  try {
    const opts = parseCliArgs(process.argv.slice(2));
    const report = runHygieneCheck(opts);
    if (opts.json) {
      console.log(JSON.stringify(report, null, 2));
    } else if (report.ok) {
      if (!opts.quiet) {
        const denyNote = report.privateDenyLoaded
          ? `local private-deny active (${report.privateDenyRuleCount} rules)`
          : 'no local private-deny file';
        console.log(
          `[hygiene-check] PASS (${report.mode}/${report.source}): ` +
            `${report.scannedTextFiles} text files scanned, ` +
            `${report.skippedBinaryFiles} binary files checked by path, ${denyNote}.`,
        );
      }
    } else {
      console.error(
        `[hygiene-check] FAIL (${report.mode}/${report.source}): ` +
          `${report.findings.length} violation(s) found across ${report.totalFiles} file(s):`,
      );
      for (const f of report.findings) {
        const loc = f.line > 0 ? `${f.file}:${f.line}` : f.file;
        console.error(`  - [${f.rule}] ${loc} — ${f.message}`);
      }
    }
    process.exit(report.ok ? 0 : 1);
  } catch (err) {
    console.error(`[hygiene-check] ERROR: ${err.message}`);
    process.exit(2);
  }
}
