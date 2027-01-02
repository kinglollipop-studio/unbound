import { lstat, realpath, stat } from "node:fs/promises";
import path from "node:path";

const inheritedVariables = ["PATH", "LANG", "LC_ALL", "LC_CTYPE"];

export function filmEnvironment(parent = process.env) {
  const env = { PATH: "/usr/local/bin:/usr/bin:/bin" };
  for (const name of inheritedVariables) {
    if (typeof parent[name] === "string" && parent[name]) env[name] = parent[name];
  }
  return env;
}

const downloadVariables = [
  "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
  "http_proxy", "https_proxy", "all_proxy", "no_proxy",
  "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "NODE_EXTRA_CA_CERTS",
  "npm_config_proxy", "npm_config_https_proxy", "npm_config_noproxy", "npm_config_cafile",
  "NPM_CONFIG_PROXY", "NPM_CONFIG_HTTPS_PROXY", "NPM_CONFIG_NOPROXY", "NPM_CONFIG_CAFILE",
];

export function downloadEnvironment(parent = process.env) {
  const env = filmEnvironment(parent);
  for (const name of downloadVariables) {
    if (typeof parent[name] === "string" && parent[name]) env[name] = parent[name];
  }
  return env;
}

export async function projectRoot(directory) {
  const root = await realpath(directory);
  if (!(await stat(root)).isDirectory()) throw new Error("Choose a project folder first.");
  return root;
}

function inside(root, absolute) {
  const relative = path.relative(root, absolute);
  return relative !== ".." && !relative.startsWith(".." + path.sep) && !path.isAbsolute(relative);
}

// Resolve one component at a time: an output need not exist yet, and a
// dangling link must not be mistaken for a missing output file.
export async function projectPath(root, value, { cwd = root, label = "Path", allowRoot = false } = {}) {
  if (typeof value !== "string" || !value.trim() || path.isAbsolute(value) || /[:\\\x00-\x1f\x7f]/.test(value)) {
    throw new Error(label + " must be a relative path inside the project folder.");
  }
  const outside = () => new Error(label + " must stay inside the project folder.");
  let current = cwd === root ? root : await projectPath(root, path.relative(root, cwd) || ".", { label, allowRoot: true });
  if (!inside(root, current)) throw outside();
  for (const part of value.split("/")) {
    if (!part || part === ".") continue;
    current = path.resolve(current, part);
    if (!inside(root, current)) throw outside();
    let info;
    try { info = await lstat(current); }
    catch (error) {
      if (error.code === "ENOENT") continue;
      throw error;
    }
    if (info.isSymbolicLink()) {
      try { current = await realpath(current); }
      catch { throw new Error(label + " must point to a resolvable path inside the project folder."); }
      if (!inside(root, current)) throw outside();
    }
  }
  if (!allowRoot && current === root) throw outside();
  return current;
}
