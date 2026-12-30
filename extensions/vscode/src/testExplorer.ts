import {spawn, type ChildProcess} from "node:child_process";
import {statSync} from "node:fs";
import {readFile} from "node:fs/promises";
import * as path from "node:path";
import type * as vscode from "vscode";
import type {resolveCli as resolveCliFn} from "./cli";

export interface DiscoveredTest {
  name: string;
  qualifiedName: string;
  packageName: string;
  moduleName: string;
  className?: string;
  line: number;
  endLine: number;
  filePath: string;
}

export interface TestFailureLocation {
  file: string;
  line: number;
  message: string;
}

export interface ParsedTestFailure {
  name: string;
  messages: string[];
  locations: TestFailureLocation[];
  timedOut: boolean;
}

export interface ParsedTestOutput {
  passed: number;
  failed: number;
  hasSummary: boolean;
  failures: Map<string, ParsedTestFailure>;
  passedNames: string[];
}

interface Token {
  kind: "ident" | "meta" | "symbol";
  value: string;
  line: number;
}

const ANSI_PATTERN = /\x1b\[[0-9;]*m/g;
/** Directories no scan for tests enters: build outputs and other projects' code. */
const EXCLUDED_DIRECTORIES = ["node_modules", "build", "out", ".git", "vendor"];
/** How many files a scan for tests reads at a time. */
const SCAN_CONCURRENCY = 16;
const FUNCTION_MODIFIERS = new Set([
  "public",
  "private",
  "static",
  "inline",
  "extern",
  "override",
  "final",
  "dynamic",
  "macro",
  "internal",
  "overload"
]);

function extractModuleName(filePath: string): string {
  const normalized = filePath.replace(/\\/g, "/");
  const lastSlash = normalized.lastIndexOf("/");
  const base = lastSlash >= 0 ? normalized.slice(lastSlash + 1) : normalized;
  return base.endsWith(".hx") ? base.slice(0, -3) : base;
}

function isIdentStart(ch: string): boolean {
  const code = ch.charCodeAt(0);
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code === 95;
}

function isIdentPart(ch: string): boolean {
  const code = ch.charCodeAt(0);
  return isIdentStart(ch) || (code >= 48 && code <= 57);
}

function tokenizeHaxe(text: string): Token[] {
  const tokens: Token[] = [];
  const len = text.length;
  let i = 0;
  let line = 0;

  while (i < len) {
    const ch = text[i];

    if (ch === "\n") {
      line++;
      i++;
      continue;
    }
    if (ch === " " || ch === "\t" || ch === "\r") {
      i++;
      continue;
    }

    // Line comment
    if (ch === "/" && i + 1 < len && text[i + 1] === "/") {
      i += 2;
      while (i < len && text[i] !== "\n") i++;
      continue;
    }

    // Block comment
    if (ch === "/" && i + 1 < len && text[i + 1] === "*") {
      i += 2;
      while (i < len) {
        if (text[i] === "\n") {
          line++;
          i++;
        } else if (text[i] === "*" && i + 1 < len && text[i + 1] === "/") {
          i += 2;
          break;
        } else {
          i++;
        }
      }
      continue;
    }

    // Conditional compilation directives (#if, #elseif, #else, #end, #error)
    if (ch === "#") {
      i++;
      while (i < len && text[i] !== "\n") i++;
      continue;
    }

    // String literals ("..." or '...')
    if (ch === "\"" || ch === "'") {
      const quote = ch;
      i++;
      while (i < len) {
        const c = text[i];
        if (c === "\\") {
          if (i + 1 < len && text[i + 1] === "\n") line++;
          i += 2;
          continue;
        }
        if (c === "\n") line++;
        i++;
        if (c === quote) break;
      }
      continue;
    }

    // Metadata (@:name or @name)
    if (ch === "@") {
      const startLine = line;
      let j = i + 1;
      if (j < len && text[j] === ":") j++;
      const nameStart = j;
      while (j < len && (isIdentPart(text[j]) || text[j] === ".")) j++;
      if (j > nameStart) {
        const metaText = text.slice(i, j);
        tokens.push({kind: "meta", value: metaText, line: startLine});
        i = j;
        // Skip optional metadata argument list (...)
        let k = i;
        while (k < len && (text[k] === " " || text[k] === "\t")) k++;
        if (k < len && text[k] === "(") {
          let parenDepth = 0;
          while (k < len) {
            const c = text[k];
            if (c === "\n") line++;
            else if (c === "\"" || c === "'") {
              const q = c;
              k++;
              while (k < len) {
                if (text[k] === "\\") {
                  if (k + 1 < len && text[k + 1] === "\n") line++;
                  k += 2;
                  continue;
                }
                if (text[k] === "\n") line++;
                const cur = text[k++];
                if (cur === q) break;
              }
              continue;
            } else if (c === "(") parenDepth++;
            else if (c === ")") {
              parenDepth--;
              if (parenDepth === 0) {
                k++;
                break;
              }
            }
            k++;
          }
          i = k;
        }
        continue;
      }
      i++;
      continue;
    }

    // Identifiers & keywords
    if (isIdentStart(ch)) {
      const start = i;
      const startLine = line;
      i++;
      while (i < len && isIdentPart(text[i])) i++;
      tokens.push({kind: "ident", value: text.slice(start, i), line: startLine});
      continue;
    }

    // Structural symbols
    if (ch === "{" || ch === "}" || ch === "(" || ch === ")" || ch === ";" || ch === "." || ch === ":") {
      tokens.push({kind: "symbol", value: ch, line});
      i++;
      continue;
    }

    i++;
  }

  return tokens;
}

function findFunctionEndLine(tokens: Token[], fnIndex: number): number {
  const fnLine = tokens[fnIndex].line;
  let i = fnIndex + 1;
  // Skip function name
  if (i < tokens.length && tokens[i].kind === "ident") i++;

  // Skip optional parameter list (...)
  let parenDepth = 0;
  let seenParams = false;
  while (i < tokens.length) {
    const tok = tokens[i];
    if (tok.kind === "symbol" && tok.value === "(") {
      parenDepth++;
      seenParams = true;
    } else if (tok.kind === "symbol" && tok.value === ")") {
      parenDepth--;
      if (parenDepth === 0 && seenParams) {
        i++;
        break;
      }
    } else if (!seenParams && tok.kind === "symbol" && (tok.value === "{" || tok.value === ";")) {
      break;
    }
    i++;
  }

  // Scan past return type until function body '{' or terminating ';'
  while (i < tokens.length) {
    const tok = tokens[i];
    if (tok.kind === "symbol" && tok.value === ";") {
      return tok.line;
    }
    if (tok.kind === "symbol" && tok.value === "{") {
      let depth = 0;
      while (i < tokens.length) {
        const inner = tokens[i];
        if (inner.kind === "symbol" && inner.value === "{") depth++;
        else if (inner.kind === "symbol" && inner.value === "}") {
          depth--;
          if (depth === 0) return inner.line;
        }
        i++;
      }
      return tokens[tokens.length - 1]?.line ?? fnLine;
    }
    i++;
  }

  return fnLine;
}

/** Whether `text` can hold a test at all, without tokenizing it: a test is a function with the metadata `@:test`, written so. */
export function mayContainTests(text: string): boolean {
  return text.includes("@:test");
}

/** The directories of a repository's submodules, relative to it, as the text of its `.gitmodules` lists them. */
export function submodulePaths(gitmodules: string): string[] {
  const paths: string[] = [];
  for (const line of gitmodules.split(/\r?\n/)) {
    const match = /^\s*path\s*=\s*(.+?)\s*$/.exec(line);
    if (match) paths.push(match[1].replace(/^"(.*)"$/, "$1").replace(/\/+$/, ""));
  }
  return paths;
}

/**
 * Whether the file at `relativePath` (from its workspace folder, with either separator) is in a directory no scan for tests
 * enters: an output, vendored code, or one of `submodules`, which are repositories of their own. A submodule opened as the
 * workspace folder is scanned, and a directory that only shares a submodule's name is too.
 */
export function isExcludedFromScan(relativePath: string, submodules: readonly string[]): boolean {
  const normalized = relativePath.replace(/\\/g, "/");
  const directories = normalized.split("/").slice(0, -1);
  return directories.some(directory => EXCLUDED_DIRECTORIES.includes(directory))
    || submodules.some(submodule => normalized.startsWith(`${submodule}/`));
}

/** Runs `work` on each of `items`, at most `limit` at a time. */
export async function forEachLimited<T>(
  items: readonly T[],
  limit: number,
  work: (item: T) => Promise<void>
): Promise<void> {
  let next = 0;
  const worker = async (): Promise<void> => {
    while (next < items.length) await work(items[next++]);
  };
  await Promise.all(Array.from({length: Math.min(limit, items.length)}, worker));
}

export function discoverTestsInText(text: string, filePath: string): DiscoveredTest[] {
  if (!mayContainTests(text)) return [];
  const tokens = tokenizeHaxe(text);
  const moduleName = extractModuleName(filePath);
  const results: DiscoveredTest[] = [];

  let packageName = "";
  let braceDepth = 0;
  let pendingClassName: string | undefined;
  let activeClass: {name: string; depth: number} | undefined;

  let pendingTestMeta = false;
  let hasStaticModifier = false;

  const resetDeclarationState = (): void => {
    pendingTestMeta = false;
    hasStaticModifier = false;
  };

  for (let i = 0; i < tokens.length; i++) {
    const tok = tokens[i];

    // Parse `package a.b.c;` at top level
    if (braceDepth === 0 && tok.kind === "ident" && tok.value === "package" && !packageName) {
      const parts: string[] = [];
      let j = i + 1;
      while (j < tokens.length) {
        const next = tokens[j];
        if (next.kind === "symbol" && next.value === ";") {
          i = j;
          break;
        }
        if (next.kind === "ident") parts.push(next.value);
        j++;
      }
      packageName = parts.join(".");
      resetDeclarationState();
      continue;
    }

    if (tok.kind === "symbol") {
      if (tok.value === "{") {
        braceDepth++;
        if (pendingClassName !== undefined && braceDepth === 1) {
          activeClass = {name: pendingClassName, depth: braceDepth};
          pendingClassName = undefined;
        }
        resetDeclarationState();
      } else if (tok.value === "}") {
        if (activeClass && braceDepth === activeClass.depth) {
          activeClass = undefined;
        }
        braceDepth = Math.max(0, braceDepth - 1);
        resetDeclarationState();
      } else if (tok.value === ";") {
        pendingClassName = undefined;
        resetDeclarationState();
      }
      continue;
    }

    // Track top-level class declarations
    if (braceDepth === 0 && tok.kind === "ident" && tok.value === "class") {
      const next = tokens[i + 1];
      if (next && next.kind === "ident") {
        pendingClassName = next.value;
      }
      resetDeclarationState();
      continue;
    }

    // Only discover module-level (depth 0) or class-member (depth 1 inside class) tests
    const inModuleScope = braceDepth === 0;
    const inClassScope = activeClass !== undefined && braceDepth === activeClass.depth;
    if (!inModuleScope && !inClassScope) {
      continue;
    }

    if (tok.kind === "meta") {
      if (tok.value === "@:test") {
        pendingTestMeta = true;
      }
      continue;
    }

    if (tok.kind === "ident") {
      if (FUNCTION_MODIFIERS.has(tok.value)) {
        if (tok.value === "static") hasStaticModifier = true;
        continue;
      }

      if (tok.value === "function") {
        const nameTok = tokens[i + 1];
        if (pendingTestMeta && nameTok && nameTok.kind === "ident") {
          if (inModuleScope || (inClassScope && hasStaticModifier)) {
            const fnName = nameTok.value;
            const qualifiedModule = packageName ? `${packageName}.${moduleName}` : moduleName;
            const className = inClassScope ? activeClass?.name : undefined;
            const qualifiedName = className && className !== moduleName
              ? `${qualifiedModule}.${className}.${fnName}`
              : `${qualifiedModule}.${fnName}`;
            const endLine = findFunctionEndLine(tokens, i);
            results.push({
              name: fnName,
              qualifiedName,
              packageName,
              moduleName,
              ...(className ? {className} : {}),
              line: tok.line,
              endLine: Math.max(tok.line, endLine),
              filePath
            });
          }
        }
        resetDeclarationState();
        continue;
      }

      // Any other keyword/identifier breaks a pending @:test declaration prefix
      if (
        tok.value === "var" ||
        tok.value === "enum" ||
        tok.value === "interface" ||
        tok.value === "struct" ||
        tok.value === "typedef" ||
        tok.value === "abstract" ||
        tok.value === "import" ||
        tok.value === "using"
      ) {
        resetDeclarationState();
      }
    }
  }

  return results;
}

export function parseTestOutput(rawOutput: string): ParsedTestOutput {
  const clean = rawOutput.replace(ANSI_PATTERN, "");
  const lines = clean.split(/\r?\n/);

  const failures = new Map<string, ParsedTestFailure>();
  const passedNames: string[] = [];
  let passed = 0;
  let failed = 0;
  let hasSummary = false;
  let currentFailure: ParsedTestFailure | undefined;

  for (const line of lines) {
    const summaryMatch = /^\s*(\d+)\s+passed,\s*(\d+)\s+failed\s*$/.exec(line);
    if (summaryMatch) {
      passed = Number.parseInt(summaryMatch[1], 10);
      failed = Number.parseInt(summaryMatch[2], 10);
      hasSummary = true;
      currentFailure = undefined;
      continue;
    }

    const failMatch = /^FAIL\s+(\S+)\s*$/.exec(line);
    if (failMatch) {
      const name = failMatch[1];
      currentFailure = failures.get(name);
      if (!currentFailure) {
        currentFailure = {name, messages: [], locations: [], timedOut: false};
        failures.set(name, currentFailure);
      }
      continue;
    }

    const passMatch = /^PASS\s+(\S+)\s*$/.exec(line);
    if (passMatch) {
      passedNames.push(passMatch[1]);
      currentFailure = undefined;
      continue;
    }

    if (currentFailure && /^\s+\S/.test(line)) {
      const detail = line.trim();
      currentFailure.messages.push(detail);
      if (/^timed out after\b/i.test(detail)) {
        currentFailure.timedOut = true;
      }
      const locMatch = /^(.+?):(\d+):\s*(.+)$/.exec(detail);
      if (locMatch) {
        const parsedLine = Number.parseInt(locMatch[2], 10);
        if (Number.isInteger(parsedLine) && parsedLine > 0) {
          currentFailure.locations.push({
            file: locMatch[1],
            line: parsedLine,
            message: locMatch[3]
          });
        }
      }
      continue;
    }

    if (line.trim().length > 0) {
      currentFailure = undefined;
    }
  }

  return {passed, failed, hasSummary, failures, passedNames};
}

function defaultFileExists(filePath: string): boolean {
  try {
    return statSync(filePath).isFile();
  } catch {
    return false;
  }
}

export function findNearestProjectDir(
  filePath: string,
  stopAtDir?: string,
  exists: (p: string) => boolean = defaultFileExists
): string | undefined {
  const isWin = /^[A-Za-z]:\\/.test(filePath) || filePath.includes("\\");
  const pathMod = isWin ? path.win32 : path.posix;
  let current = pathMod.dirname(pathMod.resolve(filePath));
  const normalizedStop = stopAtDir ? pathMod.resolve(stopAtDir) : undefined;
  const compareKey = (p: string): string => (isWin ? p.toLowerCase() : p);
  const stopKey = normalizedStop ? compareKey(normalizedStop) : undefined;

  while (true) {
    if (exists(pathMod.join(current, "haxeon.toml")) || exists(pathMod.join(current, "haxeon.json"))) {
      return current;
    }
    if (stopKey && compareKey(current) === stopKey) break;
    const parent = pathMod.dirname(current);
    if (parent === current) break;
    current = parent;
  }

  return undefined;
}

export function matchFailureForTest(
  failures: Map<string, ParsedTestFailure>,
  test: Pick<DiscoveredTest, "qualifiedName" | "moduleName" | "name">
): ParsedTestFailure | undefined {
  const exact = failures.get(test.qualifiedName);
  if (exact) return exact;
  const moduleSuffix = `.${test.moduleName}.${test.name}`;
  for (const failure of failures.values()) {
    if (failure.name.endsWith(moduleSuffix)) return failure;
  }
  const fnSuffix = `.${test.name}`;
  for (const failure of failures.values()) {
    if (failure.name === test.name || failure.name.endsWith(fnSuffix)) return failure;
  }
  return undefined;
}

export interface TestMatchCandidate<T> {
  filePath: string;
  test: Pick<DiscoveredTest, "qualifiedName" | "moduleName" | "name">;
  value: T;
}

function normalizeMatchPath(filePath: string): string {
  const normalized = filePath.replace(/\\/g, "/");
  return /^[A-Za-z]:\//.test(normalized) ? normalized.toLowerCase() : normalized;
}

function pathMatchesQuery(candidatePath: string, queryPath: string): "exact" | "suffix" | "none" {
  const candidate = normalizeMatchPath(candidatePath);
  const rawQuery = normalizeMatchPath(queryPath).replace(/^\.\//, "");
  if (!rawQuery) return "none";
  const query = /^[a-z]:\//.test(candidate) ? rawQuery.toLowerCase() : rawQuery;
  if (candidate === query) return "exact";
  if (candidate.endsWith(`/${query}`)) return "suffix";
  return "none";
}

export function findMatchingTestCandidate<T>(
  candidates: readonly TestMatchCandidate<T>[],
  filePath?: string,
  qualifiedName?: string
): T | undefined {
  if (!qualifiedName) return undefined;

  const exactFileMatches: TestMatchCandidate<T>[] = [];
  const suffixFileMatches: TestMatchCandidate<T>[] = [];
  const qualifiedMatches: TestMatchCandidate<T>[] = [];

  for (const entry of candidates) {
    const fileMatch = filePath ? pathMatchesQuery(entry.filePath, filePath) : "none";
    const nameExact = entry.test.qualifiedName === qualifiedName;
    if (fileMatch === "exact" && nameExact) return entry.value;
    if (fileMatch === "suffix" && nameExact) suffixFileMatches.push(entry);
    if (nameExact) qualifiedMatches.push(entry);
    if (fileMatch === "exact") exactFileMatches.push(entry);
  }

  if (suffixFileMatches.length > 0) return suffixFileMatches[0].value;
  if (qualifiedMatches.length > 0) return qualifiedMatches[0].value;

  const dot = qualifiedName.lastIndexOf(".");
  const shortName = dot >= 0 ? qualifiedName.slice(dot + 1) : qualifiedName;
  const suffixName = `.${qualifiedName}`;

  const matchInScope = (scope: readonly TestMatchCandidate<T>[]): T | undefined => {
    const bySuffix = scope.filter(entry => entry.test.qualifiedName.endsWith(suffixName));
    if (bySuffix.length === 1) return bySuffix[0].value;
    const byShort = scope.filter(entry => entry.test.name === shortName);
    if (byShort.length === 1) return byShort[0].value;
    return undefined;
  };

  if (exactFileMatches.length > 0) {
    const hit = matchInScope(exactFileMatches);
    if (hit !== undefined) return hit;
  }

  if (filePath) {
    const suffixScoped = candidates.filter(entry => pathMatchesQuery(entry.filePath, filePath) === "suffix");
    if (suffixScoped.length > 0) {
      const hit = matchInScope(suffixScoped);
      if (hit !== undefined) return hit;
    }
  }

  return matchInScope(candidates);
}

// --- VS Code Test Explorer integration ---

type TestItemData =
  | {kind: "project"; projectDir: string; workspaceFolder?: vscode.WorkspaceFolder}
  | {kind: "file"; projectDir: string; filePath: string; qualifiedModule: string}
  | {kind: "test"; projectDir: string; filePath: string; test: DiscoveredTest};

function formatTerminalOutput(chunk: string): string {
  return chunk.replace(/\r?\n/g, "\r\n");
}

function collectLeafTestItems(
  item: vscode.TestItem,
  itemData: WeakMap<vscode.TestItem, TestItemData>,
  out: vscode.TestItem[]
): void {
  const data = itemData.get(item);
  if (data?.kind === "test") {
    out.push(item);
    return;
  }
  item.children.forEach(child => collectLeafTestItems(child, itemData, out));
}

export function registerTestExplorer(context: vscode.ExtensionContext): vscode.TestController {
  // Loaded lazily so pure-Node unit tests can import discovery/parsing helpers without the VS Code runtime.
  const vscodeApi = require("vscode") as typeof import("vscode");
  const {resolveCli} = require("./cli") as {resolveCli: typeof resolveCliFn};

  const controller = vscodeApi.tests.createTestController("haxeonTestController", "Haxeon Tests");
  const itemData = new WeakMap<vscode.TestItem, TestItemData>();
  const fileToProjectId = new Map<string, string>();

  const getOrCreateProjectItem = (projectDir: string): vscode.TestItem => {
    const id = `project:${projectDir}`;
    const existing = controller.items.get(id);
    if (existing) return existing;

    const folder = vscodeApi.workspace.getWorkspaceFolder(vscodeApi.Uri.file(projectDir));
    let label = path.basename(projectDir);
    if (folder) {
      const rel = path.relative(folder.uri.fsPath, projectDir);
      label = rel ? `${folder.name}/${rel.replace(/\\/g, "/")}` : folder.name;
    }

    const projectItem = controller.createTestItem(id, label, vscodeApi.Uri.file(projectDir));
    projectItem.canResolveChildren = false;
    itemData.set(projectItem, {kind: "project", projectDir, workspaceFolder: folder});
    controller.items.add(projectItem);
    return projectItem;
  };

  const removeFileFromTree = (filePath: string): void => {
    const projectId = fileToProjectId.get(filePath);
    if (!projectId) return;
    fileToProjectId.delete(filePath);

    const projectItem = controller.items.get(projectId);
    if (!projectItem) return;
    projectItem.children.delete(`file:${filePath}`);
    if (projectItem.children.size === 0) {
      controller.items.delete(projectId);
    }
  };

  const updateFileTests = (uri: vscode.Uri, text: string): void => {
    const filePath = uri.fsPath;
    if (!filePath.endsWith(".hx")) return;

    const discovered = discoverTestsInText(text, filePath);
    if (discovered.length === 0) {
      removeFileFromTree(filePath);
      return;
    }

    const folder = vscodeApi.workspace.getWorkspaceFolder(uri);
    const projectDir = findNearestProjectDir(filePath, folder?.uri.fsPath) ?? folder?.uri.fsPath ?? path.dirname(filePath);
    const projectId = `project:${projectDir}`;

    const previousProjectId = fileToProjectId.get(filePath);
    if (previousProjectId && previousProjectId !== projectId) {
      removeFileFromTree(filePath);
    }

    const projectItem = getOrCreateProjectItem(projectDir);
    fileToProjectId.set(filePath, projectId);

    const fileId = `file:${filePath}`;
    const relPath = path.relative(projectDir, filePath).replace(/\\/g, "/");
    const first = discovered[0];
    const qualifiedModule = first.packageName ? `${first.packageName}.${first.moduleName}` : first.moduleName;

    let fileItem = projectItem.children.get(fileId);
    if (!fileItem) {
      fileItem = controller.createTestItem(fileId, relPath || path.basename(filePath), uri);
      projectItem.children.add(fileItem);
    }
    itemData.set(fileItem, {kind: "file", projectDir, filePath, qualifiedModule});

    const nextChildren: vscode.TestItem[] = [];
    for (const test of discovered) {
      const testId = `test:${filePath}:${test.qualifiedName}:${test.line}`;
      const label = test.className && test.className !== test.moduleName
        ? `${test.className}.${test.name}`
        : test.name;
      const testItem = controller.createTestItem(testId, label, uri);
      testItem.range = new vscodeApi.Range(test.line, 0, test.endLine, 0);
      itemData.set(testItem, {kind: "test", projectDir, filePath, test});
      nextChildren.push(testItem);
    }
    fileItem.children.replace(nextChildren);
  };

  const scanFileUri = async (uri: vscode.Uri): Promise<void> => {
    if (uri.scheme !== "file" || !uri.fsPath.endsWith(".hx")) return;
    try {
      const openDoc = vscodeApi.workspace.textDocuments.find(doc => doc.uri.fsPath === uri.fsPath);
      const text = openDoc ? openDoc.getText() : await readFile(uri.fsPath, "utf8");
      updateFileTests(uri, text);
    } catch {
      removeFileFromTree(uri.fsPath);
    }
  };

  // By workspace folder, read when a scan starts.
  const submodulesByFolder = new Map<string, string[]>();

  const readSubmodules = async (folder: vscode.WorkspaceFolder): Promise<string[]> => {
    let paths: string[] = [];
    try {
      paths = submodulePaths(await readFile(path.join(folder.uri.fsPath, ".gitmodules"), "utf8"));
    } catch {
      // Not a repository's root, or one without submodules.
    }
    submodulesByFolder.set(folder.uri.fsPath, paths);
    return paths;
  };

  const isScanned = (uri: vscode.Uri): boolean => {
    const folder = vscodeApi.workspace.getWorkspaceFolder(uri);
    if (!folder) return true;
    const relative = path.relative(folder.uri.fsPath, uri.fsPath);
    return !isExcludedFromScan(relative, submodulesByFolder.get(folder.uri.fsPath) ?? []);
  };

  const scanChangedFile = (uri: vscode.Uri): void => {
    if (isScanned(uri)) void scanFileUri(uri);
  };

  let discovery: Promise<void> | undefined;

  const scanWorkspace = async (): Promise<void> => {
    for (const folder of vscodeApi.workspace.workspaceFolders ?? []) {
      // Excluded from the search too, so that it does not walk them.
      const excluded = [
        ...EXCLUDED_DIRECTORIES.map(directory => `**/${directory}/**`),
        ...(await readSubmodules(folder)).map(submodule => `${submodule}/**`)
      ];
      const files = await vscodeApi.workspace.findFiles(
        new vscodeApi.RelativePattern(folder, "**/*.hx"),
        new vscodeApi.RelativePattern(folder, `{${excluded.join(",")}}`)
      );
      await forEachLimited(files.filter(isScanned), SCAN_CONCURRENCY, scanFileUri);
    }
  };

  // One scan at a time: the editor asks for the tests while the extension's own first scan still runs.
  const discoverAllTests = (): Promise<void> => {
    discovery ??= scanWorkspace().finally(() => {
      discovery = undefined;
    });
    return discovery;
  };

  controller.resolveHandler = async item => {
    if (!item) {
      await discoverAllTests();
    }
  };
  controller.refreshHandler = async () => {
    await discovery;
    controller.items.replace([]);
    fileToProjectId.clear();
    await discoverAllTests();
  };

  const runCliTestBatch = async (
    run: vscode.TestRun,
    projectDir: string,
    filter: string | undefined,
    leafItems: vscode.TestItem[],
    token: vscode.CancellationToken
  ): Promise<void> => {
    if (token.isCancellationRequested) {
      for (const item of leafItems) run.skipped(item);
      return;
    }

    const folder = vscodeApi.workspace.getWorkspaceFolder(vscodeApi.Uri.file(projectDir));
    const configured = vscodeApi.workspace.getConfiguration("haxeon", folder?.uri).get<string>("server.path", "haxeon");
    const workspacePaths = (vscodeApi.workspace.workspaceFolders ?? []).map(entry => entry.uri.fsPath);
    const resolved = resolveCli(configured, workspacePaths.length > 0 ? workspacePaths : [projectDir]);

    if (!resolved.found) {
      const msg = `Could not find Haxeon executable "${configured}". Install Haxeon or configure "haxeon.server.path" in Settings.`;
      run.appendOutput(`${msg}\r\n`);
      for (const item of leafItems) {
        run.errored(item, new vscodeApi.TestMessage(msg));
      }
      return;
    }

    const args = ["test", "--color=never"];
    if (filter) {
      args.push("--", "--filter", filter);
    }

    for (const item of leafItems) {
      run.started(item);
    }

    const startedAt = Date.now();
    let stdout = "";
    let stderr = "";
    let exitCode: number | null = null;
    let spawnError: Error | undefined;

    await new Promise<void>(resolve => {
      let child: ChildProcess;
      try {
        child = spawn(resolved.command, args, {
          cwd: projectDir,
          stdio: ["ignore", "pipe", "pipe"],
          shell: resolved.needsShell
        });
      } catch (err) {
        spawnError = err instanceof Error ? err : new Error(String(err));
        resolve();
        return;
      }

      const cancelDisposable = token.onCancellationRequested(() => {
        try {
          child.kill();
        } catch {
          // Process may have already exited.
        }
      });

      child.stdout?.setEncoding("utf8").on("data", (chunk: string) => {
        stdout += chunk;
        run.appendOutput(formatTerminalOutput(chunk));
      });
      child.stderr?.setEncoding("utf8").on("data", (chunk: string) => {
        stderr += chunk;
        run.appendOutput(formatTerminalOutput(chunk));
      });
      child.once("error", err => {
        spawnError = err;
        cancelDisposable.dispose();
        resolve();
      });
      child.once("close", code => {
        exitCode = code;
        cancelDisposable.dispose();
        resolve();
      });
    });

    const duration = Date.now() - startedAt;

    if (token.isCancellationRequested) {
      for (const item of leafItems) run.skipped(item);
      return;
    }

    if (spawnError) {
      const msg = new vscodeApi.TestMessage(`Failed to run haxeon test: ${spawnError.message}`);
      for (const item of leafItems) run.errored(item, msg, duration);
      return;
    }

    const combined = `${stdout}\n${stderr}`;
    const parsed = parseTestOutput(combined);
    const anyTimedOut = Array.from(parsed.failures.values()).some(f => f.timedOut);

    if (exitCode !== 0 && !parsed.hasSummary && parsed.failures.size === 0) {
      const detail = (stderr || stdout || `haxeon test exited with code ${exitCode ?? "unknown"}`).trim();
      const msg = new vscodeApi.TestMessage(detail);
      for (const item of leafItems) run.errored(item, msg, duration);
      return;
    }

    let seenTimeout = false;
    for (const item of leafItems) {
      const data = itemData.get(item);
      if (data?.kind !== "test") continue;

      const failure = matchFailureForTest(parsed.failures, data.test);
      if (failure) {
        if (failure.timedOut) seenTimeout = true;
        const messageText = failure.messages.length > 0 ? failure.messages.join("\n") : `Test ${failure.name} failed`;
        const message = new vscodeApi.TestMessage(messageText);
        const firstLoc = failure.locations[0];
        if (firstLoc) {
          const targetFile = path.isAbsolute(firstLoc.file)
            ? firstLoc.file
            : path.resolve(projectDir, firstLoc.file);
          message.location = new vscodeApi.Location(
            vscodeApi.Uri.file(targetFile),
            new vscodeApi.Position(Math.max(0, firstLoc.line - 1), 0)
          );
        }
        run.failed(item, message, duration);
      } else if (seenTimeout && anyTimedOut) {
        // TestRun stops after a timeout, so subsequent tests did not execute.
        run.skipped(item);
      } else if (exitCode === 0 || parsed.hasSummary) {
        run.passed(item, duration);
      } else {
        const detail = (stderr || stdout || `haxeon test exited with code ${exitCode ?? "unknown"}`).trim();
        run.errored(item, new vscodeApi.TestMessage(detail), duration);
      }
    }
  };

  const runProfileHandler = async (
    request: vscode.TestRunRequest,
    token: vscode.CancellationToken
  ): Promise<void> => {
    const run = controller.createTestRun(request);
    try {
      const excluded = new Set(request.exclude ?? []);
      const targets: vscode.TestItem[] = [];
      if (request.include && request.include.length > 0) {
        for (const item of request.include) {
          if (!excluded.has(item)) targets.push(item);
        }
      } else {
        controller.items.forEach(item => {
          if (!excluded.has(item)) targets.push(item);
        });
      }

      for (const target of targets) {
        if (token.isCancellationRequested) break;
        const data = itemData.get(target);
        if (!data) continue;

        const leaves: vscode.TestItem[] = [];
        collectLeafTestItems(target, itemData, leaves);
        const activeLeaves = leaves.filter(leaf => !excluded.has(leaf));
        if (activeLeaves.length === 0) continue;

        const hasExclusions = activeLeaves.length !== leaves.length;
        if (data.kind === "project" && !hasExclusions) {
          await runCliTestBatch(run, data.projectDir, undefined, activeLeaves, token);
        } else if (data.kind === "file" && !hasExclusions) {
          await runCliTestBatch(run, data.projectDir, `${data.qualifiedModule}.`, activeLeaves, token);
        } else {
          for (const leaf of activeLeaves) {
            if (token.isCancellationRequested) break;
            const leafData = itemData.get(leaf);
            if (leafData?.kind !== "test") continue;
            await runCliTestBatch(run, leafData.projectDir, leafData.test.qualifiedName, [leaf], token);
          }
        }
      }
    } finally {
      run.end();
    }
  };

  const debugProfileHandler = async (
    request: vscode.TestRunRequest,
    token: vscode.CancellationToken
  ): Promise<void> => {
    const run = controller.createTestRun(request);
    try {
      const excluded = new Set(request.exclude ?? []);
      const targets: vscode.TestItem[] = [];
      if (request.include && request.include.length > 0) {
        for (const item of request.include) {
          if (!excluded.has(item)) targets.push(item);
        }
      } else {
        controller.items.forEach(item => {
          if (!excluded.has(item)) targets.push(item);
        });
      }

      for (const target of targets) {
        if (token.isCancellationRequested) break;
        const data = itemData.get(target);
        if (!data) continue;

        const leaves: vscode.TestItem[] = [];
        collectLeafTestItems(target, itemData, leaves);
        const activeLeaves = leaves.filter(leaf => !excluded.has(leaf));
        if (activeLeaves.length === 0) continue;

        const filter = data.kind === "test"
          ? data.test.qualifiedName
          : data.kind === "file"
            ? `${data.qualifiedModule}.`
            : undefined;
        const folder = vscodeApi.workspace.getWorkspaceFolder(vscodeApi.Uri.file(data.projectDir));
        const debugConfig: vscode.DebugConfiguration = {
          type: "haxeon",
          request: "launch",
          name: filter ? `Debug Haxeon Test: ${target.label}` : `Debug Haxeon Tests: ${target.label}`,
          cwd: data.projectDir,
          args: filter ? ["--filter", filter] : []
        };

        for (const leaf of activeLeaves) run.started(leaf);

        let activeSession: vscode.DebugSession | undefined;
        let resolveSessionDone: (() => void) | undefined;
        const sessionDone = new Promise<void>(resolve => {
          resolveSessionDone = resolve;
        });

        const startListener = vscodeApi.debug.onDidStartDebugSession(session => {
          if (session.type === "haxeon" && session.name === debugConfig.name && !activeSession) {
            activeSession = session;
          }
        });
        const terminateListener = vscodeApi.debug.onDidTerminateDebugSession(session => {
          if (activeSession && session.id === activeSession.id) {
            resolveSessionDone?.();
          }
        });
        const cancelListener = token.onCancellationRequested(() => {
          if (activeSession) {
            void vscodeApi.debug.stopDebugging(activeSession);
          }
          resolveSessionDone?.();
        });

        try {
          const started = await vscodeApi.debug.startDebugging(folder, debugConfig);
          if (!started) {
            const msg = new vscodeApi.TestMessage("Could not start Haxeon debug session.");
            for (const leaf of activeLeaves) run.errored(leaf, msg);
          } else {
            await sessionDone;
          }
        } finally {
          startListener.dispose();
          terminateListener.dispose();
          cancelListener.dispose();
        }
      }
    } finally {
      run.end();
    }
  };

  const runProfile = controller.createRunProfile(
    "Run Haxeon Tests",
    vscodeApi.TestRunProfileKind.Run,
    runProfileHandler,
    true
  );
  const debugProfile = controller.createRunProfile(
    "Debug Haxeon Tests",
    vscodeApi.TestRunProfileKind.Debug,
    debugProfileHandler,
    false
  );

  const watcher = vscodeApi.workspace.createFileSystemWatcher("**/*.hx");
  watcher.onDidCreate(scanChangedFile);
  watcher.onDidChange(scanChangedFile);
  watcher.onDidDelete(uri => removeFileFromTree(uri.fsPath));

  const openDocListener = vscodeApi.workspace.onDidOpenTextDocument(doc => {
    if (doc.uri.scheme === "file" && doc.uri.fsPath.endsWith(".hx")) {
      updateFileTests(doc.uri, doc.getText());
    }
  });
  const changeDocListener = vscodeApi.workspace.onDidChangeTextDocument(event => {
    const doc = event.document;
    if (doc.uri.scheme === "file" && doc.uri.fsPath.endsWith(".hx")) {
      updateFileTests(doc.uri, doc.getText());
    }
  });
  const workspaceFoldersListener = vscodeApi.workspace.onDidChangeWorkspaceFolders(async () => {
    // A scan that runs does not know the folders added since.
    await discovery;
    await discoverAllTests();
  });

  const runTestCommand = vscodeApi.commands.registerCommand(
    "haxeon.runTest",
    async (filePath?: string, qualifiedName?: string): Promise<void> => {
      if (!qualifiedName) {
        await vscodeApi.commands.executeCommand("testing.runCurrentFile");
        return;
      }

      const resolveDiskPath = (rawPath?: string): string | undefined => {
        if (!rawPath) return undefined;
        if (path.isAbsolute(rawPath) && defaultFileExists(rawPath)) return rawPath;
        const activePath = vscodeApi.window.activeTextEditor?.document.uri.fsPath;
        if (activePath && pathMatchesQuery(activePath, rawPath) !== "none") return activePath;
        for (const folder of vscodeApi.workspace.workspaceFolders ?? []) {
          const direct = path.resolve(folder.uri.fsPath, rawPath);
          if (defaultFileExists(direct)) return direct;
          const underSrc = path.resolve(folder.uri.fsPath, "src", rawPath);
          if (defaultFileExists(underSrc)) return underSrc;
        }
        return undefined;
      };

      const diskPath = resolveDiskPath(filePath);
      if (diskPath && !fileToProjectId.has(diskPath)) {
        await scanFileUri(vscodeApi.Uri.file(diskPath));
      }

      const collectCandidates = (): TestMatchCandidate<vscode.TestItem>[] => {
        const out: TestMatchCandidate<vscode.TestItem>[] = [];
        const walk = (item: vscode.TestItem): void => {
          const data = itemData.get(item);
          if (data?.kind === "test") {
            out.push({filePath: data.filePath, test: data.test, value: item});
            return;
          }
          item.children.forEach(child => walk(child));
        };
        controller.items.forEach(item => walk(item));
        return out;
      };

      let targetItem = findMatchingTestCandidate(collectCandidates(), diskPath ?? filePath, qualifiedName);
      if (!targetItem) {
        await discoverAllTests();
        targetItem = findMatchingTestCandidate(collectCandidates(), diskPath ?? filePath, qualifiedName);
      }

      if (targetItem) {
        const cts = new vscodeApi.CancellationTokenSource();
        try {
          await runProfileHandler(
            new vscodeApi.TestRunRequest([targetItem], undefined, runProfile),
            cts.token
          );
        } finally {
          cts.dispose();
        }
        return;
      }

      const fallbackFile = diskPath ?? vscodeApi.window.activeTextEditor?.document.uri.fsPath;
      const folder = fallbackFile
        ? vscodeApi.workspace.getWorkspaceFolder(vscodeApi.Uri.file(fallbackFile))
        : vscodeApi.workspace.workspaceFolders?.[0];
      const projectDir = (fallbackFile ? findNearestProjectDir(fallbackFile, folder?.uri.fsPath) : undefined)
        ?? folder?.uri.fsPath;
      if (!projectDir) {
        void vscodeApi.window.showErrorMessage(`Could not locate a Haxeon project to run test "${qualifiedName}".`);
        return;
      }

      const configured = vscodeApi.workspace.getConfiguration("haxeon", folder?.uri).get<string>("server.path", "haxeon");
      const workspacePaths = (vscodeApi.workspace.workspaceFolders ?? []).map(entry => entry.uri.fsPath);
      const resolved = resolveCli(configured, workspacePaths.length > 0 ? workspacePaths : [projectDir]);
      if (!resolved.found) {
        void vscodeApi.window.showErrorMessage(
          `Could not find Haxeon executable "${configured}". Install Haxeon or configure "haxeon.server.path" in Settings.`
        );
        return;
      }

      const execution = new vscodeApi.ShellExecution(
        resolved.command,
        ["test", "--color=never", "--", "--filter", qualifiedName],
        {cwd: projectDir}
      );
      const task = new vscodeApi.Task(
        {type: "haxeon", command: "test", args: ["--color=never", "--", "--filter", qualifiedName]},
        folder ?? vscodeApi.TaskScope.Workspace,
        `test ${qualifiedName}`,
        "haxeon",
        execution,
        "$haxeon"
      );
      task.group = vscodeApi.TaskGroup.Test;
      await vscodeApi.tasks.executeTask(task);
    }
  );

  context.subscriptions.push(
    controller,
    runProfile,
    debugProfile,
    runTestCommand,
    watcher,
    openDocListener,
    changeDocListener,
    workspaceFoldersListener
  );

  void discoverAllTests();
  return controller;
}
